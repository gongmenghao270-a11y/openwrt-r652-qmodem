#!/bin/bash
set -euo pipefail

REPO_ROOT="${1:-$GITHUB_WORKSPACE}"

echo "=== [diy-part2] Installing R652 solidified files overlay ==="
mkdir -p files/usr/bin files/etc/init.d files/etc/rc.button files/etc/uci-defaults files/etc/hotplug.d/iface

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
	local primary valid p
	primary="$(uci -q get qmodem.@modem-device[0].at_port 2>/dev/null)"
	valid="$(uci -q get qmodem.@modem-device[0].valid_at_ports 2>/dev/null)"
	for p in $valid; do
		if [ "$p" != "$primary" ] && [ -c "$p" ]; then
			echo "$p"
			return 0
		fi
	done
	[ -c "$primary" ] && { echo "$primary"; return 0; }
	return 1
}

query_servingcell() {
	local port="$1" out=""
	[ -c "$port" ] || return 1
	if command -v tom_modem >/dev/null 2>&1; then
		out="$(tom_modem -u -d "$port" -o a -t 3 -c 'AT+QENG="servingcell"' 2>/dev/null)"
	elif command -v sms_tool >/dev/null 2>&1; then
		out="$(sms_tool -d "$port" -t 3 at 'AT+QENG="servingcell"' 2>/dev/null)"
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

cat > files/etc/hotplug.d/iface/99-r652-ipv6-relay << 'HPEOF'
#!/bin/sh
# Keep native IPv6 Relay active when QModem brings up 2_1v6 (prevents /64 extendprefix conflict)
[ "$ACTION" = "ifup" ] || exit 0
case "$INTERFACE" in
	*v6)
		changed=0
		if [ "$(uci -q get "network.${INTERFACE}.extendprefix")" = "1" ]; then
			uci set "network.${INTERFACE}.extendprefix=0"
			uci commit network
			changed=1
		fi
		base="${INTERFACE%v6}"
		if [ "$(uci -q get "qmodem.${base}.extend_prefix")" = "1" ]; then
			uci set "qmodem.${base}.extend_prefix=0"
			uci commit qmodem
		fi
		if [ "$(uci -q get "dhcp.${INTERFACE}.master")" != "1" ]; then
			uci set "dhcp.${INTERFACE}=dhcp"
			uci set "dhcp.${INTERFACE}.interface=${INTERFACE}"
			uci set "dhcp.${INTERFACE}.master=1"
			uci set "dhcp.${INTERFACE}.ra=relay"
			uci set "dhcp.${INTERFACE}.dhcpv6=relay"
			uci set "dhcp.${INTERFACE}.ndp=relay"
			uci set dhcp.lan.ra='relay'
			uci set dhcp.lan.dhcpv6='relay'
			uci set dhcp.lan.ndp='relay'
			uci commit dhcp
			/etc/init.d/odhcpd restart >/dev/null 2>&1 &
		elif [ "$changed" = "1" ]; then
			/etc/init.d/odhcpd restart >/dev/null 2>&1 &
		fi
		;;
esac
HPEOF

cat > files/etc/uci-defaults/99-r652-defaults << 'UCIEOF'
#!/bin/sh
# Solidified factory-reset defaults for PLERY R652 (AlwayLink M01K43 / M01K44)

# 1. Chinese UI + Default Argon Theme
uci -q set luci.main.lang='zh_cn'
uci -q set luci.main.mediaurlbase='/luci-static/argon'
uci -q set luci.themes.Argon='/luci-static/argon'
uci -q commit luci

# 2. Hostname, Timezone, and Solid-On Wi-Fi LED
uci -q set system.@system[0].hostname='R652'
uci -q set system.@system[0].zonename='Asia/Shanghai'
uci -q set system.@system[0].timezone='CST-8'
uci -q delete system.led_wifi_solid
uci -q set system.led_wifi_solid='led'
uci -q set system.led_wifi_solid.name='WiFi Solid'
uci -q set system.led_wifi_solid.sysfs='blue:wlan'
uci -q set system.led_wifi_solid.trigger='default-on'
uci -q commit system

# 3. Separate 2.4G / 5G SSIDs + CN + 5G HE160 out of the box
if uci -q get wireless.radio0 >/dev/null 2>&1; then
	uci -q set wireless.radio0.country='CN'
	uci -q set wireless.radio0.htmode='HE20'
	uci -q set wireless.radio0.disabled='0'
	uci -q set wireless.default_radio0.ssid='R652-2.4G'
fi
if uci -q get wireless.radio1 >/dev/null 2>&1; then
	uci -q set wireless.radio1.country='CN'
	uci -q set wireless.radio1.channel='36'
	uci -q set wireless.radio1.htmode='HE160'
	uci -q set wireless.radio1.disabled='0'
	uci -q set wireless.default_radio1.ssid='R652-5G'
fi
uci -q commit wireless

# 4. Native IPv6 Relay defaults (for 5G /64 prefix)
uci -q set dhcp.lan.ra='relay'
uci -q set dhcp.lan.dhcpv6='relay'
uci -q set dhcp.lan.ndp='relay'
uci -q set dhcp.2_1v6='dhcp'
uci -q set dhcp.2_1v6.interface='2_1v6'
uci -q set dhcp.2_1v6.master='1'
uci -q set dhcp.2_1v6.ra='relay'
uci -q set dhcp.2_1v6.dhcpv6='relay'
uci -q set dhcp.2_1v6.ndp='relay'
uci -q commit dhcp

# 5. Dual HTTP(80) + HTTPS(443) with EC P-256 self-signed cert
if [ ! -f /etc/uhttpd.crt ] || [ ! -f /etc/uhttpd.key ]; then
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -days 3650 -nodes \
		-keyout /etc/uhttpd.key -out /etc/uhttpd.crt -subj "/CN=R652.lan" 2>/dev/null
fi
uci -q delete uhttpd.main.listen_https
uci -q add_list uhttpd.main.listen_https='0.0.0.0:443'
uci -q add_list uhttpd.main.listen_https='[::]:443'
uci -q set uhttpd.main.redirect_https='0'
uci -q commit uhttpd

# 6. MediaTek MT7981B Software + Hardware Flow Offloading + FullCone
uci -q set firewall.@defaults[0].flow_offloading='1'
uci -q set firewall.@defaults[0].flow_offloading_hw='1'
uci -q set firewall.@defaults[0].fullcone='1'
uci -q commit firewall

# 7. Watchcat domestic ping target (prevent false reboot on unreachable 8.8.8.8 in China)
if uci -q get watchcat.@watchcat[0] >/dev/null 2>&1; then
	uci -q set watchcat.@watchcat[0].pinghosts='223.5.5.5'
	uci -q commit watchcat
fi

# 8. Configure uboot-envtools for 4MB SPI-NOR u-boot-env (mtd1)
printf '/dev/mtd1 0x0 0x10000 0x10000\n' > /etc/fw_env.config

# 9. Enable R652 LED daemon
chmod +x /usr/bin/r652-led-daemon /etc/init.d/r652-led /etc/rc.button/rfkill /etc/hotplug.d/iface/99-r652-ipv6-relay 2>/dev/null
/etc/init.d/r652-led enable 2>/dev/null
exit 0
UCIEOF

chmod +x files/usr/bin/r652-led-daemon files/etc/init.d/r652-led files/etc/rc.button/rfkill files/etc/hotplug.d/iface/99-r652-ipv6-relay files/etc/uci-defaults/99-r652-defaults

echo "=== [diy-part2] Ensuring QModem menu Chinese translation ==="
QMODEM_LUCI_DIR="$(find feeds/qmodem package/feeds/qmodem -maxdepth 3 -type d -name 'luci-app-qmodem*' 2>/dev/null | head -n 1 || true)"
if [ -n "$QMODEM_LUCI_DIR" ]; then
  echo "Found QModem LuCI dir: $QMODEM_LUCI_DIR"
  for po in $(find "$QMODEM_LUCI_DIR" -path '*/po/zh_Hans/*.po' 2>/dev/null); do
    if ! grep -q 'msgid "Modem"' "$po"; then
      printf '\nmsgid "Modem"\nmsgstr "5G模组"\n' >> "$po"
    fi
    if ! grep -q 'msgid "QModem"' "$po"; then
      printf '\nmsgid "QModem"\nmsgstr "5G模组"\n' >> "$po"
    fi
  done
fi

echo "=== [diy-part2] Solidifying QModem Unisoc neighborcell (servingcell top + band/scs, NO AT+QSCAN) and UI highlight ==="
python3 - << 'PYEOF'
import os, glob

# 1. Patch quectel.sh get_neighborcell_unisoc
qsh_list = glob.glob("feeds/qmodem/**/quectel.sh", recursive=True)
if not qsh_list:
    raise SystemExit("ERROR: quectel.sh not found in feeds/qmodem")

new_unisoc_fn = r'''nr_arfcn_to_band_scs(){
    local a="$1"
    local b="" s="1"
    if [ -n "$a" ] && [ "$a" -eq "$a" ] 2>/dev/null; then
        if [ "$a" -ge 151600 ] && [ "$a" -le 160600 ]; then
            b="28"; s="0"
        elif [ "$a" -ge 422000 ] && [ "$a" -le 434000 ]; then
            b="1"; s="0"
        elif [ "$a" -ge 499200 ] && [ "$a" -le 537999 ]; then
            b="41"; s="1"
        elif [ "$a" -ge 620000 ] && [ "$a" -le 653333 ]; then
            b="78"; s="1"
        elif [ "$a" -ge 653334 ] && [ "$a" -le 680000 ]; then
            b="77"; s="1"
        elif [ "$a" -ge 693334 ] && [ "$a" -le 733333 ]; then
            b="79"; s="1"
        fi
    fi
    echo "$b $s"
}

get_neighborcell_unisoc(){
    lte_lock_status=""
    nr_lock_status=""
    lte_status=$(cmd_qnwlock_query "$at_port" "common/lte" | grep "+QNWLOCK:")
    lte_lock_freq=$(echo $lte_status | awk -F',' '{print $2}' | tr -dc '0-9')
    lte_lock_pci=$(echo $lte_status | awk -F',' '{print $3}' | tr -dc '0-9')
    nr_status=$(cmd_qnwlock_query "$at_port" "common/5g" | grep "+QNWLOCK:")
    nr_lock_pci=$(echo $nr_status | awk -F',' '{print $2}' | tr -dc '0-9')
    nr_lock_freq=$(echo $nr_status | awk -F',' '{print $3}' | tr -dc '0-9')
    [ -n "$lte_lock_freq" ] && [ "$lte_lock_freq" != "0" ] && lte_lock_status="locked"
    [ -n "$nr_lock_freq" ] && [ "$nr_lock_freq" != "0" ] && nr_lock_status="locked"

    cmd_qeng_servingcell "$at_port" > /tmp/servingcell_unisoc
    cmd_qeng_neighbourcell "$at_port" > /tmp/neighborcell

    json_add_array "NR"
    json_close_array
    json_add_array "LTE"
    json_close_array
    json_add_object "lockcell_status"
    if [ -n "$lte_lock_status" ]; then
        json_add_string "LTE" "$lte_lock_status"
        json_add_string "LTE_Freq" "$lte_lock_freq"
        json_add_string "LTE_PCI" "$lte_lock_pci"
    else
        json_add_string "LTE" "unlock"
    fi
    if [ -n "$nr_lock_status" ]; then
        json_add_string "NR" "$nr_lock_status"
        json_add_string "NR_Freq" "$nr_lock_freq"
        json_add_string "NR_PCI" "$nr_lock_pci"
    else
        json_add_string "NR" "unlock"
    fi
    json_close_object

    local seen_nr=""
    local seen_lte=""

    while IFS= read -r sline; do
        sline=$(echo "$sline" | tr -d '\r')
        case "$sline" in
            *'+QENG:'*'NR5G-SA'*)
                local clean=$(echo "$sline" | sed 's/.*+QENG:[[:space:]]*//' | tr -d '"')
                local s_pci=$(echo "$clean" | awk -F',' '{print $8}' | tr -dc '0-9')
                local s_arfcn=$(echo "$clean" | awk -F',' '{print $10}' | tr -dc '0-9')
                local s_band=$(echo "$clean" | awk -F',' '{print $11}' | tr -dc '0-9')
                local s_rsrp=$(echo "$clean" | awk -F',' '{print $13}' | tr -dc '0-9-')
                local s_rsrq=$(echo "$clean" | awk -F',' '{print $14}' | tr -dc '0-9-')
                local s_scs=$(echo "$clean" | awk -F',' '{print $18}' | tr -dc '0-9')
                local bs=$(nr_arfcn_to_band_scs "$s_arfcn")
                [ -z "$s_band" ] && s_band=$(echo "$bs" | awk '{print $1}')
                case "$s_scs" in
                    0|1|2) ;;
                    *) s_scs=$(echo "$bs" | awk '{print $2}') ;;
                esac
                if [ -n "$s_arfcn" ] && [ -n "$s_pci" ]; then
                    seen_nr="${seen_nr}|${s_arfcn}:${s_pci}|"
                    json_select "NR"
                    json_add_object ""
                    json_add_string "is_serving" "1"
                    json_add_string "arfcn" "$s_arfcn"
                    json_add_string "pci" "$s_pci"
                    json_add_string "band" "$s_band"
                    json_add_string "scs" "$s_scs"
                    json_add_string "rsrp" "$s_rsrp"
                    json_add_string "rsrq" "$s_rsrq"
                    json_close_object
                    json_select ".."
                fi
                ;;
            *'+QENG:'*'LTE'*)
                local clean=$(echo "$sline" | sed 's/.*+QENG:[[:space:]]*//' | tr -d '"')
                local f1=$(echo "$clean" | awk -F',' '{print $1}')
                local s_pci="" s_arfcn="" s_band="" s_rsrp="" s_rsrq=""
                if [ "$f1" = "servingcell" ]; then
                    s_pci=$(echo "$clean" | awk -F',' '{print $7}' | tr -dc '0-9')
                    s_arfcn=$(echo "$clean" | awk -F',' '{print $8}' | tr -dc '0-9')
                    s_band=$(echo "$clean" | awk -F',' '{print $9}' | tr -dc '0-9')
                    s_rsrp=$(echo "$clean" | awk -F',' '{print $14}' | tr -dc '0-9-')
                    s_rsrq=$(echo "$clean" | awk -F',' '{print $15}' | tr -dc '0-9-')
                else
                    s_pci=$(echo "$clean" | awk -F',' '{print $5}' | tr -dc '0-9')
                    s_arfcn=$(echo "$clean" | awk -F',' '{print $6}' | tr -dc '0-9')
                    s_band=$(echo "$clean" | awk -F',' '{print $7}' | tr -dc '0-9')
                    s_rsrp=$(echo "$clean" | awk -F',' '{print $12}' | tr -dc '0-9-')
                    s_rsrq=$(echo "$clean" | awk -F',' '{print $13}' | tr -dc '0-9-')
                fi
                if [ -n "$s_arfcn" ] && [ -n "$s_pci" ]; then
                    seen_lte="${seen_lte}|${s_arfcn}:${s_pci}|"
                    json_select "LTE"
                    json_add_object ""
                    json_add_string "is_serving" "1"
                    json_add_string "arfcn" "$s_arfcn"
                    json_add_string "pci" "$s_pci"
                    json_add_string "band" "$s_band"
                    json_add_string "rsrp" "$s_rsrp"
                    json_add_string "rsrq" "$s_rsrq"
                    json_close_object
                    json_select ".."
                fi
                ;;
        esac
    done < /tmp/servingcell_unisoc

    while IFS= read -r line; do
        line=$(echo "$line" | tr -d '\r')
        if [ -n "$(echo "$line" | grep "+QENG:")" ]; then
            type=""
            neighbourcell=""
            arfcn=""
            pci=""
            band=""
            scs=""
            rsrp=""
            rsrq=""
            line=$(echo "$line" | sed 's/.*+QENG:[[:space:]]*//g')
            case $line in
                *LTE*)
                    type="LTE"
                    neighbourcell=$(echo "$line" | awk -F',' '{print $1}' | tr -d '"')
                    arfcn=$(echo "$line" | awk -F',' '{print $3}' | tr -dc '0-9')
                    pci=$(echo "$line" | awk -F',' '{print $4}' | tr -dc '0-9')
                    rsrp=$(echo "$line" | awk -F',' '{print $5}' | tr -dc '0-9-')
                    rsrq=$(echo "$line" | awk -F',' '{print $6}' | tr -dc '0-9-')
                    case "$seen_lte" in *"|${arfcn}:${pci}|"*) continue ;; esac
                    seen_lte="${seen_lte}|${arfcn}:${pci}|"
                    ;;
                *NR*)
                    type="NR"
                    arfcn=$(echo "$line" | awk -F',' '{print $3}' | tr -dc '0-9')
                    pci=$(echo "$line" | awk -F',' '{print $4}' | tr -dc '0-9')
                    rsrp=$(echo "$line" | awk -F',' '{print $5}' | tr -dc '0-9-')
                    rsrq=$(echo "$line" | awk -F',' '{print $6}' | tr -dc '0-9-')
                    case "$seen_nr" in *"|${arfcn}:${pci}|"*) continue ;; esac
                    seen_nr="${seen_nr}|${arfcn}:${pci}|"
                    local bs=$(nr_arfcn_to_band_scs "$arfcn")
                    band=$(echo "$bs" | awk '{print $1}')
                    scs=$(echo "$bs" | awk '{print $2}')
                    ;;
            esac
            [ -z "$type" ] && continue
            json_select "$type"
            json_add_object ""
            [ -n "$neighbourcell" ] && json_add_string "neighbourcell" "$neighbourcell"
            json_add_string "arfcn" "$arfcn"
            json_add_string "pci" "$pci"
            [ -n "$band" ] && json_add_string "band" "$band"
            [ -n "$scs" ] && json_add_string "scs" "$scs"
            json_add_string "rsrp" "$rsrp"
            json_add_string "rsrq" "$rsrq"
            json_close_object
            json_select ".."
        fi
    done < /tmp/neighborcell
}

'''

for p in qsh_list:
    s = open(p, "r", encoding="utf-8").read()
    i = s.find("get_neighborcell_unisoc(){")
    j = s.find("get_neighborcell(){", i) if i != -1 else -1
    if i != -1 and j != -1:
        s = s[:i] + new_unisoc_fn + s[j:]
        open(p, "w", encoding="utf-8").write(s)
        print("Patched quectel.sh:", p)

# 2. Patch config_advanced.js createNeighborCellRow
js_list = glob.glob("feeds/qmodem/**/config_advanced.js", recursive=True)
if not js_list:
    raise SystemExit("ERROR: config_advanced.js not found in feeds/qmodem")

new_row_fn = r'''createNeighborCellRow: function(modem, ratType, cellInfo, ratValue) {
		var self = this;
		var isServing = cellInfo.is_serving === '1' || cellInfo.is_serving === 1 || cellInfo.is_serving === true;
		var rowAttrs = { 'class': 'tr cbi-section-table-row' };
		if (isServing) {
			rowAttrs.style = 'background-color: #e8f5e9; border-left: 4px solid #2e7d32;';
		}
		var row = E('tr', rowAttrs);

		var ratCell = E('td', {
			'class': 'td cbi-section-table-cell',
			'style': isServing ? 'background-color: #e8f5e9; border-left: 4px solid #2e7d32;' : ''
		});
		if (isServing) {
			ratCell.appendChild(E('span', {
				'class': 'label',
				'style': 'padding: 2px 6px; border-radius: 3px; font-weight: bold; margin-right: 4px; background-color: #ff9800; color: white;'
			}, '当前'));
		}
		var ratBadge = E('span', {
			'class': 'label',
			'style': 'padding: 2px 8px; border-radius: 3px; font-weight: bold; ' +
				(ratType === 'NR' ? 'background-color: #4CAF50; color: white;' : 'background-color: #2196F3; color: white;')
		}, ratType);
		ratCell.appendChild(ratBadge);
		row.appendChild(ratCell);

		var infoCell = E('td', {
			'class': 'td cbi-section-table-cell',
			'style': isServing ? 'background-color: #e8f5e9;' : ''
		});
		var scsMap = { '0': '15kHz', '1': '30kHz', '2': '60kHz' };
		var infoParts = [];
		for (var key in cellInfo) {
			if (key === 'is_serving') continue;
			if (cellInfo[key] !== '' && cellInfo[key] !== null && cellInfo[key] !== undefined) {
				var displayVal = key === 'scs' ? (scsMap[cellInfo[key].toString()] || cellInfo[key].toString()) : cellInfo[key].toString();
				infoParts.push(E('span', { 'style': 'margin-right: 10px;' }, [
					E('strong', {}, key + ': '),
					E('span', { 'style': 'font-family: monospace;' }, displayVal)
				]));
			}
		}
		var infoWrapper = E('div', { 'style': 'display: flex; flex-wrap: wrap;' });
		infoParts.forEach(function(part) { infoWrapper.appendChild(part); });
		infoCell.appendChild(infoWrapper);
		row.appendChild(infoCell);

		var actionCell = E('td', {
			'class': 'td cbi-section-table-cell',
			'style': isServing ? 'background-color: #e8f5e9;' : ''
		});
		var copyButton = E('button', {
			'class': 'btn cbi-button cbi-button-apply',
			'click': function() {
				if (!self.neighborCellInputs || !self.neighborCellInputs[modem.id]) {
					ui.addNotification(null, E('p', _('Configuration inputs not found')), 'error');
					return;
				}
				var inputs = self.neighborCellInputs[modem.id];
				inputs.rat.value = ratValue.toString();
				inputs.pci.value = cellInfo.pci || '';
				inputs.arfcn.value = cellInfo.arfcn || '';
				inputs.band.value = cellInfo.band || '';
				if (cellInfo.scs !== undefined && cellInfo.scs !== null && cellInfo.scs !== '') {
					inputs.scs.value = cellInfo.scs.toString();
				}
				if (ratValue === 1) {
					inputs.bandRow.style.display = '';
					inputs.scsRow.style.display = '';
				} else {
					inputs.bandRow.style.display = 'none';
					inputs.scsRow.style.display = 'none';
				}
				ui.addNotification(null, E('p', _('Cell parameters copied to settings')), 'info');
			}
		}, _('Copy'));
		actionCell.appendChild(copyButton);
		row.appendChild(actionCell);
		return row;
	},

	'''

for p in js_list:
    s = open(p, "r", encoding="utf-8").read()
    i = s.find("createNeighborCellRow:")
    j = s.find("updateLockCellStatus:", i) if i != -1 else -1
    if i != -1 and j != -1:
        s = s[:i] + new_row_fn + s[j:]
        open(p, "w", encoding="utf-8").write(s)
        print("Patched config_advanced.js:", p)
PYEOF

echo "=== [diy-part2] Ensuring Argon cascade.css has .alert-message.fade-out transition (ImmortalWrt 24.10 popup close fix) ==="
for css in $(find package/luci-theme-argon -name 'cascade.css' 2>/dev/null); do
  if ! grep -q 'alert-message\.fade-out' "$css"; then
    printf '\n.alert-message { transition: opacity 0.25s ease; }\n.alert-message.fade-out { opacity: 0; pointer-events: none; }\n' >> "$css"
    echo "Patched Argon cascade.css: $css"
  fi
done

echo "=== [diy-part2] Done ==="
