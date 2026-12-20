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

echo "=== [diy-part1] Done ==="
