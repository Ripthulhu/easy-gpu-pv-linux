<#
.SYNOPSIS
Builds a Linux GPU-PV driver payload from this host's installed GPU driver.

.DESCRIPTION
Resolves the partitionable GPU's DriverStore package, selects files from the
driver's own INF manifest, and stages them for transfer to a Linux guest.

Read-only against the system. Touches no VM. Needs no WSL.

.EXAMPLE
.\Build-GpupPayload.ps1 -OutDir D:\gpup-payloads
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, ParameterSetName = 'Build')][string]$OutDir,

    # Report the resolved GPU, DriverStore folder and version, then stop.
    [Parameter(Mandatory, ParameterSetName = 'Info')][switch]$InfoOnly,

    # Skip the tarball and leave the staging tree in place.
    [Parameter(ParameterSetName = 'Build')][switch]$NoArchive,

    # Skip sha256 hashing. Faster, but the guest cannot verify the payload.
    [Parameter(ParameterSetName = 'Build')][switch]$NoHash
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Non-ELF files the driver needs at runtime. Everything else is selected by ELF
# magic; these have no magic to match and must be named.
$DataBlobs = @('nvcubins.bin', 'nvoptix.bin', 'nvcoproc.bin', 'nvdrsdb.bin')

# Present only in the WSL host package, never in the DriverStore. The d3d12
# pair is what OpenGL runs on, so a DriverStore-only payload has no GL.
$WslLibDir = 'C:\Program Files\WSL\lib'
$WslLibs   = @('libd3d12.so', 'libd3d12core.so', 'libdxcore.so')

Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class GpupSetupApi {
    // LocaleName must be a genuine NULL pointer; a marshalled null string
    // returns ERROR_INVALID_PARAMETER.
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetupGetInfDriverStoreLocationW(
        string FileName, IntPtr AlternatePlatformInfo, IntPtr LocaleName,
        StringBuilder ReturnBuffer, int ReturnBufferSize, ref int RequiredSize);
}
'@

function Resolve-GpupGpu {
    $gpus = @(Get-VMHostPartitionableGpu)
    if ($gpus.Count -eq 0) {
        throw "No partitionable GPU. Check that GPU-P is supported and the driver is WDDM 2.5+."
    }
    if ($gpus.Count -gt 1) {
        Write-Host "`nMore than one partitionable GPU. Pick one and pass -InstanceId:`n"
        foreach ($g in $gpus) { Write-Host "  $($g.Name)" }
        throw "Ambiguous GPU selection."
    }

    # \\?\PCI#VEN_10DE&DEV_2208#4&37aec4fc&0&001A#{guid}\GPUPARAV
    #   -> PCI\VEN_10DE&DEV_2208\4&37AEC4FC&0&001A
    $id = ($gpus[0].Name -replace '^\\\\\?\\', '') -replace '#\{.*$', ''
    ($id -replace '#', '\').ToUpper()
}

function Resolve-GpupDriverStore([string]$InstanceId) {
    $dev = Get-PnpDevice -InstanceId $InstanceId -ErrorAction SilentlyContinue
    if (-not $dev) { throw "GPU $InstanceId is not present in PnP." }

    $inf = (Get-PnpDeviceProperty -InstanceId $InstanceId `
                -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction Stop).Data
    if (-not $inf) {
        throw "$($dev.FriendlyName) has no driver INF bound. Install the vendor WDDM driver."
    }

    $sb = New-Object Text.StringBuilder 2048
    $need = 0
    if (-not [GpupSetupApi]::SetupGetInfDriverStoreLocationW($inf, [IntPtr]::Zero, [IntPtr]::Zero, $sb, 2048, [ref]$need)) {
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw "Could not resolve $inf in the DriverStore (win32 error $err)."
    }

    [pscustomobject]@{
        FriendlyName = $dev.FriendlyName
        InfPath      = $sb.ToString()
        Folder       = Split-Path $sb.ToString() -Parent
    }
}

function Get-InfSection([string[]]$Lines, [string]$Name) {
    $out = @(); $inSection = $false
    foreach ($line in $Lines) {
        $t = $line.Trim()
        if ($t -match '^\[(.+)\]$') { $inSection = ($matches[1] -ieq $Name); continue }
        if ($inSection -and $t -and -not $t.StartsWith(';')) { $out += $t }
    }
    $out
}

# [nv_libcuda_copyfiles] is dest,source,temp,flags, but NVIDIA wrote it with
# inconsistent arity, so fields cannot be read by position: source is the first
# field that is neither empty nor a hex flag. This matters - dest libcuda.so.1.1
# maps to source libcuda_loader.so (188 KB) while a real 27 MB libcuda.so.1.1
# sits in the same folder. Copying by destination name ships the wrong file and
# does not crash.
function ConvertFrom-CopyFilesLine([string]$Line) {
    $f = $Line.Split(',')
    $dest = $f[0].Trim()
    $src = $null
    foreach ($t in $f[1..($f.Count - 1)]) {
        $t = $t.Trim()
        if ($t -and $t -notmatch '^0x[0-9A-Fa-f]+$') { $src = $t; break }
    }
    [pscustomobject]@{ Dest = $dest; Source = $(if ($src) { $src } else { $dest }) }
}

# Not Get-FileHash: it is absent from some Windows PowerShell 5.1 installs.
function Get-Sha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { -join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') }) }
    finally { $fs.Dispose(); $sha.Dispose() }
}

function Get-FileMagic([string]$Path) {
    $fs = [IO.File]::OpenRead($Path)
    try {
        $b = New-Object byte[] 4
        if ($fs.Read($b, 0, 4) -lt 4) { return 'SHORT' }
        if ($b[0] -eq 0x7F -and $b[1] -eq 0x45 -and $b[2] -eq 0x4C -and $b[3] -eq 0x46) { return 'ELF' }
        if ($b[0] -eq 0x4D -and $b[1] -eq 0x5A) { return 'PE' }
        return 'OTHER'
    } finally { $fs.Dispose() }
}

# Windows archives lose execute bits. Driver 621.40 ships nvidia-smi as a
# position-independent executable (ET_DYN), the same ELF type as a library.
function Test-ElfExecutable([string]$Path) {
    if ([IO.Path]::GetFileName($Path) -eq 'nvidia-smi') { return $true }
    $fs = [IO.File]::OpenRead($Path)
    try {
        $b = New-Object byte[] 18
        if ($fs.Read($b, 0, 18) -lt 18) { return $false }
        if ($b[0] -ne 0x7F) { return $false }
        [BitConverter]::ToUInt16($b, 16) -eq 2
    } finally { $fs.Dispose() }
}

# DT_SONAME from the ELF dynamic section. ldconfig normally manufactures the
# SONAME symlinks, but it cannot on a read-only payload tree, so they ship.
function Get-ElfSoname([string]$Path) {
    $fs = [IO.File]::OpenRead($Path)
    try {
        $br = New-Object IO.BinaryReader $fs
        $ident = $br.ReadBytes(16)
        if ($ident[4] -ne 2) { return $null }   # 64-bit only

        $fs.Position = 0x28
        $shoff = $br.ReadInt64()
        $fs.Position = 0x3A
        $shentsize = $br.ReadUInt16()
        $shnum = $br.ReadUInt16()
        if ($shoff -le 0 -or $shnum -eq 0) { return $null }

        $dynOff = 0; $dynSize = 0; $dynLink = -1
        for ($i = 0; $i -lt $shnum; $i++) {
            $fs.Position = $shoff + ($i * $shentsize)
            $null = $br.ReadUInt32()            # sh_name
            $shType = $br.ReadUInt32()
            if ($shType -ne 6) { continue }     # SHT_DYNAMIC
            $null = $br.ReadUInt64()            # sh_flags
            $null = $br.ReadUInt64()            # sh_addr
            $dynOff = $br.ReadInt64()
            $dynSize = $br.ReadInt64()
            $dynLink = $br.ReadUInt32()
            break
        }
        if ($dynLink -lt 0) { return $null }

        $fs.Position = $shoff + ($dynLink * $shentsize) + 0x18
        $strOff = $br.ReadInt64()
        $strSize = $br.ReadInt64()

        $sonameOffset = -1
        for ($p = $dynOff; $p -lt $dynOff + $dynSize; $p += 16) {
            $fs.Position = $p
            $tag = $br.ReadInt64()
            $val = $br.ReadInt64()
            if ($tag -eq 0) { break }           # DT_NULL
            if ($tag -eq 14) { $sonameOffset = $val; break }   # DT_SONAME
        }
        if ($sonameOffset -lt 0 -or $sonameOffset -ge $strSize) { return $null }

        $fs.Position = $strOff + $sonameOffset
        $bytes = New-Object Collections.Generic.List[byte]
        while ($true) {
            $c = $fs.ReadByte()
            if ($c -le 0) { break }
            $bytes.Add([byte]$c)
        }
        [Text.Encoding]::ASCII.GetString($bytes.ToArray())
    } catch { $null } finally { $fs.Dispose() }
}

# ---------------------------------------------------------------- discovery

$instanceId = Resolve-GpupGpu
$store = Resolve-GpupDriverStore $instanceId
$folderName = Split-Path $store.Folder -Leaf

$infLines = Get-Content -LiteralPath $store.InfPath
$driverVer = ''
foreach ($l in (Get-InfSection $infLines 'Version')) {
    if ($l -match '^\s*DriverVer\s*=\s*[^,]+,\s*(\S+)') { $driverVer = $matches[1]; break }
}
if (-not $driverVer) { throw "No DriverVer in $($store.InfPath)." }

# Drift detection needs the folder name and version without building 865 MB.
if ($InfoOnly) {
    [pscustomobject]@{
        Gpu = $store.FriendlyName; InfFolder = $folderName; DriverVersion = $driverVer
    }
    return
}

Write-Host "GPU        : $($store.FriendlyName)"
Write-Host "DriverStore: $folderName"
Write-Host "DriverVer  : $driverVer"

# Recursive index. Some manifest entries live in subdirectories (NvContainer
# plugins and similar); all of those are Windows PE and get filtered out, but
# they must still resolve or the completeness assertion is meaningless.
$index = @{}
foreach ($f in (Get-ChildItem -LiteralPath $store.Folder -Recurse -File)) {
    if (-not $index.ContainsKey($f.Name)) { $index[$f.Name] = $f.FullName }
}

$declared = @(Get-InfSection $infLines 'SourceDisksFiles' |
    ForEach-Object { $_.Split('=')[0].Trim() } | Sort-Object -Unique)

$unresolved = @($declared | Where-Object { -not $index.ContainsKey($_) })
if ($unresolved.Count) {
    throw ("$($unresolved.Count) manifest entries are missing from the DriverStore " +
           "(first: $($unresolved[0])). The package is incomplete; refusing to build a partial payload.")
}
Write-Host "Manifest   : $($declared.Count) entries, all resolved"

# ---------------------------------------------------------------- selection

$payload = foreach ($name in $declared) {
    $path = $index[$name]
    $magic = Get-FileMagic $path
    if ($magic -eq 'ELF' -or $DataBlobs -contains $name) {
        [pscustomobject]@{ Name = $name; Path = $path; Magic = $magic
                           Bytes = (Get-Item -LiteralPath $path).Length }
    }
}
$payload = @($payload)
if ($payload.Count -eq 0) { throw "No Linux-loadable files in $folderName." }

$skipped = $declared.Count - $payload.Count
Write-Host ("Selected   : {0} files, {1:N0} bytes ({2} Windows files skipped)" -f `
            $payload.Count, ($payload | Measure-Object Bytes -Sum).Sum, $skipped)

# lib/ is the WSL-visible name set. Entries are symlinks into the drivers tree,
# so nothing is stored twice.
$links = foreach ($line in (Get-InfSection $infLines 'nv_libcuda_copyfiles')) {
    $e = ConvertFrom-CopyFilesLine $line
    if ($payload.Name -cnotcontains $e.Source) {
        throw "[nv_libcuda_copyfiles] names source '$($e.Source)' which is missing from the Linux payload."
    }
    [pscustomobject]@{ from = "lib/$($e.Dest)"; to = "../drivers/current/$($e.Source)" }
}
$links = @($links)

# ---------------------------------------------------------------- staging

$stage = Join-Path $OutDir "gpup-payload-$driverVer-$folderName"
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
$driversDir = Join-Path $stage "drivers\$folderName"
New-Item -ItemType Directory -Path $driversDir -Force | Out-Null

foreach ($f in $payload) { Copy-Item -LiteralPath $f.Path -Destination (Join-Path $driversDir $f.Name) }

foreach ($lib in $WslLibs) {
    $src = Join-Path $WslLibDir $lib
    if (-not (Test-Path -LiteralPath $src)) {
        throw ("$lib is missing from $WslLibDir. Run 'wsl --install --no-distribution'. " +
               "This file exists nowhere in the DriverStore and OpenGL does not work without it.")
    }
    Copy-Item -LiteralPath $src -Destination (Join-Path $driversDir $lib)
    $payload += [pscustomobject]@{ Name = $lib; Path = $src; Magic = 'ELF'
                                   Bytes = (Get-Item -LiteralPath $src).Length }
    # These are named by no INF section, so they need link entries of their own.
    # Without them libdxcore.so is staged but never reaches the loader path, and
    # every capability that depends on it fails.
    $links += [pscustomobject]@{ from = "lib/$lib"; to = "../drivers/current/$lib" }
}

# The licence covers redistribution of everything above. Ship it alongside.
if ($index.ContainsKey('license.txt')) {
    Copy-Item -LiteralPath $index['license.txt'] -Destination (Join-Path $stage 'license.txt')
}

$sonames = @{}
foreach ($f in $payload) {
    if ($f.Magic -ne 'ELF') { continue }
    $so = Get-ElfSoname (Join-Path $driversDir $f.Name)
    if ($so -and $so -ne $f.Name) { $sonames[$so] = $f.Name }
}

# The INF is authoritative; SONAME links may only add names it does not define.
# Without this, 'libcuda.so.1.1' (the 27 MB driver) carries SONAME 'libcuda.so.1'
# and would claim the name the INF assigns to the 188 KB loader shim -- putting
# the real driver on the loader path. It does not crash, it just bypasses the shim.
$infNames = [Collections.Generic.HashSet[string]]::new(
    [string[]]@($links | ForEach-Object { $_.from -replace '^lib/', '' }))

$added = 0
foreach ($so in $sonames.Keys) {
    if ($infNames.Contains($so)) { continue }
    $links += [pscustomobject]@{ from = "lib/$so"; to = "../drivers/current/$($sonames[$so])" }
    $added++
}
Write-Host "Links      : $($links.Count) (incl. $added from DT_SONAME)"

# ---------------------------------------------------------------- manifest

$files = foreach ($f in $payload) {
    $rel = "drivers/$folderName/$($f.Name)"
    $staged = Join-Path $driversDir $f.Name
    $sha = if ($NoHash) { $null } else { Get-Sha256 $staged }
    [pscustomobject]@{ path = $rel; bytes = $f.Bytes; sha256 = $sha
                       exec = ($f.Magic -eq 'ELF' -and (Test-ElfExecutable $staged)) }
}

$manifest = [ordered]@{
    schema        = 1
    gpu           = $store.FriendlyName
    instanceId    = $instanceId
    driverVersion = $driverVer
    infFolder     = $folderName
    builtOn       = [DateTime]::UtcNow.ToString('o')
    files         = @($files)
    links         = @($links)
    redistributable = $false
}
# Not Set-Content -Encoding UTF8: that writes a BOM on Windows PowerShell 5.1,
# which json.load on the guest rejects.
[IO.File]::WriteAllText(
    (Join-Path $stage 'manifest.json'),
    ($manifest | ConvertTo-Json -Depth 6),
    (New-Object Text.UTF8Encoding $false))

$total = ($payload | Measure-Object Bytes -Sum).Sum
Write-Host ("Staged     : {0} files, {1:N0} bytes" -f $payload.Count, $total)

# ---------------------------------------------------------------- archive

if (-not $NoArchive) {
    # Windows' inbox tar is bsdtar, which has zstd built in. Resolve it by full
    # path: on a host with git-bash or MSYS installed, PATH finds GNU tar first,
    # which handles --zstd differently and fails.
    $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tarExe)) {
        $found = Get-Command tar.exe -ErrorAction SilentlyContinue
        if (-not $found) { throw "tar.exe not found. Use -NoArchive and transfer the directory." }
        $tarExe = $found.Source
    }

    $archive = Join-Path $OutDir "gpup-payload-$driverVer-$folderName.tar.zst"
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive -Force }

    # bsdtar reads zstd through libarchive; --zstd is not a GNU tar flag here.
    & $tarExe --zstd -cf $archive -C $stage .
    if ($LASTEXITCODE -ne 0) { throw "tar failed with exit code $LASTEXITCODE." }

    $size = (Get-Item -LiteralPath $archive).Length
    Write-Host ("Archive    : {0} ({1:N0} bytes, {2:P0} of staged)" -f `
                (Split-Path $archive -Leaf), $size, ($size / $total))
    Remove-Item -LiteralPath $stage -Recurse -Force
    Write-Host "`n$archive"
} else {
    Write-Host "`n$stage"
}

Write-Host "`nBuilt from this host's licensed driver. Not redistributable." -ForegroundColor DarkYellow
