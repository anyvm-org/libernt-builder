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
#                        --sync tar (LiberNT ships no tar), built here
#                        from source for both arches (see below for why
#                        upstream's prebuilt binaries are not used).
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
    x86_64)  CC_TRIPLE="x86_64-w64-mingw32";  BB_DEFCONFIG="mingw64_defconfig";;
    aarch64) CC_TRIPLE="aarch64-w64-mingw32"; BB_DEFCONFIG="mingw64a_defconfig";;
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
# busybox-w32 is built here from source, for both arches, from the GitHub
# tag archive of rmyorston/busybox-w32 (pinned sha256). Upstream's own
# prebuilt binaries are not used:
#   * frippery.org, where they are published, answers some CI runners with
#     a persistent HTTP 403 (2026-11-28: one job of each of the first two CI
#     runs, still 403 after 6 tries over 30 s). GitHub is reachable from
#     every runner. The tag tree is byte-identical to frippery's
#     busybox-w32-<ver>.tgz except for .frp_describe, the file the Makefile
#     takes the version string from, which is recreated below.
#   * the prebuilt arm64 binary cannot run on LiberNT anyway: its config
#     (mingw64a_defconfig) embeds a UTF-8 activeCodePage manifest and sets
#     FEATURE_FAIL_IF_UTF8_MANIFEST_UNSUPPORTED, so on a system whose ANSI
#     code page is not UTF-8 every applet prints "UTF8 manifest not
#     supported" and exits 1 -- which is what LiberNT arm64 does (probed
#     2026-11-28: tar failed that way, the anyvmtd channel itself worked).
# Config: upstream's own recipe per arch -- mingw64_defconfig (x86_64) or
# mingw64a_defconfig (aarch64) -- with the four UTF-8 manifest options
# switched off (already off in mingw64_defconfig) and both compilers set to
# clang: the llvm-mingw toolchain above, as upstream builds its arm64
# binary; its clang also serves as the host compiler.
BUSYBOX_VER="FRP-6354-g5f09fb446"
# sha256 of the DECOMPRESSED tar stream, not of the .tar.gz: GitHub may
# regenerate a tag archive with different gzip bytes for the same files,
# and that must not break a clean build.
BUSYBOX_SRC_TAR_SHA256="603919b176aee42b3f914b9273290ec7f333b62bdd5e72b597edef6c0fe84b49"
BUSYBOX_SRC_URL="https://github.com/rmyorston/busybox-w32/archive/refs/tags/${BUSYBOX_VER}.tar.gz"
BB="$WORK/busybox-${ARCH}.exe"
BB_TGZ="$WORK/busybox-w32-${BUSYBOX_VER}.tar.gz"
_bb_tgz_ok() {                  # $1 = file; true if its tar stream matches
    [ -f "$1" ] || return 1
    echo "$BUSYBOX_SRC_TAR_SHA256  -" > "$WORK_ABS/busybox-src.sha256"
    gzip -dc "$1" | sha256sum -c --quiet "$WORK_ABS/busybox-src.sha256"
}
if ! _bb_tgz_ok "$BB_TGZ"; then
    curl -fSL --retry 5 --retry-delay 5 --retry-all-errors \
         --connect-timeout 30 --max-time 300 \
         -o "$BB_TGZ.part" "$BUSYBOX_SRC_URL"
    if ! _bb_tgz_ok "$BB_TGZ.part"; then
        echo "FATAL: $BUSYBOX_SRC_URL does not match the pinned tar sha256" >&2
        exit 1
    fi
    mv -T "$BB_TGZ.part" "$BB_TGZ"
fi
# One tree per arch, so a workdir reused for the other arch never builds
# on top of objects for the wrong target. The verified archive is
# extracted over the tree on EVERY run, with -m (mtimes = now), so any
# local edit to a tracked file is replaced and every object is rebuilt
# from verified sources -- a reused workdir can never feed the build an
# input the checksum did not cover.
BB_SRC="$WORK/busybox-w32-${BUSYBOX_VER}-${ARCH}-src"
BB_TREE="$BB_SRC/busybox-w32-${BUSYBOX_VER}"
mkdir -p "$BB_SRC"
tar -xzmf "$BB_TGZ" -C "$BB_SRC"
printf '%s\n' "$BUSYBOX_VER" > "$BB_TREE/.frp_describe"
BB_JOBS=$(nproc)
case "$BB_JOBS" in
    ''|*[!0-9]*|0)
        echo "FATAL: nproc returned '$BB_JOBS', not a CPU count" >&2
        exit 1;;
esac
(
    cd "$BB_TREE"
    export PATH="$TC_ABS/bin:$PATH"
    # busybox's Makefile lets the environment override .config's compiler
    # settings; a CROSS_COMPILE left exported for the other arch would
    # silently build the wrong target. Drop them, and pass them on every
    # make command line as well (command-line values beat both).
    unset CROSS_COMPILE CROSS_COMPILER HOST_COMPILER
    BB_MAKE_VARS=(CROSS_COMPILE="${CC_TRIPLE}-" CROSS_COMPILER=clang HOST_COMPILER=clang)
    make "${BB_MAKE_VARS[@]}" "$BB_DEFCONFIG" >/dev/null
    for opt in FEATURE_UTF8_MANIFEST FEATURE_FAIL_IF_UTF8_MANIFEST_UNSUPPORTED \
               FEATURE_UTF8_INPUT FEATURE_UTF8_OUTPUT; do
        sed -i "s/^CONFIG_${opt}=y\$/# CONFIG_${opt} is not set/" .config
        if ! grep -qx "# CONFIG_${opt} is not set" .config; then
            echo "FATAL: busybox .config: could not switch off $opt" >&2
            exit 1
        fi
    done
    for kv in 'CROSS_COMPILER="clang"' 'HOST_COMPILER="clang"'; do
        sed -i "s/^CONFIG_${kv%%=*}=.*\$/CONFIG_${kv}/" .config
        if ! grep -qx "CONFIG_${kv}" .config; then
            echo "FATAL: busybox .config: could not set CONFIG_${kv}" >&2
            exit 1
        fi
    done
    if ! grep -qx "CONFIG_CROSS_COMPILER_PREFIX=\"${CC_TRIPLE}-\"" .config; then
        echo "FATAL: $BB_DEFCONFIG does not target ${CC_TRIPLE}" >&2
        exit 1
    fi
    # oldconfig re-resolves the dependants; `yes` dies of SIGPIPE when
    # make is done, so its status is not make's.
    set +o pipefail
    yes "" | make "${BB_MAKE_VARS[@]}" oldconfig >/dev/null
    set -o pipefail
    if grep -q '^CONFIG_FEATURE_UTF8_MANIFEST=y' .config; then
        echo "FATAL: busybox oldconfig switched FEATURE_UTF8_MANIFEST back on" >&2
        exit 1
    fi
    make "${BB_MAKE_VARS[@]}" -j"$BB_JOBS" \
        >"$WORK_ABS/busybox-${ARCH}-build.log" 2>&1 || {
        tail -40 "$WORK_ABS/busybox-${ARCH}-build.log" >&2
        echo "FATAL: busybox-w32 build for $ARCH failed" >&2
        exit 1
    }
)
cp -T "$BB_TREE/busybox.exe" "$BB"
# The refusal string is compiled in only with the FAIL_IF option: its
# absence (grep status 1, not 2 = read error) is the proof this is not the
# manifest-checking binary.
bb_grep=0
grep -qa 'UTF8 manifest not supported' "$BB" || bb_grep=$?
if [ "$bb_grep" -ne 1 ]; then
    echo "FATAL: $BB still carries the UTF-8 manifest check" \
         "(or could not be read; grep status $bb_grep)" >&2
    exit 1
fi
if [ ! -f "$BB" ] || [ ! -s "$BB" ]; then
    echo "FATAL: $BB is not a non-empty regular file" >&2
    exit 1
fi
case "$ARCH" in
    x86_64)  BB_MACHINE="IMAGE_FILE_MACHINE_AMD64";;
    aarch64) BB_MACHINE="IMAGE_FILE_MACHINE_ARM64";;
esac
# Captured first: `readobj | grep -q` would race grep's early exit against
# pipefail.
bb_hdr=$("$TC_ABS/bin/llvm-readobj" --file-headers "$BB")
if ! grep -q "Machine: $BB_MACHINE" <<< "$bb_hdr"; then
    echo "FATAL: $BB is not a $BB_MACHINE PE image" >&2
    grep 'Machine:' <<< "$bb_hdr" >&2 || true
    exit 1
fi
ls -l "$BB"

echo "=== libernt beforeBuild: done ==="
