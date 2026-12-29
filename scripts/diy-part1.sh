#!/bin/bash
set -euo pipefail

REPO_ROOT="${1:-$GITHUB_WORKSPACE}"

echo "=== [diy-part1] Adding QModem (pinned cf4185d) and PassWall feeds ==="
cat >> feeds.conf.default << 'EOF'
src-git qmodem https://github.com/FUjr/QModem.git^cf4185da37e4b4c55d91508b359baaccb0ed8a86
src-git passwall_packages https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git;main
src-git passwall https://github.com/Openwrt-Passwall/openwrt-passwall.git;main
EOF

echo "=== [diy-part1] Cloning Argon theme and config packages ==="
rm -rf package/luci-theme-argon package/luci-app-argon-config
git clone --depth=1 -b master https://github.com/jerrykuku/luci-theme-argon.git package/luci-theme-argon
git clone --depth=1 -b master https://github.com/jerrykuku/luci-app-argon-config.git package/luci-app-argon-config

echo "=== [diy-part1] Injecting R652 (AlwayLink M01K43/M01K44) DTS ==="
cp -f "$REPO_ROOT/dts/mt7981b-alwaylink-m01k43.dts" target/linux/mediatek/dts/mt7981b-alwaylink-m01k43.dts

echo "=== [diy-part1] Registering alwaylink_m01k43 in target/linux/mediatek/image/filogic.mk ==="
if ! grep -q "define Device/alwaylink_m01k43" target/linux/mediatek/image/filogic.mk; then
cat >> target/linux/mediatek/image/filogic.mk << 'EOF'

define Device/alwaylink_m01k43
  DEVICE_VENDOR := AlwayLink
  DEVICE_MODEL := M01K43
  DEVICE_ALT0_VENDOR := PLERY
  DEVICE_ALT0_MODEL := R652
  DEVICE_DTS := mt7981b-alwaylink-m01k43
  DEVICE_DTS_DIR := ../dts
  DEVICE_PACKAGES := kmod-mt7915e kmod-mt7981-firmware mt7981-wo-firmware \
    kmod-usb3 kmod-usb-serial-option kmod-usb-net-cdc-ncm kmod-usb-net-cdc-ether \
    kmod-usb-net-rndis kmod-usb-net-qmi-wwan kmod-phy-realtek uboot-envtools
  KERNEL_IN_UBI := 1
  UBINIZE_OPTS := -E 5
  BLOCKSIZE := 128k
  PAGESIZE := 2048
  IMAGE_SIZE := 57344k
  IMAGES += factory.bin
  IMAGE/factory.bin := append-ubi | check-size $$(IMAGE_SIZE)
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
endef
TARGET_DEVICES += alwaylink_m01k43
EOF
fi

echo "=== [diy-part1] Registering alwaylink,m01k43 in 02_network ==="
NET_FILE="target/linux/mediatek/filogic/base-files/etc/board.d/02_network"
if ! grep -q "alwaylink,m01k43" "$NET_FILE"; then
  python3 - "$NET_FILE" << 'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()
marker = 'mediatek_setup_interfaces()'
start = s.find(marker)
idx = -1
for pat in ('case $board in', 'case "$board" in', 'case "$1" in', 'case $1 in'):
    pos = s.find(pat, start)
    if pos != -1:
        idx = pos
        break
if idx == -1:
    raise SystemExit("Could not locate case block in 02_network")
insert_pos = s.find('\n', idx) + 1
entry = '\talwaylink,m01k43)\n\t\tucidef_set_interfaces_lan_wan "lan1 lan2 lan3 lan4" wan\n\t\t;;\n'
s = s[:insert_pos] + entry + s[insert_pos:]
open(p, "w", encoding="utf-8").write(s)
PYEOF
fi

echo "=== [diy-part1] Registering alwaylink,m01k43 in 01_leds ==="
LED_FILE="target/linux/mediatek/filogic/base-files/etc/board.d/01_leds"
if ! grep -q "alwaylink,m01k43" "$LED_FILE"; then
  python3 - "$LED_FILE" << 'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()
idx = s.find('case $board in')
if idx == -1:
    idx = s.find('case "$board" in')
if idx == -1:
    raise SystemExit("Could not locate case block in 01_leds")
insert_pos = s.find('\n', idx) + 1
entry = '''alwaylink,m01k43)
\tucidef_set_led_default "status_blue" "STATUS_BLUE" "blue:status" "1"
\tucidef_set_led_default "wifi" "WIFI" "blue:wlan" "1"
\tucidef_set_led_netdev "wan" "WAN" "blue:wan" "wan" "link tx rx"
\tucidef_set_led_netdev "lan2" "LAN2" "blue:lan-2" "lan2" "link tx rx"
\tucidef_set_led_netdev "lan3" "LAN3" "blue:lan-3" "lan3" "link tx rx"
\t;;
'''
s = s[:insert_pos] + entry + s[insert_pos:]
open(p, "w", encoding="utf-8").write(s)
PYEOF
fi

echo "=== [diy-part1] Registering alwaylink,m01k43 in lib/upgrade/platform.sh (dual-slot ubi2:kernel sync + checked upgrade) ==="
UPGRADE_FILE="target/linux/mediatek/filogic/base-files/lib/upgrade/platform.sh"
if ! grep -q "alwaylink,m01k43" "$UPGRADE_FILE"; then
  python3 - "$UPGRADE_FILE" << 'PYEOF'
import sys
p = sys.argv[1]
s = open(p, "r", encoding="utf-8").read()

ramfs_anchor = "RAMFS_COPY_BIN='fitblk'"
if ramfs_anchor in s:
    s = s.replace(ramfs_anchor, "RAMFS_COPY_BIN='fitblk ubirsvol sha256sum head tr'", 1)
elif "RAMFS_COPY_BIN=" in s:
    idx_r = s.find("RAMFS_COPY_BIN=")
    eol_r = s.find("\n", idx_r)
    s = s[:eol_r + 1] + 'RAMFS_COPY_BIN="${RAMFS_COPY_BIN:+$RAMFS_COPY_BIN }ubirsvol sha256sum head tr"\n' + s[eol_r + 1:]
else:
    s = "RAMFS_COPY_BIN='ubirsvol sha256sum head tr'\n" + s

helper_fns = r'''alwaylink_m01k43_sync_ubi2_kernel() {
	local kfile="$1" klen="$2" ksha="$3"
	local dev_root="${R652_UPGRADE_DEV_ROOT:-/dev}"
	local sys_ubi="${R652_UPGRADE_SYS_UBI:-/sys/class/ubi}"
	local ubi2_mtd="$(find_mtd_index "ubi2")"

	if [ -z "$ubi2_mtd" ]; then
		echo "alwaylink,m01k43: ubi2 partition not present; skipping secondary kernel sync"
		return 0
	fi

	local ubi2_dev="$(nand_find_ubi "ubi2")"
	local attached_here=0
	if [ -z "$ubi2_dev" ]; then
		if ! ubiattach -m "$ubi2_mtd"; then
			echo "alwaylink,m01k43: failed to attach ubi2 (mtd${ubi2_mtd}); aborting before touching primary ubi"
			return 1
		fi
		attached_here=1
		ubi2_dev="$(nand_find_ubi "ubi2")"
		if [ -z "$ubi2_dev" ]; then
			echo "alwaylink,m01k43: could not locate UBI device for ubi2 after attach"
			ubidetach -m "$ubi2_mtd" 2>/dev/null || :
			return 1
		fi
	fi

	local leb_size="$(cat "${sys_ubi}/${ubi2_dev}/eraseblock_size" 2>/dev/null)"
	case "$leb_size" in ''|*[!0-9]*|0)
		echo "alwaylink,m01k43: invalid eraseblock_size on ${ubi2_dev}"
		[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
		return 1
		;;
	esac
	local need_lebs=$(( (klen + leb_size - 1) / leb_size ))
	local need_bytes=$(( need_lebs * leb_size ))

	local kvol="$(nand_find_volume "$ubi2_dev" "kernel")"
	local cur_lebs=0
	if [ -n "$kvol" ]; then
		cur_lebs="$(cat "${sys_ubi}/${kvol}/reserved_ebs" 2>/dev/null || echo 0)"
	fi

	if [ -z "$kvol" ] || [ "$need_lebs" -gt "$cur_lebs" ]; then
		local avail_lebs="$(cat "${sys_ubi}/${ubi2_dev}/avail_eraseblocks" 2>/dev/null || echo 0)"
		local deficit=$(( need_lebs - cur_lebs - avail_lebs ))
		if [ "$deficit" -gt 0 ]; then
			echo "alwaylink,m01k43: insufficient free LEBs on ubi2 for kernel (${need_lebs} needed, ${cur_lebs} current, ${avail_lebs} free); refusing to shrink ubi2:rootfs_data and aborting before touching primary ubi"
			[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
			return 1
		fi
		if [ -z "$kvol" ]; then
			if ! ubimkvol "${dev_root}/${ubi2_dev}" -N kernel -s "$need_bytes"; then
				echo "alwaylink,m01k43: failed to create ubi2:kernel volume"
				[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
				return 1
			fi
			kvol="$(nand_find_volume "$ubi2_dev" "kernel")"
		else
			if ! ubirsvol "${dev_root}/${ubi2_dev}" -N kernel -s "$need_bytes"; then
				echo "alwaylink,m01k43: failed to resize ubi2:kernel volume to ${need_bytes} bytes"
				[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
				return 1
			fi
		fi
	fi

	if [ -z "$kvol" ] || { [ ! -c "${dev_root}/${kvol}" ] && ! { [ -n "${R652_UPGRADE_TEST:-}" ] && [ -e "${dev_root}/${kvol}" ]; }; }; then
		echo "alwaylink,m01k43: missing ${dev_root}/${kvol} device node for ubi2:kernel"
		[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
		return 1
	fi

	if ! ubiupdatevol "${dev_root}/${kvol}" "$kfile"; then
		echo "alwaylink,m01k43: ubiupdatevol failed on ubi2:kernel (${dev_root}/${kvol})"
		[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
		return 1
	fi

	local vsha="$(head -c "$klen" "${dev_root}/${kvol}" 2>/dev/null | sha256sum | awk '{print $1}')"
	if [ "$vsha" != "$ksha" ]; then
		echo "alwaylink,m01k43: ubi2:kernel readback SHA256 mismatch (expected ${ksha}, got ${vsha})"
		[ "$attached_here" = 1 ] && ubidetach -m "$ubi2_mtd" 2>/dev/null || :
		return 1
	fi

	if ! nand_detach_ubi "ubi2" || [ -n "$(nand_find_ubi "ubi2")" ]; then
		echo "alwaylink,m01k43: failed to cleanly detach ubi2 after kernel sync"
		return 1
	fi

	echo "alwaylink,m01k43: ubi2:kernel synchronized and verified (bytes=${klen}, sha256=${ksha})"
	return 0
}

alwaylink_m01k43_do_upgrade() {
	local tar_file="$1"
	local dev_root="${R652_UPGRADE_DEV_ROOT:-/dev}"
	local tmp_root="${R652_UPGRADE_TMP_ROOT:-/tmp}"
	local cmd="$(identify_if_gzip "$tar_file")cat"
	local ktmp="${tmp_root}/r652_upg_kernel.bin"
	local errflag="${tmp_root}/r652_upg_tar.err"

	sync
	rm -f "$ktmp" "$errflag"

	if [ -z "$(find_mtd_index "ubi")" ]; then
		echo "alwaylink,m01k43: primary ubi partition not found"
		nand_do_upgrade_failed
		return 1
	fi

	local file_type="$(identify "$tar_file" "$cmd" "")"
	case "$file_type" in
	fit|ubi|ubifs)
		echo "alwaylink,m01k43: refusing non-tar image (${file_type}); expected sysupgrade tar"
		nand_do_upgrade_failed
		return 1
		;;
	esac

	if ! nand_verify_tar_file "$tar_file" "$cmd"; then
		nand_do_upgrade_failed
		return 1
	fi

	local board_dir="$($cmd < "$tar_file" | tar tf - 2>/dev/null | grep -m 1 '^sysupgrade-.*/$')"
	board_dir="${board_dir%/}"
	if [ -z "$board_dir" ]; then
		echo "alwaylink,m01k43: missing sysupgrade-* directory in archive"
		nand_do_upgrade_failed
		return 1
	fi

	if ! ( $cmd < "$tar_file" || { echo cmd > "$errflag"; exit 1; } ) | tar xOf - "$board_dir/kernel" > "$ktmp" 2>/dev/null || \
	   [ -e "$errflag" ] || [ ! -s "$ktmp" ]; then
		echo "alwaylink,m01k43: failed to extract ${board_dir}/kernel"
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi
	local kernel_length="$(wc -c < "$ktmp" | tr -d '[:space:]')"
	local expected_ksha="$(sha256sum "$ktmp" | awk '{print $1}')"

	local rootfs_length="$( ( ( $cmd < "$tar_file" || { echo cmd > "$errflag"; exit 1; } ) | ( tar xOf - "$board_dir/root" 2>/dev/null || { echo tar > "$errflag"; exit 1; } ) ) | wc -c | tr -d '[:space:]' )"
	if [ -e "$errflag" ] || [ -z "$rootfs_length" ] || [ "$rootfs_length" -le 0 ] 2>/dev/null; then
		echo "alwaylink,m01k43: failed to read ${board_dir}/root or empty rootfs"
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi
	local expected_rsha="$( ( ( $cmd < "$tar_file" || { echo cmd > "$errflag"; exit 1; } ) | ( tar xOf - "$board_dir/root" 2>/dev/null || { echo tar > "$errflag"; exit 1; } ) ) | sha256sum | awk '{print $1}' )"
	if [ -e "$errflag" ] || [ -z "$expected_rsha" ]; then
		echo "alwaylink,m01k43: failed to compute SHA256 for ${board_dir}/root"
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi
	local rootfs_type="$(identify_tar "$tar_file" "$cmd" "$board_dir/root")"

	# 1. Update & verify ubi2:kernel ONLY (leaves ubi2:rootfs intact and primary ubi untouched on failure)
	if ! alwaylink_m01k43_sync_ubi2_kernel "$ktmp" "$kernel_length" "$expected_ksha"; then
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi

	# 2. Checked primary ubi upgrade (fixes upstream nand_upgrade_tar ignoring ubiupdatevol exit status)
	CI_UBIPART="ubi"
	CI_KERNPART="kernel"
	CI_ROOTPART="rootfs"
	if ! nand_upgrade_prepare_ubi "$rootfs_length" "$rootfs_type" "$kernel_length" 0; then
		echo "alwaylink,m01k43: nand_upgrade_prepare_ubi failed on primary ubi"
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi

	local ubi_dev="$(nand_find_ubi "ubi")"
	local kern_ubivol="" root_ubivol=""
	if [ -n "$ubi_dev" ]; then
		kern_ubivol="$(nand_find_volume "$ubi_dev" "$CI_KERNPART")"
		root_ubivol="$(nand_find_volume "$ubi_dev" "$CI_ROOTPART")"
	fi
	if [ -z "$ubi_dev" ] || [ -z "$kern_ubivol" ] || [ -z "$root_ubivol" ] || \
	   { [ ! -c "${dev_root}/${kern_ubivol}" ] && ! { [ -n "${R652_UPGRADE_TEST:-}" ] && [ -e "${dev_root}/${kern_ubivol}" ]; }; } || \
	   { [ ! -c "${dev_root}/${root_ubivol}" ] && ! { [ -n "${R652_UPGRADE_TEST:-}" ] && [ -e "${dev_root}/${root_ubivol}" ]; }; }; then
		echo "alwaylink,m01k43: missing primary ubi volume nodes after prepare"
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi

	if ! ubiupdatevol "${dev_root}/${kern_ubivol}" "$ktmp"; then
		echo "alwaylink,m01k43: ubiupdatevol failed on primary ubi:kernel (${dev_root}/${kern_ubivol})"
		rm -f "$ktmp" "$errflag"
		nand_do_upgrade_failed
		return 1
	fi
	rm -f "$ktmp"
	local pri_ksha="$(head -c "$kernel_length" "${dev_root}/${kern_ubivol}" 2>/dev/null | sha256sum | awk '{print $1}')"
	if [ "$pri_ksha" != "$expected_ksha" ]; then
		echo "alwaylink,m01k43: primary ubi:kernel readback SHA256 mismatch (expected ${expected_ksha}, got ${pri_ksha})"
		rm -f "$errflag"
		nand_do_upgrade_failed
		return 1
	fi

	if ! ( ( $cmd < "$tar_file" || { echo cmd > "$errflag"; exit 1; } ) | ( tar xOf - "$board_dir/root" 2>/dev/null || { echo tar > "$errflag"; exit 1; } ) ) | \
	     ubiupdatevol "${dev_root}/${root_ubivol}" -s "$rootfs_length" - || [ -e "$errflag" ]; then
		echo "alwaylink,m01k43: ubiupdatevol failed on primary ubi:rootfs (${dev_root}/${root_ubivol})"
		rm -f "$errflag"
		nand_do_upgrade_failed
		return 1
	fi
	local pri_rsha="$(head -c "$rootfs_length" "${dev_root}/${root_ubivol}" 2>/dev/null | sha256sum | awk '{print $1}')"
	if [ "$pri_rsha" != "$expected_rsha" ]; then
		echo "alwaylink,m01k43: primary ubi:rootfs readback SHA256 mismatch (expected ${expected_rsha}, got ${pri_rsha})"
		rm -f "$errflag"
		nand_do_upgrade_failed
		return 1
	fi

	rm -f "$errflag"
	nand_do_upgrade_success
}

'''

marker = 'platform_do_upgrade() {'
start = s.find(marker)
if start == -1:
    raise SystemExit("Could not locate platform_do_upgrade() in platform.sh")
s = s[:start] + helper_fns + s[start:]

start = s.find(marker)
idx = s.find('case "$board" in', start)
if idx == -1:
    idx = s.find('case $board in', start)
if idx == -1:
    raise SystemExit("Could not locate case block in platform_do_upgrade()")
insert_pos = s.find('\n', idx) + 1
entry = '''\talwaylink,m01k43)
\t\talwaylink_m01k43_do_upgrade "$1"
\t\t;;
'''
s = s[:insert_pos] + entry + s[insert_pos:]
open(p, "w", encoding="utf-8").write(s)
PYEOF
fi

echo "=== [diy-part1] Done ==="
