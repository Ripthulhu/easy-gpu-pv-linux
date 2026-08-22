<#
.SYNOPSIS
  Copy the NVIDIA/Microsoft GPU userspace from this Windows host into a GPU-P Linux guest.

.DESCRIPTION
  Two payloads are required and BOTH matter:

   1. /usr/lib/wsl/lib          - the loader shims plus Microsoft's libdxcore/libd3d12.
                                  Taken from the RUNNING WSL2 instance, whose /usr/lib/wsl/lib is
                                  an overlay of gpu_lib_packaged:gpu_lib_inbox and therefore
                                  already merges what C:\Windows\System32\lxss\lib and
                                  C:\Program Files\WSL\lib hold separately.

   2. /usr/lib/wsl/drivers/<inf-folder>/  - the REAL driver payload from the Windows DriverStore.
                                  libcuda in (1) is only a ~188 KB shim; it asks /dev/dxg for the
                                  driver-store folder name at RUNTIME and dlopens the real library
                                  from here.

  *** COPY BOTH *.so* AND *.bin ***
  Filtering to *.so* looks harmless and costs hours: libcuda opens nvcubins.bin (89 MB of
  precompiled CUDA GPU binaries) and SEGFAULTS on the NULL result when it is absent. The failure
  looks like a driver-version or kernel problem and is neither.

.EXAMPLE
  .\Stage-GpupFiles.ps1 -VmIp 192.168.1.50
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $VmIp,
    [string] $VmUser = 'ubuntu',
    [string] $SshKey = "$env:USERPROFILE\.ssh\id_ed25519",
    [string] $Staging = 'C:\GPUP\staging'
)

$ErrorActionPreference = 'Stop'
function Say($m){ Write-Host "  $m" }
$ssh = "ssh -i `"$SshKey`" -o StrictHostKeyChecking=no $VmUser@$VmIp"

New-Item -ItemType Directory -Path $Staging -Force | Out-Null

# ------------------------------------------------- 1. WSL lib set (the shims)
Write-Host "`n[1/3] WSL library set" -ForegroundColor Cyan
$tar = Join-Path $Staging 'wsl-gpu-libs.tar.gz'
$wslTar = ($Staging -replace '^C:','/mnt/c' -replace '\\','/') + '/wsl-gpu-libs.tar.gz'
wsl.exe -e bash -lc "tar czf $wslTar -C /usr/lib/wsl lib" 2>&1 | Out-Null
if (-not (Test-Path $tar)) { throw "Failed to archive /usr/lib/wsl/lib from WSL. Is WSL2 running with GPU support?" }
Say ("archived: {0:N0} MB" -f ((Get-Item $tar).Length/1MB))

# --------------------------------------- 2. locate the ACTIVE DriverStore folder
Write-Host "`n[2/3] Locating the active NVIDIA DriverStore folder" -ForegroundColor Cyan
$dev = Get-PnpDevice -Class Display -Status OK | Where-Object { $_.FriendlyName -match 'NVIDIA' } | Select-Object -First 1
if (-not $dev) { throw "No healthy NVIDIA display device found." }
$drvVer = (Get-CimInstance Win32_VideoController | Where-Object { $_.Name -eq $dev.FriendlyName }).DriverVersion
Say "$($dev.FriendlyName), driver $drvVer"

$repo = 'C:\Windows\System32\DriverStore\FileRepository'
$folder = Get-ChildItem $repo -Directory -Filter 'nv_dispi*' | Where-Object {
    $n = Join-Path $_.FullName 'nvcuda64.dll'
    (Test-Path $n) -and ((Get-Item $n).VersionInfo.FileVersion -eq $drvVer)
} | Select-Object -First 1
if (-not $folder) { throw "Could not match a DriverStore folder to driver $drvVer." }
Say "folder: $($folder.Name)"

$payload = Get-ChildItem $folder.FullName -File | Where-Object { $_.Name -like '*.so*' -or $_.Extension -eq '.bin' }
Say ("payload: {0} files, {1:N0} MB (*.so* AND *.bin)" -f $payload.Count, (($payload | Measure-Object Length -Sum).Sum/1MB))

# ---------------------------------------------------------------- 3. transfer
Write-Host "`n[3/3] Transferring to $VmIp" -ForegroundColor Cyan
$dst = "/usr/lib/wsl/drivers/$($folder.Name)"

Invoke-Expression "$ssh 'sudo mkdir -p /usr/lib/wsl $dst && sudo chown -R ${VmUser}:${VmUser} /usr/lib/wsl'"
& scp -i $SshKey -q $tar "${VmUser}@${VmIp}:/tmp/wsl-gpu-libs.tar.gz"
Invoke-Expression "$ssh 'sudo tar xzf /tmp/wsl-gpu-libs.tar.gz -C /usr/lib/wsl && rm -f /tmp/wsl-gpu-libs.tar.gz'"
Say "lib set unpacked"

# scp in one shot; 560 MB over a gigabit link is ~10 s
& scp -i $SshKey -q ($payload.FullName) "${VmUser}@${VmIp}:$dst/"
Say "driver payload copied"

Invoke-Expression "$ssh 'sudo chmod -R 0555 /usr/lib/wsl/lib $dst; ls $dst | wc -l'"

# Stamp the driver version so Sync-GpupDrivers.ps1 can detect drift after a host update
Invoke-Expression "$ssh 'echo $drvVer | sudo tee /usr/lib/wsl/.driver-version >/dev/null'"
Say "stamped /usr/lib/wsl/.driver-version = $drvVer"

Write-Host "`nDone. Now inside the VM:  sudo ./setup-gpup-guest.sh`n" -ForegroundColor Green
