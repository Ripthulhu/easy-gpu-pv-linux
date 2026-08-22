# easy-gpu-pv-linux

GPU paravirtualisation (GPU-PV) for **Linux** guests on Hyper-V. Shares one NVIDIA GPU
between Windows, WSL and ordinary Hyper-V Linux VMs — no DDA, the card stays usable on
the host.

Working in the guest: **CUDA, NVENC/NVDEC, NVML, OpenGL 4.6, Vulkan 1.2**.

Easy-GPU-PV does this for Windows guests. This does it for Linux, without WSL.

## Scope

These scripts build and configure a **fresh Ubuntu 24.04 VM**. That is the only path that is
tested. Retrofitting an existing VM is not supported — too many variables (distro, kernel,
init, prior driver state) to verify.

## Prerequisites

- Windows 10 21H2 / Windows 11 / Server 2025, Hyper-V enabled
- **WSL2 installed with working GPU support** — the guest GPU userspace is taken from it
- An NVIDIA GPU supporting GPU-PV (check with `Get-VMHostPartitionableGpu`)
- An SSH keypair with no passphrase

## Instructions

Run the PowerShell scripts **as administrator** — the Hyper-V cmdlets require it. If you
downloaded a ZIP rather than cloning, Windows marks the files and blocks them:

```powershell
Get-ChildItem *.ps1 | Unblock-File
```

1. Clone this repo on the Hyper-V host. If you have no SSH key:

   ```powershell
   ssh-keygen -t ed25519 -f $env:USERPROFILE\.ssh\id_ed25519
   ```

2. Build the Ubuntu VHDX and cloud-init seed (uses WSL for the conversion):

   ```powershell
   .\Build-GpupImage.ps1 -SshPubKey $env:USERPROFILE\.ssh\id_ed25519.pub
   ```

3. Create the VM and attach a GPU partition:

   ```powershell
   .\New-GpupVM.ps1 -Name gpu1 -MemoryGB 8 -CpuCount 8 -SwitchName 'Default Switch'
   ```

   `Default Switch` is NAT-only and does not exist on Windows Server; use an external
   switch if you want the VM on your LAN. On a host with more than one partitionable GPU,
   select it with `-GpuInstancePath` (see `Get-VMHostPartitionableGpu`).

4. Find the guest's IP from your DHCP server, using the MAC from
   `Get-VMNetworkAdapter -VMName gpu1`.

5. Copy the GPU userspace into the guest:

   ```powershell
   .\Stage-GpupFiles.ps1 -VmIp 192.168.1.50
   ```

6. Configure the guest:

   ```bash
   sudo ./setup-gpup-guest.sh --vulkan     # omit --vulkan to skip the Mesa build
   ```

   On a stock cloud image the kernel is too old; the script installs the HWE kernel and
   asks you to reboot and re-run.

7. Reboot and check:

   ```bash
   ./verify-gpup.sh
   ```

   Expect `9 passed`. Each check runs a real workload — a CUDA context, an NVENC encode,
   an offscreen GL render, a Vulkan queue submit.

## Reusing a configured VM as a template

Clone a working VM instead of repeating steps 5–7:

```bash
sudo cloud-init clean --logs
sudo rm -f /etc/ssh/ssh_host_*
sudo truncate -s0 /etc/machine-id
sudo fstrim -av && sudo poweroff
```

```powershell
Optimize-VHD -Path <copy of the vhdx> -Mode Full
.\New-GpupVM.ps1 -Name gpu2 -BaseVhdx <that vhdx>
```

Clones share the seed's hostname; set it per VM with `hostnamectl set-hostname`.

## Driver updates

The copied driver files go stale when the host GPU driver updates, usually showing up as an
`nvidia-smi` version mismatch or CUDA failing after a Windows update.

```powershell
.\Sync-GpupDrivers.ps1              # re-stage any VM whose driver drifted
.\Sync-GpupDrivers.ps1 -WhatIf      # report only
.\Sync-GpupDrivers.ps1 -Register    # scheduled task, daily + at startup
```

Finds VMs by their GPU partition, gets each IP over Hyper-V KVP, and compares against a
version stamp in the guest. Reboot a VM after it re-stages.

## Values

| Script | Parameter | Default |
|---|---|---|
| `Build-GpupImage.ps1` | `-SshPubKey` | *(required)* |
| | `-VmUser` | `ubuntu` |
| | `-OutDir` | `C:\GPUP\template` |
| `New-GpupVM.ps1` | `-Name` | *(required)* |
| | `-MemoryGB` | `8` (static — GPU-P pins guest memory) |
| | `-CpuCount` | `8` |
| | `-DiskGB` | `64` |
| | `-SwitchName` | `Default Switch` |
| `Stage-GpupFiles.ps1` | `-VmIp` | *(required)* |
| | `-VmUser` | `ubuntu` |
| | `-SshKey` | `~\.ssh\id_ed25519` |
| `setup-gpup-guest.sh` | `--vulkan` | off |
| `Sync-GpupDrivers.ps1` | `-Register` | off |

## Notes

**`Start-VM` fails with "Insufficient system resources".** Check
`Microsoft-Windows-Hyper-V-Worker-Admin` for event 34508 — that means group policy blocked the
assignment, which `New-GpupVM.ps1` fixes. If it really is memory, GPU-P VMs pin their memory,
so check commit charge rather than free RAM.

**CUDA segfaults in `cuInit`.** `nvcubins.bin` is missing from the driver payload; re-run
`Stage-GpupFiles.ps1`.

**`/dev/dxg` missing.** dxgkrnl is not loading at boot, or the kernel is below 6.18.

**OpenGL reports `llvmpipe`.** That is the CPU rasteriser — it renders correctly, so it is easy
to miss. `setup-gpup-guest.sh` sets `GALLIUM_DRIVER=d3d12` in `/etc/profile.d/gpup.sh`; make
sure your shell has sourced it.

**`nvidia-smi` shows 0% encoder use during an NVENC encode.** An NVML reporting gap through a
partition, not a fallback.

**Vulkan is Mesa Dozen**, which is non-conformant and incomplete. Compute and offscreen work;
expect gaps under real applications. Presentation (swapchain) is untested and would likely need
a virtual display.

## Credits

- [staralt/dxgkrnl-dkms](https://github.com/staralt/dxgkrnl-dkms) — dxgkrnl out-of-tree module
- [jamesstringerparsec/Easy-GPU-PV](https://github.com/jamesstringerparsec/Easy-GPU-PV) — the Windows-guest original
- [Nislaco/Linux-GPU-V-Scripts-for-Hyper-V](https://github.com/Nislaco/Linux-GPU-V-Scripts-for-Hyper-V) — prior art for Linux guests
- Microsoft — dxgkrnl, and Mesa's `d3d12` and `dozen` drivers
