<#
.SYNOPSIS
  Create a Hyper-V Gen2 Linux VM with an NVIDIA GPU partition attached.

.EXAMPLE
  .\New-GpupVM.ps1 -Name gpu1 -BaseVhdx C:\GPUP\template\gpup-base.vhdx -SeedIso C:\GPUP\template\gpup-seed.iso
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Name,
    [int]    $MemoryGB   = 8,
    [int]    $CpuCount   = 8,
    [int]    $DiskGB     = 64,
    [string] $SwitchName = 'Default Switch',
    [string] $Root       = 'C:\GPUP',
    [string] $BaseVhdx   = 'C:\GPUP\template\gpup-base.vhdx',
    [string] $SeedIso    = 'C:\GPUP\template\gpup-seed.iso',
    # Only needed on hosts with more than one partitionable GPU
    [string] $GpuInstancePath
)

$ErrorActionPreference = 'Stop'
function Say($m){ Write-Host "  $m" }

Write-Host "`n[1/5] Preflight" -ForegroundColor Cyan

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run this in an elevated PowerShell - the Hyper-V cmdlets require administrator."
}

if (Get-VM -Name $Name -ErrorAction SilentlyContinue) { throw "VM '$Name' already exists." }

if (-not (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue)) {
    $avail = (Get-VMSwitch | Select-Object -ExpandProperty Name) -join ', '
    throw "No virtual switch named '$SwitchName'. Available: $avail`n" +
          "       Pass one with -SwitchName. ('Default Switch' does not exist on Windows Server.)"
}

foreach ($f in @($BaseVhdx, $SeedIso)) {
    if (-not (Test-Path $f)) {
        throw "Missing: $f`n       Build both with: .\Build-GpupImage.ps1 -SshPubKey <path to .pub>"
    }
}
if ([IO.Path]::GetExtension($BaseVhdx) -ne '.vhdx') {
    throw "-BaseVhdx must be a .vhdx. Convert a cloud image with .\Build-GpupImage.ps1"
}
try { Get-VHD $BaseVhdx -ErrorAction Stop | Out-Null }
catch { throw "-BaseVhdx is not a readable VHDX: $($_.Exception.Message)" }

$gpus = @(Get-VMHostPartitionableGpu)
if (-not $gpus) { throw "No partitionable GPU found." }
if ($GpuInstancePath) {
    $gpu = $gpus | Where-Object Name -eq $GpuInstancePath | Select-Object -First 1
    if (-not $gpu) { throw "No partitionable GPU matches -GpuInstancePath '$GpuInstancePath'." }
} else {
    if ($gpus.Count -gt 1) {
        Write-Warning "$($gpus.Count) partitionable GPUs found; using the first. Select one with -GpuInstancePath."
    }
    $gpu = $gpus[0]
}
Say "GPU: $($gpu.Name.Split('#')[1])"

# GPU-P pins guest memory, so commit headroom is what matters, not free RAM.
$limit = (Get-Counter '\Memory\Commit Limit').CounterSamples[0].CookedValue
$used  = (Get-Counter '\Memory\Committed Bytes').CounterSamples[0].CookedValue
$headroomGB = [math]::Round(($limit - $used)/1GB, 1)
Say "commit headroom: $headroomGB GB"
if ($headroomGB -lt ($MemoryGB + 2)) { Write-Warning "Low commit headroom; the VM may fail to start." }

Write-Host "`n[2/5] Device assignment policy" -ForegroundColor Cyan
# Consumer GeForce cards are blocked by default policy.
$polKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\HyperV'
New-Item -Path $polKey -Force | Out-Null
foreach ($v in 'RequireSecureDeviceAssignment','RequireSupportedDeviceAssignment') {
    New-ItemProperty -Path $polKey -Name $v -Value 0 -PropertyType DWord -Force | Out-Null
}
Say "policy set"

Write-Host "`n[3/5] Creating VM '$Name'" -ForegroundColor Cyan
$vmDir = Join-Path $Root $Name
New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
$vhdx = Join-Path $vmDir "$Name-os.vhdx"

try {
    Copy-Item $BaseVhdx $vhdx
    if ((Get-VHD $vhdx).Size -lt ($DiskGB * 1GB)) { Resize-VHD -Path $vhdx -SizeBytes ($DiskGB * 1GB) }
    Say "disk: $vhdx ($DiskGB GB)"

    New-VM -Name $Name -Generation 2 -MemoryStartupBytes ($MemoryGB * 1GB) `
           -VHDPath $vhdx -Path $vmDir -SwitchName $SwitchName | Out-Null
} catch {
    Write-Warning "Failed - cleaning up."
    Remove-VM -Name $Name -Force -ErrorAction SilentlyContinue
    Remove-Item $vmDir -Recurse -Force -ErrorAction SilentlyContinue
    throw
}

Set-VMProcessor -VMName $Name -Count $CpuCount
Set-VMMemory    -VMName $Name -DynamicMemoryEnabled $false   # GPU-P requires static memory
Set-VM          -Name $Name -CheckpointType Disabled -AutomaticStopAction ShutDown
Set-VMFirmware  -VMName $Name -EnableSecureBoot Off          # unsigned DKMS modules
Add-VMDvdDrive  -VMName $Name -Path $SeedIso
Set-VMFirmware  -VMName $Name -FirstBootDevice (Get-VMHardDiskDrive -VMName $Name)
Say "gen2, $CpuCount vCPU, $MemoryGB GB static"

Write-Host "`n[4/5] Attaching GPU partition" -ForegroundColor Cyan
Set-VM -Name $Name -GuestControlledCacheTypes $true `
       -LowMemoryMappedIoSpace 1GB -HighMemoryMappedIoSpace 64GB
Add-VMGpuPartitionAdapter -VMName $Name -InstancePath $gpu.Name
Set-VMGpuPartitionAdapter -VMName $Name `
    -MinPartitionVRAM 1 -MaxPartitionVRAM 11 -OptimalPartitionVRAM 10 `
    -MinPartitionEncode 1 -MaxPartitionEncode 11 -OptimalPartitionEncode 10 `
    -MinPartitionDecode 1 -MaxPartitionDecode 11 -OptimalPartitionDecode 10 `
    -MinPartitionCompute 1 -MaxPartitionCompute 11 -OptimalPartitionCompute 10
Say "partition attached"

Write-Host "`n[5/5] Starting" -ForegroundColor Cyan
try {
    Start-VM -Name $Name -ErrorAction Stop
    Say "started"
} catch {
    Write-Warning "Start failed. Check Hyper-V-Worker-Admin for the real reason:"
    Write-Host '  Get-WinEvent -FilterHashtable @{LogName="Microsoft-Windows-Hyper-V-Worker-Admin";Level=1,2,3} -MaxEvents 5 | Format-List'
    throw
}

Write-Host "`nNext: find the guest IP, then Stage-GpupFiles.ps1 -VmIp <ip>`n" -ForegroundColor Green
