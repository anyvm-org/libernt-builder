#!/bin/bash
# prepareImage hook -- turn upstream's pre-installed LiberNT disk into an
# anyvm image, offline, before its first boot.
#
# Input: $VM_WORK_QCOW, converted by build.py from the single ReactOS.img in
# the release zip. Layout (MBR): p1 = 64 MiB FAT32 ESP "ROSBOOT" with
# freeldr.sys (BIOS), EFI/BOOT/boot*.efi (UEFI) and freeldr.ini; p2 = a
# 959 MiB NTFS volume holding \Windows with ~370 MiB free.
#
# Five changes, each verified by reading it back (1a', the ESP partition
# type, only changes anything on arm64 -- see its comment below):
#
#   1. Disk + C: grown by DISK_GROW. The upstream volume is far too small to
#      build anything in. The engine's own "+200G" (createVMFromVHD) only
#      grows the virtual disk and leaves it unpartitioned, so the conf sets
#      VM_VHD_NO_RESIZE and the growth happens here instead: qemu-img resize
#      -> sfdisk grows p2 to the end -> ntfsresize grows the filesystem.
#      ntfsresize always flags the volume for a consistency check; ntfsfix -d
#      clears that flag again so the first boot does not hand an NTFS volume
#      to the guest's autochk.
#
#   2. freeldr.ini TimeOut=1 -> TimeOut=0. A boot-menu countdown is paid on
#      every anyvm boot by every user (fleet rule: kill bootloader
#      countdowns). freeldr's 0 means "boot the default entry at once" --
#      unlike syslinux, where 0 means wait forever.
#
#   3. C:\anyvm\ payload: anyvmtd.exe (the telnet channel), busybox.exe and
#      tar.exe (the same busybox-w32 binary; it dispatches on argv[0], so
#      the tar.exe copy IS tar), plus the empty C:\anyvm\work.
#
#   4. The anyvmtd service, registered straight in the SYSTEM hive with
#      hivex: Type 0x10 (own process), Start 2 (auto), LocalSystem. Unlike
#      ReactOS -- whose hive nk records carry no security descriptor, so
#      hivex refuses to add children (see reactos-builder files/inject.sh) --
#      LiberNT's hives are writable by hivex, verified on a real boot: the
#      SCM started the service and `sc qc anyvmtd` showed exactly these
#      values. The control set is read from \Select\Current, not assumed.

set -euo pipefail

QCOW="${VM_WORK_QCOW:-${VM_WORKDIR:-build}/${VM_OS_NAME}.qcow2}"
WORK="${VM_WORKDIR:-build}"
ARCH="${VM_ARCH:-x86_64}"
DISK_GROW="${LIBERNT_DISK_GROW:-+200G}"
NBD=/dev/nbd0
case "$WORK" in
    /*) WORK_ABS="$WORK";;
    *)  WORK_ABS="$(pwd)/$WORK";;
esac
M_ESP="$WORK_ABS/mnt-libernt-esp"
M_SYS="$WORK_ABS/mnt-libernt-sys"
ANYVMTD="$WORK/anyvmtd-${ARCH}.exe"
BUSYBOX="$WORK/busybox-${ARCH}.exe"

echo "=== libernt prepareImage: $QCOW ($ARCH) ==="
for f in "$QCOW" "$ANYVMTD" "$BUSYBOX"; do
    if [ ! -f "$f" ]; then
        echo "FATAL: $f is missing (beforeBuild did not run?)" >&2
        exit 1
    fi
done

_cleanup() {
    sudo umount "$M_ESP" 2>/dev/null || true
    sudo umount "$M_SYS" 2>/dev/null || true
    sudo qemu-nbd --disconnect "$NBD" 2>/dev/null || true
}
trap _cleanup EXIT

# --- 1a. grow the virtual disk (before nbd holds the image) -------------
qemu-img resize "$QCOW" "$DISK_GROW"

mkdir -p "$M_ESP" "$M_SYS"
sudo modprobe nbd max_part=16
sudo qemu-nbd --disconnect "$NBD" 2>/dev/null || true
sudo qemu-nbd --connect="$NBD" "$QCOW"
sudo partprobe "$NBD" 2>/dev/null || true
sleep 2
for p in p1 p2; do
    if [ ! -b "${NBD}${p}" ]; then
        echo "FATAL: ${NBD}${p} did not appear -- unexpected image layout" >&2
        sudo sfdisk -l "$NBD" >&2 || true
        exit 1
    fi
done
echo "--- partition table as shipped ---"
sudo sfdisk -l "$NBD"

# --- 1a'. p1 must be an ESP (MBR type 0xEF), so \Windows lands on C: -----
# LiberNT gives no drive letter to a type-0xEF partition, so the NTFS
# volume becomes C:. The amd64 image ships p1 as 0xEF already; the arm64
# image ships it as 0x0C (FAT32 LBA, what Raspberry Pi firmware boots
# from), and there the FAT partition took C: and \Windows came up as D:
# (probed 2026-11-28: cmd.exe ran from D:\Windows\System32, the service
# failed with "path not found" because ImagePath and everything anyvm
# uses say C:). UEFI firmware and freeldr both read p1 as 0xEF -- the
# amd64 image boots exactly that way, BIOS and UEFI. Checked BEFORE any
# partition or filesystem changes: only the two FAT32 types (0x0B CHS,
# 0x0C LBA) are rewritten; any other type means a layout this hook does
# not know, and the build stops with the partition table untouched.
_norm_type() {                 # " C\n" -> "c": strip blanks, lower-case
    local t="${1//[[:space:]]/}"
    printf '%s' "${t,,}"
}
p1_type=$(_norm_type "$(sudo sfdisk --part-type "$NBD" 1)")
echo "p1 type as shipped: $p1_type"
case "$p1_type" in
    ef) ;;
    b|c)
        sudo sfdisk --no-reread --no-tell-kernel --part-type "$NBD" 1 ef
        sudo partprobe "$NBD"
        sleep 2
        p1_type=$(_norm_type "$(sudo sfdisk --part-type "$NBD" 1)")
        if [ "$p1_type" != "ef" ]; then
            echo "FATAL: p1 type is still '$p1_type' after setting it to ef" >&2
            exit 1
        fi
        echo "p1 type now: $p1_type"
        ;;
    *)
        echo "FATAL: p1 has MBR type '$p1_type'; expected ef (ESP) or" \
             "b/c (FAT32) -- unknown image layout" >&2
        exit 1
        ;;
esac

# --- 1b. grow p2 to the end of the disk, then the NTFS on it ------------
p2_before=$(sudo blockdev --getsize64 "${NBD}p2")
# ", +" = keep the start, take all space up to the end of the disk.
echo ", +" | sudo sfdisk --no-reread --no-tell-kernel -N 2 "$NBD"
sudo partprobe "$NBD"
sleep 2
p2_after=$(sudo blockdev --getsize64 "${NBD}p2")
echo "p2: $p2_before -> $p2_after bytes"
if [ "$p2_after" -le "$p2_before" ]; then
    echo "FATAL: partition 2 did not grow" >&2
    sudo sfdisk -l "$NBD" >&2 || true
    exit 1
fi
# ntfsresize asks for confirmation; -f also lets it run on a volume that
# is already flagged. With no -s it grows to fill the partition.
echo y | sudo ntfsresize -f --no-progress-bar "${NBD}p2"
sudo ntfsfix -d "${NBD}p2"

# --- 2. freeldr: no boot-menu countdown ---------------------------------
sudo mount -t vfat "${NBD}p1" "$M_ESP"
INI="$M_ESP/freeldr.ini"
if [ ! -f "$INI" ]; then
    echo "FATAL: no freeldr.ini on the ESP" >&2
    ls -la "$M_ESP" >&2 || true
    exit 1
fi
echo "--- freeldr.ini as shipped ---"
cat "$INI"
if ! grep -q '^TimeOut=' "$INI"; then
    echo "FATAL: freeldr.ini has no TimeOut= line to change" >&2
    exit 1
fi
sudo sed -i 's/^TimeOut=.*/TimeOut=0/' "$INI"
grep -q '^TimeOut=0' "$INI" || { echo "FATAL: TimeOut edit did not stick" >&2; exit 1; }
sync -f "$M_ESP" 2>/dev/null || true
sudo umount "$M_ESP"

# --- 3. the C:\anyvm payload --------------------------------------------
sudo mount -t ntfs-3g "${NBD}p2" "$M_SYS"
echo "--- C:\\ ---"
ls -la "$M_SYS"
df -h "$M_SYS"
WINDIR="$M_SYS/Windows"
if [ ! -d "$WINDIR/system32/config" ]; then
    echo "FATAL: no \\Windows\\system32\\config on p2" >&2
    exit 1
fi
sudo mkdir -p "$M_SYS/anyvm/work"
sudo cp "$ANYVMTD" "$M_SYS/anyvm/anyvmtd.exe"
sudo cp "$BUSYBOX" "$M_SYS/anyvm/busybox.exe"
sudo cp "$BUSYBOX" "$M_SYS/anyvm/tar.exe"
cmp "$M_SYS/anyvm/anyvmtd.exe" "$ANYVMTD"
cmp "$M_SYS/anyvm/busybox.exe" "$BUSYBOX"
cmp "$M_SYS/anyvm/tar.exe" "$BUSYBOX"
ls -l "$M_SYS/anyvm"

# --- 4. register the anyvmtd service in the SYSTEM hive -----------------
# ntfs-3g matches names case-sensitively; the hive file is "system" in the
# shipped image, but take whatever case is there.
HIVE_ON_DISK=$(find "$WINDIR/system32/config" -maxdepth 1 -type f -iname system | head -1)
if [ -z "$HIVE_ON_DISK" ]; then
    echo "FATAL: no SYSTEM hive under \\Windows\\system32\\config" >&2
    ls -la "$WINDIR/system32/config" >&2 || true
    exit 1
fi
HIVE="$WORK/libernt-system.hive"
sudo cp "$HIVE_ON_DISK" "$HIVE"
sudo chown "$(id -u):$(id -g)" "$HIVE"
CUR=$(printf 'cd \\Select\nlsval\n' | hivexsh "$HIVE" \
      | sed -n 's/^"Current"=dword:\([0-9a-fA-F]\{8\}\)$/\1/p')
if [ -z "$CUR" ]; then
    echo "FATAL: cannot read \\Select\\Current from the SYSTEM hive" >&2
    printf 'cd \\Select\nlsval\n' | hivexsh "$HIVE" >&2 || true
    exit 1
fi
CS=$(printf 'ControlSet%03d' "$((16#$CUR))")
echo "current control set: $CS"
hivexsh -w "$HIVE" <<EOF
cd \\$CS\\Services
add anyvmtd
cd anyvmtd
setval 6
Type
dword:0x10
Start
dword:2
ErrorControl
dword:1
ImagePath
expandstring:C:\\anyvm\\anyvmtd.exe
ObjectName
string:LocalSystem
DisplayName
string:anyvm telnet daemon
commit
EOF
echo "--- $CS\\Services\\anyvmtd ---"
SVC=$(printf 'cd \\%s\\Services\\anyvmtd\nlsval\n' "$CS" | hivexsh "$HIVE")
echo "$SVC"
for want in '"Start"=dword:00000002' '"Type"=dword:00000010' 'anyvmtd.exe'; do
    if ! printf '%s\n' "$SVC" | grep -qF "$want"; then
        echo "FATAL: service key is missing $want after the hivex write" >&2
        exit 1
    fi
done
sudo cp "$HIVE" "$HIVE_ON_DISK"
sudo cmp "$HIVE" "$HIVE_ON_DISK"
# The working copy stays in $VM_WORKDIR (never shipped): it is the exact
# hive the image was given, which is what a red build gets debugged from.

sync -f "$M_SYS" 2>/dev/null || true
sudo umount "$M_SYS"
sudo qemu-nbd --disconnect "$NBD"

# `qemu-nbd --disconnect` returns before the server process spawned by
# --connect has dropped its write lock on the image. Wait until the kernel
# binding is gone AND a no-op resize (same lock) succeeds -- the same
# pattern as plan9-builder's prepareImage hook.
_nbd_name="$(basename "$NBD")"
_released=0
for _try in $(seq 1 120); do
    if [ ! -e "/sys/block/${_nbd_name}/pid" ] \
       && qemu-img resize "$QCOW" +0 >/dev/null 2>&1; then
        _released=1
        break
    fi
    sleep 0.5
done
if [ "$_released" != 1 ]; then
    echo "FATAL: $QCOW is still locked by qemu-nbd 60 s after disconnect" >&2
    exit 1
fi
trap - EXIT
sudo chmod 0666 "$QCOW" 2>/dev/null || true
echo "=== libernt prepareImage: done ==="
qemu-img info "$QCOW" | sed -n '1,4p'
