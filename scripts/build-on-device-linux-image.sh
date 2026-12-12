#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 OPad Contributors
#
# Reproducible, rootless (zero-sudo) builder for OPad On-Device Linux + Real OpenAI Codex:
#   1. Cross-compiles upstream openai/codex (Apache-2.0 Rust) -> riscv64gc-unknown-linux-musl
#      with opt-level="z", panic="abort", codegen-units=1, lto="thin", strip="symbols"
#   2. Builds a lean Linux 6.12 LTS riscv64 kernel for unmodified TinyEMU (bbl64.bin + virtio-mmio)
#   3. Assembles an Arch Linux RISC-V (riscv64) persistent ext4 rootfs from the official
#      archriscv rootfs tarball (pacman: bash, ca-certificates, git, curl, python, jq, vim,
#      openssh, tmux, nodejs, static C riscv64 opad-ctl, opad-seed-rng, codex)
#   4. Compresses deliverables with zstd -19 and writes manifest.json with SHA-256 checksums.
#
# Staging rule: defaults WORKDIR to ~/scratch/opad-linux-image (on disk — never /tmp tmpfs!).
#
# Usage:
#   ./build-on-device-linux-image.sh [--out DIR] [--workdir DIR] [--opad-ctl PATH] [--keep-workdir]

set -euo pipefail

OUT_DIR="${OUT_DIR:-$(pwd)/out-on-device-linux}"
WORKDIR="${WORKDIR:-$HOME/scratch/opad-linux-image}"
OPAD_CTL_PATH="${OPAD_CTL_PATH:-}"
OPAD_PTY_MUX_PATH="${OPAD_PTY_MUX_PATH:-}"
KEEP_WORKDIR=0

BUNDLE_VERSION="${BUNDLE_VERSION:-${VERSION:-0.3.0}}"
# Arch Linux RISC-V: official rootfs tarballs and binary repos (https://archriscv.felixc.at).
ARCHRISCV_IMAGES_URL="${ARCHRISCV_IMAGES_URL:-https://archriscv.felixc.at/images}"
ARCHRISCV_REPO_URL="${ARCHRISCV_REPO_URL:-https://riscv.mirror.pkgbuild.com/repo}"
# Empty = auto-discover the newest archriscv-YYYY-MM-DD.tar.zst from the images index.
ARCH_ROOTFS_TARBALL="${ARCH_ROOTFS_TARBALL:-}"
ARCH_BASE_PACKAGES="${ARCH_BASE_PACKAGES:-base bash ca-certificates coreutils curl git inetutils jq nodejs npm openssh python tmux vim}"
LINUX_VERSION="${LINUX_VERSION:-6.12.121}"
ZIG_VERSION="${ZIG_VERSION:-0.17.1}"
CODEX_REPO="${CODEX_REPO:-https://github.com/openai/codex.git}"
CODEX_REF="${CODEX_REF:-rust-v0.177.1}"
_CODEX_TAG_VER="${CODEX_REF#rust-v}"
if [[ "$_CODEX_TAG_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]]; then
  CODEX_VERSION="${CODEX_VERSION:-$_CODEX_TAG_VER}"
else
  CODEX_VERSION="${CODEX_VERSION:-0.177.1}"
fi
# Arch Linux RISC-V base plus codex needs more room than the old Alpine minirootfs.
ROOTFS_SIZE="${ROOTFS_SIZE:-2G}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --workdir) WORKDIR="$2"; shift 2 ;;
    --opad-ctl) OPAD_CTL_PATH="$2"; shift 2 ;;
    --opad-pty-mux) OPAD_PTY_MUX_PATH="$2"; shift 2 ;;
    --keep-workdir) KEEP_WORKDIR=1; shift ;;
    -h|--help)
      sed -n '2,20p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPAD_CTL_TINY_SRC=""
for candidate in \
  "$SCRIPT_DIR/../tools/opad-ctl-tiny/opad-ctl.c" \
  "$SCRIPT_DIR/../../tools/opad-ctl-tiny/opad-ctl.c"; do
  if [[ -f "$candidate" ]]; then
    OPAD_CTL_TINY_SRC="$candidate"
    break
  fi
done
OPAD_PTY_MUX_SRC=""
for candidate in \
  "$SCRIPT_DIR/../tools/opad-pty-mux/opad-pty-mux.c" \
  "$SCRIPT_DIR/../../tools/opad-pty-mux/opad-pty-mux.c"; do
  if [[ -f "$candidate" ]]; then
    OPAD_PTY_MUX_SRC="$candidate"
    break
  fi
done
if [[ -z "$OPAD_CTL_PATH" ]]; then
  for candidate in \
    "$SCRIPT_DIR/../tools/opad-ctl" \
    "$SCRIPT_DIR/../../tools/opad-ctl" \
    "$(command -v opad-ctl 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -f "$candidate" ]]; then
      OPAD_CTL_PATH="$candidate"
      break
    fi
  done
fi

for req in git curl tar xz zstd mke2fs clang ld.lld llvm-objcopy llvm-ar bison flex perl python3 rustc cargo rustup; do
  if ! command -v "$req" >/dev/null 2>&1; then
    echo "ERROR: required host tool missing: $req" >&2
    exit 1
  fi
done

HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  aarch64|arm64) ZIG_ARCH="aarch64" ;;
  x86_64|amd64)  ZIG_ARCH="x86_64" ;;
  *) echo "Unsupported host arch: $HOST_ARCH" >&2; exit 1 ;;
esac

cleanup() {
  if [[ "$KEEP_WORKDIR" == "0" && -d "$WORKDIR" ]]; then
    rm -rf "$WORKDIR"
  fi
}
trap cleanup EXIT

mkdir -p "$WORKDIR"/{tmp,bin,zig,rootfs,kbuild,kernel_test,out} "$OUT_DIR"
export TMPDIR="$WORKDIR/tmp"
export CARGO_TARGET_DIR="$WORKDIR/target"
export ZIG_GLOBAL_CACHE_DIR="$WORKDIR/zig-cache"

echo "==> [1/6] Setting up Rust riscv64 musl target + standalone zig $ZIG_VERSION ($ZIG_ARCH-linux)"
rustup target add riscv64gc-unknown-linux-musl >/dev/null
if [[ ! -x "$WORKDIR/zig/zig" ]]; then
  curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz" \
    | tar -xJ --strip-components=1 -C "$WORKDIR/zig"
fi

cat << EOF > "$WORKDIR/bin/riscv64-musl-cc"
#!/usr/bin/env python3
import os, sys
out = ["$WORKDIR/zig/zig", "cc", "-target", "riscv64-linux-musl"]
it = iter(sys.argv[1:])
for a in it:
    if a.startswith("--target="): continue
    if a == "-target": next(it, None); continue
    out.append(a)
os.execv(out[0], out)
EOF
cat << EOF > "$WORKDIR/bin/riscv64-musl-cxx"
#!/usr/bin/env python3
import os, sys
out = ["$WORKDIR/zig/zig", "c++", "-target", "riscv64-linux-musl"]
it = iter(sys.argv[1:])
for a in it:
    if a.startswith("--target="): continue
    if a == "-target": next(it, None); continue
    out.append(a)
os.execv(out[0], out)
EOF
cat << EOF > "$WORKDIR/bin/riscv64-musl-ar"
#!/bin/sh
exec "$WORKDIR/zig/zig" ar "\$@"
EOF
cat << EOF > "$WORKDIR/bin/riscv64-musl-ranlib"
#!/bin/sh
exec "$WORKDIR/zig/zig" ranlib "\$@"
EOF
chmod +x "$WORKDIR/bin/riscv64-musl-"*

# Minimal Python bc shim for Linux kernel/time/timeconst.bc when GNU bc is absent
if ! command -v bc >/dev/null 2>&1; then
  cat << 'EOF' > "$WORKDIR/bin/bc"
#!/usr/bin/env python3
import math, sys
args = [a for a in sys.argv[1:] if not a.startswith("-")]
if any("timeconst.bc" in a for a in args):
    hz = int(sys.stdin.read().strip())
    fmul = lambda b, n, d: ((1 << b) * n + d - 1) // d
    def fadj(b, n, d):
        d //= math.gcd(n, d)
        return ((1 << b) * (d - 1)) // d
    def fmuls(b, n, d):
        s = 0
        while fmul(s, n, d) < (1 << (b - 1)):
            s += 1
        return s
    print(f"/* Automatically generated by kernel/time/timeconst.bc */\n#ifndef KERNEL_TIMECONST_H\n#define KERNEL_TIMECONST_H\n#include <linux/param.h>\n#include <linux/types.h>\n#if HZ != {hz}\n#error \"wrong HZ\"\n#endif")
    for label, n, d in [("HZ_TO_MSEC", 1000, hz), ("MSEC_TO_HZ", hz, 1000), ("HZ_TO_USEC", 1000000, hz), ("USEC_TO_HZ", hz, 1000000)]:
        s = fmuls(32, n, d)
        print(f"#define {label}_MUL32\tU64_C(0x{fmul(s, n, d):X})\n#define {label}_ADJ32\tU64_C(0x{fadj(s, n, d):X})\n#define {label}_SHR32\t{s}")
    for label, scale in [("MSEC", 1000), ("USEC", 1000000), ("NSEC", 1000000000)]:
        cd = math.gcd(hz, scale)
        print(f"#define HZ_TO_{label}_NUM\t\t{scale // cd}\n#define HZ_TO_{label}_DEN\t\t{hz // cd}\n#define {label}_TO_HZ_NUM\t\t{hz // cd}\n#define {label}_TO_HZ_DEN\t\t{scale // cd}")
    print("#endif")
else:
    for line in sys.stdin.read().splitlines():
        if line.strip():
            print(eval(line.strip(), {"__builtins__": {}}))
EOF
  chmod +x "$WORKDIR/bin/bc"
fi

echo "==> [2/6] Building shrunk openai/codex (riscv64gc-unknown-linux-musl)"
if [[ ! -d "$WORKDIR/codex/.git" ]]; then
  git clone --depth 1 --branch "$CODEX_REF" "$CODEX_REPO" "$WORKDIR/codex" 2>/dev/null \
    || git clone --depth 1 "$CODEX_REPO" "$WORKDIR/codex"
fi
CODEX_SHA="$(git -C "$WORKDIR/codex" rev-parse --short HEAD)"

python3 - "$WORKDIR/codex/codex-rs" "$CODEX_VERSION" << 'PYEOF'
import os, re, sys
root, codex_ver = sys.argv[1], sys.argv[2]
p = os.path.join(root, "Cargo.toml")
s = open(p).read()
# Stamp real release semver into [workspace.package] so `codex --version` and User-Agent never ship 0.0.0!
s = re.sub(
    r'(\[workspace\.package\][^\[]*?^version\s*=\s*)"0\.0\.0"',
    rf'\1"{codex_ver}"',
    s,
    count=1,
    flags=re.MULTILINE | re.DOTALL,
)
for line in [
    '    "code-mode-host",\n',
    '    "code-mode-runtime",\n',
    '    "v8-poc",\n',
    'codex-code-mode-runtime = { path = "code-mode-runtime" }\n',
]:
    s = s.replace(line, "# " + line)
lines = []
for ln in s.splitlines(True):
    if ln.startswith("v8 = ") and not ln.startswith("# "):
        lines.append("# " + ln)
    else:
        lines.append(ln)
open(p, "w").writelines(lines)

p2 = os.path.join(root, "core", "Cargo.toml")
s2 = open(p2).read()
needle = '[target.aarch64-unknown-linux-musl.dependencies]\nopenssl-sys = { workspace = true, features = ["vendored"] }\n'
add = needle + '\n[target.riscv64gc-unknown-linux-musl.dependencies]\nopenssl-sys = { workspace = true, features = ["vendored"] }\n'
if "riscv64gc-unknown-linux-musl" not in s2:
    assert needle in s2, "Expected aarch64 musl openssl-sys block in core/Cargo.toml"
    open(p2, "w").write(s2.replace(needle, add, 1))
PYEOF

ACTIVE_TOOLCHAIN="$(rustup show active-toolchain | awk '{print $1}')"
(
  cd "$WORKDIR/codex/codex-rs"
  export RUSTUP_TOOLCHAIN="$ACTIVE_TOOLCHAIN"
  export CC_riscv64gc_unknown_linux_musl="$WORKDIR/bin/riscv64-musl-cc"
  export CXX_riscv64gc_unknown_linux_musl="$WORKDIR/bin/riscv64-musl-cxx"
  export AR_riscv64gc_unknown_linux_musl="$WORKDIR/bin/riscv64-musl-ar"
  export RANLIB_riscv64gc_unknown_linux_musl="$WORKDIR/bin/riscv64-musl-ranlib"
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_LINKER="$WORKDIR/bin/riscv64-musl-cc"
  export CARGO_TARGET_RISCV64GC_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C target-feature=+crt-static -C link-self-contained=no"
  export CARGO_PROFILE_RELEASE_OPT_LEVEL=z
  export CARGO_PROFILE_RELEASE_PANIC=abort
  export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
  export CARGO_PROFILE_RELEASE_LTO=thin
  export CARGO_PROFILE_RELEASE_STRIP=symbols
  export CARGO_PROFILE_RELEASE_DEBUG=0
  cargo build --release -p codex-cli --bin codex --target riscv64gc-unknown-linux-musl
)
CODEX_BIN="$WORKDIR/target/riscv64gc-unknown-linux-musl/release/codex"
zstd -19 -T0 -f "$CODEX_BIN" -o "$WORKDIR/tmp/codex-shrunk.zst"

echo "==> [3/6] Fetching TinyEMU bbl64.bin + building Linux $LINUX_VERSION riscv64 Image"
# Reuse a previously built bootloader + kernel (same LINUX_VERSION) to skip the kernel build,
# e.g. on hosts whose LLVM cannot emit 2-byte RISC-V nops.
if [[ -n "${OPAD_PREBUILT_KERNEL_DIR:-}" ]]; then
  PRE_BUILD="${OPAD_PREBUILT_KERNEL_DIR%/}"
  if [[ ! -f "$PRE_BUILD/bbl64.bin" || ! -f "$PRE_BUILD/kernel-riscv64-${LINUX_VERSION}.bin" ]]; then
    echo "ERROR: OPAD_PREBUILT_KERNEL_DIR=$PRE_BUILD must contain bbl64.bin and kernel-riscv64-${LINUX_VERSION}.bin" >&2
    exit 1
  fi
  echo "    Reusing prebuilt bbl64.bin + kernel-riscv64-${LINUX_VERSION}.bin from $PRE_BUILD"
  mkdir -p "$WORKDIR/kernel_test" "$WORKDIR/kbuild/arch/riscv/boot"
  cp "$PRE_BUILD/bbl64.bin" "$WORKDIR/kernel_test/bbl64.bin"
  cp "$PRE_BUILD/kernel-riscv64-${LINUX_VERSION}.bin" "$WORKDIR/kbuild/arch/riscv/boot/Image"
else
curl -fsSL "https://bellard.org/tinyemu/diskimage-linux-riscv-2018-09-23.tar.gz" \
  | tar -xz --strip-components=1 -C "$WORKDIR/kernel_test" diskimage-linux-riscv-2018-09-23/bbl64.bin

mkdir -p "$WORKDIR/linux"
curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-${LINUX_VERSION}.tar.xz" \
  | tar -xJ --strip-components=1 -C "$WORKDIR/linux"

# Apply the 3 surgical TinyEMU compatibility fixes to Linux 6.12 LTS:
# 1) Avoid U-mode rdtime (CSR 0xc01) trap under TinyEMU + bbl64.bin
sed -i 's/VDSO_CLOCKMODE_ARCHTIMER/VDSO_CLOCKMODE_NONE/' "$WORKDIR/linux/drivers/clocksource/timer-riscv.c"
# 2) Support TinyEMU MAX_QUEUE_NUM=16 in virtio_net TX wake/stop threshold
python3 - "$WORKDIR/linux/drivers/net/virtio_net.c" << 'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
rep = "min_t(unsigned int, 2 + MAX_SKB_FRAGS, virtqueue_get_vring_size(sq->vq) / 2)"
s = s.replace("2+MAX_SKB_FRAGS", rep).replace("2 + MAX_SKB_FRAGS", rep)
open(p, "w").write(s)
PYEOF
# 3) Reserve [DRAM_START, vmlinux_start) so page cache never overwrites bbl64.bin at 0x80000000
python3 - "$WORKDIR/linux/arch/riscv/mm/init.c" << 'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
needle = "\tmemblock_reserve(vmlinux_start, vmlinux_end - vmlinux_start);\n"
rep = needle + "\tif (vmlinux_start > memblock_start_of_DRAM())\n\t\tmemblock_reserve(memblock_start_of_DRAM(), vmlinux_start - memblock_start_of_DRAM());\n"
assert needle in s
open(p, "w").write(s.replace(needle, rep, 1))
PYEOF

cat << 'EOF' > "$WORKDIR/kbuild/opad.fragment"
CONFIG_ARCH_RV64I=y
CONFIG_64BIT=y
CONFIG_MMU=y
CONFIG_SMP=n
CONFIG_NONPORTABLE=y
CONFIG_RISCV_ISA_C=y
CONFIG_RISCV_ISA_FALLBACK=y
CONFIG_FPU=y
CONFIG_RISCV_ISA_V=n
CONFIG_RISCV_ISA_ZBA=n
CONFIG_RISCV_ISA_ZBB=n
CONFIG_RISCV_ISA_ZICBOM=n
CONFIG_RISCV_ISA_ZICBOZ=n
CONFIG_RISCV_ISA_SVNAPOT=n
CONFIG_RISCV_ISA_SVPBMT=n
CONFIG_RISCV_SBI=y
CONFIG_RISCV_SBI_V01=y
CONFIG_HVC_RISCV_SBI=n
CONFIG_SERIAL_EARLYCON=n
CONFIG_RISCV_INTC=y
CONFIG_RISCV_TIMER=y
CONFIG_SIFIVE_PLIC=y
CONFIG_CLINT_TIMER=y
CONFIG_MODULES=n
CONFIG_PRINTK=y
CONFIG_TTY=y
CONFIG_UNIX98_PTYS=y
CONFIG_DEVPTS_FS=y
CONFIG_VT=n
CONFIG_DEVTMPFS=y
CONFIG_DEVTMPFS_MOUNT=y
CONFIG_PROC_FS=y
CONFIG_PROC_SYSCTL=y
CONFIG_SYSCTL=y
CONFIG_SYSFS=y
CONFIG_TMPFS=y
CONFIG_TMPFS_POSIX_ACL=y
CONFIG_BLOCK=y
CONFIG_BLK_DEV=y
CONFIG_EXT4_FS=y
CONFIG_EXT4_USE_FOR_EXT2=y
CONFIG_EXT4_FS_POSIX_ACL=y
CONFIG_EXT4_FS_SECURITY=y
CONFIG_OVERLAY_FS=y
CONFIG_BINFMT_ELF=y
CONFIG_BINFMT_SCRIPT=y
CONFIG_FUTEX=y
CONFIG_EPOLL=y
CONFIG_SIGNALFD=y
CONFIG_TIMERFD=y
CONFIG_EVENTFD=y
CONFIG_INOTIFY_USER=y
CONFIG_MEMFD_CREATE=y
CONFIG_SHMEM=y
CONFIG_MULTIUSER=y
CONFIG_SYSVIPC=y
CONFIG_POSIX_MQUEUE=y
CONFIG_ANON_INODES=y
CONFIG_FILE_LOCKING=y
CONFIG_ADVISE_SYSCALLS=y
CONFIG_AIO=y
CONFIG_IO_URING=y
CONFIG_NET=y
CONFIG_UNIX=y
CONFIG_PACKET=y
CONFIG_INET=y
CONFIG_IPV6=y
CONFIG_IP_PNP=y
CONFIG_IP_PNP_DHCP=y
CONFIG_NETDEVICES=y
CONFIG_NET_CORE=y
CONFIG_VIRTIO=y
CONFIG_VIRTIO_MENU=y
CONFIG_VIRTIO_MMIO=y
CONFIG_VIRTIO_MMIO_CMDLINE_DEVICES=y
CONFIG_VIRTIO_BLK=y
CONFIG_VIRTIO_CONSOLE=y
CONFIG_VIRTIO_NET=y
CONFIG_HW_RANDOM=y
CONFIG_HW_RANDOM_VIRTIO=y
CONFIG_NET_9P=y
CONFIG_NET_9P_VIRTIO=y
CONFIG_9P_FS=y
CONFIG_9P_FS_POSIX_ACL=y
CONFIG_RTC_CLASS=y
CONFIG_RTC_HCTOSYS=y
CONFIG_RTC_DRV_GOLDFISH=y
CONFIG_PCI=n
CONFIG_DRM=n
CONFIG_SOUND=n
CONFIG_USB_SUPPORT=n
CONFIG_WIRELESS=n
CONFIG_WLAN=n
CONFIG_BT=n
CONFIG_NFS_FS=n
CONFIG_DEBUG_INFO_NONE=y
CONFIG_CC_OPTIMIZE_FOR_SIZE=y
EOF

(
  cd "$WORKDIR/linux"
  export PATH="$WORKDIR/bin:$PATH"
  make O="$WORKDIR/kbuild" ARCH=riscv LLVM=1 tinyconfig >/dev/null
  scripts/kconfig/merge_config.sh -m -O "$WORKDIR/kbuild" "$WORKDIR/kbuild/.config" "$WORKDIR/kbuild/opad.fragment" >/dev/null
  make O="$WORKDIR/kbuild" ARCH=riscv LLVM=1 olddefconfig >/dev/null
  make O="$WORKDIR/kbuild" ARCH=riscv LLVM=1 -j"$(nproc)" Image
)
fi

echo "==> [4/6] Assembling Arch Linux RISC-V rootfs + codex + opad-ctl (rootless)"

# Arch Linux RISC-V publishes full rootfs tarballs at $ARCHRISCV_IMAGES_URL/archriscv-YYYY-MM-DD.tar.zst.
# The tarball already contains a working riscv64 pacman, so extra packages are installed with
# qemu-user and `pacman --sysroot` (no root, no chroot). Scriptlets are skipped for that same
# reason; `ldconfig` and the pacman keyring are initialized on first boot by /sbin/opad-init.
if [[ -z "$ARCH_ROOTFS_TARBALL" ]]; then
  ARCH_ROOTFS_TARBALL="$(curl -fsSL "$ARCHRISCV_IMAGES_URL/" \
    | grep -oE 'archriscv-[0-9]{4}-?[0-9]{2}-?[0-9]{2}\.tar\.zst' | sort -u | tail -n 1)"
fi
if [[ -z "$ARCH_ROOTFS_TARBALL" ]]; then
  echo "ERROR: no Arch Linux RISC-V rootfs tarball found; pass ARCH_ROOTFS_TARBALL=archriscv-YYYY-MM-DD.tar.zst" >&2
  exit 1
fi

ROOTFS="$WORKDIR/rootfs"
echo "    Unpacking $ARCH_ROOTFS_TARBALL"
curl -fsSL "$ARCHRISCV_IMAGES_URL/$ARCH_ROOTFS_TARBALL" | tar --zstd -x -C "$ROOTFS"

# pacman 7 downloads through a Landlock-sandboxed 'alpm' user. The TinyEMU kernel is built
# without CONFIG_SECURITY_LANDLOCK, so `pacman -Sy` fails with "switching to sandbox user
# 'alpm' failed" unless downloads stay in-process as root.
sed -i '/^[[:space:]]*DownloadUser[[:space:]]*=/d' "$ROOTFS/etc/pacman.conf"

QEMU_RISCV="$(command -v qemu-riscv64-static || command -v qemu-riscv64 || true)"
if [[ -z "$QEMU_RISCV" ]]; then
  echo "ERROR: qemu-riscv64-static is required to run the rootfs's riscv64 pacman on $HOST_ARCH" >&2
  echo "       (Debian/Ubuntu: apt install qemu-user-static; Arch: pacman -S qemu-user-static)" >&2
  exit 1
fi
# qemu-user-static loads the guest ELF interpreter from QEMU_LD_PREFIX, not --sysroot.
export QEMU_LD_PREFIX="$ROOTFS"

cat << EOF > "$WORKDIR/tmp/pacman-opad.conf"
[options]
Architecture = riscv64
SigLevel = Never
HoldPkg = pacman glibc
EOF
{
  printf '\n[core]\nServer = %s/core\n' "$ARCHRISCV_REPO_URL"
  printf '\n[extra]\nServer = %s/extra\n' "$ARCHRISCV_REPO_URL"
  printf '\n[unsupported]\nServer = %s/unsupported\n' "$ARCHRISCV_REPO_URL"
} >> "$WORKDIR/tmp/pacman-opad.conf"

# The riscv64 pacman resolves DNS with the guest's /etc/resolv.conf under qemu-user.
rm -f "$ROOTFS/etc/resolv.conf"
if [[ -s /etc/resolv.conf ]]; then
  cp /etc/resolv.conf "$ROOTFS/etc/resolv.conf"
else
  printf 'nameserver 1.1.1.1\n' > "$ROOTFS/etc/resolv.conf"
fi
# pacman resolves --config relative to --sysroot, so the config lives inside the rootfs.
cp "$WORKDIR/tmp/pacman-opad.conf" "$ROOTFS/etc/pacman-opad.conf"
# shellcheck disable=SC2086
"$QEMU_RISCV" "$ROOTFS/usr/bin/pacman" \
  --config /etc/pacman-opad.conf \
  --sysroot "$ROOTFS" --arch riscv64 --noscriptlet \
  -Sy --noconfirm --needed $ARCH_BASE_PACKAGES

for required in usr/bin/bash usr/bin/pacman usr/bin/curl usr/bin/git usr/bin/python3; do
  if [[ ! -e "$ROOTFS/$required" ]]; then
    echo "ERROR: Arch rootfs is missing $required after pacman install" >&2
    exit 1
  fi
done

mkdir -p "$ROOTFS"/{proc,sys,dev,dev/pts,tmp,run,workspace,usr/local/bin,usr/sbin,root/.codex/skills,root/.agents/skills/opad-use,root/.config/opad-ctl,etc/profile.d}
chmod 1777 "$ROOTFS/tmp"

cp "$CODEX_BIN" "$ROOTFS/usr/local/bin/codex"
chmod 0755 "$ROOTFS/usr/local/bin/codex"

if [[ -n "$OPAD_CTL_TINY_SRC" && -f "$OPAD_CTL_TINY_SRC" ]]; then
  echo "    Compiling tiny static riscv64 opad-ctl from $OPAD_CTL_TINY_SRC"
  "$WORKDIR/bin/riscv64-musl-cc" -std=c11 -static -Os -s -Wall -Wextra -Werror \
    -ffunction-sections -fdata-sections -Wl,--gc-sections \
    "$OPAD_CTL_TINY_SRC" -o "$ROOTFS/usr/local/bin/opad-ctl"
  chmod 0755 "$ROOTFS/usr/local/bin/opad-ctl"
elif [[ -n "$OPAD_CTL_PATH" && -f "$OPAD_CTL_PATH" ]]; then
  cp "$OPAD_CTL_PATH" "$ROOTFS/usr/local/bin/opad-ctl"
  chmod 0755 "$ROOTFS/usr/local/bin/opad-ctl"
fi

if [[ -n "$OPAD_PTY_MUX_PATH" && -f "$OPAD_PTY_MUX_PATH" ]]; then
  echo "    Installing prebuilt riscv64 opad-pty-mux from $OPAD_PTY_MUX_PATH"
  cp "$OPAD_PTY_MUX_PATH" "$ROOTFS/usr/local/bin/opad-pty-mux"
  chmod 0755 "$ROOTFS/usr/local/bin/opad-pty-mux"
elif [[ -n "$OPAD_PTY_MUX_SRC" && -f "$OPAD_PTY_MUX_SRC" ]]; then
  echo "    Compiling static riscv64 opad-pty-mux from $OPAD_PTY_MUX_SRC"
  "$WORKDIR/bin/riscv64-musl-cc" -std=c11 -static -Oz -flto -s -Wall -Wextra -Werror \
    -ffunction-sections -fdata-sections -Wl,--gc-sections \
    "$OPAD_PTY_MUX_SRC" -o "$ROOTFS/usr/local/bin/opad-pty-mux"
  chmod 0755 "$ROOTFS/usr/local/bin/opad-pty-mux"
fi

# Static 13 KB CRNG seeder so Linux 6.12 initializes /dev/urandom immediately from host opad_seed=<hex>
cat << 'EOF' > "$WORKDIR/tmp/opad-seed-rng.c"
#include <fcntl.h>
#include <linux/random.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>
static int hexval(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}
int main(void) {
    struct { int entropy_count; int buf_size; uint8_t buf[64]; } req;
    memset(&req, 0, sizeof(req));
    req.buf_size = 64;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    memcpy(req.buf, &ts, sizeof(ts) < 16 ? sizeof(ts) : 16);
    clock_gettime(CLOCK_MONOTONIC, &ts);
    memcpy(req.buf + 16, &ts, sizeof(ts) < 16 ? sizeof(ts) : 16);
    FILE *f = fopen("/proc/cmdline", "r");
    if (f) {
        char line[1024];
        if (fgets(line, sizeof(line), f)) {
            char *p = strstr(line, "opad_seed=");
            if (p) {
                p += 10;
                for (int i = 0; i < 64 && p[2*i] && p[2*i+1]; i++) {
                    int hi = hexval(p[2*i]), lo = hexval(p[2*i+1]);
                    if (hi < 0 || lo < 0) break;
                    req.buf[i] ^= (uint8_t)((hi << 4) | lo);
                }
            }
        }
        fclose(f);
    }
    int fd = open("/dev/urandom", O_WRONLY);
    if (fd < 0) return 1;
    req.entropy_count = 512;
    int rc = ioctl(fd, RNDADDENTROPY, &req);
    close(fd);
    return rc == 0 ? 0 : 1;
}
EOF
"$WORKDIR/bin/riscv64-musl-cc" -static -Os -s "$WORKDIR/tmp/opad-seed-rng.c" -o "$ROOTFS/usr/sbin/opad-seed-rng"

cat << 'EOF' > "$ROOTFS/root/.config/opad-ctl/config.json"
{
  "host": "http://10.0.2.2:8491"
}
EOF
cat << 'EOF' > "$ROOTFS/root/.codex/config.toml"
sandbox_mode = "danger-full-access"
EOF
printf 'opad-linux\n' > "$ROOTFS/etc/hostname"
cat << 'EOF' > "$ROOTFS/etc/hosts"
127.0.0.1 localhost opad-linux
::1       localhost opad-linux
10.0.2.2  opad-host ipad
EOF
printf 'nameserver 10.0.2.3\n' > "$ROOTFS/etc/resolv.conf"

cat << 'EOF' > "$ROOTFS/etc/profile.d/opad.sh"
export HOME=/root
export USER=root
export SHELL=/bin/bash
export TERM="${TERM:-xterm-256color}"
export COLORTERM=truecolor
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export CODEX_HOME="/root/.codex"
export SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"
export OPAD_URL="${OPAD_URL:-http://10.0.2.2:8491}"
EOF

cat << 'EOF' > "$ROOTFS/etc/profile.d/opad-codex.sh"
# OPad On-Device Linux — automatic device-auth, --no-daemon & direct-tools helper for OpenAI Codex CLI
_opad_ensure_codex_catalog() {
  local _bin="${OPAD_CODEX_BIN:-/usr/local/bin/codex}"
  local _home="${CODEX_HOME:-/root/.codex}"
  local _cache="$_home/models_cache.json"
  local _cat="$_home/models-direct.json"
  local _auth="$_home/auth.json"
  local _stamp="$_home/.models_sync_attempt"
  if [ -x "${OPAD_CODEX_HOST_BIN:-/usr/local/bin/codex-code-mode-host}" ] || [ ! -x "$_bin" ]; then
    return 1
  fi
  local _need_py=0
  if [ ! -s "$_cat" ] || [ "$_bin" -nt "$_cat" ]; then
    _need_py=1
  elif [ -s "$_cache" ] && [ "$_cache" -nt "$_cat" ]; then
    _need_py=1
  elif ! grep -q '"gpt-6.3-astra"' "$_cat" 2>/dev/null || grep -qE '"use_responses_lite"[[:space:]]*:[[:space:]]*true' "$_cat" 2>/dev/null; then
    _need_py=1
  elif [ -s "$_auth" ]; then
    if [ ! -s "$_cache" ]; then
      if [ ! -f "$_stamp" ] || [ "$_auth" -nt "$_stamp" ] || [ -n "$(find "$_stamp" -mmin +14 2>/dev/null)" ]; then
        _need_py=1
      fi
    elif [ -n "$(find "$_cache" -mmin +14 2>/dev/null)" ]; then
      if [ ! -f "$_stamp" ] || [ "$_auth" -nt "$_stamp" ] || [ -n "$(find "$_stamp" -mmin +14 2>/dev/null)" ]; then
        _need_py=1
      fi
    fi
  fi
  if [ "$_need_py" -eq 1 ]; then
    mkdir -p "$_home" 2>/dev/null || true
    python3 -c '
import copy, json, os, re, subprocess, sys, time, urllib.request

bin_path, cache_path, out_path, auth_path, stamp_path = sys.argv[1:6]
now = time.time()

def is_fresh(path, ttl):
    return os.path.isfile(path) and (now - os.path.getmtime(path)) < ttl

auth_exists = os.path.isfile(auth_path) and os.path.getsize(auth_path) > 0
cache_stale = (not os.path.isfile(cache_path)) or os.path.getsize(cache_path) == 0 or (not is_fresh(cache_path, 900))
stamp_recent = is_fresh(stamp_path, 900) and ((not auth_exists) or os.path.getmtime(stamp_path) >= os.path.getmtime(auth_path))

if auth_exists and cache_stale and not stamp_recent:
    try:
        with open(stamp_path, "w", encoding="utf-8") as sf:
            sf.write(str(int(now)))
    except Exception:
        pass
    try:
        with open(auth_path, "r", encoding="utf-8") as af:
            auth = json.load(af)
        tokens = auth.get("tokens") if isinstance(auth, dict) else None
        access_token = tokens.get("access_token") if isinstance(tokens, dict) else None
        account_id = tokens.get("account_id") if isinstance(tokens, dict) else None
        if isinstance(access_token, str) and access_token.strip():
            ver = "0.177.1"
            try:
                vout = subprocess.check_output([bin_path, "--version"], text=True, stderr=subprocess.DEVNULL, timeout=3)
                m = re.search(r"(\d+\.\d+\.\d+)", vout)
                if m:
                    ver = m.group(1)
            except Exception:
                pass
            url = os.environ.get("OPAD_CODEX_MODELS_URL") or ("https://chatgpt.com/backend-api/codex/models?client_version=" + ver)
            hdrs = {
                "Authorization": "Bearer " + access_token.strip(),
                "User-Agent": "codex_cli_rs/" + ver,
                "Accept": "application/json",
            }
            if isinstance(account_id, str) and account_id.strip():
                hdrs["ChatGPT-Account-Id"] = account_id.strip()
            req = urllib.request.Request(url, headers=hdrs, method="GET")
            with urllib.request.urlopen(req, timeout=4) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
            remote = json.loads(raw)
            if isinstance(remote, dict) and isinstance(remote.get("models"), list) and len(remote["models"]) > 0:
                ctmp = cache_path + ".opad.tmp"
                with open(ctmp, "w", encoding="utf-8") as cf:
                    json.dump(remote, cf, separators=(",", ":"))
                os.replace(ctmp, cache_path)
    except Exception:
        pass

needs_rebuild = (not os.path.isfile(out_path)) or os.path.getsize(out_path) == 0
if not needs_rebuild:
    try:
        out_mtime = os.path.getmtime(out_path)
        if os.path.getmtime(bin_path) > out_mtime:
            needs_rebuild = True
        elif os.path.isfile(cache_path) and os.path.getsize(cache_path) > 0 and os.path.getmtime(cache_path) > out_mtime:
            needs_rebuild = True
        else:
            existing = json.load(open(out_path, "r", encoding="utf-8"))
            mods = existing.get("models") if isinstance(existing, dict) else None
            if not isinstance(mods, list) or not any(isinstance(m, dict) and m.get("slug") == "gpt-6.3-astra" for m in mods) or any(isinstance(m, dict) and m.get("use_responses_lite") for m in mods):
                needs_rebuild = True
    except Exception:
        needs_rebuild = True

if not needs_rebuild:
    sys.exit(0)

data = None
if os.path.isfile(cache_path) and os.path.getsize(cache_path) > 0:
    try:
        cand = json.load(open(cache_path, "r", encoding="utf-8"))
        if isinstance(cand, dict) and isinstance(cand.get("models"), list) and len(cand["models"]) > 0:
            data = cand
    except Exception:
        data = None
if data is None:
    raw = subprocess.check_output([bin_path, "debug", "models"], text=True, stderr=subprocess.DEVNULL)
    idx = raw.find("{")
    if idx < 0:
        sys.exit(1)
    data = json.loads(raw[idx:])

models = data.get("models")
if not isinstance(models, list):
    sys.exit(1)

for m in models:
    if isinstance(m, dict):
        m.pop("tool_mode", None)
        m["use_responses_lite"] = False

has_63 = any(isinstance(m, dict) and m.get("slug") == "gpt-6.3-astra" for m in models)
if not has_63:
    base = next((m for m in models if isinstance(m, dict) and m.get("slug") == "gpt-6.2-astra"), None)
    if base is not None:
        m63 = copy.deepcopy(base)
        m63["slug"] = "gpt-6.3-astra"
        m63["display_name"] = "GPT-6.3-Astra"
        m63["description"] = "Our most capable and intuitive model."
        m63["priority"] = 0
        m63["visibility"] = "list"
        m63["minimal_client_version"] = "0.177.0"
        m63["default_reasoning_level"] = "low"
        m63.pop("tool_mode", None)
        m63["use_responses_lite"] = False
        levels = m63.get("supported_reasoning_levels")
        if not isinstance(levels, list):
            levels = []
        if not any((isinstance(lv, dict) and lv.get("effort") == "persistent") or lv == "persistent" for lv in levels):
            levels.append({"effort": "persistent", "description": "Keep working on long-running tasks"})
        m63["supported_reasoning_levels"] = levels
        models.insert(0, m63)

tmp = out_path + ".opad.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, separators=(",", ":"))
os.replace(tmp, out_path)
' "$_bin" "$_cache" "$_cat" "$_auth" "$_stamp" 2>/dev/null || return 1
  fi
  [ -s "$_cat" ]
}

codex() {
  if [ "${1:-}" = "login" ]; then
    shift
    local _needs_device_auth=1
    local _arg
    for _arg in "$@"; do
      case "$_arg" in
        --device-auth|--with-api-key|-h|--help)
          _needs_device_auth=0
          ;;
      esac
    done
    if [ "$_needs_device_auth" -eq 1 ]; then
      printf '\033[36mOPad:\033[0m using device auth — open the verification URL below in an OPad browser tile.\n' >&2
      command codex login --device-auth "$@"
      return $?
    fi
    command codex login "$@"
    return $?
  fi

  local _needs_no_daemon=1
  local _needs_direct_catalog=1
  local _subcmd=""
  local _skip_next=0
  local _arg
  for _arg in "$@"; do
    if [ "$_skip_next" -eq 1 ]; then
      case "$_arg" in
        *model_catalog_json*) _needs_direct_catalog=0 ;;
      esac
      _skip_next=0
      continue
    fi
    case "$_arg" in
      --)
        break
        ;;
      -h|--help|-V|--version)
        _needs_no_daemon=0
        _needs_direct_catalog=0
        break
        ;;
      --no-daemon|--daemon)
        _needs_no_daemon=0
        ;;
      -c|--config|-m|--model|-s|--sandbox|-a|--ask-for-approval|-p|--profile|-C|--cd|-i|--image|--enable|--disable|--add-dir)
        _skip_next=1
        ;;
      *model_catalog_json*)
        _needs_direct_catalog=0
        ;;
      -*)
        ;;
      *)
        if [ -z "$_subcmd" ]; then
          _subcmd="$_arg"
        fi
        ;;
    esac
  done

  case "$_subcmd" in
    ""|resume|fork)
      ;;
    exec|e|review)
      _needs_no_daemon=0
      ;;
    logout|mcp|mcp-server|app-server|completion|sandbox|debug|apply|a|cloud|features|help|agents|plugin|remote-control|update|doctor|queue|archive|delete|migrate-rollouts|migrate-nfs-db|unarchive|exec-server)
      _needs_no_daemon=0
      _needs_direct_catalog=0
      ;;
  esac

  local _cat="${CODEX_HOME:-/root/.codex}/models-direct.json"
  if [ "$_needs_direct_catalog" -eq 1 ] && _opad_ensure_codex_catalog; then
    if [ "$_needs_no_daemon" -eq 1 ]; then
      command codex -c "model_catalog_json=\"$_cat\"" -c "features.remote_models=false" --no-daemon "$@"
      return $?
    fi
    command codex -c "model_catalog_json=\"$_cat\"" -c "features.remote_models=false" "$@"
    return $?
  fi
  if [ "$_needs_no_daemon" -eq 1 ]; then
    command codex --no-daemon "$@"
    return $?
  fi
  command codex "$@"
}
EOF
chmod 0644 "$ROOTFS/etc/profile.d/opad-codex.sh"

cat << 'EOF' > "$ROOTFS/root/.codex/AGENTS.md"
<!-- # BEGIN OPAD GUIDE -->
# OPad On-Device Linux Environment

You are running directly on-device inside **OPad** (Arch Linux RISC-V `riscv64` in TinyEMU).

- Packages come from `pacman` (`pacman -Sy --noconfirm <pkg>`); the keyring is initialized on first boot.

## Workspace & Files
- `~/ipad` (symlink to `/workspace`) is the iPad's live Documents folder (shared via `virtio-9p`).
- Saved SSH host aliases from OPad are synced into `/root/.ssh/config` (`ssh <alias>`).

## Controlling OPad (`opad-ctl`)
`opad-ctl` is installed on `PATH` and preconfigured with `OPAD_URL=http://10.0.2.2:8491`.
Use it whenever the user asks about or wants to control their iPad workspaces, tiles, themes, or settings:

- `opad-ctl what` — compact snapshot of active workspace, focused tile, panel, and theme
- `opad-ctl state` — full workspace & tile list across all workspaces
- `opad-ctl capabilities` — all supported API routes, actions, tile kinds, and setting keys
- `opad-ctl ws <N>` — switch to workspace `N` (1–9)
- `opad-ctl settings [KEY=VAL ...]` — inspect or live-update OPad settings
- `opad-ctl open <kind> [args...]` — open a tile (e.g. `terminal`, `browser`, `files`, `notes`, `sketch`, `settings`)
- `opad-ctl action <name>` — run a shell action (e.g. `toggle-menu`, `lock`, `toggle-float`, `screensaver`)
- `opad-ctl notify "Title" "Body" --app Codex [--workspace N]` — send a clickable Omarchy notification (tapping jumps straight to Workspace `N`)
- `opad-ctl open pencil --workspace N` / `opad-ctl pencil draw --workspace N --normalized --clear --json ...` — open Sketchpads silently on Workspace `N` and draw vector Apple PencilKit strokes across them
- **Direct Loopback HTTP (`$OPAD_URL`)** — always works immediately on any installed image (even if baked `opad-ctl` predates newer flags):
  * **NEVER** call `opad-ctl workspace N` just to open, close, or draw on a background workspace — always pass `--workspace N` / `{"workspace":N}` so the user's active workspace never flickers!
  * Silent background workspace clear (1 call, closes all tiles on Workspace `N` without switching): `curl -sS -X POST "$OPAD_URL/v1/tile/close" -H 'Content-Type: application/json' -d '{"workspace":7}'` (or `opad-ctl close --workspace 7`, or `opad-ctl close <ID>` which is also silent for background tile IDs)
  * Silent background Sketchpad open: `curl -sS -X POST "$OPAD_URL/v1/open" -H 'Content-Type: application/json' -d '{"kind":"pencil","workspace":2}'`
  * Inspect background workspace tiles & frames: `curl -sS "$OPAD_URL/v1/what?tiles=1&workspace=2"`
  * Draw workspace-spanning (or per-tile `"id"`) PencilKit strokes (`normalized:true` maps `0..1` seamlessly across tiled borders): `curl -sS -X POST "$OPAD_URL/v1/pencil/draw" -H 'Content-Type: application/json' -d '{"workspace":2,"clear":true,"normalized":true,"strokes":[{"color":"#7aa2f7","width":8,"tool":"pen","points":[[0.2,0.2],[0.8,0.8]]}]}'`
  * Clickable notification jumping to Workspace `N`: `curl -sS -X POST "$OPAD_URL/v1/notify" -H 'Content-Type: application/json' -d '{"summary":"Done","body":"Ready on Workspace 2","app":"Codex","workspace":2}'`
  * Visual snapshot of background Workspace `N` (including Sketchpad drawings, zero workspace switch): `curl -sS "$OPAD_URL/v1/screen?workspace=2" -o /tmp/ws2.png` (or `opad-ctl screenshot --workspace 2 -o /tmp/ws2.png`)
  * Sketchpad art quality: preserve aspect ratio using ONE uniform scale from `/v1/what?tiles=1&workspace=N` (~1.48:1 landscape), center `(cx,cy)`, and use crisp `width: 4..10` outlines (`12..18` max bold accents; `pen`/`monoline`) instead of 40–64 pt blobs.
- **Local Web / Landing Page Preview (`/sites/`):**
  * Write HTML/CSS/JS prototypes into `~/ipad/Sites/<name>/index.html` (`/workspace/Sites/<name>/index.html` = OPad `Documents/Sites/<name>/index.html`).
  * Open live preview in a tiled OPad Browser: `opad-ctl open web --url http://127.0.0.1:8491/sites/<name>/` (or `curl -sS -X POST "$OPAD_URL/v1/open" -H 'Content-Type: application/json' -d '{"kind":"web","address":"http://127.0.0.1:8491/sites/<name>/"}'`).
  * Visually inspect with `opad-ctl screenshot` and reload instantaneously after edits with `opad-ctl web reload` (`Cache-Control: no-store`).
- **Skills:** Read `~/.agents/skills/opad-use/SKILL.md` for full OPad Use v3 recipes (`bg`, `batch`, `pipe`, `--som`, `fingerprint`); custom user skills in `~/ipad/Skills/<name>/SKILL.md` are auto-linked into `~/.agents/skills/` and `~/.codex/skills/`.
<!-- # END OPAD GUIDE -->
EOF
chmod 0644 "$ROOTFS/root/.codex/AGENTS.md"

if [ -f "$SCRIPT_DIR/../skills/opad-use/SKILL.md" ]; then
  cp "$SCRIPT_DIR/../skills/opad-use/SKILL.md" "$ROOTFS/root/.agents/skills/opad-use/SKILL.md"
else
  cat << 'EOF' > "$ROOTFS/root/.agents/skills/opad-use/SKILL.md"
---
name: opad-use
description: Drive an iPad running OPad hands-free over Control API v3 (:8491) using the standalone MIT `opad-ctl` CLI — 1-frame atomic batching, compact tabular output & persistent keep-alive `pipe`, semantic DOM refs (`--ref`/`--name`/`--clear`/`--enter`), deterministic `web wait` & `term send --wait-idle`, native CoreGraphics `--som`/`--grid` & `ETag 304` screenshots, and multi-session zero-interference hidden background workspaces (`opad-ctl bg [--session NAME]`) with `fingerprint` verification.
---

# OPad Use (`opad-ctl`)

Standalone, zero-dependency MIT CLI (`tools/opad-ctl`) for driving OPad over its opt-in Control API (`:8491`) over LAN, WireGuard/VPN, or loopback (`127.0.0.1:8491`) from an on-device Linux companion.

## Golden Rule — Zero Live Interference

- **Background work stays in `opad-ctl bg`:** Never steal the user's live workspace, keyboard focus, pasteboard, or screensaver — and never pop preview or QA windows over their active screen — unless they explicitly ask you to act on their visible workspace.
- **Always clean up:** Call `opad-ctl bg --session NAME clean` when finished so offscreen WebViews, isolated `WKWebsiteDataStore` cookies/storage, and the ambient Waybar `bg` indicator clear cleanly.
- **Prove zero interference:** Compare `opad-ctl --compact fingerprint` before and after a `bg` workflow to confirm `activeWorkspace`, `focusedTileID`, `panel`, `screensaverActive`, `pasteboardChangeCount`, and `firstResponderClass` are unchanged.

## Fast Stack — Fastest Tier First

1. **1-Call Compact Orientation (zero pixels):**
   ```bash
   opad-ctl --compact what --tiles     # workspace, focus, theme, counts, active tiles, bg sessions
   opad-ctl --compact fingerprint      # live seat state (workspace, focus, panel, saver, pasteboard)
   opad-ctl capabilities               # machine-readable routes, settings, actions, and keys
   ```
   Pass `--compact` (or set `OPAD_COMPACT=1`) for 50–70% fewer tokens; pass `--json` for full JSON.

2. **Hidden Multi-Session Background Spaces (`opad-ctl bg [--session NAME]`):**
   Up to 4 parallel isolated sessions (`[a-z0-9_-]{1,24}`, default `"default"`). Each session runs offscreen at `1280x800` with its own `WKWebsiteDataStore(forIdentifier:)` and in-memory clipboard (`/v1/bg/clip`) — zero impact on the user's visible workspaces, cookies, or `UIPasteboard`. While active, an auto-hiding Waybar `bg` pill lets the user tap to peek or clean at any time.
   ```bash
   opad-ctl bg --session qa1 open browser --url https://example.com --wait-ready 4000
   opad-ctl --compact bg --session qa1 web elements
   opad-ctl bg --session qa1 web fill --name "Search" --clear --enter --value "rust" --return-read
   opad-ctl bg --session qa1 web click --ref 4 --wait-ms 200 --return-elements
   opad-ctl bg --session qa1 web wait --selector "#results" --return-read
   opad-ctl bg --session qa1 web wait --idle --settle-ms 300
   opad-ctl bg --session qa1 screenshot -o bg-som.png --som --grid
   opad-ctl bg --session qa1 clip "staging note"
   opad-ctl bg --session qa1 clip
   opad-ctl --compact bg sessions
   opad-ctl bg --session qa1 clean
   ```

3. **T1 — Direct Typed Live Calls (only when driving the user's visible desktop):**
   ```bash
   # Live settings (atomic patch — never open Settings UI manually!)
   opad-ctl settings                                     # read all settings
   opad-ctl settings screensaverIdleSeconds=0            # turn screensaver off
   opad-ctl settings theme=kanagawa doNotDisturb=true

   # Semantic web driving + deterministic waits (no blind sleep!)
   opad-ctl --compact web elements                       # stamps data-opad-ref 1..60
   opad-ctl web click --ref 3 --wait-ms 200 --return-elements
   opad-ctl web fill --name "Query" --role textbox --clear --enter --value "opad" --return-read
   opad-ctl web wait --load --return-elements
   opad-ctl web wait --selector ".done" --timeout 5000 --return-read

   # Terminal send with inline quiet-idle diff (1 turn instead of send + sleep + read!)
   opad-ctl --compact term send "git status -sb" --wait-idle 200 --wait-timeout 4000
   opad-ctl term key ctrl-c

   # Vision fallback: Set-of-Marks (--som), pixel ruler (--grid), ETag 304 caching
   opad-ctl screenshot -o shot.png --som --grid 200
   opad-ctl --json screenshot -o shot.png --etag '"<previous-etag>"'
   ```

4. **T2 — 1-Frame Atomic Chains (`batch` / `bg batch`) & Persistent Keep-Alive (`pipe`):**
   Pure WM/settings batches execute inside ONE animation-free frame and automatically restore `(workspace, focus)` unless `--no-restore-focus` is passed.
   ```bash
   opad-ctl --compact batch '[
     {"route":"/v1/workspace","body":{"workspace":5}},
     {"route":"/v1/settings","body":{"screensaverIdleSeconds":0,"doNotDisturb":true}},
     {"route":"/v1/tile/open","body":{"kind":"gameStream","app":"steam","host":"gaming-pc"}}
   ]'

   # Stream multiple commands over ONE TCP_NODELAY HTTP/1.1 Keep-Alive socket:
   opad-ctl --compact pipe <<'EOF'
   what --tiles
   bg --session qa1 open browser --url https://example.com --wait-ready 3000
   bg --session qa1 web elements
   bg --session qa1 clean
   EOF
   ```

5. **T3 — Saved Route Book (`~/.config/opad-ctl/routes.json`):**
   ```bash
   opad-ctl route save gaming '[{"route":"/v1/workspace","body":{"workspace":5}},{"route":"/v1/tile/open","body":{"kind":"gameStream","app":"steam"}}]'
   opad-ctl go gaming
   opad-ctl route list
   ```


## Local Web / Landing Page Preview (`/sites/`)
- Write HTML/CSS/JS prototypes into `~/ipad/Sites/<name>/index.html` (OPad `Documents/Sites/<name>/index.html`).
- Open live preview in a tiled OPad Browser: `opad-ctl open web --url http://127.0.0.1:8491/sites/<name>/` (or `POST /v1/open {"kind":"web","address":"http://127.0.0.1:8491/sites/<name>/"}`).
- Visually inspect with `opad-ctl screenshot` and reload after edits with `opad-ctl web reload` (served loopback-only with `Cache-Control: no-store`).
## Endpoint Setup

```bash
opad-ctl config set --host http://<ipad-ip>:8491 --token <bearer-token>
opad-ctl config show
```
Or pass `--host` / `$OPAD_URL` and `--token` / `$OPAD_TOKEN`. Inside OPad On-Device Linux, `OPAD_URL` is preconfigured to `http://10.0.2.2:8491`; outside the VM, `opad-ctl` defaults to `http://127.0.0.1:8491`.

## Safety Boundaries (Enforced Server-Side)
- Control API never reads or writes lock PINs, SSH private keys, passwords, cookies, clipboard contents (`fingerprint` reads only `pasteboardChangeCount`), or private/incognito window contents.
- Private and incognito tiles are refused (`403`) on `web elements` / `returnElements` and strictly excluded from `--som` overlays and `X-OPad-Refs`.
- `web elements` never reads `input[type=password]` values.
- All `/v1/bg/*` and read endpoints are strictly passive: they never wake the screensaver or disturb the user's live seat.
EOF
fi
chmod 0644 "$ROOTFS/root/.agents/skills/opad-use/SKILL.md"
ln -sfn /root/.agents/skills/opad-use "$ROOTFS/root/.codex/skills/opad-use"

cat << 'EOF' > "$ROOTFS/etc/profile.d/opad-skills.sh"
# OPad On-Device Linux — Codex Agent Skills discovery (~/.agents/skills, ~/.codex/skills, ~/ipad/Skills)
_opad_sync_skills() {
  local _agents_dir="${OPAD_AGENTS_SKILLS_DIR:-/root/.agents/skills}"
  local _codex_dir="${OPAD_CODEX_SKILLS_DIR:-/root/.codex/skills}"
  local _ws_skills="${OPAD_WORKSPACE_SKILLS_DIR:-/workspace/Skills}"

  mkdir -p "$_agents_dir" "$_codex_dir" 2>/dev/null || true

  # 1. Link built-in opad-use skill into ~/.codex/skills/opad-use
  if [ -f "$_agents_dir/opad-use/SKILL.md" ]; then
    if [ -L "$_codex_dir/opad-use" ] || [ ! -e "$_codex_dir/opad-use" ]; then
      ln -sfn "$_agents_dir/opad-use" "$_codex_dir/opad-use" 2>/dev/null || true
    fi
  fi

  # 2. Prune stale symlinks that previously pointed into $_ws_skills
  local _link _target
  for _link in "$_agents_dir"/* "$_codex_dir"/*; do
    [ -L "$_link" ] || continue
    _target="$(readlink "$_link" 2>/dev/null || true)"
    case "$_target" in
      "$_ws_skills"/*)
        if [ ! -f "$_target/SKILL.md" ]; then
          rm -f "$_link" 2>/dev/null || true
        fi
        ;;
    esac
  done

  # 3. Auto-link user-dropped ~/ipad/Skills/<name>/SKILL.md folders
  if [ -d "$_ws_skills" ]; then
    local _skill_md _dir _name
    for _skill_md in "$_ws_skills"/*/SKILL.md; do
      [ -f "$_skill_md" ] || continue
      _dir="${_skill_md%/SKILL.md}"
      _name="${_dir##*/}"
      case "$_name" in
        ""|.|..|opad-use|*/*) continue ;;
      esac
      if [ -L "$_agents_dir/$_name" ] || [ ! -e "$_agents_dir/$_name" ]; then
        ln -sfn "$_dir" "$_agents_dir/$_name" 2>/dev/null || true
      fi
      if [ -L "$_codex_dir/$_name" ] || [ ! -e "$_codex_dir/$_name" ]; then
        ln -sfn "$_dir" "$_codex_dir/$_name" 2>/dev/null || true
      fi
    done
  fi
}

_opad_sync_skills
EOF
chmod 0644 "$ROOTFS/etc/profile.d/opad-skills.sh"

cat << 'EOF' > "$ROOTFS/etc/profile.d/opad-prompt.sh"
# Omarchy 4.6 terminal prompt (~ ❯ )
case "$-" in
  *i*) ;;
  *) return 0 2>/dev/null || true ;;
esac

_opad_prompt_cmd() {
  local _ec=$?
  if [ "${_OPAD_PROMPT_SEEN:-0}" -eq 1 ]; then
    printf '\n'
  else
    _OPAD_PROMPT_SEEN=1
  fi

  local _dir="$PWD"
  if [ "$_dir" = "$HOME" ]; then
    _dir="~"
  elif [ "${_dir#"$HOME/"}" != "$_dir" ]; then
    _dir="~/${_dir#"$HOME/"}"
  fi
  if [ "$_dir" != "/" ] && [ "$_dir" != "~" ]; then
    local _trimmed="${_dir#/}"
    local _old_ifs="$IFS"
    IFS='/'
    set -f
    set -- $_trimmed
    set +f
    IFS="$_old_ifs"
    if [ "$#" -gt 2 ]; then
      shift $(($# - 2))
      _dir="…/$1/$2"
    fi
  fi

  local _branch=""
  local _g="$PWD"
  while [ -n "$_g" ]; do
    if [ -e "$_g/.git" ]; then
      _branch="$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --short HEAD 2>/dev/null)"
      break
    fi
    [ "$_g" = "/" ] && break
    _g="${_g%/*}"
    [ -z "$_g" ] && _g="/"
  done

  _OPAD_DIR="$_dir"
  _OPAD_GIT="$_branch"
  if [ "$_ec" -eq 0 ]; then
    _OPAD_SYM="❯"
  else
    _OPAD_SYM="✗"
  fi

  if [ -n "$_OPAD_GIT" ]; then
    PS1='\[\e[1;36m\]${_OPAD_DIR}\[\e[0m\] \[\e[3;36m\]${_OPAD_GIT}\[\e[0m\] \[\e[1;36m\]${_OPAD_SYM}\[\e[0m\] '
  else
    PS1='\[\e[1;36m\]${_OPAD_DIR}\[\e[0m\] \[\e[1;36m\]${_OPAD_SYM}\[\e[0m\] '
  fi

  printf '\033]2;%s\007' "$_OPAD_DIR"
}

PROMPT_COMMAND=_opad_prompt_cmd
PS1='\[\e[1;36m\]~\[\e[0m\] \[\e[1;36m\]❯\[\e[0m\] '
EOF
chmod 0644 "$ROOTFS/etc/profile.d/opad-prompt.sh"

cat << 'EOF' > "$ROOTFS/root/.profile"
[ -r /etc/profile.d/opad.sh ] && . /etc/profile.d/opad.sh
[ -r /etc/profile.d/opad-codex.sh ] && . /etc/profile.d/opad-codex.sh
[ -r /etc/profile.d/opad-skills.sh ] && . /etc/profile.d/opad-skills.sh
[ -r /etc/profile.d/opad-prompt.sh ] && . /etc/profile.d/opad-prompt.sh
EOF
ln -sf /root/.profile "$ROOTFS/root/.bashrc"
ln -sf /workspace "$ROOTFS/root/ipad"

cat << 'EOF' > "$ROOTFS/sbin/opad-init"
#!/bin/sh
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mkdir -p /dev/pts /dev/shm /tmp /run /workspace
mount -t devpts devpts /dev/pts 2>/dev/null || true
mount -t tmpfs tmpfs /tmp 2>/dev/null || true
mount -t tmpfs tmpfs /run 2>/dev/null || true
mount -o remount,rw / 2>/dev/null || true
hostname -F /etc/hostname 2>/dev/null || true
/usr/sbin/opad-seed-rng 2>/dev/null || true
ldconfig 2>/dev/null || true

# First boot only: initialize the Arch keyring so the user can `pacman -S` inside the VM.
# This runs in the background: `pacman-key --init` takes minutes under emulation and, run in
# the foreground, kept the console blank with no shell prompt until it finished.
if [ ! -e /var/lib/pacman/.opad-keyring-ready ]; then
  (
    pacman-key --init >/dev/null 2>&1 || true
    for _keyring in archlinuxriscv archlinux; do
      if [ -f "/usr/share/pacman/keyrings/${_keyring}.gpg" ]; then
        pacman-key --populate "$_keyring" >/dev/null 2>&1 || true
      fi
    done
    mkdir -p /var/lib/pacman 2>/dev/null || true
    touch /var/lib/pacman/.opad-keyring-ready 2>/dev/null || true
  ) &
fi

mount -t 9p -o trans=virtio,version=9p2000.L,cache=loose /dev/root /workspace 2>/dev/null \
  || mount -t 9p /dev/root /workspace 2>/dev/null || true
[ -r /etc/profile.d/opad-skills.sh ] && . /etc/profile.d/opad-skills.sh 2>/dev/null || true

ip link set lo up 2>/dev/null || ifconfig lo 127.0.0.1 up 2>/dev/null || true
if [ -e /sys/class/net/eth0 ]; then
  ip link set eth0 up 2>/dev/null || ifconfig eth0 up 2>/dev/null || true
  ip addr add 10.0.2.15/24 dev eth0 2>/dev/null || ifconfig eth0 10.0.2.15 netmask 255.255.255.0 up 2>/dev/null || true
  ip route add default via 10.0.2.2 2>/dev/null || route add default gw 10.0.2.2 2>/dev/null || true
fi

for tok in $(cat /proc/cmdline 2>/dev/null); do
  case "$tok" in
    opad_epoch=*) date -u -s "@${tok#opad_epoch=}" >/dev/null 2>&1 || true ;;
  esac
done
if [ "$(date -u +%Y 2>/dev/null || echo 1970)" -lt 2026 ]; then
  hdr="$(curl -fsSI --max-time 2 http://1.1.1.1 2>/dev/null | sed -n 's/^[Dd]ate: *//p' | tr -d '\r' | head -n 1)"
  if [ -n "$hdr" ]; then
    python3 -c 'import email.utils, subprocess, sys; ts = int(email.utils.parsedate_to_datetime(sys.argv[1]).timestamp()); subprocess.run(["date", "-u", "-s", f"@{ts}"], check=False)' "$hdr" >/dev/null 2>&1 || true
  fi
fi

export HOME=/root USER=root TERM="${TERM:-xterm-256color}" COLORTERM=truecolor
export CODEX_HOME=/root/.codex SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt OPAD_URL=http://10.0.2.2:8491

cd /workspace 2>/dev/null || cd /root
while true; do
  setsid /bin/bash -l </dev/console >/dev/console 2>&1 || /bin/sh -l
done
EOF
chmod 0755 "$ROOTFS/sbin/opad-init"

echo "==> [5/6] Packing sparse ext4 rootfs ($ROOTFS_SIZE) + compressing deliverables (zstd -19)"
chmod -R u+r "$ROOTFS"
RAW_IMG="$WORKDIR/out/rootfs-arch-codex.ext4"
rm -f "$RAW_IMG"
mke2fs -q -t ext4 -E root_owner=0:0 -d "$ROOTFS" -L opad-root -m 1 "$RAW_IMG" "$ROOTFS_SIZE"

cp "$WORKDIR/kernel_test/bbl64.bin" "$OUT_DIR/bbl64.bin"
cp "$WORKDIR/kbuild/arch/riscv/boot/Image" "$OUT_DIR/kernel-riscv64-${LINUX_VERSION}.bin"
zstd -19 -T0 -f "$OUT_DIR/kernel-riscv64-${LINUX_VERSION}.bin" -o "$OUT_DIR/kernel-riscv64-${LINUX_VERSION}.bin.zst"
zstd -19 -T0 -f "$RAW_IMG" -o "$OUT_DIR/rootfs-arch-codex.ext4.zst"
zstd -t "$OUT_DIR/kernel-riscv64-${LINUX_VERSION}.bin.zst" "$OUT_DIR/rootfs-arch-codex.ext4.zst"

echo "==> [6/6] Writing manifest.json"
python3 - "$OUT_DIR" "$RAW_IMG" "$CODEX_BIN" "$WORKDIR/tmp/codex-shrunk.zst" "$LINUX_VERSION" "$ARCH_ROOTFS_TARBALL" "$CODEX_SHA" "$BUNDLE_VERSION" "$CODEX_VERSION" << 'PYEOF'
import datetime, hashlib, json, os, sys
out, raw_img, codex_bin, codex_zst, linux_ver, arch_rootfs, codex_sha, bundle_ver, codex_ver = sys.argv[1:10]
def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1 << 20), b""): h.update(c)
    return h.hexdigest()
def entry(name, raw=None):
    p = os.path.join(out, name)
    d = {"file": name, "bytes": os.path.getsize(p), "sha256": sha256(p)}
    if raw:
        d["uncompressed_bytes"] = os.path.getsize(raw)
        d["uncompressed_sha256"] = sha256(raw)
    return d
kname = f"kernel-riscv64-{linux_ver}.bin"
manifest = {
    "schema": 1,
    "version": bundle_ver,
    "codex_version": codex_ver,
    "name": "opad-on-device-linux-codex",
    "built_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
    "arch": "riscv64",
    "bootloader": entry("bbl64.bin"),
    "kernel": {**entry(kname), "compressed": entry(kname + ".zst"), "version": linux_ver},
    "rootfs": {
        **entry("rootfs-arch-codex.ext4.zst", raw_img),
        "distro": "archlinux-riscv",
        "arch_rootfs": arch_rootfs,
        "codex": {"version": codex_ver, "commit": codex_sha, "bytes": os.path.getsize(codex_bin), "zstd19_bytes": os.path.getsize(codex_zst), "sha256": sha256(codex_bin)},
    },
}
with open(os.path.join(out, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2)
    f.write("\n")
PYEOF

ls -lh "$OUT_DIR"
echo "Done! Deliverables staged in $OUT_DIR"
