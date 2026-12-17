#!/bin/bash
set -euo pipefail

REPO_ROOT="${1:-$GITHUB_WORKSPACE}"

echo "=== [diy-part2] Installing custom files overlay (LED daemon, top LED toggle, Chinese defaults) ==="
mkdir -p files/usr/bin files/etc/init.d files/etc/rc.button files/etc/uci-defaults

if [ -d "$REPO_ROOT/files" ]; then
  cp -a "$REPO_ROOT/files/." files/
else
  cat > files/usr/bin/r652-led-daemon << 'LEDEOF'
#!/bin/sh
# R652 (M01K43/M01K44) LED status daemon
# Top status LED: blue:status (GPIO 5) + red:status-1 (GPIO 6), toggleable via Alive LED Switch (GPIO 7)
# 4G/5G signal LEDs: 5G Blue (GPIO 11), 5G Yellow (GPIO 12), 4G Blue (GPIO 13), 4G Yellow (GPIO 10)

LED_BASE="/sys/class/leds"
LED_TOP_BLUE="$LED_BASE/blue:status"
LED_TOP_RED="$LED_BASE/red:status-1"
LED_4G_YELLOW="$LED_BASE/yellow:indicator-0"
LED_5G_BLUE="$LED_BASE/blue:indicator-1"
LED_5G_YELLOW="$LED_BASE/yellow:indicator-2"
LED_4G_BLUE="$LED_BASE/blue:indicator-3"

TOP_STATE_FILE="/etc/r652_top_led_off"
INTERVAL="${1:-15}"

set_led() {
	local dir="$1" val="$2"
	[ -d "$dir" ] || return 0
	echo none > "$dir/trigger" 2>/dev/null
	echo "$val" > "$dir/brightness" 2>/dev/null
}

set_top_led() {
	local mode="$1"
	if [ -f "$TOP_STATE_FILE" ]; then
		set_led "$LED_TOP_BLUE" 0
		set_led "$LED_TOP_RED" 0
		return 0
	fi
	case "$mode" in
	online)
		set_led "$LED_TOP_BLUE" 1
		set_led "$LED_TOP_RED" 0
		;;
	connecting)
		set_led "$LED_TOP_BLUE" 1
		set_led "$LED_TOP_RED" 1
		;;
	*)
		set_led "$LED_TOP_BLUE" 0
		set_led "$LED_TOP_RED" 1
		;;
	esac
}

set_signal_leds() {
	local rat="$1" rsrp="$2"
	set_led "$LED_4G_BLUE" 0
	set_led "$LED_4G_YELLOW" 0
	set_led "$LED_5G_BLUE" 0
	set_led "$LED_5G_YELLOW" 0

	case "$rat" in
	5G)
		if [ -n "$rsrp" ] && [ "$rsrp" -ge -95 ] 2>/dev/null; then
			set_led "$LED_5G_BLUE" 1
		else
			set_led "$LED_5G_YELLOW" 1
		fi
		;;
	4G)
		if [ -n "$rsrp" ] && [ "$rsrp" -ge -95 ] 2>/dev/null; then
			set_led "$LED_4G_BLUE" 1
		else
			set_led "$LED_4G_YELLOW" 1
		fi
		;;
	esac
}

find_at_port() {
	local p
	p="$(uci -q get qmodem.@modem-device[0].at_port 2>/dev/null)"
	[ -c "$p" ] && { echo "$p"; return 0; }
	for p in /dev/ttyUSB2 /dev/ttyUSB3 /dev/ttyUSB1; do
		[ -c "$p" ] && { echo "$p"; return 0; }
	done
	return 1
}

query_servingcell() {
	local port="$1" out=""
	[ -c "$port" ] || return 1
	if command -v sms_tool >/dev/null 2>&1; then
		out="$(sms_tool -d "$port" at 'AT+QENG="servingcell"' 2>/dev/null)"
	elif command -v at_tool >/dev/null 2>&1; then
		out="$(at_tool -d "$port" -c 'AT+QENG="servingcell"' 2>/dev/null)"
	fi
	printf '%s\n' "$out"
}

check_online() {
	if ip -4 route show default 2>/dev/null | grep -q 'via\|dev'; then
		if ping -c 1 -W 1 223.5.5.5 >/dev/null 2>&1 || ping -c 1 -W 1 119.29.29.29 >/dev/null 2>&1; then
			echo "online"
		else
			echo "connecting"
		fi
	else
		echo "offline"
	fi
}

while true; do
	net_state="$(check_online)"
	set_top_led "$net_state"

	at_port="$(find_at_port)"
	if [ -n "$at_port" ]; then
		raw="$(query_servingcell "$at_port")"
		if echo "$raw" | grep -qiE 'NR5G-SA|NR5G-NSA'; then
			rsrp="$(echo "$raw" | grep -i 'NR5G' | head -n 1 | tr -d '"' | awk -F',' '{if ($3=="NR5G-SA") print $13; else print $5}' | tr -dc '0-9-')"
			set_signal_leds "5G" "$rsrp"
		elif echo "$raw" | grep -qi 'LTE'; then
			rsrp="$(echo "$raw" | grep -i 'LTE' | head -n 1 | tr -d '"' | awk -F',' '{print $14}' | tr -dc '0-9-')"
			set_signal_leds "4G" "$rsrp"
		else
			set_signal_leds "NONE" ""
		fi
	else
		set_signal_leds "NONE" ""
	fi

	sleep "$INTERVAL"
done
LEDEOF

  cat > files/etc/init.d/r652-led << 'INITEOF'
#!/bin/sh /etc/rc.common

START=98
STOP=10
USE_PROCD=1

start_service() {
	procd_open_instance
	procd_set_param command /usr/bin/r652-led-daemon 15
	procd_set_param respawn 3600 5 5
	procd_close_instance
}
INITEOF

  cat > files/etc/rc.button/rfkill << 'BTNEOF'
#!/bin/sh
# Alive LED Switch (GPIO 7, KEY_RFKILL) -> Toggle top status LED on/off (night mode)

[ "$ACTION" = "released" ] || exit 0

TOP_STATE_FILE="/etc/r652_top_led_off"
LED_TOP_BLUE="/sys/class/leds/blue:status"
LED_TOP_RED="/sys/class/leds/red:status-1"

if [ -f "$TOP_STATE_FILE" ]; then
	rm -f "$TOP_STATE_FILE"
	[ -d "$LED_TOP_BLUE" ] && echo 1 > "$LED_TOP_BLUE/brightness" 2>/dev/null
	logger -t r652-led "Top status LED enabled by Alive LED Switch"
else
	touch "$TOP_STATE_FILE"
	[ -d "$LED_TOP_BLUE" ] && echo 0 > "$LED_TOP_BLUE/brightness" 2>/dev/null
	[ -d "$LED_TOP_RED" ] && echo 0 > "$LED_TOP_RED/brightness" 2>/dev/null
	logger -t r652-led "Top status LED disabled (night mode) by Alive LED Switch"
fi

exit 0
BTNEOF

  cat > files/etc/uci-defaults/99-r652-defaults << 'UCIEOF'
#!/bin/sh
uci -q set luci.main.lang='zh_cn'
uci -q commit luci

uci -q set system.@system[0].hostname='R652'
uci -q set system.@system[0].zonename='Asia/Shanghai'
uci -q set system.@system[0].timezone='CST-8'
uci -q commit system

uci -q set firewall.@defaults[0].flow_offloading='1'
uci -q set firewall.@defaults[0].flow_offloading_hw='1'
uci -q commit firewall

chmod +x /usr/bin/r652-led-daemon /etc/init.d/r652-led /etc/rc.button/rfkill 2>/dev/null
/etc/init.d/r652-led enable 2>/dev/null
exit 0
UCIEOF
fi

chmod +x files/usr/bin/r652-led-daemon files/etc/init.d/r652-led files/etc/rc.button/rfkill files/etc/uci-defaults/99-r652-defaults

echo "=== [diy-part2] Ensuring QModem menu & Chinese translation ==="
QMODEM_LUCI_DIR="$(find feeds/qmodem package/feeds/qmodem -maxdepth 3 -type d -name 'luci-app-qmodem*' 2>/dev/null | head -n 1 || true)"
if [ -n "$QMODEM_LUCI_DIR" ]; then
  echo "Found QModem LuCI dir: $QMODEM_LUCI_DIR"
  for po in $(find "$QMODEM_LUCI_DIR" -path '*/po/zh_Hans/*.po' 2>/dev/null); do
    echo "Checking QModem zh_Hans PO: $po"
    if ! grep -q 'msgid "Modem"' "$po"; then
      printf '\nmsgid "Modem"\nmsgstr "5G模组"\n' >> "$po"
    fi
    if ! grep -q 'msgid "QModem"' "$po"; then
      printf '\nmsgid "QModem"\nmsgstr "5G模组"\n' >> "$po"
    fi
  done
fi

echo "=== [diy-part2] Checking non-blocking AT+QSCAN guard for Quectel modems in QModem ==="
python3 - << 'PYEOF'
import os, re
hits = []
for root_dir in ("feeds/qmodem", "package/feeds/qmodem"):
    if not os.path.isdir(root_dir):
        continue
    for dirpath, _, filenames in os.walk(root_dir):
        for fn in filenames:
            p = os.path.join(dirpath, fn)
            try:
                txt = open(p, "r", encoding="utf-8", errors="ignore").read()
            except Exception:
                continue
            if "QSCAN" in txt:
                hits.append(p)
                new_txt = re.sub(r'(sms_tool\b[^\n]*?-t\s+)(\d+)([^\n]*QSCAN)', lambda m: m.group(1) + str(max(int(m.group(2)), 120)) + m.group(3), txt)
                if new_txt != txt:
                    open(p, "w", encoding="utf-8").write(new_txt)
                    print(f"Patched QSCAN timeout in: {p}")
print(f"QSCAN references scanned: {len(hits)}")
PYEOF

echo "=== [diy-part2] Done ==="
