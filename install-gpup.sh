#!/usr/bin/env bash
# Installs a GPU-PV driver payload built by Build-GpupPayload.ps1.
#
# Usage: sudo ./install-gpup.sh <payload.tar.zst | payload-dir> [--unsupported]
#
# Refuses on any unmet precondition rather than attempting repairs. Every
# refusal names the cause and the fix.
set -euo pipefail

PREFIX=/usr/lib/gpup
WSL_DIR=/usr/lib/wsl
DXGKRNL_REPO=https://github.com/staralt/dxgkrnl-dkms
DXGKRNL_COMMIT=02565c9
MIN_KERNEL="5.15"

# The per-vGPU channel, present only when a partition is attached. Not the
# global DXGK channel {dde9cbc0-...}, and not {f8e65716-...}, which is unbound.
VGPU_CLASS=6e382d18

UNSUPPORTED=0
PREFLIGHT_ONLY=0
INSTALL_DEPS=1
PAYLOAD=""
for a in "$@"; do
    case "$a" in
        --unsupported)      UNSUPPORTED=1 ;;
        --preflight-only)   PREFLIGHT_ONLY=1 ;;
        --no-install-deps)  INSTALL_DEPS=0 ;;
        -*) echo "unknown option: $a" >&2; exit 2 ;;
        *)  PAYLOAD="$a" ;;
    esac
done
if [ $PREFLIGHT_ONLY -eq 0 ] && [ -z "$PAYLOAD" ]; then
    echo "usage: $0 <payload.tar.zst | payload-dir> [--unsupported]" >&2; exit 2
fi
[ "$(id -u)" -eq 0 ] || { echo "must run as root" >&2; exit 2; }

# One stream for everything, refusals included: split across stdout and stderr
# they arrive out of order once ssh merges them.
die()  { echo ""; echo "REFUSED: $1"; [ $# -gt 1 ] && echo "  fix: $2"; exit 1; }
warn() { echo "  WARN  $1"; }
ok()   { echo "  ok    $1"; }

# --------------------------------------------------------------- preflight

echo "Preflight"

KVER=$(uname -r)

# Not 'grep -q': it closes the pipe on the first match, and under pipefail the
# resulting SIGPIPE (141) makes a successful match look like a failed test.
matches() { local n; n=$(grep -c "$@" || true); [ "${n:-0}" -gt 0 ]; }

has_pci_hyperv() {
    lsmod | matches -w pci_hyperv && return 0
    modprobe pci_hyperv 2>/dev/null || true
    lsmod | matches -w pci_hyperv
}

# Everything that cannot be fixed by installing a package is checked first, so a
# guest that can never work is not modified on the way to finding that out.

[ "$(systemd-detect-virt 2>/dev/null || true)" = "microsoft" ] ||
    die "not running under Hyper-V" "run this inside the guest VM, not on the host"
ok "Hyper-V guest"

if ! grep -qls "$VGPU_CLASS" /sys/bus/vmbus/devices/*/class_id 2>/dev/null; then
    echo "  vmbus classes present:"
    cat /sys/bus/vmbus/devices/*/class_id 2>/dev/null | sed 's/^/    /'
    die "no GPU partition attached to this VM" \
        "on the host: Add-VMGpuPartitionAdapter -VMName <vm>  (VM must be Off)"
fi
ok "GPU partition attached"

if [ "$(printf '%s\n%s\n' "$MIN_KERNEL" "${KVER%%-*}" | sort -V | head -1)" != "$MIN_KERNEL" ]; then
    die "kernel $KVER is below the minimum $MIN_KERNEL"
fi
ok "kernel $KVER"

. /etc/os-release 2>/dev/null || die "cannot read /etc/os-release"
if [ $UNSUPPORTED -eq 0 ]; then
    case "${ID:-}" in
        ubuntu|debian) ;;
        arch)
            # Arch works and is tested, but it is a moving target: the kernel
            # changes weekly and the dxgkrnl branch mapping only reaches 7.x.
            echo ""
            echo "  Arch is tested, but it is a rolling release - the kernel it was tested"
            echo "  against is not the kernel you have. Re-run with --unsupported."
            exit 1 ;;
        *)
            echo ""
            echo "  Tested on Ubuntu and Debian. Found: ${PRETTY_NAME:-unknown}"
            echo "  Re-run with --unsupported to proceed anyway; reports welcome, fixes not promised."
            exit 1 ;;
    esac
fi
ok "${PRETTY_NAME:-$ID}"

# dxgkrnl needs CONFIG_SYNC_FILE. Without it the module compiles and then fails
# at modpost with two undefined symbols, which looks like a source bug. Trimmed
# cloud kernels omit it; Debian's -cloud flavour does.
kconfig_says_yes() {
    # Arch ships no /boot/config-*; /proc/config.gz is the reliable source there,
    # and /lib/modules/.../build/.config only exists once headers are installed.
    [ -r "/boot/config-$KVER" ] && { grep -q "^$1=y" "/boot/config-$KVER"; return; }
    [ -r /proc/config.gz ] && command -v zcat >/dev/null &&
        { zcat /proc/config.gz | matches "^$1=y"; return; }
    [ -r "/lib/modules/$KVER/build/.config" ] &&
        { grep -q "^$1=y" "/lib/modules/$KVER/build/.config"; return; }
    return 2   # no config available to read
}

# Capture the status in the same statement: a bare call returning non-zero would
# be killed by 'set -e' before the case could interpret it.
kconfig_says_yes CONFIG_SYNC_FILE && KRC=0 || KRC=$?
case $KRC in
    0) ok "CONFIG_SYNC_FILE" ;;
    1) case "${ID:-}" in
           debian)
               # Installing the generic kernel is not enough: both metapackages
               # then coexist and grub sorts cloud first, so nothing changes.
               die "kernel $KVER was built without CONFIG_SYNC_FILE; dxgkrnl cannot link against it" \
                   "sudo apt install linux-image-amd64 && sudo apt purge linux-image-cloud-amd64 $(dpkg-query -W -f='${Package}' "linux-image-$KVER" 2>/dev/null || echo "linux-image-$KVER") && sudo reboot
       (installing the full kernel alone will not change what boots - grub keeps
        choosing the cloud flavour until it is removed)" ;;
           *)
               die "kernel $KVER was built without CONFIG_SYNC_FILE; dxgkrnl cannot link against it" \
                   "boot a kernel flavour built with CONFIG_SYNC_FILE; trimmed cloud kernels usually omit it" ;;
       esac ;;
    *) warn "cannot read the kernel config; skipping the CONFIG_SYNC_FILE check" ;;
esac

if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | matches -i enabled; then
    die "Secure Boot is enabled; the dxgkrnl module is unsigned" \
        "disable Secure Boot on the VM, or sign the module yourself"
fi
if [ -f /sys/kernel/security/lockdown ] && ! grep -q '\[none\]' /sys/kernel/security/lockdown; then
    die "kernel lockdown is active; unsigned modules cannot load"
fi
ok "Secure Boot off, no lockdown"

# ------------------------------------------------------- build prerequisites

# Ordinary packages: additive and matched to the running kernel. Anything that
# changes which kernel boots is deliberately not in this list.
MISSING=""
want() { MISSING="$MISSING $1"; }
have() { command -v "$1" >/dev/null 2>&1; }

if   have apt-get; then PKGMGR=apt
elif have pacman;  then PKGMGR=pacman
elif have dnf;     then PKGMGR=dnf
else                    PKGMGR=""
fi

case "$PKGMGR" in
    apt)
        have dkms  || want dkms
        { have gcc && have make; } || want build-essential
        have git   || want git
        have patch || want patch
        [ -d "/lib/modules/$KVER/build" ] || want "linux-headers-$KVER"
        # pci-hyperv is split across packages by kernel flavour: modules-extra on
        # Ubuntu GA, modules on HWE. Asking for it by name is the reliable route.
        has_pci_hyperv || want "linux-modules-extra-$KVER"
        ;;
    pacman)
        have dkms || want dkms
        { have gcc && have make && have patch; } || want base-devel
        have git  || want git
        [ -d "/lib/modules/$KVER/build" ] || want linux-headers
        ;;
    dnf)
        have dkms || want dkms
        { have gcc && have make; } || want gcc make
        have git   || want git
        have patch || want patch
        [ -d "/lib/modules/$KVER/build" ] || want "kernel-devel-$KVER"
        ;;
esac

if [ -n "$MISSING" ]; then
    if [ $INSTALL_DEPS -eq 0 ]; then
        die "missing build prerequisites:$MISSING" "install them, or drop --no-install-deps"
    fi
    [ -n "$PKGMGR" ] || die "missing build prerequisites:$MISSING" \
        "no apt, pacman or dnf found - install them by hand and re-run"

    echo "  installing:$MISSING"
    case "$PKGMGR" in
        apt)
            DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $MISSING >/dev/null 2>&1
            ;;
        # -S, never -Sy: syncing the database without upgrading is what leaves
        # headers newer than the running kernel.
        pacman) pacman -S --noconfirm --needed $MISSING >/dev/null 2>&1 ;;
        dnf)    dnf install -y $MISSING >/dev/null 2>&1 ;;
    esac && INSTALL_RC=0 || INSTALL_RC=$?
    if [ "$INSTALL_RC" -ne 0 ]; then
        if [ "$PKGMGR" = pacman ]; then
            die "could not install:$MISSING" \
                "run 'sudo pacman -Syu' first, and reboot if it updates the kernel. This script will not run 'pacman -Sy' itself: syncing the database without upgrading is what leaves headers newer than the running kernel."
        fi
        die "could not install:$MISSING" "install them by hand and re-run"
    fi
    ok "installed$MISSING"
fi

# ------------------------------------------------- prerequisites, re-checked

for t in dkms make gcc git patch; do
    have "$t" || die "$t is still missing after installation" \
        "install it by hand and re-run"
done

if [ ! -d "/lib/modules/$KVER/build" ]; then
    # Either the headers package is absent, or it is installed for a different
    # kernel than the one running - which only a reboot fixes.
    OTHER=$(ls /lib/modules 2>/dev/null | grep -v "^$KVER\$" | tr '\n' ' ')
    [ -n "$OTHER" ] && die \
        "headers for the running kernel $KVER are missing (headers exist for: $OTHER)" \
        "the installed headers are for a different kernel - reboot into it, or install headers matching $KVER"
    die "kernel headers for $KVER are missing" \
        "install the headers package matching $KVER exactly - note the flavour, not just the version"
fi

has_pci_hyperv || die "pci-hyperv is not available for kernel $KVER" \
    "this kernel flavour does not ship the vPCI driver the GPU partition arrives on"

ok "dkms, compiler, headers, git, pci-hyperv"

# A distro NVIDIA driver owns libcuda.so.1 and would shadow or be shadowed by
# this payload depending on loader order. Name the owning package and stop.
FOREIGN=$(ldconfig -p 2>/dev/null | awk '/libcuda\.so\.1 /{print $NF}' | grep -v "^$PREFIX\|^$WSL_DIR" | head -1 || true)
if [ -n "$FOREIGN" ]; then
    OWNER=$(dpkg -S "$FOREIGN" 2>/dev/null | cut -d: -f1 || echo "unknown package")
    die "a foreign libcuda.so.1 is on the loader path: $FOREIGN ($OWNER)" \
        "remove the distro NVIDIA driver first"
fi
ok "no foreign libcuda"

# The host runs this first, before spending several minutes building and
# copying ~330 MB that a failed precondition would throw away.
if [ $PREFLIGHT_ONLY -eq 1 ]; then
    echo ""
    echo "Preflight passed. This guest can take the payload."
    exit 0
fi

# --------------------------------------------------------------- payload

WORK=""
cleanup() { [ -n "$WORK" ] && rm -rf "$WORK"; }
trap cleanup EXIT

if [ -f "$PAYLOAD" ]; then
    WORK=$(mktemp -d)
    echo "Extracting $(basename "$PAYLOAD")"
    tar -xf "$PAYLOAD" -C "$WORK"
    SRC="$WORK"
else
    SRC="$PAYLOAD"
fi
[ -f "$SRC/manifest.json" ] || die "no manifest.json in $SRC" "rebuild with Build-GpupPayload.ps1"

read -r FOLDER NFILES < <(python3 - "$SRC/manifest.json" <<'PY'
import json,sys
m=json.load(open(sys.argv[1],encoding="utf-8-sig"))
print(m["infFolder"], len(m["files"]))
PY
)
echo "Payload  : $FOLDER ($NFILES files)"

echo "Verifying"
python3 - "$SRC" <<'PY' || die "payload verification failed" "the transfer was incomplete; rebuild and re-copy"
import json,sys,hashlib,os
root=sys.argv[1]
m=json.load(open(os.path.join(root,"manifest.json"),encoding="utf-8-sig"))
bad=0
for f in m["files"]:
    p=os.path.join(root,f["path"])
    if not os.path.exists(p):
        print("  missing: %s"%f["path"]); bad+=1; continue
    if os.path.getsize(p)!=f["bytes"]:
        print("  size:    %s"%f["path"]); bad+=1; continue
    if f.get("sha256"):
        h=hashlib.sha256()
        with open(p,"rb") as fh:
            for b in iter(lambda: fh.read(1<<20), b""): h.update(b)
        if h.hexdigest()!=f["sha256"]:
            print("  sha256:  %s"%f["path"]); bad+=1
print("  ok    %d files"%(len(m["files"])-bad) if not bad else "  %d BAD"%bad)
sys.exit(1 if bad else 0)
PY

# --------------------------------------------------------------- install

echo "Installing"

install -d -m 0755 "$PREFIX/drivers" "$PREFIX/lib"
NEW="$PREFIX/drivers/$FOLDER"
rm -rf "$NEW.incoming"
cp -a "$SRC/drivers/$FOLDER" "$NEW.incoming"
[ -f "$SRC/license.txt" ] && install -D -m 0644 "$SRC/license.txt" /usr/share/doc/gpup/license.txt

# Normalize Windows archive modes before exposing the new files to the loader.
python3 - "$SRC/manifest.json" "$NEW.incoming" <<'PY'
import json,sys,os
m=json.load(open(sys.argv[1],encoding="utf-8-sig")); d=sys.argv[2]; n=0
os.chmod(d, 0o755)
for f in m["files"]:
    name = os.path.basename(f["path"])
    # Older manifests misclassified the PIE build of nvidia-smi.
    executable = f.get("exec", False) or name == "nvidia-smi"
    os.chmod(os.path.join(d, name), 0o755 if executable else 0o644)
    n += executable
print("  ok    %d executables marked +x"%n)
PY
if [ ! -x "$NEW.incoming/nvidia-smi" ] || [ ! -s "$NEW.incoming/nvcubins.bin" ]; then
    die "missing executable nvidia-smi or empty/missing nvcubins.bin" "rebuild the driver payload"
fi
rm -rf "$NEW"
mv "$NEW.incoming" "$NEW"
ln -sfn "$FOLDER" "$PREFIX/drivers/current.new"
mv -T "$PREFIX/drivers/current.new" "$PREFIX/drivers/current"
ok "drivers/current -> $FOLDER"

rm -rf "$PREFIX/lib"; install -d -m 0755 "$PREFIX/lib"
python3 - "$SRC/manifest.json" "$PREFIX" <<'PY'
import json,sys,os
m=json.load(open(sys.argv[1],encoding="utf-8-sig")); prefix=sys.argv[2]
for l in m["links"]:
    dst=os.path.join(prefix,l["from"])
    os.makedirs(os.path.dirname(dst),exist_ok=True)
    if os.path.islink(dst) or os.path.exists(dst): os.remove(dst)
    os.symlink(l["to"],dst)
print("  ok    %d symlinks"%len(m["links"]))
PY

# WSL builds the driver path host-side and hands the guest an absolute
# /usr/lib/wsl/drivers/<folder>/... string, so these two names must exist.
for pair in "drivers:$PREFIX/drivers" "lib:$PREFIX/lib"; do
    name=${pair%%:*}; target=${pair#*:}; path="$WSL_DIR/$name"
    if [ -L "$path" ]; then
        ln -sfn "$target" "$path"
    elif [ -d "$path" ]; then
        backup="$path.pre-gpup.$(date +%s)"
        mv "$path" "$backup"
        ln -s "$target" "$path"
        warn "moved existing $path to $backup"
    else
        install -d -m 0755 "$WSL_DIR"
        ln -s "$target" "$path"
    fi
done
ok "$WSL_DIR/{lib,drivers}"

echo "$PREFIX/lib" > /etc/ld.so.conf.d/zz-gpup.conf
ldconfig
ok "ld.so.conf.d + ldconfig"

# Mesa >= 24.3 (commit f87072f5) short-circuits an empty GALLIUM_DRIVER to
# llvmpipe, so the d3d12 driver is never tried. profile.d alone is not enough:
# it is PAM-only and reaches neither services nor containers.
if ! grep -qs '^GALLIUM_DRIVER=' /etc/environment; then
    echo 'GALLIUM_DRIVER=d3d12' >> /etc/environment
fi
for scope in system user; do
    install -d -m 0755 "/etc/systemd/$scope.conf.d"
    printf '[Manager]\nDefaultEnvironment=GALLIUM_DRIVER=d3d12\n' \
        > "/etc/systemd/$scope.conf.d/gpup.conf"
done
ok "GALLIUM_DRIVER (environment + systemd system/user)"

if ! dkms status 2>/dev/null | matches "dxgkrnl.*$KVER.*installed"; then
    # A failed build leaves the module registered but unbuilt; staralt's install.sh
    # then sees the registration and exits 0 without building. Clear it first.
    for m in $(dkms status 2>/dev/null | grep '^dxgkrnl/' | cut -d: -f1 | cut -d, -f1 | sort -u); do
        echo "  clearing stale DKMS registration: $m"
        dkms remove "$m" --all >/dev/null 2>&1 || true
        rm -rf "/usr/src/$(echo "$m" | tr '/' '-')"
    done

    # staralt's install.sh expects headers at the Debian path. Arch keeps them
    # under /usr/lib/modules/<ver>/build, so give it the name it looks for.
    [ -e "/usr/src/linux-headers-$KVER" ] || \
        ln -sfn "/lib/modules/$KVER/build" "/usr/src/linux-headers-$KVER"

    echo "Building dxgkrnl for $KVER"
    SRCDIR=$(mktemp -d)
    git clone -q "$DXGKRNL_REPO" "$SRCDIR/dxgkrnl-dkms"
    git -C "$SRCDIR/dxgkrnl-dkms" checkout -q "$DXGKRNL_COMMIT"

    # No -k: install.sh treats any dash-word containing an 'h' anywhere in its
    # arguments as --help, so a kernel named 7.1.9-arch1-2 makes it print usage
    # and exit 0. With no arguments it defaults to uname -r, which is what we want.
    # -n: its dependency step refuses any non-Debian, non-Fedora distro.
    ( cd "$SRCDIR/dxgkrnl-dkms" && ./install.sh -n ) || true
    rm -rf "$SRCDIR"

    # install.sh exits 0 whether or not it built anything.
    if ! dkms status 2>/dev/null | matches "dxgkrnl.*$KVER.*installed"; then
        LOG=$(ls -t /var/lib/dkms/dxgkrnl/*/build/make.log 2>/dev/null | head -1)
        [ -n "$LOG" ] && grep -m3 -E '^ERROR|error:' "$LOG" 2>/dev/null | sed 's/^/    /'
        die "dxgkrnl did not build for $KVER" \
            "${LOG:-no build log was produced} - the kernel may be too new or too old for the pinned dxgkrnl branch"
    fi
fi
depmod -a

# Ubuntu autoloads dxgkrnl from its vmbus modalias at boot, so this looks
# redundant there. Debian does not, and without it /dev/dxg never appears.
echo dxgkrnl > /etc/modules-load.d/dxgkrnl.conf
ok "dxgkrnl"

# /tmp does not survive a reboot, and the verifier is needed after one.
SELF_DIR=$(cd "$(dirname "$0")" && pwd)
if [ -f "$SELF_DIR/verify-gpup.sh" ]; then
    install -m 0755 "$SELF_DIR/verify-gpup.sh" /usr/local/bin/gpup-verify
    ok "gpup-verify"
fi

echo ""
# dxgkrnl has to be loaded when VMBus enumerates, so a first install needs a
# reboot. An update to the payload alone does not: the module and its channel
# are already up, and the driver tree is swapped by rename.
if python3 -c "
import os,sys
try: os.close(os.open('/dev/dxg', os.O_RDWR)); sys.exit(0)
except Exception: sys.exit(1)" 2>/dev/null; then
    echo "Installed. No reboot needed - GPU access is already live."
    echo "Long-running processes keep the libraries they mapped; restart them to pick this up."
else
    echo "Installed. REBOOT REQUIRED - dxgkrnl must be present when VMBus enumerates."
fi
echo "Check with: sudo gpup-verify"
