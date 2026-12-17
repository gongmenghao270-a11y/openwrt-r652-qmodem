# /lib/upgrade/platform.sh -- stock-firmware -> ImmortalWrt/OpenWrt helper (RAM-only)
# For PLERY R652 V1.2 / AlwayLink M01K43 (MT7981B, 128MB SPI-NAND + 4MB SPI-NOR)
# Only writes NAND UBI slots mtd8 ("ubi") and mtd9 ("ubi2"); NEVER touches 4MB SPI-NOR (BL2/Factory/FIP/ledeinfo).

RAMFS_COPY_BIN='mkfs.f2fs blkid blockdev fw_printenv fw_setenv dmsetup'
RAMFS_COPY_DATA="/etc/fw_env.config /var/lock/fw_printenv.lock"

PART_NAME=firmware

snand_do_upgrade() {
	local img="$1"

	ubidetach -m 8
	ubiformat /dev/mtd8 -y -f "$img" || exit 1

	ubidetach -m 9
	ubiformat /dev/mtd9 -y -f "$img" || exit 1
}

platform_do_upgrade() {
	if grep -q ubi2 /proc/mtd; then
		snand_do_upgrade "$1"
	else
		echo "ERROR: ubi2 partition not found; aborting for safety!" >&2
		exit 1
	fi
}

platform_check_image() {
	return 0
}
