<#
.SYNOPSIS
Gives an existing Linux VM a GPU partition, end to end.

.DESCRIPTION
Configures the host and the VM, attaches a GPU partition, builds a driver
payload from this host's installed driver, installs it in the guest, and
verifies the result.

Refuses on anything it cannot safely change, naming the cause and the fix.
Never provisions an operating system. Use -WhatIf to see every mutation first.

.EXAMPLE
.\Enable-GpupVM.ps1 -VMName gpu1 -User ubuntu

.EXAMPLE
.\Enable-GpupVM.ps1 -VMName gpu1 -User ubuntu -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$VMName,
    [Parameter(Mandatory)][string]$User,

    [string]$KeyFile = "$HOME\.ssh\id_ed25519",

    # Override guest address discovery. Normally the address comes from the
    # host over KVP and needs no configuration in the guest.
    [string]$Ssh,

    # Required when the VM uses dynamic memory, which GPU-P cannot use.
    [int]$StaticMemoryGB,

    [switch]$DisableSecureBoot,
    [switch]$StopVM,
    [switch]$NoReboot,
    [switch]$SkipVerify,

    # Pass through to the guest installer for a distro it does not treat as
    # tested - anything other than Ubuntu or Debian.
    [switch]$Unsupported,

    # Let the guest installer refuse instead of installing build prerequisites.
    [switch]$NoInstallDeps
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# StrictMode errors on reading $LASTEXITCODE before any native command has run.
$global:LASTEXITCODE = 0

# Measured on an RTX 3080 Ti: below 8 GiB the guest gets EBADF from /dev/dxg
# with 'getiospace failed' in dmesg. 16 GiB is headroom, not a requirement.
$MmioHighBytes = 16GB

$SshExe = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
$ScpExe = Join-Path $env:SystemRoot 'System32\OpenSSH\scp.exe'
foreach ($e in @($SshExe, $ScpExe)) {
    if (-not (Test-Path -LiteralPath $e)) {
        throw "$e not found. Install the Windows OpenSSH client."
    }
}

function Deny([string]$Reason, [string]$Fix) {
    Write-Host ""
    Write-Host "REFUSED: $Reason" -ForegroundColor Red
    if ($Fix) { Write-Host "  fix: $Fix" }
    exit 1
}

# PowerShell does not raise on a nonzero native exit, even under 'Stop', so a
# failed transfer would otherwise pass silently.
function Invoke-Native([string]$Exe, [string[]]$Arguments, [string]$What) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit $LASTEXITCODE)" }
}

# Under $ErrorActionPreference='Stop', PowerShell 5.1 turns native stderr into a
# terminating error that no 2> redirect can suppress. ssh writes there while a
# guest boots, git writes "Cloning into...", apt writes warnings - none are
# failures. Judge the guest by its exit code instead.
function Invoke-SshVisible([string]$Target, [string]$Command) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $SshExe @sshArgs $Target $Command 2>&1 | Out-Host
        return $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
}

function Test-SshUp([string]$Target) { Test-Remote $Target 'true' }

function Test-Remote([string]$Target, [string]$Command) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $SshExe @sshArgs $Target $Command 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    } finally { $ErrorActionPreference = $prev }
}

# ---------------------------------------------------------------- preflight

if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Deny "not elevated" "run this in an Administrator PowerShell"
}

$vm = Get-VM -Name $VMName -ErrorAction SilentlyContinue
if (-not $vm) { Deny "no VM named '$VMName'" "Get-VM  # to list them" }

Write-Host "VM       : $VMName (Generation $($vm.Generation), $($vm.State))"

if ($vm.Generation -ne 2) {
    Deny "$VMName is Generation 1; GPU-P requires Generation 2" `
         "create a Generation 2 VM and migrate the workload"
}

$snaps = @(Get-VMSnapshot -VMName $VMName -ErrorAction SilentlyContinue)
if ($snaps.Count) {
    Write-Host "  checkpoints:"
    foreach ($s in $snaps) { Write-Host "    $($s.Name)  $($s.CreationTime)" }
    Deny "$VMName has $($snaps.Count) checkpoint(s); Add-VMGpuPartitionAdapter fails with them present" `
         "delete or apply them yourself - removing them merges or discards guest data"
}

foreach ($d in (Get-VMHardDiskDrive -VMName $VMName)) {
    if ($d.Path -like '*.vhds') {
        Deny "$VMName uses a shared VHD Set ($($d.Path))" "detach the shared disk"
    }
}

$fw = Get-VMFirmware -VMName $VMName
$sec = Get-VMSecurity -VMName $VMName
$needSecureBootChange = ($fw.SecureBoot -eq 'On')

if ($needSecureBootChange -and $sec.TpmEnabled) {
    Deny "$VMName has a vTPM and Secure Boot on" `
         ("changing Secure Boot changes the PCRs a sealed key is bound to; a LUKS or " +
          "systemd-cryptenroll volume would stop unlocking. Disable the vTPM, or turn " +
          "Secure Boot off yourself after confirming nothing is sealed to it.")
}
if ($needSecureBootChange -and -not $DisableSecureBoot) {
    Deny "$VMName has Secure Boot on; the dxgkrnl module is unsigned" `
         "re-run with -DisableSecureBoot, or sign the module yourself"
}

# Hyper-V's MemoryMaximum defaults to 1 TB, so it is not a usable fallback.
# Pinning to MemoryStartup instead would silently shrink the VM. Ask.
if ($vm.DynamicMemoryEnabled -and -not $StaticMemoryGB) {
    Deny ("$VMName uses dynamic memory, which GPU-P cannot use " +
          "(startup $([int]($vm.MemoryStartup/1GB)) GB, maximum $([int]($vm.MemoryMaximum/1GB)) GB)") `
         "re-run with -StaticMemoryGB <n> to say what it should be pinned to"
}

if ($vm.State -ne 'Off' -and -not $StopVM) {
    Deny "$VMName is $($vm.State); its configuration cannot be changed while it runs" `
         "shut the VM down, or re-run with -StopVM to let this script stop it"
}

if (-not (Test-Path -LiteralPath $KeyFile)) {
    Deny "no SSH key at $KeyFile" "pass -KeyFile <path>"
}

# ---------------------------------------------------------------- plan

$mutations = [Collections.Generic.List[string]]::new()
# Group policy, not the Virtualization key. Without these the VM refuses to
# start and the host logs Hyper-V-Worker event 34508.
$policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\HyperV'
$policyItem = Get-ItemProperty -Path $policy -ErrorAction SilentlyContinue
foreach ($n in 'RequireSecureDeviceAssignment', 'RequireSupportedDeviceAssignment') {
    # Both values are absent on a host that has never run GPU-P, and StrictMode
    # treats a missing property as an error rather than $null.
    $cur = if ($policyItem -and ($policyItem.PSObject.Properties.Name -contains $n)) { $policyItem.$n } else { $null }
    if ($cur -ne 0) { $mutations.Add("host registry: $n = 0 (currently $(if ($null -eq $cur) { 'unset' } else { $cur }))") }
}
if ($vm.State -ne 'Off')            { $mutations.Add("stop VM $VMName") }
if ($vm.DynamicMemoryEnabled)       { $mutations.Add("memory: static ${StaticMemoryGB} GB (was dynamic)") }
elseif ($StaticMemoryGB)            { $mutations.Add("memory: static ${StaticMemoryGB} GB") }
if ($vm.CheckpointType -ne 'Disabled') { $mutations.Add("CheckpointType = Disabled") }
if ($needSecureBootChange)          { $mutations.Add("Secure Boot = Off") }
if ($fw.SecureBootTemplate -ne 'MicrosoftUEFICertificateAuthority') {
    $mutations.Add("SecureBootTemplate = MicrosoftUEFICertificateAuthority (was $($fw.SecureBootTemplate))")
}
if ($vm.HighMemoryMappedIoSpace -lt $MmioHighBytes) {
    $mutations.Add("HighMemoryMappedIoSpace = $([int]($MmioHighBytes/1GB)) GB (was $(if ($vm.HighMemoryMappedIoSpace -lt 1GB) { "$([int]($vm.HighMemoryMappedIoSpace/1MB)) MB" } else { "$([int]($vm.HighMemoryMappedIoSpace/1GB)) GB" }))")
}
if (-not $vm.GuestControlledCacheTypes) { $mutations.Add("GuestControlledCacheTypes = True") }
$adapters = @(Get-VMGpuPartitionAdapter -VMName $VMName -ErrorAction SilentlyContinue)
if (-not $adapters.Count)           { $mutations.Add("attach a GPU partition adapter") }
$mutations.Add("guest: install driver payload into /usr/lib/gpup and link /usr/lib/wsl")
if (-not $NoReboot)                 { $mutations.Add("guest: reboot") }

Write-Host ""
Write-Host "Planned changes:"
foreach ($m in $mutations) { Write-Host "  - $m" }

if ($WhatIfPreference) {
    Write-Host ""
    Write-Host "-WhatIf: nothing was changed."
    exit 0
}
if (-not $PSCmdlet.ShouldProcess($VMName, "apply $($mutations.Count) changes")) { exit 0 }

# ---------------------------------------------------------------- apply

Write-Host ""
Write-Host "Applying"

foreach ($n in 'RequireSecureDeviceAssignment', 'RequireSupportedDeviceAssignment') {
    if (-not (Test-Path $policy)) { New-Item -Path $policy -Force | Out-Null }
    Set-ItemProperty -Path $policy -Name $n -Value 0 -Type DWord
}
Write-Host "  ok    host policy keys"

if ($vm.State -ne 'Off') { Stop-VM -Name $VMName -Force; Write-Host "  ok    stopped $VMName" }

if ($StaticMemoryGB) {
    Set-VMMemory -VMName $VMName -DynamicMemoryEnabled $false -StartupBytes ($StaticMemoryGB * 1GB)
    Write-Host "  ok    memory pinned to $StaticMemoryGB GB"
}
Set-VM -Name $VMName -CheckpointType Disabled -AutomaticCheckpointsEnabled $false
Set-VM -Name $VMName -GuestControlledCacheTypes $true
if ($vm.HighMemoryMappedIoSpace -lt $MmioHighBytes) {
    Set-VM -Name $VMName -HighMemoryMappedIoSpace $MmioHighBytes
}
Write-Host "  ok    VM properties"

if ($needSecureBootChange) { Set-VMFirmware -VMName $VMName -EnableSecureBoot Off }
Set-VMFirmware -VMName $VMName -SecureBootTemplate MicrosoftUEFICertificateAuthority
Write-Host "  ok    firmware"

if (-not $adapters.Count) {
    # No sizing parameters: the documented no-argument call assigns a full
    # partition, and the sizing properties measured inert on this hardware.
    Add-VMGpuPartitionAdapter -VMName $VMName
    Write-Host "  ok    GPU partition attached"
}

Start-VM -Name $VMName
Write-Host "  ok    started"

# ---------------------------------------------------------------- connect

if ($Ssh) {
    $target = $Ssh
} else {
    Write-Host "Waiting for guest address (KVP)" -NoNewline
    $addr = $null
    for ($i = 0; $i -lt 60; $i++) {
        # KVP reports nothing until the guest integration service is up, so this
        # must tolerate adapters that have no addresses yet.
        $addr = @(Get-VMNetworkAdapter -VMName $VMName -ErrorAction SilentlyContinue |
                    ForEach-Object { $_.IPAddresses }) |
                    Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -First 1
        if ($addr) { break }
        Start-Sleep -Seconds 3; Write-Host "." -NoNewline
    }
    Write-Host ""
    if (-not $addr) {
        Deny "the guest never reported an IPv4 address over KVP" `
             "install hv-kvp-daemon in the guest, or pass -Ssh user@host"
    }
    $target = "$User@$addr"
}
Write-Host "  ok    guest at $target"

$sshArgs = @('-i', $KeyFile, '-o', 'StrictHostKeyChecking=no', '-o', 'ConnectTimeout=5', '-o', 'BatchMode=yes',
                   '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=8')

Write-Host "Waiting for SSH" -NoNewline
$up = $false
for ($i = 0; $i -lt 60; $i++) {
    if (Test-SshUp $target) { $up = $true; break }
    Start-Sleep -Seconds 3; Write-Host "." -NoNewline
}
Write-Host ""
if (-not $up) { Deny "cannot SSH to $target" "check the key, the user, and that sshd is running" }
Write-Host "  ok    ssh"

# Everything in the guest runs through sudo on a connection with no tty. A sudo
# that wants a password fails halfway through with "a password is required",
# after the VM has already been reconfigured.
if (-not (Test-Remote $target 'sudo -n true')) {
    Deny "$User cannot use sudo without a password on the guest" `
         ("this runs over SSH with no terminal, so sudo cannot prompt. Grant it with:`n" +
          "         echo '$User ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/gpup`n" +
          "       Cloud images usually have this already.")
}
Write-Host "  ok    passwordless sudo"

# ---------------------------------------------------------------- payload

# Check the guest can actually take the payload before building and shipping
# ~330 MB of it. A failed precondition here costs seconds, not minutes.
Write-Host ""
Write-Host "Guest preflight"
Invoke-Native $ScpExe (@('-i', $KeyFile, '-o', 'StrictHostKeyChecking=no', '-q',
    (Join-Path $PSScriptRoot 'install-gpup.sh'), (Join-Path $PSScriptRoot 'verify-gpup.sh'),
    "${target}:/tmp/")) "scp installer"

$preflightExit = Invoke-SshVisible $target "chmod +x /tmp/install-gpup.sh /tmp/verify-gpup.sh && sudo /tmp/install-gpup.sh --preflight-only$(if ($Unsupported) { ' --unsupported' })$(if ($NoInstallDeps) { ' --no-install-deps' })"
if ($preflightExit -ne 0) {
    Write-Host ""
    Write-Host "The guest is not ready. Nothing was transferred and nothing in the guest changed." -ForegroundColor Yellow
    Write-Host "The VM's host-side configuration has been applied, so once the guest is fixed,"
    Write-Host "re-running this command will pick up where it stopped."
    exit 1
}

Write-Host ""
$staging = Join-Path $env:TEMP "gpup-$VMName"
if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
New-Item -ItemType Directory -Path $staging -Force | Out-Null

& (Join-Path $PSScriptRoot 'Build-GpupPayload.ps1') -OutDir $staging
$tarball = Get-ChildItem -LiteralPath $staging -Filter '*.tar.zst' | Select-Object -First 1
if (-not $tarball) { throw "Build-GpupPayload.ps1 produced no archive." }

Write-Host ""
Write-Host "Transferring $([int]($tarball.Length/1MB)) MB"
Invoke-Native $ScpExe (@('-i', $KeyFile, '-o', 'StrictHostKeyChecking=no', '-q',
    $tarball.FullName, "${target}:/tmp/")) "scp payload"
Write-Host "  ok    copied"

Write-Host ""
$installExit = Invoke-SshVisible $target "sudo /tmp/install-gpup.sh /tmp/$($tarball.Name)$(if ($Unsupported) { ' --unsupported' })$(if ($NoInstallDeps) { ' --no-install-deps' })"
Remove-Item -LiteralPath $staging -Recurse -Force
if ($installExit -ne 0) {
    Write-Host ""
    Write-Host "The guest installer stopped (exit $installExit)." -ForegroundColor Yellow
    Write-Host "Each step it completed is intact - the payload is swapped in by rename, never"
    Write-Host "written over a live file - but the install as a whole did not finish, so the"
    Write-Host "guest does not have working GPU access. Fix the cause above and re-run; the"
    Write-Host "installer is idempotent."
    exit $installExit
}

# ---------------------------------------------------------------- verify

if ($NoReboot) {
    Write-Host ""
    Write-Host "Not rebooting. dxgkrnl must be present when VMBus enumerates, so the"
    Write-Host "guest will not have GPU access until it restarts."
    exit 0
}

Write-Host ""
Write-Host "Rebooting guest" -NoNewline
& $SshExe @sshArgs $target 'sudo systemctl reboot' 2>&1 | Out-Null
Start-Sleep -Seconds 10
$up = $false
for ($i = 0; $i -lt 60; $i++) {
    if (Test-SshUp $target) { $up = $true; break }
    Start-Sleep -Seconds 4; Write-Host "." -NoNewline
}
Write-Host ""
if (-not $up) { Deny "the guest did not come back after reboot" "check it on the console" }

if ($SkipVerify) { Write-Host "Done."; exit 0 }

$verifyExit = Invoke-SshVisible $target 'sudo gpup-verify'

Write-Host ""
if ($verifyExit -eq 0) {
    Write-Host "$VMName has working GPU access." -ForegroundColor Green
} else {
    Write-Host "$VMName is configured but some checks failed. Re-run:" -ForegroundColor Yellow
    Write-Host "  ssh -i $KeyFile $target 'sudo gpup-verify --trace'"
}
exit $verifyExit
