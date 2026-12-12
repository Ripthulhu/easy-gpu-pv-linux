#!/usr/bin/env bash
# Verify every GPU-P capability in the guest. Each check RUNS something and
# checks the result - no capability is inferred from a version string.
#
#   ./verify-gpup.sh            all checks
#   ./verify-gpup.sh --trace    print every library path the CUDA shim requests
#
# This script deliberately sets no environment variables. It is verifying the
# system's configuration; exporting GALLIUM_DRIVER or LD_LIBRARY_PATH here would
# make it pass on a host where nothing is configured.

PASS=0; FAIL=0; SKIP=0
ok(){   printf '  \033[32mPASS\033[0m  %-22s %s\n' "$1" "${2:-}"; PASS=$((PASS+1)); }
no(){   printf '  \033[31mFAIL\033[0m  %-22s %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
skip(){ printf '  \033[33mSKIP\033[0m  %-22s %s\n' "$1" "${2:-}"; SKIP=$((SKIP+1)); }

TARGET=${SUDO_USER:-$(id -un)}

# GL and CUDA are checked as a normal user, which is how they are used. Do not
# let PAM rebuild the environment: runuser skips pam_env, and Arch's su does not
# read /etc/environment, so a correct install reports as broken. Apply it here;
# whether services receive it is checked separately below.
ENVPRE='set -a; [ -r /etc/environment ] && . /etc/environment; set +a;'
asuser(){
    if [ "$(id -u)" -eq 0 ] && [ "$TARGET" != root ]; then
        su "$TARGET" -s /bin/bash -c "$ENVPRE $1" 2>/dev/null
    else
        bash -c "$ENVPRE $1" 2>/dev/null
    fi
}

# ---- --trace --------------------------------------------------------------
if [ "${1:-}" = "--trace" ]; then
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    cat > "$T/t.c" <<'EOF'
#define _GNU_SOURCE
#include <stdio.h>
#include <dlfcn.h>
void *dlopen(const char *f, int fl){
    static void *(*real)(const char*,int);
    if(!real) real = dlsym(RTLD_NEXT, "dlopen");
    fprintf(stderr, "  dlopen %s\n", f ? f : "(self)");
    return real(f, fl);
}
EOF
    gcc -shared -fPIC -o "$T/t.so" "$T/t.c" -ldl 2>/dev/null || {
        echo "need gcc for --trace"; exit 1; }
    echo "Library paths requested by the CUDA shim:"
    LD_PRELOAD="$T/t.so" python3 -c 'import ctypes; ctypes.CDLL("libcuda.so.1").cuInit(0)' 2>&1 |
        grep -E '^  dlopen' | sort -u
    exit 0
fi

echo
echo "kernel $(uname -r)   dxgkrnl $(modinfo dxgkrnl 2>/dev/null | awk '/^version/{print $2}' || echo '-')"
echo

# ---- plumbing -------------------------------------------------------------
# The device node exists as soon as dxgkrnl loads, whether or not the driver can
# actually talk to the host. Opening it is the only real test; a node-exists
# check reports PASS on a completely dead device.
DXG=$(python3 - <<'PY'
import os
try:
    os.close(os.open("/dev/dxg", os.O_RDWR)); print("OK")
except OSError as e: print(e.errno)
except Exception: print("NONODE")
PY
)
case "$DXG" in
    OK) ok "/dev/dxg" "opened" ;;
    2|NONODE)
        no "/dev/dxg" "ENOENT - dxgkrnl not loaded (modprobe dxgkrnl)" ;;
    13) no "/dev/dxg" "EACCES - permission denied on the node" ;;
    9)
        # Three host-side faults produce EBADF with identical symptoms. Name
        # which one rather than leaving the user to guess.
        if ! grep -qls 6e382d18 /sys/bus/vmbus/devices/*/class_id 2>/dev/null; then
            no "/dev/dxg" "EBADF - no GPU partition attached (Add-VMGpuPartitionAdapter)"
        elif ! lsmod | grep -qw pci_hyperv; then
            no "/dev/dxg" "EBADF - pci-hyperv not loaded (linux-modules-extra)"
        elif dmesg 2>/dev/null | grep -q 'getiospace failed'; then
            no "/dev/dxg" "EBADF - MMIO too small (HighMemoryMappedIoSpace >= 8GB)"
        else
            no "/dev/dxg" "EBADF - global VMBus channel not established"
        fi ;;
    *)  no "/dev/dxg" "errno $DXG" ;;
esac

if lsmod | grep -q '^dxgkrnl'; then
    n=$(ls /sys/bus/vmbus/drivers/dxgkrnl/ 2>/dev/null | grep -c '^[0-9a-f]\{8\}-')
    [[ $n -ge 1 ]] && ok "vmbus channels" "$n claimed" || no "vmbus channels" "none claimed"
else
    no "dxgkrnl" "not loaded"
fi

D=/usr/lib/wsl/drivers/current
[[ -s "$D/nvcubins.bin" ]] && ok "nvcubins.bin" "$(du -h "$D/nvcubins.bin" 2>/dev/null | cut -f1)" \
                           || no "nvcubins.bin" "MISSING - CUDA will segfault"

# ---- loader ---------------------------------------------------------------
# ld.so.conf.d is the only thing making libdxcore/libd3d12 dlopen-able. Without
# it OpenGL fails outright on Mesa >= 24.3 and silently drops to llvmpipe below.
ldconfig -p 2>/dev/null | grep -q 'libdxcore\.so' \
    && ok "loader path" "libdxcore.so visible to ld.so" \
    || no "loader path" "libdxcore.so not in ld.so cache (/etc/ld.so.conf.d)"

# ---- NVML -----------------------------------------------------------------
# nvidia-smi prints its failures to stdout and exits 0, so "produced output" is
# not the test - a non-empty line here is as likely to be an error as a GPU name.
smi=/usr/lib/wsl/lib/nvidia-smi
if [[ ! -x "$smi" ]]; then
    no "NVML / nvidia-smi" "missing or not executable - re-run Sync-GpupDrivers.ps1 with -Force"
elif g=$("$smi" --query-gpu=index,name --format=csv,noheader 2>&1) && [[ "$g" =~ ^[0-9]+,[[:space:]]*[^[:space:]] ]]; then
    ok "NVML / nvidia-smi" "$g"
else
    no "NVML / nvidia-smi" "${g:-no GPU reported}"
fi

# ---- CUDA -----------------------------------------------------------------
cuda=$(asuser 'python3 - <<'\''PY'\''
import ctypes
try:
    cu=ctypes.CDLL("libcuda.so.1")
    cu.cuInit.argtypes=[ctypes.c_uint]; cu.cuInit.restype=ctypes.c_int
    if cu.cuInit(0)!=0: raise SystemExit
    n=ctypes.c_int(); cu.cuDeviceGetCount.argtypes=[ctypes.POINTER(ctypes.c_int)]
    if cu.cuDeviceGetCount(ctypes.byref(n)) != 0 or n.value < 1: raise SystemExit
    b=ctypes.create_string_buffer(256)
    cu.cuDeviceGetName.argtypes=[ctypes.c_char_p,ctypes.c_int,ctypes.c_int]
    if cu.cuDeviceGetName(b,256,0) != 0 or not b.value: raise SystemExit
    ctx=ctypes.c_void_p()
    if cu.cuDevicePrimaryCtxRetain(ctypes.byref(ctx),0) != 0 or not ctx.value: raise SystemExit
    print(f"{n.value} device(s): {b.value.decode()}")
except Exception: pass
PY')
[[ -n "$cuda" ]] && ok "CUDA" "$cuda" || no "CUDA" "could not initialize a device and CUDA context"

# ---- NVENC / NVDEC --------------------------------------------------------
if command -v ffmpeg >/dev/null; then
    tmp=$(mktemp --suffix=.mp4)
    if ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=duration=1:size=640x480:rate=30 \
              -c:v h264_nvenc "$tmp" -y >/dev/null 2>&1; then
        ok "NVENC h264"
        # Demand GPU frames so a software decoder cannot pass this check.
        ffmpeg -hide_banner -loglevel error -hwaccel cuda -hwaccel_output_format cuda \
            -i "$tmp" -vf hwdownload,format=nv12 -f null - >/dev/null 2>&1 \
            && ok "NVDEC" || no "NVDEC"
    else
        no "NVENC h264"
        skip "NVDEC" "no encoded sample"
    fi
    rm -f "$tmp"
else
    skip "NVENC/NVDEC" "ffmpeg not installed"
fi

# ---- OpenGL ---------------------------------------------------------------
# Run with whatever environment a normal login actually provides. llvmpipe is a
# failure, not a warning: it renders correctly and is roughly 100x slower, so it
# is the one wrong result nobody notices.
if command -v eglinfo >/dev/null; then
    r=$(asuser 'eglinfo -B 2>/dev/null' | awk -F': ' '/core profile renderer/{print $2; exit}')
    case "$r" in
        *D3D12*)    ok "OpenGL" "$r" ;;
        *llvmpipe*) no "OpenGL" "llvmpipe - software. GALLIUM_DRIVER=d3d12 not reaching this user" ;;
        *)          no "OpenGL" "${r:-no renderer - dxcore failed to initialise}" ;;
    esac
else
    skip "OpenGL" "eglinfo not installed (mesa-utils-extra)"
fi

# A login shell picks GALLIUM_DRIVER up from /etc/environment, but services and
# containers do not read it. Check the path a real workload takes.
if command -v systemd-run >/dev/null; then
    sv=$(systemd-run --quiet --wait --pipe --collect /usr/bin/printenv GALLIUM_DRIVER 2>/dev/null)
    [[ "$sv" = "d3d12" ]] \
        && ok "systemd services" "GALLIUM_DRIVER=d3d12" \
        || no "systemd services" "unset - add DefaultEnvironment to /etc/systemd/system.conf.d"
else
    skip "systemd services" "systemd-run not available"
fi

# ---- Vulkan ---------------------------------------------------------------
# Every Mesa install provides a software ICD, so "a device was found" is not the
# question. Dozen is packaged on Arch, Fedora 42+ and Tumbleweed; not on Debian
# or Ubuntu.
if ! command -v vulkaninfo >/dev/null; then
    skip "Vulkan (Dozen)" "vulkaninfo not installed"
elif ! compgen -G '/usr/share/vulkan/icd.d/dzn_icd*.json' >/dev/null &&
     ! compgen -G '/etc/vulkan/icd.d/dzn_icd*.json' >/dev/null; then
    skip "Vulkan (Dozen)" "no dzn ICD - Mesa Dozen is not packaged on this distro"
else
    v=$(asuser 'vulkaninfo --summary 2>/dev/null' | awk -F'= ' '/deviceName/{print $2; exit}')
    case "$v" in
        *D3D12*|*Direct3D12*) ok "Vulkan (Dozen)" "$v" ;;
        *llvmpipe*)           no "Vulkan (Dozen)" "llvmpipe - software; dzn ICD present but not selected" ;;
        *)                    no "Vulkan (Dozen)" "${v:-no device}" ;;
    esac
fi

echo
echo "  $PASS passed, $FAIL failed, $SKIP skipped"
[[ $FAIL -eq 0 ]]
