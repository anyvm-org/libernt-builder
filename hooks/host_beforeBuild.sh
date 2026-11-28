#!/bin/bash
# beforeBuild hook -- build the guest-side payload this builder injects.
#
# Runs before setup() and before _prep_vhd_disk(): the disk image itself is
# fetched by the engine from VM_VHD_LINK and modified by
# hooks/host_prepareImage.sh. (clearVM() runs between this hook and
# _prep_vhd_disk and deletes <os>.qcow2 / <os>.img, so nothing that touches
# the disk may happen here.)
#
# Products, all under $VM_WORKDIR and named per arch so a workdir reused
# for another arch can never hand prepareImage the wrong binaries:
#
#   anyvmtd-<arch>.exe   the no-login Win32 telnet server from
#                        files/anyvmtd.c -- LiberNT's own telnetd prompts
#                        for a password, which anyvm's telnet transport
#                        cannot answer.
#   busybox-<arch>.exe   busybox-w32, baked as C:\anyvm\tar.exe for
#                        --sync tar (LiberNT ships no tar). x86_64 takes
#                        upstream's prebuilt w64 binary; aarch64 is built
#                        from the same release's source (see below for
#                        why upstream's w64a binary cannot run).
#
# Toolchain: llvm-mingw (msvcrt flavour), pinned + sha256-checked, unpacked
# under $VM_WORKDIR. One toolchain covers both guest arches -- Ubuntu
# packages no aarch64 mingw compiler -- and nothing is installed into the
# host system for it. msvcrt rather than ucrt so the binaries import only
# msvcrt.dll + ws2_32.dll, the same imports as the gcc-mingw build that was
# verified on LiberNT.
#
# Any failure is fatal by design (run_hook aborts on a non-zero .sh hook):
# a build that went on without the payload would boot a guest nothing can
# reach.

set -euo pipefail

WORK="${VM_WORKDIR:-build}"
FILES="$(pwd)/files"
ARCH="${VM_ARCH:-x86_64}"
mkdir -p "$WORK"
case "$WORK" in
    /*) WORK_ABS="$WORK";;
    *)  WORK_ABS="$(pwd)/$WORK";;
esac

case "$ARCH" in
    x86_64)  CC_TRIPLE="x86_64-w64-mingw32";  BB_FLAVOUR="w64";;
    aarch64) CC_TRIPLE="aarch64-w64-mingw32"; BB_FLAVOUR="w64a";;
    *) echo "FATAL: no LiberNT payload recipe for VM_ARCH=$ARCH" >&2; exit 1;;
esac

echo "=== libernt beforeBuild: host tools ==="
# Only touch apt when something is actually missing: a local dev box that
# already has the tools then needs no package-manager run at all.
need=()
command -v curl       >/dev/null || need+=(curl)
command -v xz         >/dev/null || need+=(xz-utils)
command -v sha256sum  >/dev/null || need+=(coreutils)
command -v ntfsresize >/dev/null || need+=(ntfs-3g)
command -v ntfs-3g    >/dev/null || need+=(ntfs-3g)
command -v hivexsh    >/dev/null || need+=(libhivex-bin)
command -v qemu-nbd   >/dev/null || need+=(qemu-utils)
command -v sfdisk     >/dev/null || need+=(fdisk)
command -v partprobe  >/dev/null || need+=(parted)
command -v make       >/dev/null || need+=(make)
if [ "${#need[@]}" -gt 0 ]; then
    echo "installing: ${need[*]}"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get update -q
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
        --no-install-recommends "${need[@]}"
fi

echo "=== libernt beforeBuild: llvm-mingw ==="
LLVM_MINGW_VER="20261117"
LLVM_MINGW_NAME="llvm-mingw-${LLVM_MINGW_VER}-msvcrt-ubuntu-22.04-x86_64"
LLVM_MINGW_SHA256="4966284839f53d1f11dfbb73f0c30f8a390e6114355b727d858043c1232b649c"
LLVM_MINGW_URL="https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VER}/${LLVM_MINGW_NAME}.tar.xz"
TC="$WORK/$LLVM_MINGW_NAME"
TC_ABS="$WORK_ABS/$LLVM_MINGW_NAME"
# A tree is reused only if THIS hook finished extracting the pinned tarball
# into it (the stamp is written last and names the sha256): an interrupted
# extraction, or a tree from another tarball, is extracted again.
TC_STAMP="$TC/.anyvm-extracted-$LLVM_MINGW_SHA256"
if [ ! -f "$TC_STAMP" ]; then
    TARBALL="$WORK/${LLVM_MINGW_NAME}.tar.xz"
    if [ ! -f "$TARBALL" ] \
       || ! echo "$LLVM_MINGW_SHA256  $TARBALL" | sha256sum -c --quiet -; then
        # Bounded: a stalled transfer must fail the build, not hang it.
        curl -fSL --retry 5 --retry-delay 5 --connect-timeout 30 \
             --max-time 900 -o "$TARBALL.part" "$LLVM_MINGW_URL"
        echo "$LLVM_MINGW_SHA256  $TARBALL.part" | sha256sum -c -
        mv "$TARBALL.part" "$TARBALL"
    fi
    tar -xJf "$TARBALL" -C "$WORK"
    touch "$TC_STAMP"
fi
"$TC/bin/${CC_TRIPLE}-clang" --version | head -1

echo "=== libernt beforeBuild: cross-compiling anyvmtd for $ARCH ==="
# -static keeps the C runtime's own helpers out of extra DLLs; -Wall
# -Wextra stay on because this binary is the whole remote channel and a
# silent miscompile would look like a boot failure.
"$TC/bin/${CC_TRIPLE}-clang" -O2 -Wall -Wextra -static \
    -o "$WORK/anyvmtd-${ARCH}.exe" "$FILES/anyvmtd.c" -lws2_32
ls -l "$WORK/anyvmtd-${ARCH}.exe"

echo "=== libernt beforeBuild: busybox-w32 for --sync tar ($ARCH) ==="
# One pinned busybox-w32 release for both arches; frippery.org rejects
# bot-like user agents, hence -A. It also answers some requests from CI
# runners with a transient 403 (first CI run, 2026-11-28: the x86_64 job
# got 403 while the aarch64 job fetched the tarball from the same site,
# and the automatic rerun passed). curl's plain --retry never retries a
# 4xx, so these downloads add --retry-all-errors; the sha256 check still
# guards what finally arrives.
BUSYBOX_VER="FRP-6354-g5f09fb446"
BB_UA="Mozilla/5.0 (X11; Linux x86_64)"
BB="$WORK/busybox-${ARCH}.exe"
if [ "$BB_FLAVOUR" = "w64" ]; then
    # x86_64: upstream's prebuilt w64 binary (no UTF-8 manifest), pinned by
    # sha256 -- the binary verified on LiberNT amd64.
    BUSYBOX_SHA256="95343c871869cc0ab57ecec26b2f9af0370eb9c954f7e5ddd017163e4e0d09a0"
    BUSYBOX_URL="https://frippery.org/files/busybox/busybox-w64-${BUSYBOX_VER}.exe"
    if [ ! -f "$BB" ] || ! echo "$BUSYBOX_SHA256  $BB" | sha256sum -c --quiet -; then
        curl -fSL --retry 5 --retry-delay 5 --retry-all-errors \
             --connect-timeout 30 --max-time 300 \
             -A "$BB_UA" -o "$BB.part" "$BUSYBOX_URL"
        echo "$BUSYBOX_SHA256  $BB.part" | sha256sum -c -
        mv -T "$BB.part" "$BB"
    fi
else
    # aarch64: built here from the same release's source. Upstream's
    # prebuilt w64a binary cannot be used: its config (mingw64a_defconfig)
    # embeds a UTF-8 activeCodePage manifest and sets
    # FEATURE_FAIL_IF_UTF8_MANIFEST_UNSUPPORTED, so on a system whose ANSI
    # code page is not UTF-8 every applet prints "UTF8 manifest not
    # supported" and exits 1 -- which is what LiberNT arm64 does (probed
    # 2026-11-28: tar failed that way, the anyvmtd channel itself worked).
    # The fix is upstream's own arm64 recipe with the four UTF-8 manifest
    # options switched off, i.e. what mingw64_defconfig (the x86_64 build
    # above) already has. Built with the llvm-mingw toolchain from above,
    # as upstream builds w64a; its clang also serves as the host compiler
    # (the defconfig's CONFIG_HOST_COMPILER="clang").
    BUSYBOX_SRC_SHA256="950d2c73e979e54c65c7723668406d1d6e740fc474f41516a82ddae805fbf24b"
    BUSYBOX_SRC_URL="https://frippery.org/files/busybox/busybox-w32-${BUSYBOX_VER}.tgz"
    BB_TGZ="$WORK/busybox-w32-${BUSYBOX_VER}.tgz"
    if [ ! -f "$BB_TGZ" ] \
       || ! echo "$BUSYBOX_SRC_SHA256  $BB_TGZ" | sha256sum -c --quiet -; then
        curl -fSL --retry 5 --retry-delay 5 --retry-all-errors \
             --connect-timeout 30 --max-time 300 \
             -A "$BB_UA" -o "$BB_TGZ.part" "$BUSYBOX_SRC_URL"
        echo "$BUSYBOX_SRC_SHA256  $BB_TGZ.part" | sha256sum -c -
        mv "$BB_TGZ.part" "$BB_TGZ"
    fi
    BB_SRC="$WORK/busybox-w32-${BUSYBOX_VER}-src"
    # Same stamp rule as the toolchain: reuse only a tree this hook fully
    # extracted from the verified tarball.
    BB_STAMP="$BB_SRC/.anyvm-extracted-$BUSYBOX_SRC_SHA256"
    if [ ! -f "$BB_STAMP" ]; then
        mkdir -p "$BB_SRC"
        tar -xzf "$BB_TGZ" -C "$BB_SRC"
        touch "$BB_STAMP"
    fi
    BB_JOBS=$(nproc)
    case "$BB_JOBS" in
        ''|*[!0-9]*|0)
            echo "FATAL: nproc returned '$BB_JOBS', not a CPU count" >&2
            exit 1;;
    esac
    (
        cd "$BB_SRC/busybox-w32"
        export PATH="$TC_ABS/bin:$PATH"
        make mingw64a_defconfig >/dev/null
        for opt in FEATURE_UTF8_MANIFEST FEATURE_FAIL_IF_UTF8_MANIFEST_UNSUPPORTED \
                   FEATURE_UTF8_INPUT FEATURE_UTF8_OUTPUT; do
            sed -i "s/^CONFIG_${opt}=y\$/# CONFIG_${opt} is not set/" .config
            if ! grep -qx "# CONFIG_${opt} is not set" .config; then
                echo "FATAL: busybox .config: could not switch off $opt" >&2
                exit 1
            fi
        done
        # oldconfig re-resolves the dependants; `yes` dies of SIGPIPE when
        # make is done, so its status is not make's.
        set +o pipefail
        yes "" | make oldconfig >/dev/null
        set -o pipefail
        if grep -q '^CONFIG_FEATURE_UTF8_MANIFEST=y' .config; then
            echo "FATAL: busybox oldconfig switched FEATURE_UTF8_MANIFEST back on" >&2
            exit 1
        fi
        make -j"$BB_JOBS" >"$WORK_ABS/busybox-${ARCH}-build.log" 2>&1 || {
            tail -40 "$WORK_ABS/busybox-${ARCH}-build.log" >&2
            echo "FATAL: busybox-w32 build for $ARCH failed" >&2
            exit 1
        }
    )
    cp -T "$BB_SRC/busybox-w32/busybox.exe" "$BB"
    # The refusal string is compiled in only with the FAIL_IF option: its
    # absence (grep status 1, not 2 = read error) is the proof this is not
    # the manifest-checking binary.
    bb_grep=0
    grep -qa 'UTF8 manifest not supported' "$BB" || bb_grep=$?
    if [ "$bb_grep" -ne 1 ]; then
        echo "FATAL: $BB still carries the UTF-8 manifest check" \
             "(or could not be read; grep status $bb_grep)" >&2
        exit 1
    fi
fi
if [ ! -f "$BB" ] || [ ! -s "$BB" ]; then
    echo "FATAL: $BB is not a non-empty regular file" >&2
    exit 1
fi
ls -l "$BB"

echo "=== libernt beforeBuild: done ==="
