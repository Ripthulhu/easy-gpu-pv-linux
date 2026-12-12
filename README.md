# easy-gpu-pv-linux

GPU paravirtualisation (GPU-PV) for **Linux** guests on Hyper-V. Shares one NVIDIA GPU
between Windows, WSL and ordinary Hyper-V Linux VMs — no DDA, the card stays usable on
the host.

Working in the guest: **CUDA, NVENC/NVDEC, NVML, OpenGL 4.6, Vulkan 1.2**.

Easy-GPU-PV does this for Windows guests. This does it for Linux.

> **Work in progress.** Tested on one host against three distros. It works, but the
> parameters and layout may still change, and one card is not much of a sample.

## Scope

This gives a GPU partition to a **Linux VM you already have**. It does not create VMs and
does not install operating systems.

Ubuntu 24.04 and Debian 13 are tested and work without any flag.

Arch works too, and is tested, but it is a rolling release — the kernel it was tested
against is not the kernel you have, so it asks for `-Unsupported` as a speed bump. Any
other distro is untried; `-Unsupported` proceeds anyway, reports welcome, fixes not
promised.

Tested on one host: Windows 11 26200, RTX 3080 Ti, driver 32.0.16.1088.

## Prerequisites

- Windows 10 21H2 / Windows 11 / Server 2025, Hyper-V enabled
- An NVIDIA GPU supporting GPU-PV (check with `Get-VMHostPartitionableGpu`)
- WSL installed on the host — `wsl --install --no-distribution` is enough. No distro
  and no running VM; three libraries are taken from the WSL package itself
- A Generation 2 Linux VM with SSH running
- An SSH keypair with **no passphrase**, with the public key already in the guest's
  `~/.ssh/authorized_keys`
- A guest user that can **sudo without a password**. Everything in the guest runs over
  SSH with no terminal, so sudo cannot prompt. Cloud images set this up already; on a VM
  you installed by hand you probably need to grant it:

  ```bash
  echo "$USER ALL=(ALL) NOPASSWD:ALL" | sudo tee /etc/sudoers.d/gpup
  ```

## Instructions

Run the PowerShell scripts **as administrator** — the Hyper-V cmdlets require it. If you
downloaded a ZIP rather than cloning, Windows marks the files and blocks them:

```powershell
Get-ChildItem *.ps1 | Unblock-File
```

You need two things: the VM's name as Hyper-V knows it, and the Linux username you log
into that VM with. They are unrelated to each other.

```powershell
Get-VM        # the Name column is what -VMName wants
```

`-VMName` is the Hyper-V name, not the guest's hostname — they are often different.
`-User` is the account inside the guest, the one you would `ssh` as: `ubuntu` on an
Ubuntu cloud image, `debian` on Debian's, `arch` on Arch's, or whatever you chose when
you installed it.

Shut the VM down, then, substituting your own two values:

```powershell
.\Enable-GpupVM.ps1 -VMName <vm-name> -User <linux-user>
```

So if Hyper-V lists the VM as `MediaServer` and you log into it as `dylan`:

```powershell
.\Enable-GpupVM.ps1 -VMName MediaServer -User dylan
```

That configures the host and the VM, attaches a GPU partition, builds a driver payload
from the host's installed driver, installs it in the guest, reboots, and verifies. Roughly
two minutes.

Use `-WhatIf` first to see every change it would make and write nothing.

The guest's IP address comes from the host over Hyper-V KVP, so you do not normally need
to know it. Cloud images do not ship `hv-kvp-daemon`, and without it the script cannot
find the guest — pass the address yourself in that case:

```powershell
.\Enable-GpupVM.ps1 -VMName <vm-name> -User <linux-user> -Ssh <linux-user>@<guest-ip>
```

Check it again at any time from inside the guest:

```bash
sudo gpup-verify
```

Expect `10 passed` on Ubuntu and Debian, `11 passed` on Arch. Each check runs a real
workload — a CUDA context, an NVENC encode, an offscreen GL render, a Vulkan queue submit.

### It will refuse

The script stops rather than changing anything it cannot safely reverse, and names the fix.
Common ones:

- **Secure Boot is on.** The dxgkrnl module is unsigned. Re-run with `-DisableSecureBoot`,
  or sign it yourself. If the VM also has a vTPM the script refuses outright — changing
  Secure Boot changes the PCRs a sealed LUKS key is bound to.
- **The VM uses dynamic memory.** GPU-P cannot. Pass `-StaticMemoryGB <n>`.
- **The VM has checkpoints.** `Add-VMGpuPartitionAdapter` fails with them present, and
  removing them merges or discards guest data. Deal with them yourself.
- **The guest kernel lacks `CONFIG_SYNC_FILE`.** Trimmed cloud kernels omit it and dxgkrnl
  cannot link. On Debian that means the `-cloud` flavour; the fix is printed in full.

Build prerequisites — `dkms`, a compiler, `git`, headers, and `linux-modules-extra` for
`pci-hyperv` — are installed for you. Pass `-NoInstallDeps` to be refused instead.

## Distros

The payload and the installer are distro-neutral; what differs is packaging.

| | Kernel | Flag | Notes |
|---|---|---|---|
| Ubuntu 24.04 | 6.8 GA | — | `pci-hyperv` needs `linux-modules-extra`; installed automatically |
| Debian 13 | 6.12 generic | — | The `-cloud` kernel has no `CONFIG_SYNC_FILE`. Install `linux-image-amd64` **and remove the cloud one**, or grub keeps booting it |
| Arch | 7.x | `-Unsupported` | Run `pacman -Syu` and reboot first. The installer never runs `pacman -Sy` itself, since syncing without upgrading leaves headers newer than the running kernel |
| Anything else | — | `-Unsupported` | Untried. There is a `dnf` branch in the package logic that has never been run |

Vulkan needs Mesa's Dozen driver, which is packaged on Arch, Fedora 42+ and Tumbleweed,
and **not** on Debian or Ubuntu. Everything else works without it.

## Driver updates

This applies to VMs with a **GPU partition**. A VM with a dedicated PCI GPU
(Discrete Device Assignment) uses its own Linux driver. Update that driver inside
the guest. A Windows driver update for a different GPU does not require syncing it.

The guest's driver files go stale when the host GPU driver updates, usually showing up as
an `nvidia-smi` version mismatch or CUDA failing after a Windows update.

```powershell
.\Sync-GpupDrivers.ps1 -User <linux-user>            # report drift
.\Sync-GpupDrivers.ps1 -User <linux-user> -Force     # update the guests that drifted
.\Sync-GpupDrivers.ps1 -User <linux-user> -Register  # scheduled task, at startup
```

The script compares each guest's active DriverStore folder with the host's and checks
for an executable `nvidia-smi` and a nonempty `nvcubins.bin`. It reports only by default.
This catches older payloads that installed the position-independent `nvidia-smi` in
driver 621.40 without execute permission, even if the folder already matches.

Use `-VMName <vm-name>` to limit a run to one VM. Add `-Force` when GPU workloads
can be interrupted. The script updates affected guests and runs `gpup-verify` on each.
A failed check returns a nonzero exit code and the new files may already be active.
Follow any reboot instruction from the installer, then restart long-running GPU
processes so they load the new libraries.

Scheduled updates retain a single `-VMName` and optional `-Ssh` override. Omit
`-VMName` to schedule all GPU-P guests. Re-register an existing task to change its scope.

Pass the same `-Unsupported` you used with `Enable-GpupVM.ps1`, or the guest installer will
refuse the distro.

## Values

| Script | Parameter | Default |
|---|---|---|
| `Enable-GpupVM.ps1` | `-VMName` | *(required)* — the VM name from `Get-VM` |
| | `-User` | *(required)* — the Linux account inside the guest |
| | `-KeyFile` | `~\.ssh\id_ed25519` |
| | `-Ssh` | KVP discovery |
| | `-StaticMemoryGB` | *(required only if the VM is dynamic)* |
| | `-DisableSecureBoot` | off |
| | `-StopVM` | off — the VM must be Off, or pass this |
| | `-Unsupported` | off — needed for Arch and untested distros |
| | `-NoInstallDeps` | off |
| | `-NoReboot`, `-SkipVerify` | off |
| `Build-GpupPayload.ps1` | `-OutDir` | *(required)* |
| | `-InfoOnly` | report the resolved GPU and folder, then stop |
| | `-NoArchive`, `-NoHash` | off |
| `Sync-GpupDrivers.ps1` | `-User` | *(required)* — the Linux account inside the guest |
| | `-VMName` | every VM with a GPU partition |
| | `-Ssh` | KVP discovery — needs a single `-VMName` |
| | `-KeyFile` | `~\.ssh\id_ed25519` |
| | `-Force` | off — report only |
| | `-Unsupported`, `-NoInstallDeps` | off — must match `Enable-GpupVM.ps1` |
| | `-Register`, `-Unregister` | off |
| `install-gpup.sh` | `--unsupported`, `--no-install-deps`, `--preflight-only` | off |
| `verify-gpup.sh` | `--trace` | off |

## Notes

**`Start-VM` fails with "Insufficient system resources".** Check
`Microsoft-Windows-Hyper-V-Worker-Admin` for event 34508 — that means group policy blocked
the assignment, which `Enable-GpupVM.ps1` fixes. If it really is memory, GPU-P VMs pin
their memory, so check commit charge rather than free RAM.

**`/dev/dxg` returns EBADF.** Three different faults produce this with identical symptoms,
and `gpup-verify` names which one: no GPU partition attached, `pci-hyperv` not loaded, or
`HighMemoryMappedIoSpace` below 8 GB. The last is the least obvious — the device node
exists and vmbus channels are claimed, and everything above CUDA still fails.

**CUDA segfaults in `cuInit`.** `nvcubins.bin` is missing from the payload. Re-run the
install.

**OpenGL reports `llvmpipe`.** That is the CPU rasteriser — it renders correctly and is
around 100× slower, so it is easy to miss. From Mesa 24.3 an empty `GALLIUM_DRIVER`
short-circuits to llvmpipe and the d3d12 driver is never tried, so the installer sets it in
`/etc/environment` and in systemd's `DefaultEnvironment`. `/etc/profile.d` alone is not
enough: it is PAM-only and reaches neither services nor containers. For a container, pass
`-e GALLIUM_DRIVER=d3d12`.

**Setting `GALLIUM_DRIVER` disables Mesa's software fallback.** If dxcore ever fails to
initialise you get `EGL_NOT_INITIALIZED` rather than a slow-but-working desktop.
`LIBGL_ALWAYS_SOFTWARE=1` is the escape hatch, and it only works with `GALLIUM_DRIVER`
unset.

**`nvidia-smi` shows 0% encoder use during an NVENC encode.** An NVML reporting gap through
a partition, not a fallback.

**Vulkan is Mesa Dozen**, which is non-conformant and incomplete. Compute and offscreen
work; expect gaps under real applications. Presentation (swapchain) is untested and would
likely need a virtual display.

**The driver payload is not redistributable.** It is built from the NVIDIA driver installed
on your own machine, for your own VMs. Do not publish it.

## Credits

- [staralt/dxgkrnl-dkms](https://github.com/staralt/dxgkrnl-dkms) — dxgkrnl out-of-tree module
- [jamesstringerparsec/Easy-GPU-PV](https://github.com/jamesstringerparsec/Easy-GPU-PV) — the Windows-guest original
- [Nislaco/Linux-GPU-V-Scripts-for-Hyper-V](https://github.com/Nislaco/Linux-GPU-V-Scripts-for-Hyper-V) — prior art for Linux guests
- Microsoft — dxgkrnl, and Mesa's `d3d12` and `dozen` drivers
