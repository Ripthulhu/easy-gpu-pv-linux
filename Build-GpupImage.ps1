<#
.SYNOPSIS
  Build the two inputs New-GpupVM.ps1 needs: an Ubuntu VHDX and a cloud-init seed ISO.

.DESCRIPTION
  Ubuntu ships cloud images as .img (qcow2), which Hyper-V cannot boot, and an unattended
  first boot needs a cloud-init NoCloud seed. Windows has no tooling for either, so this
  uses WSL - already a prerequisite of this project - to do the conversion.

  Produces:
    <OutDir>\gpup-base.vhdx   Ubuntu 24.04 cloud image, converted and resized
    <OutDir>\gpup-seed.iso    cloud-init seed: user, SSH key, no password login

.EXAMPLE
  .\Build-GpupImage.ps1 -SshPubKey "$env:USERPROFILE\.ssh\id_ed25519.pub"

.EXAMPLE
  .\Build-GpupImage.ps1 -SshPubKey ~\.ssh\id_ed25519.pub -VmUser ubuntu -Hostname gpu1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $SshPubKey,
    [string] $VmUser   = 'ubuntu',
    [string] $Hostname = 'gpup',
    [string] $OutDir   = 'C:\GPUP\template',
    [int]    $DiskGB   = 64,
    [string] $Release  = '24.04'
)

$ErrorActionPreference = 'Stop'
function Say($m){ Write-Host "  $m" }

if (-not (Test-Path $SshPubKey)) { throw "SSH public key not found: $SshPubKey" }
$pub = (Get-Content $SshPubKey -Raw).Trim()
if ($pub -notmatch '^(ssh-|ecdsa-)') { throw "$SshPubKey does not look like an SSH public key." }

New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$wslOut = ($OutDir -replace '^([A-Za-z]):','/mnt/$1' -replace '\\','/').ToLower() -replace '^/mnt/([a-z])','/mnt/$1'

# ---------------------------------------------------------------- WSL check
Write-Host "`n[1/4] Checking WSL tooling" -ForegroundColor Cyan
$have = wsl.exe -e bash -c 'command -v qemu-img >/dev/null && echo yes || echo no' 2>$null
if ($have -notmatch 'yes') {
    Say "installing qemu-utils + cloud-image-utils in WSL (needs sudo in the distro)"
    wsl.exe -e bash -c 'sudo apt-get update -qq && sudo apt-get install -y qemu-utils cloud-image-utils genisoimage' | Out-Null
} else {
    # cloud-localds ships separately from qemu-img
    wsl.exe -e bash -c 'command -v cloud-localds >/dev/null || (sudo apt-get update -qq && sudo apt-get install -y cloud-image-utils genisoimage)' | Out-Null
}
$ok = wsl.exe -e bash -c 'command -v qemu-img >/dev/null && command -v cloud-localds >/dev/null && echo yes || echo no' 2>$null
if ($ok -notmatch 'yes') { throw "WSL is missing qemu-img and/or cloud-localds and they could not be installed." }
Say "qemu-img + cloud-localds available"

# ------------------------------------------------------------- cloud image
Write-Host "`n[2/4] Fetching the Ubuntu $Release cloud image" -ForegroundColor Cyan
$img = "ubuntu-$Release-server-cloudimg-amd64.img"
$url = "https://cloud-images.ubuntu.com/releases/$Release/release/$img"
wsl.exe -e bash -c "cd '$wslOut' && [ -f '$img' ] || curl -fL --progress-bar -o '$img' '$url'"
if ($LASTEXITCODE -ne 0) { throw "Download failed: $url" }
Say "have $img"

# ----------------------------------------------------------- convert + grow
Write-Host "`n[3/4] Converting to VHDX and resizing to ${DiskGB}GB" -ForegroundColor Cyan
# qemu-img cannot resize vhdx, so grow the raw image first, then convert.
wsl.exe -e bash -c "cd '$wslOut' && qemu-img resize -f qcow2 '$img' ${DiskGB}G >/dev/null 2>&1; qemu-img convert -O vhdx -o subformat=dynamic '$img' gpup-base.vhdx"
if ($LASTEXITCODE -ne 0) { throw "qemu-img convert failed." }
$vhdx = Join-Path $OutDir 'gpup-base.vhdx'
# Hyper-V is stricter about geometry than qemu-img; make sure it reads back cleanly
$info      = Get-VHD $vhdx
$virtualGB = [math]::Round($info.Size / 1GB, 0)
$fileGB    = [math]::Round($info.FileSize / 1GB, 1)
Say "gpup-base.vhdx: $($info.VhdType), virtual ${virtualGB} GB, file ${fileGB} GB"

# -------------------------------------------------------------- seed image
Write-Host "`n[4/4] Building the cloud-init seed" -ForegroundColor Cyan
$userData = @"
#cloud-config
hostname: $Hostname
users:
  - name: $VmUser
    groups: [adm, sudo]
    shell: /bin/bash
    sudo: ["ALL=(ALL) NOPASSWD:ALL"]
    ssh_authorized_keys:
      - $pub
ssh_pwauth: false
package_update: true
packages: [curl, git]
"@
$metaData = "instance-id: $Hostname-001`nlocal-hostname: $Hostname`n"

# write via WSL so line endings stay LF - cloud-init rejects CRLF yaml
$ud = ($userData -replace "`r","")
$md = ($metaData -replace "`r","")
[IO.File]::WriteAllText((Join-Path $OutDir 'user-data'), $ud)
[IO.File]::WriteAllText((Join-Path $OutDir 'meta-data'), $md)
wsl.exe -e bash -c "cd '$wslOut' && cloud-localds gpup-seed.iso user-data meta-data && rm -f user-data meta-data"
if ($LASTEXITCODE -ne 0) { throw "cloud-localds failed." }
Say "gpup-seed.iso built (user '$VmUser', key from $(Split-Path $SshPubKey -Leaf))"

Write-Host "`nReady. Next:" -ForegroundColor Green
Write-Host "  .\New-GpupVM.ps1 -Name gpu1 -BaseVhdx '$vhdx' -SeedIso '$(Join-Path $OutDir 'gpup-seed.iso')'`n"
