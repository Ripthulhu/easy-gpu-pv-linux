#!/usr/bin/env bash
# Guest-side GPU-P setup. Run after Stage-GpupFiles.ps1.
#
#   sudo ./setup-gpup-guest.sh            # CUDA, NVENC/NVDEC, OpenGL
#   sudo ./setup-gpup-guest.sh --vulkan   # also build Mesa Dozen for Vulkan (~10 min)
#
set -euo pipefail

WANT_VULKAN=0
[[ "${1:-}" == "--vulkan" ]] && WANT_VULKAN=1

say(){ printf '  %s\n' "$*"; }
hdr(){ printf '\n\033[36m%s\033[0m\n' "$*"; }
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
REAL_USER="${SUDO_USER:-root}"

hdr "[1/5] Preflight"
[[ -d /usr/lib/wsl/lib ]] || { echo "FATAL: /usr/lib/wsl/lib missing - run Stage-GpupFiles.ps1 first"; exit 1; }
DRVDIR=$(find /usr/lib/wsl/drivers -maxdepth 1 -name 'nv_dispi*' -type d | head -1)
[[ -n "$DRVDIR" ]] || { echo "FATAL: no driver payload under /usr/lib/wsl/drivers"; exit 1; }
say "driver payload: $DRVDIR"
# libcuda dlopens this and does not fail gracefully without it
[[ -f "$DRVDIR/nvcubins.bin" ]] || { echo "FATAL: $DRVDIR/nvcubins.bin missing - re-run Stage-GpupFiles.ps1"; exit 1; }
say "nvcubins.bin present ($(du -h "$DRVDIR/nvcubins.bin" | cut -f1))"

hdr "[2/5] Kernel"
KVER=$(uname -r); say "running: $KVER"
# dxgkrnl-dkms selects its branch from the running kernel; below 6.18 it picks one that does not work
if [[ "$(printf '%s\n6.18\n' "${KVER%%-*}" | sort -V | head -1)" != "6.18" ]]; then
    say "kernel < 6.18 - installing HWE kernel"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y linux-generic-hwe-24.04
    echo; echo "Reboot, then run this script again."; exit 0
fi

hdr "[3/5] dxgkrnl"
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    build-essential dkms git "linux-headers-$KVER" pciutils curl >/dev/null
SRC="/home/$REAL_USER/dxgkrnl-dkms"
[[ -d "$SRC" ]] || sudo -u "$REAL_USER" git clone -q https://github.com/staralt/dxgkrnl-dkms "$SRC"
if ! ( cd "$SRC" && ./install.sh -k "$KVER" -f > /tmp/dxgkrnl-build.log 2>&1 ); then
    if ! dkms status 2>/dev/null | grep -q "dxgkrnl.*$KVER.*installed"; then
        echo "FATAL: dxgkrnl build failed:"; tail -20 /tmp/dxgkrnl-build.log
        exit 1
    fi
fi
# vmbus enumerates before a late modprobe and does not re-probe, so load at boot
echo dxgkrnl > /etc/modules-load.d/dxgkrnl.conf
say "installed: $(dkms status | grep dxgkrnl | head -1)"

hdr "[4/5] Userspace"
echo /usr/lib/wsl/lib > /etc/ld.so.conf.d/wsl-gpu.conf
ldconfig
chmod -R 0555 /usr/lib/wsl/lib "$DRVDIR"
# Without these, OpenGL silently falls back to llvmpipe on the CPU
cat > /etc/profile.d/gpup.sh <<'EOF'
export LD_LIBRARY_PATH=/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
export GALLIUM_DRIVER=d3d12
export MESA_LOADER_DRIVER_OVERRIDE=d3d12
EOF
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ffmpeg mesa-utils-extra >/dev/null

# KVP lets the host read this guest's IP, which Sync-GpupDrivers.ps1 uses.
# The HWE build is required to match a >=6.18 kernel.
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq linux-cloud-tools-virtual-hwe-24.04 >/dev/null 2>&1 || true
echo hv_utils > /etc/modules-load.d/hv_utils.conf
modprobe hv_utils 2>/dev/null || true
udevadm trigger --subsystem-match=misc 2>/dev/null || true
systemctl enable --now hv-kvp-daemon.service >/dev/null 2>&1 || true
say "hv-kvp-daemon: $(systemctl is-active hv-kvp-daemon 2>/dev/null || echo inactive)"

if [[ $WANT_VULKAN -eq 1 ]]; then
hdr "[5/5] Vulkan (Mesa Dozen)"
sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/ubuntu.sources
apt-get update -qq
apt-get build-dep -y -qq mesa >/dev/null
# vulkan-tools provides vulkaninfo, which verify-gpup.sh needs
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    ninja-build python3-mako glslang-tools directx-headers-dev libvulkan-dev \
    vulkan-tools python3-pip >/dev/null
# Ubuntu's meson may be older than the 1.4 Mesa needs; install system-wide
pip3 install -q --break-system-packages 'meson>=1.6' 2>/dev/null || \
    python3 -m pip install -q --break-system-packages 'meson>=1.6' 2>/dev/null || true
MESON=$(command -v meson)
[[ -x /usr/local/bin/meson ]] && MESON=/usr/local/bin/meson
say "meson: $("$MESON" --version)"

B="/home/$REAL_USER/mesa-src"
sudo -u "$REAL_USER" mkdir -p "$B"
( cd "$B" && sudo -u "$REAL_USER" apt-get source mesa >/dev/null 2>&1 )
# -mindepth 1 so the parent 'mesa-src' does not match the glob itself
MDIR=$(find "$B" -mindepth 1 -maxdepth 1 -type d -name 'mesa-[0-9]*' | head -1)
[[ -f "$MDIR/meson.build" ]] || { echo "FATAL: mesa source not found under $B"; exit 1; }

if ! ( cd "$MDIR" && sudo -u "$REAL_USER" "$MESON" setup build-dzn \
        -Dgallium-drivers=d3d12 -Dvulkan-drivers=microsoft-experimental \
        -Dplatforms= -Dglx=disabled -Dgbm=disabled -Degl=enabled \
        -Dvideo-codecs= -Dllvm=disabled -Dbuildtype=release \
        --prefix=/opt/mesa-dzn > /tmp/mesa-build.log 2>&1 \
      && sudo -u "$REAL_USER" ninja -C build-dzn >> /tmp/mesa-build.log 2>&1 ); then
    echo "FATAL: Mesa build failed:"; tail -20 /tmp/mesa-build.log
    exit 1
fi
# ninja install runs meson from sudo's PATH, which may be the older one - copy by hand
mkdir -p /opt/mesa-dzn/lib
cp "$MDIR/build-dzn/src/microsoft/vulkan/libvulkan_dzn.so" /opt/mesa-dzn/lib/
python3 - "$MDIR" <<'PY'
import json,sys
src=f"{sys.argv[1]}/build-dzn/src/microsoft/vulkan/dzn_icd.x86_64.json"
d=json.load(open(src)); d["ICD"]["library_path"]="/opt/mesa-dzn/lib/libvulkan_dzn.so"
open("/usr/share/vulkan/icd.d/dzn_icd.x86_64.json","w").write(json.dumps(d,indent=2))
PY
rm -rf "$B"
say "Dozen installed"
else
hdr "[5/5] Vulkan - skipped (pass --vulkan)"
fi

hdr "Done - reboot, then run verify-gpup.sh"
