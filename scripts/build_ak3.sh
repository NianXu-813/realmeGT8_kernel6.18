#!/bin/bash
# build_ak3.sh: out/boot/AnyKernel3-op13.zip, boot-full.img's kernel in an AnyKernel3 zip (Shaosu's
# method, JlANBA/op13_kernel_6.18 scripts/build_ak3.sh).
#
# boot-full.img replaces the whole boot partition, its AVB footer included, and the footer's security
# patch level is what the bootloader reports to the keystore: one fixed level cannot fit every ROM
# (device/rmx6699/stock/avb-boot.txt, scripts/stock_boot.sh). The zip instead takes the phone's own boot,
# puts this kernel in it and writes it back (AnyKernel3's split_boot / flash_boot, magiskboot repack): the
# header and the AVB footer stay the ROM's own, so the patch level always matches the ROM, and going
# back to the stock boot stays a plain flash. Everything the kernel needs is in the Image itself: the
# driver layer (its initramfs) and the command line (CONFIG_CMDLINE, scripts/build_bootimg.sh).
# SukiSU-Nova is a loadable module (LKM, CONFIG_KSU=m): the zip carries kernelsu.ko (unsigned: ksuinit
# rewrites its symbol table before loading it, scripts/build_bootimg.sh) and ksud, and anykernel.sh
# patches init_boot with them at flash time (ksud boot-patch: ksuinit as init, kernelsu.ko, ksu_config);
# the kernel has no KernelSU of its own.
#
# AnyKernel3 (osm0sis, src/AnyKernel3: master's scripts) with its arm64 tools (src/AnyKernel3-arm64: the
# arm64-tools branch; master ships 32-bit ARM ones, which a 64-bit-only CPU cannot run).
# scripts/test_ak3.sh flashes the zip onto a fake boot partition to check it.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
B=$ROOT/out/boot
FULL=$B/boot-full.img
AK=$ROOT/src/AnyKernel3
AK64=$ROOT/src/AnyKernel3-arm64
OUT=$B/AnyKernel3-rmx6699.zip
[ -f "$FULL" ] || { echo "build_ak3: no $FULL (scripts/build_bootimg.sh)"; exit 1; }
[ -f "$AK/tools/ak3-core.sh" ] && [ -f "$AK/META-INF/com/google/android/update-binary" ] \
	|| { echo "build_ak3: $AK missing (scripts/fetch.sh)"; exit 1; }
[ -f "$AK64/magiskboot" ] || { echo "build_ak3: $AK64 missing (scripts/fetch.sh)"; exit 1; }
# the arm64 tools' Magisk release, from the branch's last commit ("tools: update magisk utils to vX")
v64=$(git -C "$AK64" log -1 --format=%s 2>/dev/null | sed -n 's/.*magisk utils to \(v[^ ]*\).*/\1/p')

ST=$B/ak3-stage
rm -rf "$ST" && mkdir -p "$ST/unpack" "$ST/zip/tools"
python3 "$ROOT/src/mkbootimg/unpack_bootimg.py" --boot_img "$FULL" --out "$ST/unpack" > /dev/null
K=$ST/unpack/kernel
[ -s "$K" ] || { echo "build_ak3: no kernel in $FULL"; exit 1; }
REL=$(grep -aom1 'Linux version 6\.18\.[^ ]*' "$K" | cut -d' ' -f3)
[ -n "$REL" ] || { echo "build_ak3: $FULL's kernel is not a 6.18 one"; exit 1; }

Z=$ST/zip
cp -a "$AK/META-INF" "$AK/LICENSE" "$Z/"
cp "$AK/tools/ak3-core.sh" "$Z/tools/"
# k618: recovery (TWRP) has no ro.boot.* properties and the GKI command line has no
# androidboot.slot_suffix (ABL hands the bootloader parameters over in bootconfig): let ak3-core.sh
# find the slot in /proc/bootconfig (androidboot.slot_suffix = "_a") and the device tree as well, or
# setup_ak aborts with "Unable to determine active slot"
python3 - "$Z/tools/ak3-core.sh" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = r"""      SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null);
      [ "$SLOT" ] || SLOT=$(grep -o 'androidboot.slot_suffix=.*$' /proc/cmdline | cut -d\  -f1 | cut -d= -f2);
      if [ ! "$SLOT" ]; then
        SLOT=$(getprop ro.boot.slot 2>/dev/null);
        [ "$SLOT" ] || SLOT=$(grep -o 'androidboot.slot=.*$' /proc/cmdline | cut -d\  -f1 | cut -d= -f2);
        [ "$SLOT" ] && SLOT=_$SLOT;
      fi;
"""
new = r"""      SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null);
      [ "$SLOT" ] || SLOT=$(grep -o 'androidboot.slot_suffix=.*$' /proc/cmdline 2>/dev/null | cut -d\  -f1 | cut -d= -f2);
      # k618: bootloader parameters in bootconfig (TWRP does not import them as ro.boot.*)
      [ "$SLOT" ] || SLOT=$(tr -d '"' < /proc/bootconfig 2>/dev/null | sed -n 's/.*androidboot\.slot_suffix *= *_\([ab]\).*$/_\1/p' | head -1);
      [ "$SLOT" ] || SLOT=$(cat /proc/device-tree/firmware/android/slot_suffix 2>/dev/null);
      if [ ! "$SLOT" ]; then
        SLOT=$(getprop ro.boot.slot 2>/dev/null);
        [ "$SLOT" ] || SLOT=$(grep -o 'androidboot.slot=.*$' /proc/cmdline 2>/dev/null | cut -d\  -f1 | cut -d= -f2);
        [ "$SLOT" ] || SLOT=$(tr -d '"' < /proc/bootconfig 2>/dev/null | sed -n 's/.*androidboot\.slot *= *\([ab]\).*$/\1/p' | head -1);
        [ "$SLOT" ] && SLOT="_$SLOT";
      fi;
"""
if s.count(old) != 1:
    sys.exit("build_ak3: ak3-core.sh's slot detection is not the expected one (upstream changed?)")
open(p, "w").write(s.replace(old, new))
PY

for t in busybox magiskboot magiskpolicy fec httools_static lptools_static snapshotupdater_static; do
	f=$AK64/$t
	[ -f "$f" ] || { echo "build_ak3: no arm64 $t"; exit 1; }
	# ELF, 64-bit, little-endian, e_machine 0xb7 (AArch64)
	[ "$(od -An -tx1 -N5 "$f" | tr -d ' \n')" = 7f454c4602 ] && [ "$(od -An -tx1 -j18 -N2 "$f" | tr -d ' \n')" = b700 ] \
		|| { echo "build_ak3: $t is not an arm64 binary"; exit 1; }
	cp "$f" "$Z/tools/$t"
done
chmod 755 "$Z/tools/"*
cp "$K" "$Z/Image"

# SukiSU-Nova as a loadable module (LKM): kernelsu.ko (scripts/build_bootimg.sh, UNSIGNED: ksuinit
# rewrites its symbol table, an appended signature would fail verification and the module be rejected)
# and ksud (SukiSU-Nova v3.0.1 release, aarch64, pinned by sha256). anykernel.sh patches init_boot
# with them: ksuinit as init, which loads kernelsu.ko before the ROM's init. The kernel has no
# KernelSU of its own (CONFIG_KSU=m)
KSU_KO=$B/kernelsu.ko
[ -f "$KSU_KO" ] || { echo "build_ak3: no $KSU_KO (scripts/build_bootimg.sh)"; exit 1; }
grep -q 'Module signature appended' "$KSU_KO" && { echo "build_ak3: $KSU_KO is signed (ksuinit patches the symbols, module_sig_check would reject it)"; exit 1; }
KSUD=$ROOT/src/ksud-aarch64/ksud
KSUD_SHA=216147346d17e6eaf16decca48a0ae4e81fe7d4e3814879c13ba37bcf9752121
[ -f "$KSUD" ] || { echo "build_ak3: no $KSUD (SukiSU-Nova release ksud-aarch64-linux-android v3.0.1)"; exit 1; }
[ "$(sha256sum "$KSUD" | cut -d' ' -f1)" = "$KSUD_SHA" ] || { echo "build_ak3: $KSUD is not the pinned ksud"; exit 1; }
# ELF, 64-bit, little-endian, e_machine 0xb7 (AArch64)
[ "$(od -An -tx1 -N5 "$KSUD" | tr -d ' \n')" = 7f454c4602 ] && [ "$(od -An -tx1 -j18 -N2 "$KSUD" | tr -d ' \n')" = b700 ] \
	|| { echo "build_ak3: ksud is not an arm64 binary"; exit 1; }
cp "$KSU_KO" "$Z/kernelsu.ko"
cp "$KSUD" "$Z/tools/ksud"
chmod 755 "$Z/tools/ksud"

cat > "$Z/anykernel.sh" <<EOF
### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers
## palazik/op13_kernel_6.18 (scripts/build_ak3.sh), after Shaosu's (JlANBA/op13_kernel_6.18)

### AnyKernel setup
# global properties
properties() { '
kernel.string=Realme GT8 (RMX6699) - Linux $REL (palazik/op13_kernel_6.18 port, SukiSU-Nova LKM)
do.devicecheck=0
do.modules=0
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
device.name1=RMX6699
device.name2=RE6400L1
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
## boot shell variables
BLOCK=boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh;

# Android (Kernel Flasher) and recovery (TWRP) both work: the LKM patch of init_boot (ksud) needs the
# phone's partitions, which exist in either. In recovery getprop ro.boot.slot_suffix may be missing
# (TWRP's shell getprop and bionic properties differ), so make /dev/block/by-name/init_boot point at
# the active slot that AnyKernel3 found; ksud then opens it by its plain name.
ksu_link=;
if [ -n "\$SLOT" ] && [ -e /dev/block/by-name/init_boot\$SLOT ] && [ ! -e /dev/block/by-name/init_boot ]; then
	ln -s init_boot\$SLOT /dev/block/by-name/init_boot 2>/dev/null && ksu_link=1;
fi;

# the GT8's SoC only (SM8750; an empty value, as in recoveries, is let through)
soc=\$(getprop ro.soc.model 2>/dev/null);
[ -z "\$soc" ] || [ "\$soc" = SM8750 ] || abort "This kernel is for the Realme GT8 (RMX6699, SM8750), not \$soc. Aborting...";

# boot install: GKI's boot has only a kernel (the ramdisk is init_boot's). The phone's own header and
# AVB footer (its security patch level) stay; the kernel carries its driver layer and command line
split_boot;
# the boot it replaces, while it is still a stock one: to go back with (not a 6.18 test build's)
if ! grep -q 'Linux version 6\.18\.' \$BOOTIMG 2>/dev/null; then
	for d in /sdcard/Download /data/media/0/Download; do
		if [ -d \$d ] && cp -f \$BOOTIMG \$d/boot-stock\$SLOT.img 2>/dev/null; then
			ui_print "Stock boot saved: \$d/boot-stock\$SLOT.img";
			break;
		fi;
	done;
fi;
flash_boot;
## end boot install

# SukiSU-Nova LKM: init_boot gets ksuinit as init (the ROM's init becomes init.real), kernelsu.ko and
# ksud's ksu_config; ksuinit loads kernelsu.ko before the ROM's init runs. The kernel itself has no
# KernelSU (CONFIG_KSU=m), so without this init_boot patch there is no root
ui_print " ";
ui_print "Patching init_boot with SukiSU-Nova LKM (kernelsu.ko)...";
chmod 755 \$AKHOME/tools/ksud \$AKHOME/tools/magiskboot 2>/dev/null;
ksu_patch() {
	PATH="\$AKHOME/tools:\$PATH" "\$AKHOME/tools/ksud" boot-patch \
		--module "\$AKHOME/kernelsu.ko" \
		--kmi android17-6.18 \
		--flash "\$@";
};
if ksu_patch --partition init_boot \
	|| { [ -n "\$SLOT" ] && [ -e /dev/block/by-name/init_boot\$SLOT ] && ksu_patch --boot /dev/block/by-name/init_boot\$SLOT; }; then
	ui_print "init_boot patched with SukiSU-Nova LKM";
	if [ "\$ksu_link" ]; then rm -f /dev/block/by-name/init_boot; fi;
else
	abort "Failed to patch init_boot with SukiSU-Nova LKM! boot was flashed; patch init_boot manually.";
fi;
## end init_boot install
EOF

rm -f "$OUT"
(cd "$Z" && zip -r9 -q -X "$OUT" .)
echo "build_ak3: $(basename "$OUT") $(stat -c %s "$OUT") bytes, Linux $REL, AnyKernel3 $(git -C "$AK" rev-parse --short HEAD 2>/dev/null || echo ?), arm64 tools $(git -C "$AK64" rev-parse --short HEAD 2>/dev/null || echo ?) (Magisk ${v64:-?})"
