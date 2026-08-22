<#
.SYNOPSIS
  Copy the NVIDIA/Microsoft GPU userspace from this Windows host into a GPU-P Linux guest.

.DESCRIPTION
  Copies two things:
    /usr/lib/wsl/lib          - loader shims, from the running WSL2 instance
    /usr/lib/wsl/drivers/...  - the real driver payload from the Windows DriverStore

  Both *.so* and *.bin are required. libcuda dlopens nvcubins.bin at runtime.

.EXAMPLE
  .\Stage-GpupFiles.ps1 -VmIp 192.168.1.50
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $VmIp,
    [string] $VmUser  = 'ubuntu',
    [string] $SshKey  = "$env:USERPROFILE\.ssh\id_ed25519",
    [string] $Staging = 'C:\GPUP\staging'
)

$ErrorActionPreference = 'Stop'
function Say($m){ Write-Host "  $m" }
$ssh = "ssh -i `"$SshKey`" -o StrictHostKeyChecking=no $VmUser@$VmIp"

New-Item -ItemType Directory -Path $Staging -Force | Out-Null

Write-Host "`n[1/3] WSL library set" -ForegroundColor Cyan
$tar = Join-Path $Staging 'wsl-gpu-libs.tar.gz'
$wslTar = ($Staging -replace '^C:','/mnt/c' -replace '\\','/') + '/wsl-gpu-libs.tar.gz'
wsl.exe -e bash -lc "tar czf $wslTar -C /usr/lib/wsl lib" 2>&1 | Out-Null
if (-not (Test-Path $tar)) { throw "Could not archive /usr/lib/wsl/lib. Is WSL2 running with GPU support?" }
Say ("archived: {0:N0} MB" -f ((Get-Item $tar).Length/1MB))

Write-Host "`n[2/3] Locating the DriverStore folder" -ForegroundColor Cyan
$dev = Get-PnpDevice -Class Display -Status OK | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Select-Object -First 1
if (-not $dev) { throw "No healthy NVIDIA display device found." }
$drvVer = (Get-CimInstance Win32_VideoController | Where-Object { $_.Name -eq $dev.FriendlyName }).DriverVersion
Say "$($dev.FriendlyName), driver $drvVer"

$repo = 'C:\Windows\System32\DriverStore\FileRepository'
$folder = Get-ChildItem $repo -Directory -Filter 'nv_dispi*' | Where-Object {
    $n = Join-Path $_.FullName 'nvcuda64.dll'
    (Test-Path $n) -and ((Get-Item $n).VersionInfo.FileVersion -eq $drvVer)
} | Select-Object -First 1
if (-not $folder) { throw "No DriverStore folder matches driver $drvVer." }
Say "folder: $($folder.Name)"

$payload = Get-ChildItem $folder.FullName -File | Where-Object { $_.Name -like '*.so*' -or $_.Extension -eq '.bin' }
Say ("payload: {0} files, {1:N0} MB" -f $payload.Count, (($payload | Measure-Object Length -Sum).Sum/1MB))

Write-Host "`n[3/3] Transferring to $VmIp" -ForegroundColor Cyan
$dst = "/usr/lib/wsl/drivers/$($folder.Name)"

Invoke-Expression "$ssh 'sudo mkdir -p /usr/lib/wsl $dst && sudo chown -R ${VmUser}:${VmUser} /usr/lib/wsl'"
& scp -i $SshKey -q $tar "${VmUser}@${VmIp}:/tmp/wsl-gpu-libs.tar.gz"
Invoke-Expression "$ssh 'sudo tar xzf /tmp/wsl-gpu-libs.tar.gz -C /usr/lib/wsl && rm -f /tmp/wsl-gpu-libs.tar.gz'"
Say "lib set unpacked"

& scp -i $SshKey -q ($payload.FullName) "${VmUser}@${VmIp}:$dst/"
Say "driver payload copied"

Invoke-Expression "$ssh 'sudo chmod -R 0555 /usr/lib/wsl/lib $dst'"
Invoke-Expression "$ssh 'echo $drvVer | sudo tee /usr/lib/wsl/.driver-version >/dev/null'"
Say "stamped driver version $drvVer"

Write-Host "`nNext, in the VM:  sudo ./setup-gpup-guest.sh [--vulkan]`n" -ForegroundColor Green
