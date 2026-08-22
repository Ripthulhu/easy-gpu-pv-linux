#!/usr/bin/env bash
# Verify every GPU-P capability in the guest. Each check RUNS something and
# checks the result - no capability is inferred from a version string.
#
#   ./verify-gpup.sh
#
export LD_LIBRARY_PATH=/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
export GALLIUM_DRIVER=d3d12 MESA_LOADER_DRIVER_OVERRIDE=d3d12
PASS=0; FAIL=0; SKIP=0
ok(){   printf '  \033[32mPASS\033[0m  %-22s %s\n' "$1" "${2:-}"; PASS=$((PASS+1)); }
no(){   printf '  \033[31mFAIL\033[0m  %-22s %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
skip(){ printf '  \033[33mSKIP\033[0m  %-22s %s\n' "$1" "${2:-}"; SKIP=$((SKIP+1)); }

echo
echo "kernel $(uname -r)   dxgkrnl $(modinfo dxgkrnl 2>/dev/null | awk '/^version/{print $2}' || echo '-')"
echo

# ---- plumbing -------------------------------------------------------------
[[ -c /dev/dxg ]] && ok "/dev/dxg" "$(stat -c%t:%T /dev/dxg)" || no "/dev/dxg" "absent - is dxgkrnl loaded at boot?"

if lsmod | grep -q '^dxgkrnl'; then
    n=$(ls /sys/bus/vmbus/drivers/dxgkrnl/ 2>/dev/null | grep -c '^[0-9a-f]\{8\}-')
    [[ $n -ge 1 ]] && ok "vmbus channels" "$n claimed" || no "vmbus channels" "none claimed"
else
    no "dxgkrnl" "not loaded"
fi

D=$(find /usr/lib/wsl/drivers -maxdepth 1 -name 'nv_dispi*' -type d 2>/dev/null | head -1)
[[ -f "$D/nvcubins.bin" ]] && ok "nvcubins.bin" "$(du -h "$D/nvcubins.bin" 2>/dev/null | cut -f1)" \
                           || no "nvcubins.bin" "MISSING - CUDA will segfault"

# ---- NVML -----------------------------------------------------------------
g=$(/usr/lib/wsl/lib/nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)
[[ -n "$g" ]] && ok "NVML / nvidia-smi" "$g" || no "NVML / nvidia-smi" "no GPU reported"

# ---- CUDA -----------------------------------------------------------------
cuda=$(python3 - <<'PY' 2>/dev/null
import ctypes
try:
    cu=ctypes.CDLL("libcuda.so.1")
    cu.cuInit.argtypes=[ctypes.c_uint]; cu.cuInit.restype=ctypes.c_int
    if cu.cuInit(0)!=0: raise SystemExit
    n=ctypes.c_int(); cu.cuDeviceGetCount.argtypes=[ctypes.POINTER(ctypes.c_int)]
    cu.cuDeviceGetCount(ctypes.byref(n))
    b=ctypes.create_string_buffer(256)
    cu.cuDeviceGetName.argtypes=[ctypes.c_char_p,ctypes.c_int,ctypes.c_int]
    cu.cuDeviceGetName(b,256,0)
    print(f"{n.value} device(s): {b.value.decode()}")
except Exception: pass
PY
)
[[ -n "$cuda" ]] && ok "CUDA" "$cuda" || no "CUDA" "cuInit failed or segfaulted"

# ---- NVENC / NVDEC --------------------------------------------------------
if command -v ffmpeg >/dev/null; then
    ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc=duration=1:size=640x480:rate=30 \
           -c:v h264_nvenc -f null - >/dev/null 2>&1 && ok "NVENC h264" || no "NVENC h264"
    tmp=$(mktemp --suffix=.mp4)
    if ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc=duration=1:size=640x480:rate=30 \
              -c:v h264_nvenc "$tmp" -y >/dev/null 2>&1; then
        ffmpeg -hide_banner -loglevel error -hwaccel cuda -i "$tmp" -f null - >/dev/null 2>&1 \
            && ok "NVDEC" || no "NVDEC"
    fi
    rm -f "$tmp"
else
    skip "NVENC/NVDEC" "ffmpeg not installed"
fi

# ---- OpenGL ---------------------------------------------------------------
if command -v eglinfo >/dev/null; then
    r=$(eglinfo -B 2>/dev/null | awk -F': ' '/core profile renderer/{print $2; exit}')
    case "$r" in
        *D3D12*)    ok   "OpenGL" "$r" ;;
        *llvmpipe*) no   "OpenGL" "llvmpipe - software; GALLIUM_DRIVER=d3d12 not taking effect" ;;
        *)          no   "OpenGL" "${r:-no renderer}" ;;
    esac
else
    skip "OpenGL" "eglinfo not installed (mesa-utils-extra)"
fi

# ---- Vulkan ---------------------------------------------------------------
ICD=/usr/share/vulkan/icd.d/dzn_icd.x86_64.json
if [[ -f $ICD ]] && command -v vulkaninfo >/dev/null; then
    v=$(VK_ICD_FILENAMES=$ICD vulkaninfo --summary 2>/dev/null | awk -F'= ' '/deviceName/{print $2; exit}')
    [[ "$v" == *Direct3D12* ]] && ok "Vulkan (Dozen)" "$v" || no "Vulkan (Dozen)" "${v:-no device}"
else
    skip "Vulkan" "Dozen not installed (setup-gpup-guest.sh --vulkan)"
fi

echo
printf '  %d passed, %d failed, %d skipped\n\n' $PASS $FAIL $SKIP
[[ $FAIL -eq 0 ]]
