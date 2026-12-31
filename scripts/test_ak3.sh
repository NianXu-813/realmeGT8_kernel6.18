#!/bin/bash
# test_ak3.sh <AnyKernel3 zip> <boot image> [boot image...]: flash the zip onto a fake boot partition
# holding each image, with the zip's own update steps (its anykernel.sh, ak3-core.sh and arm64
# magiskboot; on an x86 host through qemu-user's binfmt), then check the partition: the zip's kernel in
# it, the header otherwise the image's own, and its AVB footer's properties (the security patch level
# the keystore sees) unchanged.
#
# Without an image it makes a stock-like one: a header-v4 boot with only a kernel (as GKI's) and an AVB
# footer with a ROM's boot properties, signed with AOSP's test key. avbtool and the key are the pinned
# ones (scripts/build_bootimg.sh). What differs from a phone: the partition is a file (ak3-core's block
# detection takes a path; its "dd if=/dev/zero" fill is bounded to the partition's size), getprop answers
# as the phone in Android (slot _a, SM8750), and the shell is the host's bash.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
ZIP=$(realpath "${1:?usage: test_ak3.sh <zip> [boot image...]}"); shift
PART=$((96 * 1024 * 1024))
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
AVB_REV=761178607206f4cb2af79ed9eec52d8cbd814adb
get() {	# get <path in platform/external/avb> <sha256> <out>
	local c=$ROOT/out/boot/avb/$(basename "$1")
	if [ "$(sha256sum "$c" 2>/dev/null | cut -d' ' -f1)" = "$2" ]; then cp "$c" "$3"; return; fi
	curl -fsSL --retry 5 "https://android.googlesource.com/platform/external/avb/+/$AVB_REV/$1?format=TEXT" | base64 -d > "$3"
	[ "$(sha256sum "$3" | cut -d' ' -f1)" = "$2" ] || { echo "test_ak3: $1: not the pinned file"; exit 1; }
}
get avbtool.py e5a664a38db623da00f080219bc0ee60a640a9dc4a872803616fae4938ac749b "$T/avbtool.py"
get test/data/testkey_rsa4096.pem 6a224754880a57ab9cbd308267cd157d94cf05a1c8cb851aec4090e045d24121 "$T/key.pem"
avb() { python3 "$T/avbtool.py" "$@"; }
props() { avb info_image --image "$1" | grep -E '^ *Prop: '; }

imgs=("$@")
if [ ${#imgs[@]} = 0 ]; then
	# a stock-like boot: a raw "6.6" kernel only, header v4, the footer a ROM's boot carries
	{ printf 'Linux version 6.6.118-android15-8-stocklike (test_ak3)\n'; head -c 30000000 /dev/urandom; } > "$T/k66"
	python3 "$ROOT/src/mkbootimg/mkbootimg.py" --header_version 4 --kernel "$T/k66" -o "$T/stocklike.img"
	avb add_hash_footer --image "$T/stocklike.img" --partition_name boot --partition_size "$PART" \
		--algorithm SHA256_RSA4096 --key "$T/key.pem" \
		--prop com.android.build.boot.os_version:15 \
		--prop com.android.build.boot.fingerprint:qti/sun/sun:15/AP3A.240617.008/1700000000000:user/release-keys \
		--prop com.android.build.boot.security_patch:2025-01-01
	imgs=("$T/stocklike.img")
fi

mkdir -p "$T/zipx" && (cd "$T/zipx" && unzip -q "$ZIP")
ZK=$T/zipx/Image
[ -f "$ZK" ] || { echo "test_ak3: no Image in the zip"; exit 1; }
fail=
for img in "${imgs[@]}"; do
	name=$(basename "$img")
	[ "$(stat -c %s "$img")" = "$PART" ] || { echo "test_ak3: $name: not a whole 96 MB boot partition"; fail=1; continue; }
	A=$T/ak && rm -rf "$A" && mkdir -p "$A/bin" "$T/dev" && (cd "$A" && unzip -q "$ZIP")
	cp "$img" "$T/dev/boot_a"
	# the zip's anykernel.sh with the partition as a path, and ak3-core.sh taking any absolute path
	sed -i "s|^BLOCK=boot;|BLOCK=$T/dev/boot;|" "$A/anykernel.sh"
	sed -i 's|^    /dev/\*)$|    /*)|' "$A/tools/ak3-core.sh"
	# recovery/TWRP: no ro.boot.* getprop; the slot comes from bootconfig (/proc/bootconfig here a file)
	sed -i "s|/proc/bootconfig|$T/bootconfig|g" "$A/tools/ak3-core.sh"
	grep -q "^BLOCK=$T/dev/boot;" "$A/anykernel.sh" && grep -q '^    /\*)$' "$A/tools/ak3-core.sh" \
		&& grep -q "$T/bootconfig" "$A/tools/ak3-core.sh" \
		|| { echo "test_ak3: the zip's scripts changed shape (BLOCK=boot, ak3-core's /dev/* case and bootconfig)"; exit 1; }
	printf 'androidboot.hardware = "qcom"\nandroidboot.slot_suffix = "_a"\n' > "$T/bootconfig"
	# the LKM step: ksud is an arm64 Android binary patching the phone's init_boot (--flash). Here a stub
	# records the arguments it was called with, and the zip's kernelsu.ko is checked
	[ -s "$A/kernelsu.ko" ] || { echo "test_ak3: $name: FAIL: the zip has no kernelsu.ko"; fail=1; continue; }
	# unsigned: ksuinit rewrites the symbol table before loading it, so a signature could not verify
	# and module_sig_check() would reject the module (only an unsigned one loads without sig_enforce)
	! grep -q 'Module signature appended' "$A/kernelsu.ko" \
		|| { echo "test_ak3: $name: FAIL: the zip's kernelsu.ko is signed"; fail=1; continue; }
	# arm64 tools on an x86 host: the static ones (magiskboot, busybox) through qemu-aarch64-static,
	# instead of relying on binfmt_misc (see test_ak3.sh's header)
	if [ -x /usr/bin/qemu-aarch64-static ]; then
		for t in magiskboot busybox; do
			[ -f "$A/tools/$t" ] || continue
			mv -f "$A/tools/$t" "$A/tools/$t.arm64"
			printf '#!/bin/sh\nexec /usr/bin/qemu-aarch64-static "%s/%s.arm64" "$@"\n' "$A/tools" "$t" > "$A/tools/$t"
			chmod 755 "$A/tools/$t"
		done
	fi
	mv -f "$A/tools/ksud" "$A/tools/ksud.real" 2>/dev/null || true
	cat > "$A/tools/ksud" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" > "$KSUD_ARGS"
exit 0
EOF
	chmod 755 "$A/tools/ksud"
	rm -f "$T/ksud.args"
	cat > "$T/run.sh" <<'EOF'
set +e
getprop() { case $1 in ro.boot.slot_suffix) [ "$AK3_RECOVERY" ] || echo _a;; ro.soc.model) [ "$AK3_RECOVERY" ] || echo SM8750;; sys.boot_completed) [ "$AK3_RECOVERY" ] || echo 1;; esac; }
dd() {	# the partition is a file: the zero fill stops at its size
	local a ifz= of=
	for a; do case $a in if=/dev/zero) ifz=1;; of=*) of=${a#of=};; esac; done
	if [ "$ifz" ] && [ -f "$of" ]; then head -c "$(stat -c %s "$of")" /dev/zero > "$of.z" && mv -f "$of.z" "$of"; return; fi
	command dd "$@" 2>/dev/null
}
blockdev() { :; }
export -f getprop dd blockdev
cd "$AKHOME"
. ./anykernel.sh
EOF
	bad=
	for mode in boot recovery; do
		cp "$img" "$T/dev/boot_a"
		rm -f "$T/ksud.args"
		rec=; [ "$mode" = recovery ] && rec=1
		# recovery: BOOTMODE=false, no sys.boot_completed, no ro.soc.model (as in TWRP)
		(export AKHOME=$A OUTFD=1 PATH="$A/tools:$PATH" BOOTMODE=$([ "$mode" = boot ] && echo true || echo false) KSUD_ARGS=$T/ksud.args AK3_RECOVERY=$rec; bash "$T/run.sh" 1) > "$T/log" 2>&1 || true
		out=$T/dev/boot_a
		# the result: same size, the zip's kernel, the image's own footer properties and header otherwise
		m_bad=
		[ "$(stat -c %s "$out")" = "$PART" ] || m_bad="the partition is $(stat -c %s "$out") bytes"
		# ksud called as: boot-patch --module <zip>/kernelsu.ko --kmi android17-6.18 --flash --partition init_boot
		[ "$(tr '\n' ' ' < "$T/ksud.args" 2>/dev/null)" = "boot-patch --module $A/kernelsu.ko --kmi android17-6.18 --flash --partition init_boot " ] \
			|| m_bad="${m_bad:+$m_bad; }ksud was not called as expected: $(tr '\n' ' ' < "$T/ksud.args" 2>/dev/null)"
		rm -rf "$T/u0" "$T/u1"
		python3 "$ROOT/src/mkbootimg/unpack_bootimg.py" --boot_img "$img" --out "$T/u0" --format mkbootimg > "$T/h0" 2>/dev/null || true
		python3 "$ROOT/src/mkbootimg/unpack_bootimg.py" --boot_img "$out" --out "$T/u1" --format mkbootimg > "$T/h1" 2>/dev/null \
			|| m_bad="${m_bad:+$m_bad; }the result does not unpack"
		[ -z "$m_bad" ] && { cmp -s "$T/u1/kernel" "$ZK" || m_bad="the kernel is not the zip's"; }
		[ -z "$m_bad" ] && { diff <(sed 's|[^ ]*/u0/|X/|g' "$T/h0") <(sed 's|[^ ]*/u1/|X/|g' "$T/h1") > /dev/null || m_bad="the header changed: $(diff <(sed 's|[^ ]*/u0/|X/|g' "$T/h0") <(sed 's|[^ ]*/u1/|X/|g' "$T/h1") | tr '\n' ' ')"; }
		[ -z "$m_bad" ] && { diff <(props "$img") <(props "$out") > /dev/null 2>&1 || m_bad="the AVB footer's properties changed: $(props "$out" 2>&1 | tr '\n' ' ')"; }
		[ -n "${TEST_AK3_VERBOSE:-}" ] && grep -v '^ *ui_print *$' "$T/log" | sed 's/^/  | /'
		if [ -n "$m_bad" ]; then
			bad="${bad:+$bad; }$mode: $m_bad"
		fi
	done
	if [ -n "$bad" ]; then
		echo "test_ak3: $name: FAIL: $bad"; sed 's/^/  | /' "$T/log" | grep -v '^  | *ui_print *$' | tail -40; fail=1
	else
		echo "test_ak3: $name: ok (boot and recovery: kernel replaced, ksud called, header and footer kept: $(props "$T/dev/boot_a" | sed -n "s/.*security_patch -> '\(.*\)'/patch level \1/p"))"
	fi
done
[ -z "$fail" ]
