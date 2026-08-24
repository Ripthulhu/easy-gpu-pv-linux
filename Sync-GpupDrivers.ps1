<#
.SYNOPSIS
Re-stages GPU-P guests after the host GPU driver changes.

.DESCRIPTION
Compares the DriverStore folder each guest has installed against the one the
host is running now, and updates the guests that differ.

Reports only by default. Updating a running guest replaces libraries a live
CUDA process may be using, so it takes an explicit -Force.

.EXAMPLE
.\Sync-GpupDrivers.ps1 -User ubuntu

.EXAMPLE
.\Sync-GpupDrivers.ps1 -User ubuntu -Force
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$User,

    # Limit to these VMs. Default is every VM with a GPU partition adapter.
    [string[]]$VMName,

    # Address override for a single VM, when the guest has no hv-kvp-daemon and
    # so reports no address to the host. Stock cloud images do not ship it.
    [string]$Ssh,

    [string]$KeyFile = "$HOME\.ssh\id_ed25519",

    # Actually update drifted guests. Without this the script only reports.
    [switch]$Force,

    # These must match what Enable-GpupVM.ps1 was run with, or a guest it set up
    # cannot be updated: the installer refuses an untested distro without it.
    [switch]$Unsupported,
    [switch]$NoInstallDeps,

    [switch]$Register,
    [switch]$Unregister
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# StrictMode errors on reading $LASTEXITCODE before any native command has run.
$global:LASTEXITCODE = 0

if ($Ssh -and @($VMName).Count -ne 1) {
    throw "-Ssh names a single guest; pass exactly one -VMName with it."
}

$TaskName = 'GPUP driver sync'
$SshExe = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
$ScpExe = Join-Path $env:SystemRoot 'System32\OpenSSH\scp.exe'
$sshArgs = @('-i', $KeyFile, '-o', 'StrictHostKeyChecking=no', '-o', 'ConnectTimeout=8', '-o', 'BatchMode=yes')

function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
}

# ---------------------------------------------------------------- task

if ($Unregister) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed scheduled task '$TaskName'."
    return
}

if ($Register) {
    # At startup only: a daily trigger would fire -Force mid-workload. A host
    # driver update reboots the host anyway, which is when guests are cold.
    $me = $MyInvocation.MyCommand.Path
    $arg = "-NoProfile -ExecutionPolicy Bypass -File `"$me`" -User $User -KeyFile `"$KeyFile`" -Force$(if ($Unsupported) { ' -Unsupported' })$(if ($NoInstallDeps) { ' -NoInstallDeps' })"
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = 'PT5M'   # let the guests finish booting
    Register-ScheduledTask -TaskName $TaskName -Force -RunLevel Highest -User 'SYSTEM' `
        -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg) `
        -Trigger $trigger `
        -Settings (New-ScheduledTaskSettingsSet -StartWhenAvailable `
                      -ExecutionTimeLimit (New-TimeSpan -Hours 1)) | Out-Null
    Write-Host "Registered '$TaskName' (at startup, +5 min delay, -Force)."
    Write-Host "  script: $me"
    return
}

# A task registered against a path that no longer exists runs, fails silently,
# and reports success. Say so rather than letting it look armed.
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    $taskFile = ''
    if ($existing.Actions[0].Arguments -match '-File\s+"([^"]+)"') { $taskFile = $matches[1] }
    if ($taskFile -and -not (Test-Path -LiteralPath $taskFile)) {
        Write-Host "WARNING: scheduled task '$TaskName' points at a file that does not exist:" -ForegroundColor Yellow
        Write-Host "         $taskFile"
        Write-Host "         It cannot run. Re-register with -Register, or remove it with -Unregister."
        Write-Host ""
    }
}

# ---------------------------------------------------------------- host

$info = & (Join-Path $PSScriptRoot 'Build-GpupPayload.ps1') -InfoOnly
Write-Host "Host: $($info.Gpu)"
Write-Host "      $($info.InfFolder)  ($($info.DriverVersion))"
Write-Host ""

$vms = @(Get-VM | Where-Object {
    (-not $VMName -or $VMName -contains $_.Name) -and
    @(Get-VMGpuPartitionAdapter -VMName $_.Name -ErrorAction SilentlyContinue).Count -gt 0
})
if (-not $vms.Count) { Write-Host "No GPU-P VMs found."; return }

# ---------------------------------------------------------------- survey

$drifted = [Collections.Generic.List[object]]::new()
$checked = 0
$skipped = 0
foreach ($vm in $vms) {
    Write-Host "$($vm.Name) [$($vm.State)]"

    if ($vm.State -ne 'Running') {
        Write-Host "  not running - cannot be reached or updated"
        $skipped++
        continue
    }

    if ($Ssh) {
        $target = $Ssh
    } else {
        $ip = @(Get-VMNetworkAdapter -VMName $vm.Name -ErrorAction SilentlyContinue |
                    ForEach-Object { $_.IPAddresses }) |
                    Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -notmatch '^169\.254' } |
                    Select-Object -First 1
        if (-not $ip) {
            Write-Host "  no IPv4 over KVP - install hv-kvp-daemon in the guest, or pass -VMName $($vm.Name) -Ssh user@host"
            $skipped++; continue
        }
        $target = "$User@$ip"
    }
    # Drift is keyed on the folder name, not the version: Windows re-stages a
    # repaired install of the same version into a new hash folder, changing the
    # guest's driver path while the version stays put.
    # Capture before taking a line - piping into Select-Object -First can end the
    # pipeline before ssh sets $LASTEXITCODE.
    $out = & $SshExe @sshArgs $target 'readlink /usr/lib/gpup/drivers/current 2>/dev/null' 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Host "  unreachable over ssh"; $skipped++; continue }
    $guestFolder = @($out) | Select-Object -First 1

    if (-not $guestFolder) {
        Write-Host "  no gpup install found - run Enable-GpupVM.ps1 first"; $skipped++
        continue
    }
    if ($guestFolder -eq $info.InfFolder) {
        Write-Host "  in sync ($guestFolder)"; $checked++
        continue
    }

    Write-Host "  DRIFTED" -ForegroundColor Yellow
    Write-Host "    guest: $guestFolder"
    Write-Host "    host : $($info.InfFolder)"
    $checked++
    $drifted.Add([pscustomobject]@{ Name = $vm.Name; Target = $target })
}

Write-Host ""
if (-not $drifted.Count) {
    # "nothing drifted" is not good news when nothing could be inspected.
    if (-not $checked) {
        Write-Host "No guest could be checked ($skipped skipped or unreachable)." -ForegroundColor Yellow
        exit 1
    }
    Write-Host "$checked guest(s) in sync$(if ($skipped) { ", $skipped skipped or unreachable" })." -ForegroundColor Green
    return
}

if (-not $Force) {
    Write-Host "$($drifted.Count) guest(s) need updating. Not touching them: each is running," -ForegroundColor Yellow
    Write-Host "and replacing driver libraries under a live CUDA process will disrupt it."
    Write-Host ""
    Write-Host "  .\Sync-GpupDrivers.ps1 -User $User -Force"
    return
}

# ---------------------------------------------------------------- update

Write-Host "Updating $($drifted.Count) guest(s)."
foreach ($d in $drifted) { Write-Host "  $($d.Name) - work in progress on it will be disrupted" }
Write-Host ""

$staging = Join-Path $env:TEMP 'gpup-sync'
if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
New-Item -ItemType Directory -Path $staging -Force | Out-Null

& (Join-Path $PSScriptRoot 'Build-GpupPayload.ps1') -OutDir $staging
$tarball = Get-ChildItem -LiteralPath $staging -Filter '*.tar.zst' | Select-Object -First 1
if (-not $tarball) { throw "Build-GpupPayload.ps1 produced no archive." }

$failed = 0
foreach ($d in $drifted) {
    Write-Host ""
    Write-Host "=== $($d.Name) ==="
    try {
        # install-gpup.sh unpacks beside the live tree and renames into place, so
        # nothing is written over a file a running process has mapped.
        Invoke-Native $ScpExe (@('-i', $KeyFile, '-o', 'StrictHostKeyChecking=no',
            $tarball.FullName, (Join-Path $PSScriptRoot 'install-gpup.sh'),
            (Join-Path $PSScriptRoot 'verify-gpup.sh'), "$($d.Target):/tmp/")) "scp to $($d.Name)"

        Invoke-Native $SshExe (@('-i', $KeyFile, '-o', 'StrictHostKeyChecking=no', $d.Target,
            "chmod +x /tmp/install-gpup.sh /tmp/verify-gpup.sh && sudo /tmp/install-gpup.sh /tmp/$($tarball.Name)$(if ($Unsupported) { ' --unsupported' })$(if ($NoInstallDeps) { ' --no-install-deps' })")) `
            "install on $($d.Name)"

        Write-Host "  updated. No reboot needed; restart long-running GPU processes." -ForegroundColor Green
    } catch {
        $failed++
        Write-Host "  FAILED: $_" -ForegroundColor Red
        Write-Host "  $($d.Name) keeps its previous payload; nothing was left half-written."
    }
}

Remove-Item -LiteralPath $staging -Recurse -Force

Write-Host ""
if ($failed) {
    Write-Host "$failed of $($drifted.Count) guest(s) failed to update." -ForegroundColor Red
    exit 1
}
Write-Host "$($drifted.Count) guest(s) updated." -ForegroundColor Green
