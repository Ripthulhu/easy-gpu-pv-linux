# easy-gpu-pv-linux

GPU paravirtualisation (GPU-PV) for **Linux** guests on Hyper-V. Shares one NVIDIA GPU
between Windows, WSL and ordinary Hyper-V Linux VMs — no DDA, the card stays usable on
the host.

Working in the guest: **CUDA, NVENC/NVDEC, NVML, OpenGL 4.6, Vulkan 1.2**.

Easy-GPU-PV does this for Windows guests. This does it for Linux, without WSL.

## Prerequisites

- Windows 10 21H2 / Windows 11 / Server 2025, Hyper-V enabled
- **WSL2 installed with working GPU support** — the guest GPU userspace is taken from it
- An NVIDIA GPU whose driver supports GPU-PV (check: `Get-VMHostPartitionableGpu`)
- Ubuntu 24.04 guest, kernel **≥ 6.18** (`linux-generic-hwe-24.04`)
- SSH key access to the guest

## Instructions

1. Clone this repo on the Hyper-V host.

2. Create the VM. This sets every prerequisite GPU-P needs (Gen2, static memory,
   Secure Boot off, checkpoints disabled, MMIO space) and attaches a GPU partition:

   ```powershell
   .\New-GpupVM.ps1 -Name gpu1 -MemoryGB 8 -CpuCount 8 -BaseVhdx <ubuntu-cloudimg.vhdx>
   ```

   It also sets `RequireSecureDeviceAssignment=0` and `RequireSupportedDeviceAssignment=0`
   under `HKLM\SOFTWARE\Policies\Microsoft\Windows\HyperV`. Without those, consumer GeForce
   cards refuse to start the VM.

3. Copy the GPU userspace from the host into the guest:

   ```powershell
   .\Stage-GpupFiles.ps1 -VmIp 192.168.1.50 -VmUser ubuntu
   ```

   Two payloads: `/usr/lib/wsl/lib` (taken from your running WSL2 instance) and the matching
   NVIDIA folder from the Windows DriverStore, `*.so*` **and** `*.bin`.

4. Set up the guest:

   ```bash
   sudo ./setup-gpup-guest.sh            # CUDA, NVENC/NVDEC, OpenGL
   sudo ./setup-gpup-guest.sh --vulkan   # also builds Mesa Dozen for Vulkan (~10 min)
   ```

   If the guest kernel is below 6.18 the script installs the HWE kernel and asks you to
   reboot and re-run.

5. Reboot, then check:

   ```bash
   ./verify-gpup.sh
   ```

   Every check runs a real workload — a CUDA context, an NVENC encode, an offscreen GL
   render, a Vulkan queue submit. Expect `9 passed`.

## Reusing a configured VM as a template

Once one VM works, clone it instead of repeating steps 3–5:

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

New VMs then boot GPU-ready. Note that clones sharing a cloud-init seed also share its
hostname — set it per VM with `hostnamectl set-hostname`.

## Driver updates

WSL projects the host DriverStore into its guest as a live 9p mount, so it never needs
syncing. Ordinary Hyper-V VMs have no such channel, so the copied files go stale when the
host GPU driver updates — usually showing up as an `nvidia-smi` version mismatch or CUDA
failing after a Windows update.

```powershell
.\Sync-GpupDrivers.ps1              # re-stage any VM whose driver has drifted
.\Sync-GpupDrivers.ps1 -WhatIf      # report only
.\Sync-GpupDrivers.ps1 -Register    # scheduled task, daily + at startup
```

It finds VMs by their attached GPU partition, gets each guest IP over Hyper-V KVP, and
compares the host driver version against a stamp written by `Stage-GpupFiles.ps1`. It is a
no-op when in sync. Reboot a VM after it re-stages.

## Values

| Script | Parameter | Default | Notes |
|---|---|---|---|
| `New-GpupVM.ps1` | `-Name` | *(required)* | VM name |
| | `-MemoryGB` | `8` | Static; GPU-P VMs pin their memory |
| | `-CpuCount` | `8` | |
| | `-DiskGB` | `64` | |
| | `-SwitchName` | `Default Switch` | |
| | `-BaseVhdx` | template path | Ubuntu cloud image, or a configured template |
| `Stage-GpupFiles.ps1` | `-VmIp` | *(required)* | |
| | `-VmUser` | `ubuntu` | |
| | `-SshKey` | `~\.ssh\id_ed25519` | |
| `setup-gpup-guest.sh` | `--vulkan` | off | Builds Mesa Dozen |
| `Sync-GpupDrivers.ps1` | `-Register` | off | Installs the scheduled task |

## Notes

**`Start-VM` fails with "Insufficient system resources".** Usually not about RAM. Check
`Microsoft-Windows-Hyper-V-Worker-Admin` for **event 34508** — it means group policy blocked
the assignment. `New-GpupVM.ps1` sets the two policy values that fix it.

**Genuinely out of memory.** GPU-P VMs pin their memory, so they need *commit* headroom, not
just free RAM. `Get-Counter '\Memory\Committed Bytes','\Memory\Commit Limit'`.

**CUDA segfaults in `cuInit`.** `nvcubins.bin` is missing from the DriverStore payload.
`libcuda` is a small shim that dlopens the real driver and reads that file; it does not fail
gracefully. Copy `*.bin` as well as `*.so*` — `verify-gpup.sh` checks for it.

**`/dev/dxg` missing, or `open()` returns EBADF.** Either dxgkrnl is not loading at boot
(vmbus enumerates before a later `modprobe` and does not re-probe — use
`/etc/modules-load.d/`), or the guest kernel is below 6.18, where the dkms project selects a
dxgkrnl branch that does not work.

**OpenGL reports `llvmpipe`.** That is the software rasteriser — it renders correctly, so it
is easy to miss. `GALLIUM_DRIVER=d3d12` and `MESA_LOADER_DRIVER_OVERRIDE=d3d12` select the
GPU; `setup-gpup-guest.sh` writes them to `/etc/profile.d/gpup.sh`.

**`nvidia-smi` shows 0% encoder utilisation during an NVENC encode.** An NVML reporting gap
through a partition, not a fallback. Judge by wall-clock instead.

**No IP from `Sync-GpupDrivers.ps1`.** The guest needs `linux-cloud-tools-virtual-hwe-24.04`
(the non-HWE package builds against 6.8 and the daemon will not start) plus `hv_utils`.

**Vulkan is Mesa Dozen**, which announces itself as non-conformant and is incomplete. Compute
and offscreen work fine; expect gaps under real applications. Presentation (swapchain) is
untested and would likely need a virtual display.

## Credits

- [staralt/dxgkrnl-dkms](https://github.com/staralt/dxgkrnl-dkms) — dxgkrnl out-of-tree module
- [jamesstringerparsec/Easy-GPU-PV](https://github.com/jamesstringerparsec/Easy-GPU-PV) — the Windows-guest original
- [Nislaco/Linux-GPU-V-Scripts-for-Hyper-V](https://github.com/Nislaco/Linux-GPU-V-Scripts-for-Hyper-V) — prior art for Linux guests
- Microsoft — dxgkrnl, and Mesa's `d3d12` and `dozen` drivers
