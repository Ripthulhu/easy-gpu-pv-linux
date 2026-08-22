<#
.SYNOPSIS
  Keep GPU-P guests' driver userspace in sync with the host GPU driver.

.DESCRIPTION
  WSL never has this problem: it projects C:\Windows\System32\DriverStore\FileRepository
  into the guest as a live read-only 9p mount (/usr/lib/wsl/drivers, ~983 folders), so a host
  driver update is visible immediately with zero copying. That 9p channel is set up by the WSL
  service and is NOT available to ordinary Hyper-V VMs, so we copy instead - and a copy goes
  stale the moment the host driver updates.

  Symptoms of drift: nvidia-smi reports a KMD/userspace version mismatch, or CUDA/NVENC start
  failing after a Windows/NVIDIA update that the VM knows nothing about.

  This script compares the host driver version against a stamp written into each guest and
  re-stages only where they differ. Safe to run on a schedule; it is a no-op when in sync.

.EXAMPLE
  .\Sync-GpupDrivers.ps1                # check and fix any drifted VM
  .\Sync-GpupDrivers.ps1 -WhatIf        # report only
  .\Sync-GpupDrivers.ps1 -Register      # install a scheduled task (daily + at startup)
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch] $Register,
    [string] $VmUser = 'ubuntu',
    [string] $SshKey = "$env:USERPROFILE\.ssh\id_ed25519"
)

$ErrorActionPreference = 'Stop'
$Me = $MyInvocation.MyCommand.Path
function Say($m){ Write-Host "  $m" }

# ------------------------------------------------------------ scheduled task
if ($Register) {
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' `
              -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$Me`""
    # Daily plus at boot. A driver update usually lands with a reboot, so the startup
    # trigger catches it quickly without polling hard.
    $t1 = New-ScheduledTaskTrigger -Daily -At 04:20
    $t2 = New-ScheduledTaskTrigger -AtStartup
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopOnIdleEnd `
              -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskName 'GPUP driver sync' -Action $act -Trigger $t1,$t2 `
        -Settings $set -RunLevel Highest -User 'SYSTEM' -Force | Out-Null
    Write-Host "Registered scheduled task 'GPUP driver sync' (daily 04:20 + at startup)."
    return
}

# ------------------------------------------------------------- host driver
$dev = Get-PnpDevice -Class Display -Status OK | Where-Object FriendlyName -match 'NVIDIA' | Select-Object -First 1
if (-not $dev) { throw "No healthy NVIDIA display device." }
$hostVer = (Get-CimInstance Win32_VideoController | Where-Object Name -eq $dev.FriendlyName).DriverVersion
Write-Host "`nHost driver: $hostVer ($($dev.FriendlyName))" -ForegroundColor Cyan

# ------------------------------------------------------- find the GPU-P VMs
$vms = Get-VM | Where-Object {
    (Get-VMGpuPartitionAdapter -VMName $_.Name -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0
}
if (-not $vms) { Write-Host "No GPU-P VMs found."; return }

$drifted = @()
foreach ($vm in $vms) {
    Write-Host "`n$($vm.Name) [$($vm.State)]" -ForegroundColor Cyan
    if ($vm.State -ne 'Running') { Say "not running - skipped"; continue }

    # KVP gives us the guest IP without touching DHCP or the router. Needs
    # linux-cloud-tools-virtual-hwe-* and hv_utils in the guest.
    $ip = (Get-VMNetworkAdapter -VMName $vm.Name).IPAddresses |
              Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_ -notmatch '^169\.254' } |
              Select-Object -First 1
    if (-not $ip) { Say "no IP via KVP - is hv-kvp-daemon running in the guest?"; continue }
    Say "ip: $ip"

    $stamp = & ssh -i $SshKey -o StrictHostKeyChecking=no -o ConnectTimeout=8 `
                  "$VmUser@$ip" 'cat /usr/lib/wsl/.driver-version 2>/dev/null' 2>$null
    $stamp = ($stamp | Select-Object -First 1)
    if (-not $stamp) { $stamp = '(none)' }

    if ($stamp -eq $hostVer) {
        Say "guest: $stamp - in sync"
    } else {
        Say "guest: $stamp - DRIFTED"
        $drifted += [pscustomobject]@{ Vm = $vm.Name; Ip = $ip; Guest = $stamp }
    }
}

# --------------------------------------------------------------- re-stage
if (-not $drifted) { Write-Host "`nAll GPU-P VMs in sync.`n" -ForegroundColor Green; return }

Write-Host "`n$($drifted.Count) VM(s) need re-staging:" -ForegroundColor Yellow
$drifted | Format-Table -AutoSize

$stager = Join-Path (Split-Path $Me) 'Stage-GpupFiles.ps1'
foreach ($d in $drifted) {
    if ($PSCmdlet.ShouldProcess($d.Vm, "re-stage GPU driver files ($($d.Guest) -> $hostVer)")) {
        Write-Host "`nRe-staging $($d.Vm)..." -ForegroundColor Cyan
        & $stager -VmIp $d.Ip -VmUser $VmUser -SshKey $SshKey
        # stamp it so the next run is a no-op
        & ssh -i $SshKey -o StrictHostKeyChecking=no "$VmUser@$($d.Ip)" `
              "echo '$hostVer' | sudo tee /usr/lib/wsl/.driver-version >/dev/null"
        Write-Host "  $($d.Vm) re-staged. REBOOT it so libraries reload cleanly." -ForegroundColor Yellow
    }
}
Write-Host ""
