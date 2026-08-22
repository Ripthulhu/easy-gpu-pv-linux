#!/usr/bin/env bash
# Guest-side GPU-P setup for a non-WSL Hyper-V Linux VM.
#
# Run AFTER Stage-GpupFiles.ps1 has placed /usr/lib/wsl/{lib,drivers}.
#
#   sudo ./setup-gpup-guest.sh            # CUDA + NVENC/NVDEC + OpenGL
#   sudo ./setup-gpup-guest.sh --vulkan   # ...and build Mesa's Dozen for Vulkan (~10 min)
#
set -euo pipefail

WANT_VULKAN=0
[[ "${1:-}" == "--vulkan" ]] && WANT_VULKAN=1

say(){ printf '  %s\n' "$*"; }
hdr(){ printf '\n\033[36m%s\033[0m\n' "$*"; }
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
REAL_USER="${SUDO_USER:-root}"

# --------------------------------------------------------------- preflight
hdr "[1/5] Preflight"
[[ -d /usr/lib/wsl/lib ]] || { echo "FATAL: /usr/lib/wsl/lib missing - run Stage-GpupFiles.ps1 first"; exit 1; }
DRVDIR=$(find /usr/lib/wsl/drivers -maxdepth 1 -name 'nv_dispi*' -type d | head -1)
[[ -n "$DRVDIR" ]] || { echo "FATAL: no DriverStore folder under /usr/lib/wsl/drivers"; exit 1; }
say "driver payload: $DRVDIR"

# The single most common mistake: copying only *.so* and omitting the CUDA blob.
if [[ ! -f "$DRVDIR/nvcubins.bin" ]]; then
    echo "FATAL: $DRVDIR/nvcubins.bin is MISSING."
    echo "       libcuda dlopens it at runtime and SEGFAULTS on the NULL result."
    echo "       Re-run Stage-GpupFiles.ps1 - it copies *.bin as well as *.so*."
    exit 1
fi
say "nvcubins.bin present ($(du -h "$DRVDIR/nvcubins.bin" | cut -f1))"

# ------------------------------------------------------------------ kernel
hdr "[2/5] Kernel"
KVER=$(uname -r); say "running: $KVER"
# install.sh picks its dxgkrnl branch from the RUNNING kernel version:
#   >= 6.18 -> linux-msft-wsl-6.18.y  (works)
#   6.6-6.17 -> linux-msft-wsl-6.6.y  (open(/dev/dxg) returns EBADF - unusable)
if [[ "$(printf '%s\n6.18\n' "${KVER%%-*}" | sort -V | head -1)" != "6.18" ]]; then
    say "kernel < 6.18 - installing HWE kernel, REBOOT then re-run this script"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y linux-generic-hwe-24.04
    echo; echo "Reboot now, then run this script again."; exit 0
fi
say "kernel >= 6.18, dxgkrnl 6.18.y branch will be selected"

# ----------------------------------------------------------------- dxgkrnl
hdr "[3/5] dxgkrnl"
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    build-essential dkms git "linux-headers-$KVER" pciutils curl >/dev/null
SRC="/home/$REAL_USER/dxgkrnl-dkms"
[[ -d "$SRC" ]] || sudo -u "$REAL_USER" git clone -q https://github.com/staralt/dxgkrnl-dkms "$SRC"
( cd "$SRC" && ./install.sh -k "$KVER" >/dev/null 2>&1 ) || { echo "dxgkrnl build failed - see $SRC"; exit 1; }
# MUST load at boot: vmbus enumerates its devices before a later modprobe and does not re-probe,
# so a hand-loaded module never claims the vGPU channels.
echo dxgkrnl > /etc/modules-load.d/dxgkrnl.conf
say "installed: $(dkms status | grep dxgkrnl | head -1)"

# ---------------------------------------------------------------- userspace
hdr "[4/5] Userspace"
echo /usr/lib/wsl/lib > /etc/ld.so.conf.d/wsl-gpu.conf
ldconfig
chmod -R 0555 /usr/lib/wsl/lib "$DRVDIR"
# OpenGL via Mesa's d3d12 gallium driver (already packaged in Ubuntu 24.04 as d3d12_dri.so).
# Without these the same query silently returns llvmpipe on the CPU.
cat > /etc/profile.d/gpup.sh <<'EOF'
export LD_LIBRARY_PATH=/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
export GALLIUM_DRIVER=d3d12
export MESA_LOADER_DRIVER_OVERRIDE=d3d12
EOF
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ffmpeg mesa-utils-extra >/dev/null
say "ld.so.conf + /etc/profile.d/gpup.sh written"

# Hyper-V KVP so the HOST can read this guest's IP (Get-VMNetworkAdapter .IPAddresses).
# Sync-GpupDrivers.ps1 uses that to find VMs without touching DHCP or the router.
# NOTE: needs the HWE cloud-tools to match a >=6.18 kernel; the plain
# linux-cloud-tools-virtual pulls the 6.8 build and the daemon never starts.
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq linux-cloud-tools-virtual-hwe-24.04 >/dev/null 2>&1 || true
echo hv_utils > /etc/modules-load.d/hv_utils.conf
modprobe hv_utils 2>/dev/null || true
# the .device unit stays 'dead' if hv_utils loaded after udev settled - re-trigger it
udevadm trigger --subsystem-match=misc 2>/dev/null || true
systemctl enable --now hv-kvp-daemon.service >/dev/null 2>&1 || true
say "hv-kvp-daemon: $(systemctl is-active hv-kvp-daemon 2>/dev/null || echo inactive)"

# ------------------------------------------------------------------ vulkan
if [[ $WANT_VULKAN -eq 1 ]]; then
hdr "[5/5] Vulkan (Mesa Dozen)"
# Ubuntu ships no dzn ICD; build the microsoft-experimental Vulkan-on-D3D12 driver.
sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
apt-get update -qq
apt-get build-dep -y -qq mesa >/dev/null
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    ninja-build python3-mako glslang-tools directx-headers-dev libvulkan-dev python3-pip >/dev/null
# Ubuntu's meson is 1.3.2; Mesa needs >= 1.4
sudo -u "$REAL_USER" pip install -q --break-system-packages 'meson>=1.6'
MESON="/home/$REAL_USER/.local/bin/meson"
B="/home/$REAL_USER/mesa-src"
sudo -u "$REAL_USER" mkdir -p "$B"
# archive.mesa3d.org is glacial (~1 MB/min); apt-get source is ~44 MB in 1 s
( cd "$B" && sudo -u "$REAL_USER" apt-get source mesa >/dev/null 2>&1 )
MDIR=$(find "$B" -maxdepth 1 -type d -name 'mesa-*' | head -1)
( cd "$MDIR" && sudo -u "$REAL_USER" "$MESON" setup build-dzn \
      -Dgallium-drivers=d3d12 -Dvulkan-drivers=microsoft-experimental \
      -Dplatforms= -Dglx=disabled -Dgbm=disabled -Degl=enabled \
      -Dvideo-codecs= -Dllvm=disabled -Dbuildtype=release --prefix=/opt/mesa-dzn >/dev/null
  sudo -u "$REAL_USER" ninja -C build-dzn >/dev/null )
# NOTE: `sudo ninja install` FAILS - sudo resolves the system meson, not the pip one. Copy by hand.
mkdir -p /opt/mesa-dzn/lib
cp "$MDIR/build-dzn/src/microsoft/vulkan/libvulkan_dzn.so" /opt/mesa-dzn/lib/
python3 - "$MDIR" <<'PY'
import json,sys
src=f"{sys.argv[1]}/build-dzn/src/microsoft/vulkan/dzn_icd.x86_64.json"
d=json.load(open(src)); d["ICD"]["library_path"]="/opt/mesa-dzn/lib/libvulkan_dzn.so"
open("/usr/share/vulkan/icd.d/dzn_icd.x86_64.json","w").write(json.dumps(d,indent=2))
PY
rm -rf "$B"
say "Dozen installed. Select it with:"
say "  VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/dzn_icd.x86_64.json"
else
hdr "[5/5] Vulkan - skipped (pass --vulkan to build Mesa Dozen)"
fi

hdr "Done - REBOOT, then run verify-gpup.sh"
