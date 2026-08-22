<#
.SYNOPSIS
  Create a Hyper-V Gen2 Linux VM with an NVIDIA GPU partition (GPU-PV) attached.

.DESCRIPTION
  Host-side half of the GPU-P setup. Creates the VM with every prerequisite
  GPU partitioning needs, relaxes the device-assignment policy that blocks
  consumer GeForce cards, and attaches a partition of the host GPU.

  Run Stage-GpupFiles.ps1 next, then setup-gpup-guest.sh inside the VM.

.EXAMPLE
  .\New-GpupVM.ps1 -Name gpup2 -MemoryGB 8 -CpuCount 8
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Name,
    [int]    $MemoryGB   = 8,
    [int]    $CpuCount   = 8,
    [int]    $DiskGB     = 64,
    [string] $SwitchName = 'Default Switch',
    [string] $Root       = 'C:\Hyper-V\GPUP',
    # Golden image: Ubuntu 24.04 + HWE 7.0 kernel + dxgkrnl + WSL GPU userspace
    # + Mesa Dozen, already verified 9/9 by verify-gpup.sh. Clone and go.
    [string] $BaseVhdx   = 'C:\Hyper-V\GPUP\template\gpup-gpu-ready.vhdx',
    [string] $SeedIso    = 'C:\Hyper-V\GPUP\template\gpup-seed.iso'
)

$ErrorActionPreference = 'Stop'

function Say($m){ Write-Host "  $m" }

# ---------------------------------------------------------------- preflight
Write-Host "`n[1/5] Preflight" -ForegroundColor Cyan

if (Get-VM -Name $Name -ErrorAction SilentlyContinue) {
    throw "VM '$Name' already exists. Remove it first, or pick another name."
}
foreach ($f in @($BaseVhdx, $SeedIso)) {
    if (-not (Test-Path $f)) { throw "Missing required file: $f" }
}

$gpu = Get-VMHostPartitionableGpu | Select-Object -First 1
if (-not $gpu) { throw "No partitionable GPU. Check the driver supports GPU-PV." }
Say "partitionable GPU: $($gpu.Name.Split('#')[1])"

# GPU-P VMs pin their memory, so this needs real commit headroom - not just
# 'available' RAM. Win32_OperatingSystem.FreePhysicalMemory is misleading here.
$limit = (Get-Counter '\Memory\Commit Limit').CounterSamples[0].CookedValue
$used  = (Get-Counter '\Memory\Committed Bytes').CounterSamples[0].CookedValue
$headroomGB = [math]::Round(($limit - $used)/1GB, 1)
Say "commit headroom: $headroomGB GB (need > $MemoryGB GB)"
if ($headroomGB -lt ($MemoryGB + 2)) {
    Write-Warning "Low commit headroom. The VM may fail to start with 'Not enough memory'."
}

# ------------------------------------------------------- policy (the big one)
Write-Host "`n[2/5] Device assignment policy" -ForegroundColor Cyan

# Without these, Start-VM fails with the MISLEADING error
#   'Insufficient system resources exist to complete the requested service'
# and the real reason only appears as event 34508 in Hyper-V-Worker-Admin:
#   'not compliant with currently set group policy'.
# Consumer GeForce cards are not 'supported/secure' for device assignment.
$polKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\HyperV'
New-Item -Path $polKey -Force | Out-Null
foreach ($v in 'RequireSecureDeviceAssignment','RequireSupportedDeviceAssignment') {
    New-ItemProperty -Path $polKey -Name $v -Value 0 -PropertyType DWord -Force | Out-Null
}
Say "RequireSecureDeviceAssignment=0, RequireSupportedDeviceAssignment=0"

# ------------------------------------------------------------------- the VM
Write-Host "`n[3/5] Creating VM '$Name'" -ForegroundColor Cyan

$vmDir = Join-Path $Root $Name
New-Item -ItemType Directory -Path $vmDir -Force | Out-Null
$vhdx = Join-Path $vmDir "$Name-os.vhdx"

Copy-Item $BaseVhdx $vhdx
Resize-VHD -Path $vhdx -SizeBytes ($DiskGB * 1GB)
Say "root disk: $vhdx ($DiskGB GB)"

New-VM -Name $Name -Generation 2 -MemoryStartupBytes ($MemoryGB * 1GB) `
       -VHDPath $vhdx -Path $vmDir -SwitchName $SwitchName | Out-Null

Set-VMProcessor -VMName $Name -Count $CpuCount
# GPU-P requires STATIC memory; checkpoints break partition assignment
Set-VMMemory    -VMName $Name -DynamicMemoryEnabled $false
Set-VM          -Name $Name -CheckpointType Disabled -AutomaticStopAction ShutDown
# Secure Boot off so unsigned DKMS modules load
Set-VMFirmware  -VMName $Name -EnableSecureBoot Off
Add-VMDvdDrive  -VMName $Name -Path $SeedIso
Set-VMFirmware  -VMName $Name -FirstBootDevice (Get-VMHardDiskDrive -VMName $Name)
Say "gen2, $CpuCount vCPU, $MemoryGB GB static, secure boot off, checkpoints disabled"

# ------------------------------------------------------------ GPU partition
Write-Host "`n[4/5] Attaching GPU partition" -ForegroundColor Cyan

Set-VM -Name $Name -GuestControlledCacheTypes $true `
       -LowMemoryMappedIoSpace 1GB -HighMemoryMappedIoSpace 64GB
Add-VMGpuPartitionAdapter -VMName $Name -InstancePath $gpu.Name
Set-VMGpuPartitionAdapter -VMName $Name `
    -MinPartitionVRAM 1 -MaxPartitionVRAM 11 -OptimalPartitionVRAM 10 `
    -MinPartitionEncode 1 -MaxPartitionEncode 11 -OptimalPartitionEncode 10 `
    -MinPartitionDecode 1 -MaxPartitionDecode 11 -OptimalPartitionDecode 10 `
    -MinPartitionCompute 1 -MaxPartitionCompute 11 -OptimalPartitionCompute 10
Say "partition attached, MMIO 1GB / 64GB"

# ------------------------------------------------------------------- start
Write-Host "`n[5/5] Starting" -ForegroundColor Cyan
try {
    Start-VM -Name $Name -ErrorAction Stop
    Say "started"
} catch {
    Write-Warning "Start failed. Check the REAL reason with:"
    Write-Host '  Get-WinEvent -FilterHashtable @{LogName="Microsoft-Windows-Hyper-V-Worker-Admin";Level=1,2,3} -MaxEvents 5 | Format-List TimeCreated,Id,Message'
    Write-Host '  (event 34508 = policy; "Insufficient system resources" is usually NOT about RAM)'
    throw
}

Write-Host "`nNext:" -ForegroundColor Green
Write-Host "  Cloned from the gpu-ready template, so nothing needs installing."
Write-Host "  1. Find its IP (new DHCP lease, MAC starts 00:15:5D)"
Write-Host "  2. ssh in and run ./verify-gpup.sh  - expect 9 passed"
Write-Host ""
Write-Host "  If you built from a PLAIN Ubuntu cloud image instead, run:"
Write-Host "    .\Stage-GpupFiles.ps1 -VmIp <ip>"
Write-Host "    sudo ./setup-gpup-guest.sh [--vulkan]   (in the guest)"
Write-Host ""
Write-Host "  NOTE: the host GPU driver is baked into the template. After a host"
Write-Host "  driver UPDATE, re-run Stage-GpupFiles.ps1 to refresh /usr/lib/wsl.`n"
