#!/bin/bash
set -euo pipefail

REPO_ROOT="${1:-$GITHUB_WORKSPACE}"

echo "=== [diy-part2] Installing R652 solidified files overlay ==="
mkdir -p files/usr/bin files/etc/init.d files/etc/rc.button files/etc/uci-defaults
rm -f files/etc/hotplug.d/iface/99-r652-ipv6-relay

cat > files/usr/bin/r652-led-daemon << 'LEDEOF'
#!/bin/sh
# R652 (M01K43/M01K44) LED status daemon (Run #12)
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
WATCHCAT_STATE_FILE="/var/run/r652-watchcat.state"
INTERVAL="${1:-15}"

FAIL_COUNT=0
LAST_NET_STATE="offline"
LAST_SIG_RAT="NONE"
LAST_SIG_QUAL=""
SIG_STALE_COUNT=0

CACHED_KEY=""
CACHED_SEC_PORT=""
CACHED_FAILS=0
FALLBACK_PROBES=0
POLL_RAW=""

for _led in "$LED_TOP_BLUE" "$LED_TOP_RED" "$LED_4G_YELLOW" "$LED_5G_BLUE" "$LED_5G_YELLOW" "$LED_4G_BLUE"; do
	[ -d "$_led" ] && echo none > "$_led/trigger" 2>/dev/null
done

set_led() {
	local dir="$1" val="$2" cur=""
	[ -d "$dir" ] || return 0
	read -r cur < "$dir/brightness" 2>/dev/null || cur=""
	[ "$cur" = "$val" ] && return 0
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

is_valid_rsrp() {
	local v="$1"
	[ -n "$v" ] && [ "$v" -eq "$v" ] 2>/dev/null || return 1
	[ "$v" -le -30 ] && [ "$v" -ge -150 ]
}

set_signal_leds() {
	local rat="$1" rsrp="$2" qual="" target="" led

	# Hysteresis: upgrade to good at >= -92 dBm, downgrade to fair at <= -98 dBm
	if is_valid_rsrp "$rsrp"; then
		if [ "$LAST_SIG_QUAL" = "good" ]; then
			if [ "$rsrp" -le -98 ]; then qual="fair"; else qual="good"; fi
		elif [ "$LAST_SIG_QUAL" = "fair" ]; then
			if [ "$rsrp" -ge -92 ]; then qual="good"; else qual="fair"; fi
		else
			if [ "$rsrp" -ge -95 ]; then qual="good"; else qual="fair"; fi
		fi
		LAST_SIG_QUAL="$qual"
	else
		qual="fair"
		LAST_SIG_QUAL=""
	fi

	case "$rat" in
	5G)
		LAST_SIG_RAT="5G"
		if [ "$qual" = "good" ]; then
			target="$LED_5G_BLUE"
		else
			target="$LED_5G_YELLOW"
		fi
		;;
	4G)
		LAST_SIG_RAT="4G"
		if [ "$qual" = "good" ]; then
			target="$LED_4G_BLUE"
		else
			target="$LED_4G_YELLOW"
		fi
		;;
	*)
		LAST_SIG_RAT="NONE"
		LAST_SIG_QUAL=""
		target=""
		;;
	esac

	for led in "$LED_4G_BLUE" "$LED_4G_YELLOW" "$LED_5G_BLUE" "$LED_5G_YELLOW"; do
		[ "$led" = "$target" ] || set_led "$led" 0
	done
	[ -n "$target" ] && set_led "$target" 1
}

find_active_modem_section() {
	local s st ap fallback=""
	for s in $(uci -q show qmodem 2>/dev/null | sed -n 's/^qmodem\.\([^.=]*\)=modem-device$/\1/p'); do
		ap="$(uci -q get "qmodem.${s}.at_port" 2>/dev/null)"
		[ -n "$ap" ] || continue
		[ -z "$fallback" ] && fallback="$s"
		st="$(uci -q get "qmodem.${s}.state" 2>/dev/null)"
		if [ "$st" != "disabled" ]; then
			printf '%s\n' "$s"
			return 0
		fi
	done
	if [ -n "$fallback" ]; then
		printf '%s\n' "$fallback"
		return 0
	fi
	return 1
}

in_word_list() {
	local needle="$1" list="$2" item
	for item in $list; do
		[ "$item" = "$needle" ] && return 0
	done
	return 1
}

list_sysfs_at_candidates() {
	# Dedicated Quectel/Unisoc USB AT interfaces (bInterfaceNumber 04/05 != primary) under modem sysfs path
	local mpath="${1%/}" primary="$2" ifc ifnum tty_dir tty_name cand out=""
	[ -n "$mpath" ] && [ -d "$mpath" ] || return 0
	for ifc in "$mpath"/*:*; do
		[ -d "$ifc" ] || continue
		[ -f "$ifc/bInterfaceNumber" ] || continue
		read -r ifnum < "$ifc/bInterfaceNumber" 2>/dev/null || ifnum=""
		case "$ifnum" in
		04|05)
			for tty_dir in "$ifc"/ttyUSB* "$ifc"/ttyACM* "$ifc"/tty/ttyUSB* "$ifc"/tty/ttyACM*; do
				[ -d "$tty_dir" ] || continue
				tty_name="${tty_dir##*/}"
				cand="/dev/$tty_name"
				if [ "$cand" != "$primary" ] && [ -c "$cand" ] && ! in_word_list "$cand" "$out"; then
					out="${out:+$out }$cand"
				fi
			done
			;;
		esac
	done
	printf '%s\n' "$out"
}

is_valid_at_reply() {
	case "$1" in
	*+QENG:*) return 0 ;;
	*)
		printf '%s\n' "$1" | tr -d '\r' | grep -qx '[[:space:]]*OK[[:space:]]*'
		;;
	esac
}

query_servingcell() {
	local port="$1" timeout="${2:-3}" port_key="" lockfile="" out=""
	[ -c "$port" ] || return 1
	# Match QModem modem_util.sh at() lock naming: /var/lock/qmodem-at-<port_key>.lock
	port_key="$(printf '%s' "$port" | tr -c 'A-Za-z0-9_' '_')"
	mkdir -p /var/lock
	lockfile="/var/lock/qmodem-at-${port_key}.lock"
	if command -v flock >/dev/null 2>&1; then
		out="$(
			exec 6>"$lockfile"
			flock -n 6 || { echo "__BUSY__"; exit 0; }
			if command -v tom_modem >/dev/null 2>&1; then
				tom_modem -u -d "$port" -o a -t "$timeout" -c 'AT+QENG="servingcell"' 2>/dev/null
			elif command -v sms_tool >/dev/null 2>&1; then
				sms_tool -d "$port" -t "$timeout" at 'AT+QENG="servingcell"' 2>/dev/null
			fi
		)"
	else
		return 1
	fi
	printf '%s\n' "$out"
}

poll_secondary_servingcell() {
	# Must run directly in main shell (never inside $(...)) so CACHED_* state persists in RAM.
	# Never touches primary at_port (zero contention with qmodem_smsd / modem_dial / lockcell).
	local sec primary mpath devnum="" cur_key valid p prio_cands ports raw=""
	POLL_RAW=""
	sec="$(find_active_modem_section)" || return 1
	primary="$(uci -q get "qmodem.${sec}.at_port" 2>/dev/null)"
	[ -n "$primary" ] || return 1
	mpath="$(uci -q get "qmodem.${sec}.path" 2>/dev/null)"
	mpath="${mpath%/}"
	if [ -n "$mpath" ] && [ -f "$mpath/devnum" ]; then
		read -r devnum < "$mpath/devnum" 2>/dev/null || devnum=""
	fi
	cur_key="${sec}|${primary}|${mpath}|${devnum}"
	if [ "$cur_key" != "$CACHED_KEY" ]; then
		CACHED_KEY="$cur_key"
		CACHED_SEC_PORT=""
		CACHED_FAILS=0
		FALLBACK_PROBES=0
	fi

	# 1. Fast path: in-memory cached secondary AT port (zero discovery overhead)
	if [ -n "$CACHED_SEC_PORT" ]; then
		if [ "$CACHED_SEC_PORT" != "$primary" ] && [ -c "$CACHED_SEC_PORT" ]; then
			raw="$(query_servingcell "$CACHED_SEC_PORT" 3)"
			if [ "$raw" = "__BUSY__" ]; then
				POLL_RAW="$raw"
				return 0
			elif is_valid_at_reply "$raw"; then
				CACHED_FAILS=0
				POLL_RAW="$raw"
				return 0
			fi
			CACHED_FAILS=$((CACHED_FAILS + 1))
			if [ "$CACHED_FAILS" -lt 3 ]; then
				return 1
			fi
		fi
		CACHED_SEC_PORT=""
		CACHED_FAILS=0
	fi

	# 2. UCI valid_at_ports secondary port (when modem_scand recorded >=2 AT ports)
	valid="$(uci -q get "qmodem.${sec}.valid_at_ports" 2>/dev/null)"
	for p in $valid; do
		if [ "$p" != "$primary" ] && [ -c "$p" ]; then
			raw="$(query_servingcell "$p" 3)"
			if [ "$raw" = "__BUSY__" ]; then
				CACHED_SEC_PORT="$p"
				CACHED_FAILS=0
				POLL_RAW="$raw"
				return 0
			elif is_valid_at_reply "$raw"; then
				CACHED_SEC_PORT="$p"
				CACHED_FAILS=0
				POLL_RAW="$raw"
				return 0
			fi
		fi
	done

	# 3. Sysfs dedicated AT sibling discovery (USB bInterfaceNumber 04/05, e.g. RM500U-CNV ttyUSB2/ttyUSB3)
	#    Cures cold-boot race where modem_scand missed the sibling AT port due to early boot URCs.
	prio_cands="$(list_sysfs_at_candidates "$mpath" "$primary")"
	for p in $prio_cands; do
		in_word_list "$p" "$valid" && continue
		raw="$(query_servingcell "$p" 2)"
		if [ "$raw" = "__BUSY__" ]; then
			POLL_RAW="$raw"
			return 0
		elif is_valid_at_reply "$raw"; then
			CACHED_SEC_PORT="$p"
			CACHED_FAILS=0
			logger -t r652-led "Discovered secondary AT port $p (primary=$primary, section=$sec)"
			POLL_RAW="$raw"
			return 0
		fi
	done

	# 4. Bounded generic sibling fallback (only when no USB 04/05 sibling exists; max 2 sweeps per USB devnum)
	if [ -z "$prio_cands" ] && [ "$FALLBACK_PROBES" -lt 2 ]; then
		FALLBACK_PROBES=$((FALLBACK_PROBES + 1))
		ports="$(uci -q get "qmodem.${sec}.ports" 2>/dev/null)"
		for p in $ports; do
			[ "$p" != "$primary" ] && [ -c "$p" ] || continue
			in_word_list "$p" "$valid" && continue
			raw="$(query_servingcell "$p" 2)"
			if is_valid_at_reply "$raw"; then
				CACHED_SEC_PORT="$p"
				CACHED_FAILS=0
				logger -t r652-led "Discovered fallback secondary AT port $p (primary=$primary, section=$sec)"
				POLL_RAW="$raw"
				return 0
			fi
		done
	fi

	return 1
}

check_online() {
	local has_v4=0 has_v6=0
	if ip -4 route show default 2>/dev/null | grep -q 'via\|dev'; then
		has_v4=1
		if ping -4 -c 1 -W 1 223.5.5.5 >/dev/null 2>&1 || ping -4 -c 1 -W 1 119.29.29.29 >/dev/null 2>&1; then
			echo "online"
			return 0
		fi
	fi
	# Compatible with source-restricted IPv6 default routes ("default from P/64 via fe80::... dev usb0")
	if ip -6 route show default 2>/dev/null | grep -q 'via\|dev'; then
		has_v6=1
		if ping -6 -c 1 -W 1 2400:3200::1 >/dev/null 2>&1 || ping -6 -c 1 -W 1 240c::6666 >/dev/null 2>&1; then
			echo "online"
			return 0
		fi
	fi
	if [ "$has_v4" -eq 1 ] || [ "$has_v6" -eq 1 ]; then
		echo "connecting"
	else
		echo "offline"
	fi
}

parse_serving_signal() {
	# Outputs "<RAT>|<RSRP>" where RAT is 5G, 4G, or NONE
	local raw="$1" line clean f1 f3 rsrp="" rat="NONE" lte_rsrp=""
	while IFS= read -r line; do
		case "$line" in
		*+QENG:*)
			clean="$(printf '%s\n' "$line" | sed 's/.*+QENG:[[:space:]]*//' | tr -d '"\r')"
			f1="$(printf '%s\n' "$clean" | awk -F',' '{print $1}')"
			f3="$(printf '%s\n' "$clean" | awk -F',' '{print $3}')"
			if [ "$f1" = "servingcell" ] && [ "$f3" = "NR5G-SA" ]; then
				rsrp="$(printf '%s\n' "$clean" | awk -F',' '{print $13}' | tr -d '[:space:]')"
				rat="5G"
				break
			elif [ "$f1" = "NR5G-NSA" ]; then
				rsrp="$(printf '%s\n' "$clean" | awk -F',' '{print $5}' | tr -d '[:space:]')"
				rat="5G"
				break
			elif [ "$f1" = "servingcell" ] && [ "$f3" = "LTE" ]; then
				# Standalone LTE: field 14 is RSRP (field 12 is DL_bw)
				lte_rsrp="$(printf '%s\n' "$clean" | awk -F',' '{print $14}' | tr -d '[:space:]')"
				rat="4G"
			elif [ "$f1" = "LTE" ]; then
				# EN-DC LTE anchor line: field 12 is RSRP
				lte_rsrp="$(printf '%s\n' "$clean" | awk -F',' '{print $12}' | tr -d '[:space:]')"
				[ "$rat" = "NONE" ] && rat="4G"
			fi
			;;
		esac
	done << EOF
$raw
EOF
	if [ "$rat" = "4G" ] && [ -z "$rsrp" ]; then
		rsrp="$lte_rsrp"
	fi
	printf '%s|%s\n' "$rat" "$rsrp"
}

while true; do
	raw_state="$(check_online)"
	if [ "$raw_state" = "online" ]; then
		FAIL_COUNT=0
		LAST_NET_STATE="online"
		# Reset Watchcat recovery streak counter once network is healthy
		[ -f "$WATCHCAT_STATE_FILE" ] && rm -f "$WATCHCAT_STATE_FILE" 2>/dev/null
	else
		if [ "$LAST_NET_STATE" = "online" ]; then
			FAIL_COUNT=$((FAIL_COUNT + 1))
			if [ "$FAIL_COUNT" -ge 3 ]; then
				LAST_NET_STATE="$raw_state"
			fi
		else
			LAST_NET_STATE="$raw_state"
		fi
	fi
	set_top_led "$LAST_NET_STATE"

	if poll_secondary_servingcell; then
		raw="$POLL_RAW"
		if [ "$raw" = "__BUSY__" ] || [ -z "$raw" ]; then
			SIG_STALE_COUNT=$((SIG_STALE_COUNT + 1))
			if [ "$SIG_STALE_COUNT" -ge 4 ]; then
				set_signal_leds "NONE" ""
			fi
		else
			parsed="$(parse_serving_signal "$raw")"
			sig_rat="${parsed%%|*}"
			sig_rsrp="${parsed#*|}"
			if { [ "$sig_rat" = "5G" ] || [ "$sig_rat" = "4G" ]; } && is_valid_rsrp "$sig_rsrp"; then
				SIG_STALE_COUNT=0
				set_signal_leds "$sig_rat" "$sig_rsrp"
			elif [ "$sig_rat" = NONE ] && printf '%s\n' "$raw" | grep -Eq 'servingcell.*(SEARCH|LIMSRV)'; then
				SIG_STALE_COUNT=0
				set_signal_leds "NONE" ""
			else
				SIG_STALE_COUNT=$((SIG_STALE_COUNT + 1))
				[ "$SIG_STALE_COUNT" -ge 4 ] && set_signal_leds "NONE" ""
			fi
		fi
	else
		SIG_STALE_COUNT=$((SIG_STALE_COUNT + 1))
		[ "$SIG_STALE_COUNT" -ge 4 ] && set_signal_leds "NONE" ""
	fi

	sleep "$INTERVAL"
done
LEDEOF

cat > files/usr/bin/r652-watchcat-recover << 'WCEOF'
#!/bin/sh
# One-shot bounded Watchcat recovery handler for PLERY R652 (Run #10, A8)
# Zero background daemon: invoked by watchcat run_script only after 60m outage.
# Guardrails:
#  - Never reboots the router (keeps LAN/Wi-Fi uninterrupted).
#  - Exits immediately if EITHER IPv4 OR IPv6 is reachable.
#  - Exits if QModem is disabled, actively dialing, SIM missing/PIN-locked, or no cellular registration.
#  - Cooldown >= 1800s between attempts, max 3 targeted interface recoveries per outage streak.

LOCK_FILE="/var/lock/r652-watchcat-recover.lock"
STATE_FILE="/var/run/r652-watchcat.state"
MAX_RETRIES=3
COOLDOWN_SEC=1800

mkdir -p /var/lock /var/run
exec 8>"$LOCK_FILE"
flock -n 8 || exit 0

log_msg() {
	logger -t r652-watchcat "$1"
}

# 1. Dual-stack independent verification: if ANY target in IPv4 OR IPv6 responds, do nothing
for t4 in 223.5.5.5 119.29.29.29; do
	if ping -4 -c 1 -W 2 "$t4" >/dev/null 2>&1; then
		rm -f "$STATE_FILE" 2>/dev/null
		exit 0
	fi
done
for t6 in 2400:3200::1 240c::6666; do
	if ping -6 -c 1 -W 2 "$t6" >/dev/null 2>&1; then
		rm -f "$STATE_FILE" 2>/dev/null
		exit 0
	fi
done

# 2. Resolve active QModem section
SECTION="$(uci -q show qmodem | sed -n "s/^qmodem\.\([^.=]*\)=modem-device$/\1/p")"
case "$SECTION" in ''|*[!A-Za-z0-9_]*) exit 0;; esac
active_modem() {
	[ "$(uci -q get "qmodem.${SECTION}.state")" != disabled ] &&
	[ "$(uci -q get "qmodem.${SECTION}.enable_dial")" = 1 ] &&
	[ "$(uci -q get qmodem.main.enable_dial)" != 0 ] &&
	[ "$(uci -q get "qmodem.${SECTION}.en_bridge")" != 1 ]
}
active_modem || exit 0

# 3. dial.lock belongs to the entire monitor lifetime. Acquire the short action lock only at recovery.

# 4. Enforce monotonic cooldown and retry cap
NOW_UP="$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)"
COUNT=0
LAST_TS=0
if [ -f "$STATE_FILE" ]; then
	COUNT="$(awk -F= '/^count=[0-9]+$/{print $2; exit}' "$STATE_FILE")"
	LAST_TS="$(awk -F= '/^last_ts=[0-9]+$/{print $2; exit}' "$STATE_FILE")"
	[ -n "$COUNT" ] && [ -n "$LAST_TS" ] || exit 0
fi
[ "$COUNT" -lt "$MAX_RETRIES" ] || exit 0
if [ "$LAST_TS" -gt 0 ] && [ "$NOW_UP" -ge "$LAST_TS" ] && [ "$((NOW_UP - LAST_TS))" -lt "$COOLDOWN_SEC" ]; then
	exit 0
fi

# 5. Check SIM state & cellular registration via secondary AT port (non-blocking)
PRIMARY_AT="$(uci -q get "qmodem.${SECTION}.at_port")"
VALID_AT="$(uci -q get "qmodem.${SECTION}.valid_at_ports")"
[ -n "$PRIMARY_AT" ] || exit 0
SEC_AT=""
for p in $VALID_AT; do
	if [ "$p" != "$PRIMARY_AT" ] && [ -c "$p" ]; then
		SEC_AT="$p"
		break
	fi
done
if [ -z "$SEC_AT" ] || ! command -v tom_modem >/dev/null 2>&1; then
	log_msg "Secondary AT port unavailable for diagnosis; keeping LAN running without blind recovery"
	exit 0
fi

PORT_KEY="$(printf '%s' "$SEC_AT" | tr -c 'A-Za-z0-9_' '_')"
registered() (
	exec 6>"/var/lock/qmodem-at-${PORT_KEY}.lock"
	flock -n 6 || exit 1
	query() {
		local out
		out="$(tom_modem -u -d "$SEC_AT" -o a -t 3 -c "$1" 2>/dev/null)" || return 1
		printf '%s\n' "$out" | awk -v pattern="$2" '
			{ sub(/\r$/, ""); if (NF) last=$0 }
			/ERROR|BUSY|TIMEOUT/ {bad=1}
			$0 ~ pattern {found=1}
			END {exit !(found && !bad && last=="OK")}'
	}
	query 'AT+CPIN?' '^[+]CPIN:[[:space:]]*READY[[:space:]]*$' || exit 1
	query 'AT+CEREG?' '^[+]CEREG:[[:space:]]*[0-9]+,(1|5)(,|$)' ||
		query 'AT+C5GREG?' '^[+]C5GREG:[[:space:]]*[0-9]+,(1|5)(,|$)'
)
registered || exit 0

# 6. Only repair owned ECM DHCP clients with local evidence of a stall.
# Do not down/up a perfectly addressed interface just because public ICMP failed.
exec 5>"/var/lock/r652-action-${SECTION}.lock"
flock -n 5 || exit 0
active_modem || exit 0
[ "$(uci -q get "qmodem.${SECTION}.at_port")" = "$PRIMARY_AT" ] || exit 0
IF4="$(uci -q get "qmodem.${SECTION}.alias")"
case "$IF4" in ''|-) IF4="$SECTION";; *[!A-Za-z0-9_]*) exit 0;; esac
IF6="${IF4}v6"
PDP="$(uci -q get "qmodem.${SECTION}.pdp_type" | tr 'A-Z' 'a-z')"
[ -d /sys/class/net/usb0 ] || exit 0
stalled() {
	local name="$1" proto="$2" dev="$3" key="$4" status
	[ "$(uci -q get "network.$name.modem_config")" = "$SECTION" ] &&
	[ "$(uci -q get "network.$name.proto")" = "$proto" ] &&
	[ "$(uci -q get "network.$name.device")" = "$dev" ] &&
	[ "$(uci -q get "network.$name.auto")" != 0 ] || return 1
	status=$(ubus call "network.interface.$name" status 2>/dev/null) || return 1
	printf '%s' "$status" | jq -e --arg addr "$key" '
		.available == true and .pending == false and
		(.l3_device == null or .l3_device == "usb0") and
		(.up == false or (.up == true and
		  ((.[$addr] | type) == "array" and (.route | type) == "array") and
		  ((.[$addr] | length) == 0 or (any(.route[]; .mask == 0) | not))))' >/dev/null 2>&1
}
case "$PDP" in
	ip|ipv4) stalled "$IF4" dhcp usb0 ipv4-address || exit 0; TARGET="$IF4" ;;
	ipv6) stalled "$IF6" dhcpv6 usb0 ipv6-address || exit 0; TARGET="$IF6" ;;
	ipv4v6)
		if stalled "$IF4" dhcp usb0 ipv4-address; then
			TARGET="$IF4"
		elif [ "$(uci -q get "network.$IF4.modem_config")" = "$SECTION" ] &&
		     ubus call "network.interface.$IF4" status 2>/dev/null |
		     jq -e '.up == true and .pending == false and .available == true and .l3_device == "usb0"' >/dev/null 2>&1 &&
		     stalled "$IF6" dhcpv6 "@$IF4" ipv6-address; then
			TARGET="$IF6"
		else
			exit 0
		fi ;;
	*) exit 0 ;;
esac
NEW_COUNT=$((COUNT + 1))
printf 'count=%d\nlast_ts=%d\n' "$NEW_COUNT" "$NOW_UP" > "$STATE_FILE.$$" &&
	mv "$STATE_FILE.$$" "$STATE_FILE" || exit 0
log_msg "Repairing $TARGET after failed dual-stack probes and local state check ($NEW_COUNT/$MAX_RETRIES)"
ifup "$TARGET" >/dev/null 2>&1 || log_msg "ifup failed for $TARGET"
exit 0
WCEOF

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
# Solidified factory-reset defaults for PLERY R652 (AlwayLink M01K43 / M01K44) - Run #10

# 1. Chinese UI + Default Argon Theme
uci -q set luci.main.lang='zh_cn'
uci -q set luci.main.mediaurlbase='/luci-static/argon'
uci -q set luci.themes.Argon='/luci-static/argon'
uci -q commit luci

# 2. Hostname, Timezone & Solid-On Wi-Fi LED (A10: reuse board.d/01_leds system.led_wifi)
uci -q set system.@system[0].hostname='R652'
uci -q set system.@system[0].zonename='Asia/Shanghai'
uci -q set system.@system[0].timezone='CST-8'
uci -q delete system.led_wifi_solid
uci -q set system.led_wifi.trigger='default-on'
uci -q commit system

# 3. Separate 2.4G / 5G SSIDs + CN + 5G HE160 out of the box (open Wi-Fi kept per owner preference)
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

# 4. modem_dial.sh owns LAN Relay only while its upstream master is active.
# Leave initial LAN settings unchanged until the modem selects IPv6.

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

# 7. Watchcat (A8): dual-stack targets + 60s check + 60m threshold + non-reboot bounded recovery script
if uci -q get watchcat.@watchcat[0] >/dev/null 2>&1; then
	uci -q set watchcat.@watchcat[0].mode='run_script'
	uci -q set watchcat.@watchcat[0].script='/usr/bin/r652-watchcat-recover'
	uci -q set watchcat.@watchcat[0].pinghosts='223.5.5.5 119.29.29.29 2400:3200::1 240c::6666'
	uci -q set watchcat.@watchcat[0].addressfamily='any'
	uci -q set watchcat.@watchcat[0].pingperiod='60s'
	uci -q set watchcat.@watchcat[0].period='60m'
	uci -q delete watchcat.@watchcat[0].interface
	uci -q commit watchcat
fi

# 8. Disable standalone HAProxy sample service (prevents 6x boot crash loop on deprecated 'mode health')
if [ -x /etc/init.d/haproxy ]; then
	/etc/init.d/haproxy disable 2>/dev/null || true
	/etc/init.d/haproxy stop 2>/dev/null || true
fi

# 9. Configure uboot-envtools for 4MB SPI-NOR u-boot-env (mtd1)
printf '/dev/mtd1 0x0 0x10000 0x10000\n' > /etc/fw_env.config

# 10. Clean up legacy hotplug if upgrading with keep-config, and enable LED daemon
rm -f /etc/hotplug.d/iface/99-r652-ipv6-relay
chmod +x /usr/bin/r652-led-daemon /usr/bin/r652-watchcat-recover /etc/init.d/r652-led /etc/rc.button/rfkill 2>/dev/null
/etc/init.d/r652-led enable 2>/dev/null
exit 0
UCIEOF

chmod +x files/usr/bin/r652-led-daemon files/usr/bin/r652-watchcat-recover files/etc/init.d/r652-led files/etc/rc.button/rfkill files/etc/uci-defaults/99-r652-defaults

# The repository files/ mirror is checked offline. Never write into the checkout here.
echo "=== [diy-part2] Ensuring QModem menu Chinese translation ==="
QMODEM_LUCI_DIR="feeds/qmodem/luci/luci-app-qmodem-next"
if [ ! -d "$QMODEM_LUCI_DIR" ]; then
  echo "ERROR: $QMODEM_LUCI_DIR not found"
  exit 1
fi
for po in $(find "$QMODEM_LUCI_DIR" -path '*/po/zh_Hans/*.po' 2>/dev/null); do
  if ! grep -q 'msgid "Modem"' "$po"; then
    printf '\nmsgid "Modem"\nmsgstr "5G模组"\n' >> "$po"
  fi
  if ! grep -q 'msgid "QModem"' "$po"; then
    printf '\nmsgid "QModem"\nmsgstr "5G模组"\n' >> "$po"
  fi
done

echo "=== [diy-part2] Applying strict Run #10 QModem C, shell & LuCI patches ==="
python3 - << 'PYEOF'
import os

def must_replace(path, old, new, label):
    if not os.path.isfile(path):
        raise SystemExit(f"ERROR: missing target file for {label}: {path}")
    s = open(path, "r", encoding="utf-8").read()
    cnt = s.count(old)
    if cnt != 1:
        raise SystemExit(f"ERROR: patch anchor '{label}' matched {cnt} times (expected 1) in {path}")
    open(path, "w", encoding="utf-8").write(s.replace(old, new, 1))
    print(f"OK [{label}] -> {path}")

# ==============================================================================
# 1. modem_scand.c: extend_prefix=0 + ra_master=1 on first scan (Run #9 P0 fix)
# ==============================================================================
must_replace(
    "feeds/qmodem/application/modem_scan/src/modem_scand.c",
    '\t\tsnprintf(key, sizeof(key), "qmodem.%s.extend_prefix", section); uci_set(key, "1");',
    '\t\tsnprintf(key, sizeof(key), "qmodem.%s.extend_prefix", section); uci_set(key, "0");\n\t\tsnprintf(key, sizeof(key), "qmodem.%s.ra_master", section); uci_set(key, "1");',
    "modem_scand.c extend_prefix=0 + ra_master=1"
)
# Include the complete sysfs suffix even at maximum dirent/slot lengths.
scan_c = "feeds/qmodem/application/modem_scan/src/modem_scand.c"
for old, new in (
    ('char slot_path[256], path[512], driver_path[512], driver[128];',
     'char slot_path[256], path[512], driver_path[512 + sizeof("/driver")], driver[128];'),
    ('char net_path[512];', 'char net_path[sizeof(path) + sizeof("/net")];'),
    ('char slot_path[256], path[512], short_slot[128];',
     'char slot_path[256], path[512 + sizeof("/mhi_uci_q")], short_slot[128];'),
    ('char driver_path[512], driver[128];', 'char driver_path[512 + sizeof("/driver")], driver[128];'),
):
    must_replace(scan_c, old, new, "modem_scand bound sysfs path: " + old)

# ==============================================================================
# 2. qmodem_smsd/src/main.c (A1 + A3):
#    - A1: default sms_auto_delete_from_sim to "0", only enable on explicit "1"
#    - A3: only call apply_modem_settings() when sms_mode actually changed
# ==============================================================================
SMSD_MAIN_C = "feeds/qmodem/application/qmodem_smsd/src/main.c"
# glibc exposes pipe2 only with GNU extensions. Keep builds that already define it unchanged.
must_replace(SMSD_MAIN_C, '#include "sms_db.h"', '''#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "sms_db.h"''', "qmodem_smsd declare pipe2 for host C builds")

must_replace(
    SMSD_MAIN_C,
    '''    cfg->auto_delete = strcmp(option_string(uci, section,
                              "sms_auto_delete_from_sim", "1"), "0") != 0;''',
    '''    cfg->auto_delete = !strcmp(option_string(uci, section,
                               "sms_auto_delete_from_sim", "0"), "1");''',
    "A1 qmodem_smsd default auto_delete=false (explicit 1 only)"
)

must_replace(
    SMSD_MAIN_C,
    '''    if (option_count && set_uci_options(section, options, values, option_count) != 0)
        goto error;
    if (load_config(section, &cfg) != 0)
        goto error;
    if ((tb[ARG_MODE] || tb[ARG_POLL_INTERVAL] || tb[ARG_FORWARDING] || tb[ARG_AUTO_DELETE]) &&
        apply_modem_settings(section) != 0)
        pending = 1;''',
    '''    struct modem_config prev_cfg;
    int had_prev = (load_config(section, &prev_cfg) == 0);
    if (option_count && set_uci_options(section, options, values, option_count) != 0)
        goto error;
    if (load_config(section, &cfg) != 0)
        goto error;
    /* A3: Only invoke qmodem-settings apply when sms_mode changes (e.g. URC setup),
       never when toggling auto_delete, poll_interval, forwarding, or country_code. */
    if (tb[ARG_MODE] && (!had_prev || strcmp(prev_cfg.mode, cfg.mode) != 0) &&
        apply_modem_settings(section) != 0)
        pending = 1;''',
    "A3 qmodem_smsd skip apply_modem_settings on non-mode SMS config changes"
)

# ==============================================================================
# 2b. tom_modem/src/operations.c: Hardened AT+CMGL=4 -> AT+CPMS? + AT+CMGR fallback
#     - Cures Unisoc RM500U-CNV ~4 KiB AT+CMGL stall when >~12-15 SMS accumulate
#     - Enforces post-CMGL serial resync, monotonic time budget, consecutive timeout
#       abort, empty-slot vs comm-error distinction, strict 3GPP PDU hex/length
#       validation, and full-scan completeness (never triggers sms_db_finish_scan
#       on partial reads)
# ==============================================================================
TOM_OPS_C = "feeds/qmodem/application/tom_modem/src/operations.c"
must_replace(
    TOM_OPS_C,
    '#include "operations.h"',
    """#include "operations.h"
#include <ctype.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>""",
    "tom_modem operations.c standard headers for SMS fallback"
)

old_tom_sms_read = """int sms_read(PROFILE_T *profile, void *transport_ptr)
{
    transport_t *transport = (transport_t *)transport_ptr;
    SMS_T *sms_list[SMS_LIST_SIZE];
    SMS_T *sms;
    char *response_text = NULL;
    int result;

    // Set PDU format
    result = transport_send_at_with_response(transport, profile, SET_PDU_FORMAT, "OK", 0, NULL);
    if (result != SUCCESS)
    {
        dbg_msg("Error setting PDU format, error code: %d", result);
        return result;
    }
    dbg_msg("Set PDU format success");

    // Read all SMS
    result = transport_send_at_with_response(transport, profile, READ_ALL_SMS, "OK", 0, &response_text);
    if (result != SUCCESS)
    {
        dbg_msg("Error reading SMS, error code: %d", result);
        return result;
    }"""

new_tom_sms_read = """#define R652_SMS_FB_DEFAULT_BUDGET_MS 8500
#define R652_SMS_FB_CMD_TIMEOUT_SEC   1
#define R652_SMS_FB_MAX_CONSEC_ERR    3
#define R652_SMS_FB_RESYNC_TRIES      3
#define R652_SMS_FB_MAX_SLOTS         500

static int64_t fb_monotonic_ms(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
        return 0;
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static int64_t fb_budget_ms(void)
{
    const char *env = getenv("TOM_MODEM_FB_BUDGET_MS");
    if (env && *env)
    {
        long v = strtol(env, NULL, 10);
        if (v >= 50 && v <= 12000)
            return (int64_t)v;
    }
    return R652_SMS_FB_DEFAULT_BUDGET_MS;
}

static void fb_free_sms_list(SMS_T **sms_list, int count)
{
    for (int i = 0; i < count; i++)
    {
        if (sms_list[i])
        {
            destroy_sms(sms_list[i]);
            sms_list[i] = NULL;
        }
    }
}

static void fb_trim_span(const char *s, size_t len, const char **out_start, size_t *out_len)
{
    while (len > 0 && (*s == ' ' || *s == '\\t' || *s == '\\r' || *s == '\\n'))
    {
        s++;
        len--;
    }
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\\t' || s[len - 1] == '\\r' || s[len - 1] == '\\n'))
        len--;
    *out_start = s;
    *out_len = len;
}

static int fb_hex_byte(const char *p)
{
    int hi, lo;
    unsigned char c0 = (unsigned char)p[0], c1 = (unsigned char)p[1];
    if (!isxdigit(c0) || !isxdigit(c1))
        return -1;
    hi = isdigit(c0) ? (c0 - '0') : (tolower(c0) - 'a' + 10);
    lo = isdigit(c1) ? (c1 - '0') : (tolower(c1) - 'a' + 10);
    return (hi << 4) | lo;
}

static int fb_is_all_hex(const char *s, size_t len)
{
    if (len == 0)
        return 0;
    for (size_t i = 0; i < len; i++)
    {
        if (!isxdigit((unsigned char)s[i]))
            return 0;
    }
    return 1;
}

static void fb_inspect_at_lines(const char *resp, int *has_ok, int *has_err, int *cms_code,
                                int *has_cmgl, int *has_long_hex, int *echo_cmgr_idx)
{
    *has_ok = 0;
    *has_err = 0;
    *cms_code = -1;
    *has_cmgl = 0;
    *has_long_hex = 0;
    *echo_cmgr_idx = -1;
    if (!resp)
        return;

    const char *p = resp;
    while (*p)
    {
        const char *eol = strpbrk(p, "\\r\\n");
        size_t raw_len = eol ? (size_t)(eol - p) : strlen(p);
        const char *line = NULL;
        size_t len = 0;
        fb_trim_span(p, raw_len, &line, &len);

        if (len > 0)
        {
            if (len == 2 && strncmp(line, "OK", 2) == 0)
                *has_ok = 1;
            else if ((len == 5 && strncmp(line, "ERROR", 5) == 0) ||
                     (len == 10 && strncmp(line, "NO CARRIER", 10) == 0) ||
                     (len >= 11 && strncmp(line, "+CME ERROR:", 11) == 0))
                *has_err = 1;
            else if (len >= 11 && strncmp(line, "+CMS ERROR:", 11) == 0)
            {
                *has_err = 1;
                const char *q = line + 11;
                size_t rem = len - 11;
                while (rem > 0 && (*q == ' ' || *q == '\\t'))
                {
                    q++;
                    rem--;
                }
                if (rem > 0 && isdigit((unsigned char)*q))
                {
                    int code = 0;
                    while (rem > 0 && isdigit((unsigned char)*q))
                    {
                        code = code * 10 + (*q - '0');
                        q++;
                        rem--;
                    }
                    *cms_code = code;
                }
            }
            else if (len >= 6 && strncmp(line, "+CMGL:", 6) == 0)
                *has_cmgl = 1;
            else if (len >= 8 && strncmp(line, "AT+CMGR=", 8) == 0)
            {
                const char *q = line + 8;
                size_t rem = len - 8;
                if (rem > 0 && rem <= 6)
                {
                    int v = 0, valid = 1;
                    for (size_t k = 0; k < rem; k++)
                    {
                        if (!isdigit((unsigned char)q[k]))
                        {
                            valid = 0;
                            break;
                        }
                        v = v * 10 + (q[k] - '0');
                    }
                    if (valid)
                        *echo_cmgr_idx = v;
                }
            }
            else if (len >= 32 && fb_is_all_hex(line, len))
                *has_long_hex = 1;
        }

        if (!eol)
            break;
        p = eol + 1;
        while (*p == '\\r' || *p == '\\n')
            p++;
    }
}

static int fb_resync_after_cmgl(PROFILE_T *fb_prof, transport_t *transport, int64_t deadline_ms)
{
    for (int attempt = 0; attempt < R652_SMS_FB_RESYNC_TRIES; attempt++)
    {
        if (fb_monotonic_ms() >= deadline_ms)
            return COMM_ERROR;
        char *resp = NULL;
        int rc = transport_send_at_with_response(transport, fb_prof, SET_PDU_FORMAT, NULL, 0, &resp);
        int has_ok = 0, has_err = 0, cms = -1, has_cmgl = 0, has_hex = 0, echo_idx = -1;
        if (rc == SUCCESS && resp)
            fb_inspect_at_lines(resp, &has_ok, &has_err, &cms, &has_cmgl, &has_hex, &echo_idx);
        int clean = (rc == SUCCESS && resp && has_ok && !has_err && !has_cmgl && !has_hex &&
                     strstr(resp, "+CMGR:") == NULL);
        if (resp)
            free(resp);
        if (clean)
            return SUCCESS;
    }
    dbg_msg("Fallback SMS resync failed after %d attempts", R652_SMS_FB_RESYNC_TRIES);
    return COMM_ERROR;
}

static int fb_query_cpms(PROFILE_T *fb_prof, transport_t *transport, int *used_out, int *total_out)
{
    char *resp = NULL;
    int rc = transport_send_at_with_response(transport, fb_prof, "AT+CPMS?", NULL, 0, &resp);
    if (rc != SUCCESS || !resp)
    {
        if (resp)
            free(resp);
        return COMM_ERROR;
    }
    int has_ok = 0, has_err = 0, cms = -1, has_cmgl = 0, has_hex = 0, echo_idx = -1;
    fb_inspect_at_lines(resp, &has_ok, &has_err, &cms, &has_cmgl, &has_hex, &echo_idx);
    if (!has_ok || has_err || has_cmgl || has_hex)
    {
        free(resp);
        return COMM_ERROR;
    }
    int used = -1, total = 0;
    char *p = strstr(resp, "+CPMS:");
    if (p)
    {
        char *comma = strchr(p, ',');
        if (!comma || sscanf(comma + 1, "%d,%d", &used, &total) != 2)
            used = -1;
    }
    free(resp);

    if (used < 0 || total <= 0 || used > total || total > R652_SMS_FB_MAX_SLOTS || used > SMS_LIST_SIZE)
        return COMM_ERROR;
    *used_out = used;
    *total_out = total;
    return SUCCESS;
}

static int fb_validate_cmgr_pdu(const char *cmgr_hdr, size_t hdr_len, const char *pdu_str, size_t pdu_len)
{
    if (!cmgr_hdr || !pdu_str || hdr_len < 7 || strncmp(cmgr_hdr, "+CMGR:", 6) != 0)
        return 0;
    if (pdu_len < 16 || pdu_len >= SMS_PDU_STR_SIZE || (pdu_len % 2) != 0)
        return 0;
    if (!fb_is_all_hex(pdu_str, pdu_len))
        return 0;

    /* Extract expected TPDU octet length after last comma in +CMGR: <stat>,[<alpha>],<length> */
    const char *last_comma = NULL;
    for (size_t i = 0; i < hdr_len; i++)
    {
        if (cmgr_hdr[i] == ',')
            last_comma = cmgr_hdr + i;
    }
    if (!last_comma)
        return 0;
    const char *lp = last_comma + 1;
    size_t lrem = (size_t)((cmgr_hdr + hdr_len) - lp);
    while (lrem > 0 && (*lp == ' ' || *lp == '\\t'))
    {
        lp++;
        lrem--;
    }
    if (lrem == 0)
        return 0;
    int expected_tpdu = 0;
    for (size_t i = 0; i < lrem; i++)
    {
        if (!isdigit((unsigned char)lp[i]))
            return 0;
        expected_tpdu = expected_tpdu * 10 + (lp[i] - '0');
        if (expected_tpdu > 255)
            return 0;
    }
    if (expected_tpdu < 7 || expected_tpdu > 176)
        return 0;

    int smsc_len = fb_hex_byte(pdu_str);
    int total_octets = (int)(pdu_len / 2);
    if (smsc_len < 0 || smsc_len > 12 || (1 + smsc_len) >= total_octets)
        return 0;
    int actual_tpdu = total_octets - 1 - smsc_len;
    if (actual_tpdu != expected_tpdu && total_octets != expected_tpdu)
        return 0;

    int first_octet = fb_hex_byte(pdu_str + (1 + smsc_len) * 2);
    if (first_octet < 0)
        return 0;
    int mti = first_octet & 0x03;
    if (mti == 0)
    {
        /* SMS-DELIVER: 1(FO) + 1(OA_len) + 1(OA_toa) + ceil(OA_len/2) + 1(PID) + 1(DCS) + 7(SCTS) + 1(UDL) */
        if (actual_tpdu < 13)
            return 0;
        int oa_digits = fb_hex_byte(pdu_str + (1 + smsc_len + 1) * 2);
        if (oa_digits < 0 || oa_digits > 20)
            return 0;
        int min_deliver_len = 13 + (oa_digits + 1) / 2;
        if (actual_tpdu < min_deliver_len)
            return 0;
    }
    else if (actual_tpdu < 7)
    {
        return 0;
    }
    return 1;
}

static int fb_extract_cmgr_pair(const char *resp, const char **hdr_out, size_t *hdr_len_out,
                                const char **pdu_out, size_t *pdu_len_out)
{
    *hdr_out = NULL;
    *hdr_len_out = 0;
    *pdu_out = NULL;
    *pdu_len_out = 0;
    if (!resp)
        return 0;

    int cmgr_headers = 0;
    const char *p = resp;
    while (*p)
    {
        const char *eol = strpbrk(p, "\\r\\n");
        size_t raw_len = eol ? (size_t)(eol - p) : strlen(p);
        const char *line = NULL;
        size_t len = 0;
        fb_trim_span(p, raw_len, &line, &len);

        if (len >= 6 && strncmp(line, "+CMGR:", 6) == 0)
        {
            cmgr_headers++;
            *hdr_out = line;
            *hdr_len_out = len;
        }
        else if (cmgr_headers == 1 && *pdu_out == NULL && len > 0)
        {
            *pdu_out = line;
            *pdu_len_out = len;
        }

        if (!eol)
            break;
        p = eol + 1;
        while (*p == '\\r' || *p == '\\n')
            p++;
    }
    return cmgr_headers;
}

static int sms_read_by_index_fallback(PROFILE_T *profile, transport_t *transport,
                                      SMS_T **sms_list, int *sms_count_out)
{
    *sms_count_out = 0;
    int64_t deadline_ms = fb_monotonic_ms() + fb_budget_ms();
    PROFILE_T fb_prof = *profile;
    fb_prof.timeout = R652_SMS_FB_CMD_TIMEOUT_SEC;

    /* 1. Drain any delayed residual lines after AT+CMGL=4 timeout and re-assert PDU mode */
    if (fb_resync_after_cmgl(&fb_prof, transport, deadline_ms) != SUCCESS)
        return COMM_ERROR;

    /* 2. Query authoritative storage occupancy */
    int used = -1, total = 0;
    if (fb_monotonic_ms() >= deadline_ms ||
        fb_query_cpms(&fb_prof, transport, &used, &total) != SUCCESS)
        return COMM_ERROR;

    dbg_msg("AT+CMGL=4 fallback via AT+CPMS?: used=%d total=%d", used, total);
    if (used == 0)
        return SUCCESS;

    int sms_count = 0;
    int occupied_found = 0;
    int comm_failures = 0;
    int decode_errors = 0;
    int consec_timeouts = 0;
    int aborted = 0;

    for (int idx = 0; idx <= total && occupied_found < used; idx++)
    {
        if (fb_monotonic_ms() >= deadline_ms)
        {
            dbg_msg("Fallback SMS scan hit overall time budget at slot %d (%d/%d read)",
                    idx, occupied_found, used);
            aborted = 1;
            break;
        }

        char cmd[32];
        char *cmgr_resp = NULL;
        snprintf(cmd, sizeof(cmd), "AT+CMGR=%d", idx);
        int rc = transport_send_at_with_response(transport, &fb_prof, cmd, NULL, 0, &cmgr_resp);
        if (rc != SUCCESS || !cmgr_resp)
        {
            if (cmgr_resp)
                free(cmgr_resp);
            comm_failures++;
            consec_timeouts++;
            if (consec_timeouts >= R652_SMS_FB_MAX_CONSEC_ERR)
            {
                dbg_msg("Fallback SMS scan aborted after %d consecutive transport timeouts at slot %d",
                        consec_timeouts, idx);
                aborted = 1;
                break;
            }
            continue;
        }
        consec_timeouts = 0;

        int has_ok = 0, has_err = 0, cms_code = -1, has_cmgl = 0, has_hex = 0, echo_idx = -1;
        fb_inspect_at_lines(cmgr_resp, &has_ok, &has_err, &cms_code, &has_cmgl, &has_hex, &echo_idx);
        if (has_cmgl || (echo_idx >= 0 && echo_idx != idx))
        {
            dbg_msg("Fallback SMS protocol desync at slot %d (has_cmgl=%d echo_idx=%d)",
                    idx, has_cmgl, echo_idx);
            comm_failures++;
            aborted = 1;
            free(cmgr_resp);
            break;
        }

        const char *hdr = NULL, *pdu = NULL;
        size_t hdr_len = 0, pdu_len = 0;
        int cmgr_cnt = fb_extract_cmgr_pair(cmgr_resp, &hdr, &hdr_len, &pdu, &pdu_len);

        if (cmgr_cnt == 1)
        {
            occupied_found++;
            if (!has_ok || has_err || !pdu || !fb_validate_cmgr_pdu(hdr, hdr_len, pdu, pdu_len))
            {
                dbg_msg("Invalid or truncated CMGR PDU at slot %d (ok=%d err=%d)", idx, has_ok, has_err);
                decode_errors++;
            }
            else
            {
                SMS_T *sms = (SMS_T *)malloc(sizeof(SMS_T));
                if (!sms)
                {
                    decode_errors++;
                }
                else
                {
                    memset(sms, 0, sizeof(SMS_T));
                    sms->sms_pdu = (char *)malloc(pdu_len + 1);
                    sms->sender = (char *)malloc(PHONE_NUMBER_SIZE);
                    sms->sms_text = (char *)malloc(SMS_TEXT_SIZE);
                    if (!sms->sms_pdu || !sms->sender || !sms->sms_text)
                    {
                        destroy_sms(sms);
                        decode_errors++;
                    }
                    else
                    {
                        memcpy(sms->sms_pdu, pdu, pdu_len);
                        sms->sms_pdu[pdu_len] = '\\0';
                        memset(sms->sender, 0, PHONE_NUMBER_SIZE);
                        memset(sms->sms_text, 0, SMS_TEXT_SIZE);
                        sms->sms_index = idx;
                        if (decode_pdu(sms) > 0 && sms_count < SMS_LIST_SIZE)
                        {
                            sms_list[sms_count++] = sms;
                        }
                        else
                        {
                            dbg_msg("Error decoding validated PDU at slot %d", idx);
                            destroy_sms(sms);
                            decode_errors++;
                        }
                    }
                }
            }
        }
        else if (cmgr_cnt > 1)
        {
            dbg_msg("Unexpected multiple +CMGR headers at slot %d", idx);
            comm_failures++;
            aborted = 1;
            free(cmgr_resp);
            break;
        }
        else
        {
            /* No +CMGR header: distinguish legitimate empty slot from modem/SIM error */
            if (has_ok && !has_err && !has_hex)
            {
                /* Confirmed empty slot (standard 3GPP OK without +CMGR:) */
            }
            else if (has_err && cms_code == 321 && idx == 0 && !has_hex)
            {
                /* 1-based modem reporting +CMS ERROR: 321 (invalid index) on probe slot 0 */
            }
            else
            {
                dbg_msg("Slot %d read failed without +CMGR (ok=%d err=%d cms=%d hex=%d)",
                        idx, has_ok, has_err, cms_code, has_hex);
                comm_failures++;
            }
        }
        free(cmgr_resp);
    }

    /* 3. Strict completeness gate: never report partial reads as full scan (protects sms_db_finish_scan) */
    if (aborted || comm_failures > 0 || decode_errors > 0 || sms_count != occupied_found)
    {
        dbg_msg("Fallback SMS scan incomplete (aborted=%d comm_err=%d decode_err=%d count=%d/%d)",
                aborted, comm_failures, decode_errors, sms_count, used);
        fb_free_sms_list(sms_list, sms_count);
        return COMM_ERROR;
    }
    if (occupied_found != used)
    {
        int used_after = -1, total_after = 0;
        if (fb_monotonic_ms() >= deadline_ms ||
            fb_query_cpms(&fb_prof, transport, &used_after, &total_after) != SUCCESS ||
            occupied_found != used_after)
        {
            dbg_msg("Fallback SMS count mismatch (found=%d before=%d after=%d); rejecting partial scan",
                    occupied_found, used, used_after);
            fb_free_sms_list(sms_list, sms_count);
            return COMM_ERROR;
        }
    }

    *sms_count_out = sms_count;
    return SUCCESS;
}

int sms_read(PROFILE_T *profile, void *transport_ptr)
{
    transport_t *transport = (transport_t *)transport_ptr;
    SMS_T *sms_list[SMS_LIST_SIZE];
    SMS_T *sms;
    char *response_text = NULL;
    int result;
    memset(sms_list, 0, sizeof(sms_list));

    // Set PDU format
    result = transport_send_at_with_response(transport, profile, SET_PDU_FORMAT, "OK", 0, NULL);
    if (result != SUCCESS)
    {
        dbg_msg("Error setting PDU format, error code: %d", result);
        return result;
    }
    dbg_msg("Set PDU format success");

    // Read all SMS (with complete-only per-index AT+CMGR fallback when AT+CMGL=4 stalls above ~4 KiB)
    result = transport_send_at_with_response(transport, profile, READ_ALL_SMS, "OK", 0, &response_text);
    if (result != SUCCESS)
    {
        int fb_count = 0;
        dbg_msg("AT+CMGL=4 failed (code %d), trying verified AT+CMGR fallback", result);
        if (response_text)
        {
            free(response_text);
            response_text = NULL;
        }
        if (sms_read_by_index_fallback(profile, transport, sms_list, &fb_count) == SUCCESS)
        {
            display_sms_in_json(sms_list, fb_count);
            fb_free_sms_list(sms_list, fb_count);
            dbg_msg("Read SMS success via complete AT+CMGR fallback (%d messages)", fb_count);
            return SUCCESS;
        }
        dbg_msg("Error reading SMS, error code: %d", result);
        return result;
    }"""

must_replace(TOM_OPS_C, old_tom_sms_read, new_tom_sms_read, "tom_modem hardened AT+CMGL=4 -> complete-only AT+CMGR fallback")

# ==============================================================================
# 3. qmodem-settings & modem_hook.sh (A3):
#    Bind lockcell_boot_hook execution to real hardware enumeration token
#    (USB busnum:devnum + verified IMSI) and abort if lease lost
# ==============================================================================
QSETTINGS_SH = "feeds/qmodem/application/qmodem_settings/files/usr/sbin/qmodem-settings"

old_qsettings_lock = '''\tconfig_get status "$section" lockcell_boot_hook_enabled 0
\tcase "$status" in
\t\t1|on|true|yes|enabled)
\t\t\tconfig_get delay "$section" lockcell_boot_hook_delay 15
\t\t\tcase "$delay" in ''|*[!0-9]*) delay=15;; esac
\t\t\t[ "$delay" -eq 0 ] || sleep "$delay"
\t\t\trenew_lease || degraded=lease_renew_failed
\t\t\tconfig_list_foreach "$section" lockcell_boot_hook_at_cmds apply_command
\t\t\t;;
\tesac'''

# Build the same response parser and boot guard into both transports.
r652_response = r'''qnwlock_at_status(){
    printf '%s\n' "$1" | awk '
        { sub(/\r$/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
        NF { last=$0; line=toupper($0)
             if (line ~ /TIMEOUT|TIMED OUT/) fail="timeout"
             if (line ~ /BUSY|RESOURCE TEMPORARILY UNAVAILABLE/) fail="busy"
             if (line ~ /ERROR|NO CARRIER/) fail="error"
             if ($0=="OK") ok++
        }
        END { print fail ? fail : (!last ? "empty" : (last=="OK" && ok==1 ? "ok" : "unknown")) }'
}

qnwlock_cmd_status(){
    # Scoped to Unisoc QNWLOCK lock/unlock/readback/boot-restore paths:
    # requires exactly one standalone OK, rejects ERROR/NO CARRIER/TIMEOUT/BUSY/empty/duplicate OK,
    # and tolerates recognized asynchronous URC lines emitted after OK.
    printf '%s\n' "$1" | awk '
        { sub(/\r$/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
        NF {
            seen=1; line=toupper($0)
            if (line ~ /TIMEOUT|TIMED OUT/) fail="timeout"
            if (line ~ /BUSY|RESOURCE TEMPORARILY UNAVAILABLE/) fail="busy"
            if (line ~ /ERROR|NO CARRIER/) fail="error"
            if ($0=="OK") { ok++; next }
            if (ok>=1) {
                if (line !~ /^(\+(C5GREG|CEREG|CREG|CGREG|CGEV|QIND|QNETDEVSTATUS|QCSQ|QENG|QUSIM|QNWINFO|CSQ|CPIN|QNWLOCK):|NO SERVICE$|RDY$|POWERED DOWN$)/) bad_tail=1
            }
        }
        END { print fail ? fail : (!seen ? "empty" : (ok==1 && !bad_tail ? "ok" : "unknown")) }'
}

parse_unisoc_qnwlock_readback(){
    # state|first_freq|first_pci|comma-separated pairs|display. Never mix domains.
    [ "$(qnwlock_cmd_status "$1")" = ok ] || { echo 'unknown||||'; return; }
    printf '%s\n' "$1" | awk -F, -v domain="$2" '
        function trim(v) { sub(/^[[:space:]]+/,"",v); sub(/[[:space:]]+$/,"",v); return v }
        /^[[:space:]]*\+QNWLOCK:/ {
            sub(/^[[:space:]]*\+QNWLOCK:[[:space:]]*/, "")
            if (trim($1) != "\"" domain "\"" || (domain!="common/lte" && domain!="common/5g")) { bad=1; next }
            if (NF==1 || (NF==2 && trim($2)=="0")) { clear++; next }
            start=2
            if (NF%2==0) {
                if (trim($2)!~/^[1-6]$/ || NF!=2+2*$2) { bad=1; next }
                start=3
            }
            for (i=start; i<=NF; i+=2) {
                f=trim($i); p=trim($(i+1))
                if (f !~ /^[0-9]+$/ || p !~ /^[0-9]+$/ || f+0<1 ||
                    f+0>(domain=="common/5g"?3279165:262143) || p+0>(domain=="common/5g"?1007:503)) { bad=1; break }
                if (++count>6) { bad=1; break }
                if (count==1) { first=f+0; pci=p+0 }
                pairs=pairs (count>1?",":"") (f+0) ":" (p+0)
                human=human (count>1?", ":"") (f+0) "/" (p+0)
            }
        }
        END {
            if (bad || (clear && count) || clear>1) print "unknown||||"
            else if (count) print "locked|" first "|" pci "|" pairs "|" human
            else if (clear==1) print "unlocked||||"
            else print "unknown||||"
        }'
}

r652_imsi(){
    [ "$(qnwlock_cmd_status "$1")" = ok ] || return 1
    printf '%s\n' "$1" | awk '{ sub(/\r$/,""); sub(/^[[:space:]]+/,""); sub(/[[:space:]]+$/,"") }
        $0=="OK" { stop=1; next }
        !stop && /^[0-9]+$/ { v=$0; n++ }
        END { if (n==1 && length(v)>=14 && length(v)<=16) print v; else exit 1 }'
}

r652_usb_token(){
    local path bus dev
    path=$(uci -q get "qmodem.$1.path") || return 1
    [ -n "$path" ] || return 1
    bus=$(cat "${path%/}/busnum" 2>/dev/null) || return 1
    dev=$(cat "${path%/}/devnum" 2>/dev/null) || return 1
    case "$bus:$dev" in :*|*:|*[!0-9:]*) return 1;; esac
    [ "$bus" -gt 0 ] && [ "$dev" -gt 0 ] || return 1
    printf '%s:%s\n' "$bus" "$dev"
}

r652_boot_locked(){
    local section="$1" delay token stamp saved cur cmd domain tail rb response
    flock -n 5 || return 0
    token=$(r652_usb_token "$section") || return 0
    stamp="/var/run/qmodem/lockcell_boot_${section}.stamp"
    [ "$(cat "$stamp" 2>/dev/null)" != "$token" ] || return 0
    [ "$(cat "$stamp.attempt" 2>/dev/null)" != "$token" ] || return 0
    [ "$(uci -q get "qmodem.$section.lockcell_boot_hook_enabled")" = 1 ] || return 0
    saved=$(uci -q get "qmodem.$section.lockcell_boot_hook_sim_id")
    cmd=$(uci -q get "qmodem.$section.lockcell_boot_hook_at_cmds")
    # R652 saves exactly one verified Unisoc target. Old unbound/multi-command lists stay dormant.
    [ -n "$saved" ] && printf '%s\n' "$cmd" | grep -Eq '^AT\+QNWLOCK="common/(5g|lte)",1,[0-9]+,[0-9]+$' || return 0
    domain=${cmd#*\"}; domain=${domain%%\"*}
    tail=${cmd#*,1,}
    [ "$cmd" = "AT+QNWLOCK=\"$domain\",1,$tail" ] || return 0
    case "$domain" in
        common/5g) [ "${tail%,*}" -le 3279165 ] && [ "${tail#*,}" -le 1007 ] || return 0 ;;
        common/lte) [ "${tail%,*}" -le 262143 ] && [ "${tail#*,}" -le 503 ] || return 0 ;;
        *) return 0 ;;
    esac
    [ "${tail%,*}" -gt 0 ] || return 0
    delay=$(uci -q get "qmodem.$section.lockcell_boot_hook_delay")
    case "$delay" in ''|*[!0-9]*) delay=15;; esac
    [ "$delay" -le 60 ] 2>/dev/null || delay=15
    printf '%s\n' "$token" > "$stamp.attempt" || return 0
    [ "$delay" -eq 0 ] || sleep "$delay"
    [ "$(r652_usb_token "$section")" = "$token" ] || return 0
    r652_renew || return 1
    if ! response=$(r652_send 'AT+CIMI') || ! cur=$(r652_imsi "$response"); then
        sleep 2
        [ "$(r652_usb_token "$section")" = "$token" ] && r652_renew || return 1
        response=$(r652_send 'AT+CIMI') && cur=$(r652_imsi "$response") || return 1
    fi
    [ "$cur" = "$saved" ] || return 1
    response=$(r652_send "$cmd") || return 1
    case "$(qnwlock_cmd_status "$response")" in
        ok|unknown) ;;
        *) return 1 ;;
    esac
    response=$(r652_send "AT+QNWLOCK=\"$domain\"") || return 1
    rb=$(parse_unisoc_qnwlock_readback "$response" "$domain")
    [ "${rb%%|*}" = locked ] && [ "$(printf '%s\n' "$rb" | cut -d'|' -f4)" = "${tail%,*}:${tail#*,}" ] || return 1
    [ "$(r652_usb_token "$section")" = "$token" ] && printf '%s\n' "$token" > "$stamp"
}

r652_boot_once(){
    mkdir -p /var/run/qmodem /var/lock || return 0
    r652_boot_locked "$1" 5>"/var/lock/r652-cell-$1.lock" ||
        logger -t qmodem "Skipped or unverified cell restore on $1; paused for this USB cycle"
    return 0
}
'''
must_replace(QSETTINGS_SH, 'apply_one()\n{', r652_response + r'''
r652_renew(){ renew_lease; }
r652_send(){
    local reply
    reply=$(send_at "$1") || return 1
    printf '%s' "$reply" | jsonfilter -e '@.response'
}

apply_one()
{''', "A3 share one verified boot target across transports")
new_qsettings_lock = '''\tconfig_get status "$section" lockcell_boot_hook_enabled 0
\t[ "$status" != 1 ] || r652_boot_once "$section"'''

must_replace(QSETTINGS_SH, old_qsettings_lock, new_qsettings_lock, "A3 qmodem-settings hardware-cycle & SIM guard for lockcell boot hook")

HOOK_SH = "feeds/qmodem/application/qmodem/files/usr/share/qmodem/modem_hook.sh"
old_hook_lock = '''_execute_lockcell_boot_hook(){
    local enabled lockcell_delay

    [ "$init_type" = "post_init" ] || return 0

    config_get enabled $config_section lockcell_boot_hook_enabled
    qmodem_bool_enabled "$enabled" || return 0

    config_get lockcell_delay $config_section lockcell_boot_hook_delay
    [ -z "$lockcell_delay" ] && lockcell_delay="15"
    sleep "$lockcell_delay"

    config_list_foreach $config_section lockcell_boot_hook_at_cmds _execute_ats
}'''

new_hook_lock = '''r652_renew(){ return 0; }
r652_send(){ at "$at_port" "$1"; }
_execute_lockcell_boot_hook(){
    [ "$init_type" = "post_init" ] || return 0
    r652_boot_once "$config_section"
}'''

must_replace(HOOK_SH, old_hook_lock, new_hook_lock, "A3 modem_hook.sh hardware-cycle & SIM guard for lockcell boot hook")

# ==============================================================================
# 4. modem_util.sh: shared SIM/USB verification and checked UCI persistence
# ==============================================================================
UTIL_SH = "feeds/qmodem/application/qmodem/files/usr/share/qmodem/modem_util.sh"

must_replace(UTIL_SH, 'qmodem_lockcell_boot_hook_clear()\n{', r652_response + r'''
# Isolate deltas until the full replacement is ready. Serialize only the UCI transaction.
r652_cell_config() (
    local section="$1" cmd="$2" sim="$3" key tmp
    [ -n "$section" ] || exit 1
    umask 077
    exec 8>/var/lock/qmodem-config.lock
    flock -n 8 || exit 1
    local pending
    pending=$(uci -q changes qmodem) || exit 1
    [ -z "$pending" ] || exit 1
    tmp=$(mktemp -d /tmp/r652-cell.XXXXXX) || exit 1
    trap 'rm -f "$tmp/qmodem"; rmdir "$tmp" 2>/dev/null || :' EXIT
    cell_uci(){ uci -q -t "$tmp" "$@"; }
    [ "$(cell_uci get "qmodem.$section")" = modem-device ] || exit 1
    for key in enabled delay at_cmds sim_id; do
        key="qmodem.$section.lockcell_boot_hook_$key"
        if cell_uci get "$key" >/dev/null; then cell_uci delete "$key" || exit 1; fi
    done
    if [ -n "$cmd" ]; then
        [ -n "$sim" ] || exit 1
        cell_uci set "qmodem.$section.lockcell_boot_hook_sim_id=$sim" &&
        cell_uci set "qmodem.$section.lockcell_boot_hook_delay=15" &&
        cell_uci add_list "qmodem.$section.lockcell_boot_hook_at_cmds=$cmd" &&
        cell_uci set "qmodem.$section.lockcell_boot_hook_enabled=1" || exit 1
    fi
    cell_uci commit qmodem || exit 1
    if [ -n "$cmd" ]; then
        [ "$(uci -q get "qmodem.$section.lockcell_boot_hook_enabled")" = 1 ] &&
        [ "$(uci -q get "qmodem.$section.lockcell_boot_hook_at_cmds")" = "$cmd" ] &&
        [ "$(uci -q get "qmodem.$section.lockcell_boot_hook_sim_id")" = "$sim" ] || exit 1
    else
        for key in enabled delay at_cmds sim_id; do
            if uci -q get "qmodem.$section.lockcell_boot_hook_$key" >/dev/null; then exit 1; fi
        done
    fi
    rm -f "/var/run/qmodem/lockcell_boot_${section}.stamp" "/var/run/qmodem/lockcell_boot_${section}.stamp.attempt"
)

qmodem_lockcell_boot_hook_clear()
{''', "A2/A3 shared parser, replay and private UCI changes")
must_replace(UTIL_SH, 'qmodem_testcase_collect_enabled()\n{', r'''qmodem_testcase_collect_enabled()
{
  case "$1" in *+CPIN=*|*+CIMI*|*+QCCID*|*+ICCID*) return 1;; esac''', "A7 skip sensitive AT fixtures")
for tool in ("at", "fastat"):
    anchor = '  if qmodem_testcase_collect_enabled; then\n    local response_file rc\n    response_file=$(mktemp /tmp/qmodem_at_response.XXXXXX) || {\n      if [ "$(uci get qmodem.main.at_tool 2>/dev/null)" == "1" ]; then\n        sms_tool_q ' + ('-t 1 ' if tool == "fastat" else '') + '-d $at_port at "$atcmd"'
    must_replace(UTIL_SH, anchor, anchor.replace("collect_enabled;", 'collect_enabled "$atcmd";'), "A7 check command in " + tool)


# ==============================================================================
# 5. modem_dial.sh (A4, A5, A6, A7):
#    - A7: require explicit ICCID binding; guard uncertain PIN submissions across reboots
#    - A6: idempotent 3-mode (ip / ipv6 / ipv4v6) set_if() lifecycle & Relay ownership
#    - A4: Quectel Unisoc AT+QNETDEVCTL=$pdp_index,1,1 parameter order
#    - A5: reset unexpected_response_count on valid response, bounded backoff on no-IP
# ==============================================================================
DIAL_SH = "feeds/qmodem/application/qmodem/files/usr/share/qmodem/modem_dial.sh"

old_unlock_sim = '''unlock_sim()
{
    pin=$1
    sim_lock_file="/var/run/qmodem/${modem_config}_dir/pincode"
    lock ${sim_lock_file}.lock
    if [ -f $sim_lock_file ] && [ "$pin" == "$(cat $sim_lock_file)"];then
        m_debug "pin code is already try"
    else
        
        res=$(cmd_dial_cpin_unlock "$at_port" "$pin")
        case "$?" in
            0)
                m_debug "unlock sim card with pin code $pin success"
                ;;
            *)
                echo $pin > $sim_lock_file
                m_debug "info" "unlock sim card with pin code $pin failed,block try until nextboot"
                ;;
        esac
    fi
    lock -u ${sim_lock_file}.lock

}'''

new_unlock_sim = r'''r652_pin_iccid()
{
    local query raw id
    for query in AT+QCCID AT+ICCID; do
        raw=$(cmd_dial_command "$at_port" "$query" 2>/dev/null) || continue
        [ "$(qnwlock_at_status "$raw")" = ok ] || continue
        id=$(printf '%s\n' "$raw" | tr -d '\r' | sed -nE 's/^[[:space:]]*\+ICCID:[[:space:]]*"?([0-9]{18,22}[Ff]?)"?[[:space:]]*$/\1/p; s/^[[:space:]]*\+QCCID:[[:space:]]*"?([0-9]{18,22}[Ff]?)"?[[:space:]]*$/\1/p' | sed 's/[Ff]$//')
        case "$id" in ''|*[!0-9]*) continue;; esac
        printf '%s\n' "$id"
        return 0
    done
    return 1
}

unlock_sim()
(
    local pin="$1" sim_iccid bound slot raw tag guard
    case "$pin" in ''|*[!0-9]*) return 1;; esac
    [ "${#pin}" -ge 4 ] && [ "${#pin}" -le 8 ] || return 1
    umask 077
    mkdir -p /var/lock /etc/qmodem || return 1
    exec 5>/var/lock/r652-pin.lock
    flock -n 5 || return 1
    raw=$(cmd_util_quimslot_query "$at_port") || return 1
    [ "$(qnwlock_at_status "$raw")" = ok ] || return 1
    slot=$(printf '%s\n' "$raw" | tr -d '\r' | sed -nE 's/^\+QUIMSLOT:[[:space:]]*([12])[[:space:]]*$/\1/p; s/^\+QUSIMSLOT:[[:space:]]*([12])[[:space:]]*$/\1/p')
    [ "$slot" = "$sim_slot" ] || return 1
    case "$slot" in
        1) config_get bound "$modem_config" pincode_iccid ;;
        2) config_get bound "$modem_config" pincode2_iccid ;;
        *) return 1 ;;
    esac
    bound=$(printf '%s' "$bound" | sed 's/[Ff]$//')
    [ -n "$bound" ] || return 1
    sim_iccid=$(r652_pin_iccid) && [ "$sim_iccid" = "$bound" ] || return 1
    tag=$(printf '%s' "$sim_iccid" | sha256sum | awk '{print $1}')
    [ "${#tag}" = 64 ] || return 1
    guard="/etc/qmodem/pin_fail_guard_$tag"
    [ ! -e "$guard" ] || return 1
    # Compatibility: a previous Run #10 candidate may already have a failed submission.
    [ ! -e "/etc/qmodem/pin_fail_guard_$modem_config" ] || return 1
    raw=$(cmd_dial_cpin_query "$at_port") || return 1
    [ "$(qnwlock_at_status "$raw")" = ok ] &&
        printf '%s\n' "$raw" | tr -d '\r' | grep -Eq '^\+CPIN:[[:space:]]*SIM PIN[[:space:]]*$' || return 1
    # Mark a pending attempt before submitting; only a verified READY clears it.
    printf 'pending\n' > "$guard" || return 1
    cmd_dial_cpin_unlock "$at_port" "$pin" >/dev/null 2>&1
    sleep 1
    raw=$(cmd_dial_cpin_query "$at_port") || return 1
    if [ "$(qnwlock_at_status "$raw")" = ok ] &&
       printf '%s\n' "$raw" | tr -d '\r' | grep -Eq '^\+CPIN:[[:space:]]*READY[[:space:]]*$' &&
       [ "$(r652_pin_iccid)" = "$sim_iccid" ]; then
        rm -f "$guard"
        return 0
    fi
    m_debug "Automatic PIN paused for this SIM; verify manually before retrying"
    return 1
)'''

must_replace(DIAL_SH, '&& unlock_sim $pincode', '&& unlock_sim "$pincode"', "A7 quote PIN input")
NET_JS = "feeds/qmodem/luci/luci-app-qmodem-next/htdocs/luci-static/resources/view/qmodem/network_config.js"
must_replace(NET_JS, """	o = s.option(form.Flag, 'ra_master', _('RA Master'));
	o.description = _('Caution: Enabling this option will make it the IPV6 RA Master, and only one interface can be configured as such.');
	o.default = '0';""", """	o = s.option(form.Flag, 'ra_master', _('RA Master'));
	o.description = '默认使用 IPv6 中继。已有其他上游时不抢占，启用中继时忽略扩展前缀。';
	o.default = '1';""", "A6 keep LuCI implicit Relay default aligned with backend")
must_replace(NET_JS, """	o = s.option(form.Value, 'pincode', _('PIN Code'));
	o.description = _('If the PIN code is not set, leave it blank.');
	o.rmempty = true;
	o.modalonly = true;""", r"""	['pincode', 'pincode2'].forEach(function(key, i) {
		var pin = s.option(form.Value, key, _('PIN Code') + ' ' + (i + 1));
		pin.password = true;
		pin.rmempty = true;
		pin.modalonly = true;
		pin.validate = function(section, value) {
			return !value || /^[0-9]{4,8}$/.test(value) || '请输入 4 至 8 位数字。';
		};
		var card = s.option(form.Value, key + '_iccid', 'SIM ' + (i + 1) + ' ICCID');
		card.description = '自动提交 PIN 仅用于此卡。未绑定、卡槽不明或卡号不符时跳过。失败后需人工确认。';
		card.rmempty = true;
		card.modalonly = true;
		card.validate = function(section, value) {
			return !value || /^[0-9]{18,22}[Ff]?$/.test(value) || '请填写 SIM 卡 ICCID。';
		};
	});""", "A7 explicit per-slot SIM binding for PIN")


must_replace(DIAL_SH, old_unlock_sim, new_unlock_sim, "A7 modem_dial.sh safe unlock_sim without plaintext PIN or reboot retry burn")

must_replace(
    DIAL_SH,
    '    config_get manufacturer $modem_config manufacturer',
    '    config_get manufacturer $modem_config manufacturer\n    [ -z "$vendor" ] && vendor="$manufacturer"',
    "modem_dial.sh sync vendor from manufacturer"
)

must_replace(
    DIAL_SH,
    '''        [ -z "$auth" ] && config_get auth $modem_config auth
        [ -z "$pin" ] && config_get pincode $modem_config pincode
        ;;''',
    '''        [ -z "$auth" ] && config_get auth $modem_config auth
        # A7: never inherit slot 1 pincode when slot 2 pincode2 is empty
        ;;''',
    "A7 modem_dial.sh prevent slot 2 inheriting slot 1 pincode"
)

old_set_if_body = '''    interface=$(uci -q get network.$interface_name)
    interfacev6=$(uci -q get network.$interface6_name)
    if [ -n "$interface" ] && [ "$(uci -q get network.$interface_name.proto)" != "$proto" ]; then
        uci set network.$interface_name.proto="$proto"
        network_reload_flag=1
    fi
    num=$(qmodem_wan_zone)
    [ -n "$num" ] || { qmodem_config_unlock; return 1; }
    if [ "$env4" -eq 1 ];then
        if [ -z "$interface" ];then
            uci set network.${interface_name}=interface
            uci set network.${interface_name}.modem_config="${modem_config}"
            uci set network.${interface_name}.proto="${proto}"
            uci set network.${interface_name}.defaultroute='1'
            uci set network.${interface_name}.metric="${metric}"
            uci del network.${interface_name}.dns
            if [ -n "$dns_list" ];then
                uci set network.${interface_name}.peerdns='0'
                for dns in $dns_list;do
                    uci add_list network.${interface_name}.dns="${dns}"
                done
            else
                uci del network.${interface_name}.peerdns
            fi
            local wwan_num=$(uci -q get firewall.$num.network | grep -w "${interface_name}" | wc -l)
            if [ "$wwan_num" = "0" ]; then
                append_to_fw_zone $num ${interface_name}
            fi
            network_reload_flag=1
            firewall_reload_flag=1
            m_debug "create interface $interface_name with proto $proto and metric $metric"
        fi
    else
        if [ -n "$interface" ];then
            uci delete network.${interface_name}
            network_reload_flag=1
            m_debug "delete interface $interface_name"
        fi
    fi
    if [ "$env6" -eq 1 ];then
        if [ -z "$interfacev6" ];then
            # uci set network.lan.ipv6='1' # user decide themself whether to enable IPv6 on LAN.
            # uci set network.lan.ip6assign='64'
            uci set network.${interface6_name}='interface'
            uci set network.${interface6_name}.modem_config="${modem_config}"
            uci set network.${interface6_name}.proto="${protov6}"
            uci set network.${interface6_name}.ifname="@${interface_name}"
            uci set network.${interface6_name}.device="@${interface_name}"
            uci set network.${interface6_name}.metric="${metric}"
            
            local wwan6_num=$(uci -q get firewall.$num.network | grep -w "${interface6_name}" | wc -l)
            if [ "$wwan6_num" = "0" ]; then
                append_to_fw_zone $num ${interface6_name}
            fi
            network_reload_flag=1
            firewall_reload_flag=1
            m_debug "create interface $interface6_name with proto $protov6 and metric $metric"
        fi
        if [ "$ra_master" = "1" ];then
            uci set dhcp.${interface6_name}='dhcp'
            uci set dhcp.${interface6_name}.interface="${interface6_name}"
            uci set dhcp.${interface6_name}.ra='relay'
            uci set dhcp.${interface6_name}.ndp='relay'
            uci set dhcp.${interface6_name}.master='1'
            uci set dhcp.${interface6_name}.ignore='1'
            uci set dhcp.lan.ra='relay'
            uci set dhcp.lan.ndp='relay'
            uci set dhcp.lan.dhcpv6='relay'
            dhcp_reload_flag=1
        elif [ "$extend_prefix" = "1" ];then
            uci set network.${interface6_name}.extendprefix=1
            dhcpv6=$(uci -q get dhcp.${interface6_name})
            if [ -n "$dhcpv6" ];then
                uci delete dhcp.${interface6_name}
                dhcp_reload_flag=1
            fi
        else
            dhcpv6=$(uci -q get dhcp.${interface6_name})
            if [ -n "$dhcpv6" ];then
                uci delete dhcp.${interface6_name}
                dhcp_reload_flag=1
            fi
        fi
    else
        if [ -n "$interfacev6" ];then
            uci delete network.${interface6_name}
            network_reload_flag=1
            dhcpv6=$(uci -q get dhcp.${interface6_name})
            if [ -n "$dhcpv6" ];then
                dhcp_reload_flag=1
            fi
            m_debug "delete interface $interface6_name"
        fi
    fi


    set_modem_netcard=$modem_netcard
    if [ -z "$set_modem_netcard" ];then
        m_debug "no netcard found"
    fi
    ethernet_check=$(handle_5gethernet)
    if [ -n "$ethernet_check" ] && [ -n "/sys/class/net/$ethernet_5g" ] && [ -n "$ethernet_5g" ];then
        set_modem_netcard=$ethernet_5g
    fi
    if [ "$bridge_manager" = "misectel-interface-v1" ]; then
        if [ "$bridge_enabled" = "1" ]; then
            if ! external_bridge_manager apply "$set_modem_netcard"; then
                ifdown "${interface_name}" >/dev/null 2>&1
                m_debug "managed bridge setup failed; interface remains down"
                qmodem_config_unlock
                return 1
            fi
            target_netcard="$bridge_device_name"
        else
            if ! external_bridge_manager release "$set_modem_netcard"; then
                m_debug "managed bridge release failed"
                qmodem_config_unlock
                return 1
            fi
            target_netcard="$set_modem_netcard"
        fi
    elif [ "$bridge_enabled" = "1" ]; then
        if ! ensure_bridge_passthrough "$set_modem_netcard"; then
            m_debug "modem bridge port policy failed; interface remains down"
            qmodem_config_unlock
            return 1
        fi
        if ! ensure_bridge_management_interface; then
            m_debug "invalid bridge management IP: $bridge_management_ip"
        fi
        target_netcard="$bridge_device_name"
    else
        cleanup_bridge_passthrough || { qmodem_config_unlock; return 1; }
        target_netcard="$set_modem_netcard"
    fi
    [ -z "$target_netcard" ] && target_netcard="$set_modem_netcard"

    #set led
    set_led "net" $modem_config $set_modem_netcard
    origin_netcard=$(uci -q get network.$interface_name.ifname)
    origin_device=$(uci -q get network.$interface_name.device)
    origin_metric=$(uci -q get network.$interface_name.metric)
    origin_proto=$(uci -q get network.$interface_name.proto)
    if [ "$origin_netcard" == "$target_netcard" ] && [ "$origin_device" == "$target_netcard" ] && [ "$origin_metric" == "$metric" ] && [ "$origin_proto" == "$proto" ];then
        m_debug "interface $interface_name already set to $target_netcard"
    else
        uci set network.${interface_name}.ifname="${target_netcard}"
        uci set network.${interface_name}.device="${target_netcard}"
        uci set network.${interface_name}.modem_config="${modem_config}"
        if [ "$env4" -eq 1 ];then
            uci set network.${interface_name}.proto="${proto}"
            uci set network.${interface_name}.metric="${metric}"
        fi
        if [ "$env6" -eq 1 ];then
            uci set network.${interface6_name}.proto="${protov6}"
            uci set network.${interface6_name}.metric="${metric}"
        fi
        interface_update_flag=1
        m_debug "set interface $interface_name to $target_netcard"
    fi

    [ "$bridge_qmodem_dirty" -eq 0 ] || uci commit qmodem
    if [ "$network_reload_flag" -eq 1 ] || [ "$interface_update_flag" -eq 1 ] || [ "$bridge_network_dirty" -eq 1 ]; then uci commit network; fi
    [ "$firewall_reload_flag" -eq 0 ] || uci commit firewall
    [ "$dhcp_reload_flag" -eq 0 ] || uci commit dhcp
    qmodem_config_unlock
    if [ "$network_reload_flag" -eq 1 ] || [ "$interface_update_flag" -eq 1 ] || [ "$bridge_network_dirty" -eq 1 ]; then
        if [ "$bridge_network_dirty" -eq 1 ]; then /etc/init.d/network restart
        else ifup "$interface_name"; [ "$env6" != 1 ] || ifup "$interface6_name"; fi
    fi
    [ "$firewall_reload_flag" -eq 0 ] || /etc/init.d/firewall restart
    [ "$dhcp_reload_flag" -eq 0 ] || /etc/init.d/dhcp restart'''

must_replace(DIAL_SH, '''set_if()
{
    qmodem_config_lock || return 1''', r'''# LAN relay is borrowed from its previous owner only during a managed IPv6 session.
r652_relay_owned()
{
    local name="$1" owner
    owner=$(uci -q get "dhcp.$name.r652_owner")
    [ "$owner" = "$modem_config" ] && return 0
    # Recognise Run #9 only when the upstream interface and all relay flags agree.
    [ -z "$owner" ] && [ "$(uci -q get "network.$name.modem_config")" = "$modem_config" ] &&
        [ "$(uci -q get "dhcp.$name.interface")" = "$name" ] &&
        [ "$(uci -q get "dhcp.$name.master")" = 1 ] &&
        [ "$(uci -q get "dhcp.$name.ra")" = relay ] &&
        [ "$(uci -q get "dhcp.$name.ndp")" = relay ] &&
        [ "$(uci -q get "dhcp.$name.dhcpv6")" = relay ]
}

r652_other_master()
{
    uci -q show dhcp | awk -F. -v own="$1" '$2!=own && $3=="master=\0471\047" {found=1} END {exit !found}'
}

r652_lan_relay()
{
    local mode="$1" name="$2" owner key old value
    owner=$(uci -q get dhcp.lan.r652_owner)
    [ -z "$owner" ] || [ "$owner" = "$modem_config" ] || return 0
    if [ "$mode" = on ]; then
        [ -z "$owner" ] || return 0
        [ "$(uci -q get dhcp.lan)" = dhcp ] || return 0
        for key in ra dhcpv6 ndp; do
            old=$(uci -q get "dhcp.lan.$key")
            # A pre-existing relay with no other master has no independent server mode to restore.
            [ "$old" != relay ] || old=disabled
            uci -q set "dhcp.lan.r652_prev_$key=${old:-unset}"
            uci -q set "dhcp.lan.$key=relay"
        done
        uci -q set "dhcp.lan.r652_owner=$modem_config"
    else
        [ "$owner" = "$modem_config" ] || return 0
        local restore=1
        if r652_other_master "$name"; then restore=0; fi
        for key in ra dhcpv6 ndp; do
            old=$(uci -q get "dhcp.lan.r652_prev_$key")
            value=$(uci -q get "dhcp.lan.$key")
            if [ "$restore" = 1 ] && [ "$value" = relay ]; then
                case "$old" in
                    unset) uci -q delete "dhcp.lan.$key" ;;
                    server|hybrid|disabled) uci -q set "dhcp.lan.$key=$old" ;;
                esac
            fi
            uci -q delete "dhcp.lan.r652_prev_$key"
        done
        uci -q delete dhcp.lan.r652_owner
    fi
    dhcp_reload_flag=1
}

r652_release_relay()
{
    local name="$1"
    if r652_relay_owned "$name"; then
        # Adopt an unmarked Run #9 relay only if its LAN triple was also managed.
        if [ -z "$(uci -q get dhcp.lan.r652_owner)" ] &&
           [ "$(uci -q get dhcp.lan.ra)" = relay ] &&
           [ "$(uci -q get dhcp.lan.dhcpv6)" = relay ] &&
           [ "$(uci -q get dhcp.lan.ndp)" = relay ] && ! r652_other_master "$name"; then
            r652_lan_relay on "$name"
        fi
        uci -q delete "dhcp.$name"
        dhcp_reload_flag=1
    fi
    r652_lan_relay off "$name"
}

set_if()
{
    local env4 env6 v4_changed=0 v6_changed=0 removed=0 ethernet_check=""
    local interface interfacev6 num target_netcard set_modem_netcard
    local firewall_reload_flag dhcp_reload_flag network_reload_flag interface_update_flag
    case "$pdp_type" in
        IP|ip|ipv4|IPV4) pdp_type=ip ;;
        IPV6|ipv6) pdp_type=ipv6 ;;
        IPV4V6|ipv4v6) pdp_type=ipv4v6 ;;
        ethernet) [ "$bridge_enabled" = 1 ] || return 1 ;;
        *) m_debug "Invalid PDP type; leaving network untouched"; return 1 ;;
    esac
    if [ -n "$ethernet_5g" ] && [ -d "/sys/class/net/$ethernet_5g" ]; then
        ethernet_check=$(handle_5gethernet)
    fi
    qmodem_config_lock || return 1''', "A6 local flags, reject unknown PDP, preserve LAN owner")

new_set_if_body = r'''    num=$(qmodem_wan_zone)
    [ -n "$num" ] || { qmodem_config_unlock; return 1; }

    # Resolve physical / bridge target_netcard first so IPv4 and IPv6 can be compared independently (A6)
    set_modem_netcard=$modem_netcard
    if [ "$ethernet_check" = 1 ] && [ -n "$ethernet_5g" ] && [ -d "/sys/class/net/$ethernet_5g" ]; then
        set_modem_netcard=$ethernet_5g
    fi
    [ -n "$set_modem_netcard" ] || { qmodem_config_unlock; return 1; }
    if [ "$bridge_manager" = "misectel-interface-v1" ]; then
        if [ "$bridge_enabled" = "1" ]; then
            if ! external_bridge_manager apply "$set_modem_netcard"; then
                ifdown "${interface_name}" >/dev/null 2>&1
                m_debug "managed bridge setup failed; interface remains down"
                qmodem_config_unlock
                return 1
            fi
            target_netcard="$bridge_device_name"
        else
            if ! external_bridge_manager release "$set_modem_netcard"; then
                m_debug "managed bridge release failed"
                qmodem_config_unlock
                return 1
            fi
            target_netcard="$set_modem_netcard"
        fi
    elif [ "$bridge_enabled" = "1" ]; then
        if ! ensure_bridge_passthrough "$set_modem_netcard"; then
            m_debug "modem bridge port policy failed; interface remains down"
            qmodem_config_unlock
            return 1
        fi
        if ! ensure_bridge_management_interface; then
            m_debug "invalid bridge management IP: $bridge_management_ip"
        fi
        target_netcard="$bridge_device_name"
    else
        cleanup_bridge_passthrough || { qmodem_config_unlock; return 1; }
        target_netcard="$set_modem_netcard"
    fi
    [ -z "$target_netcard" ] && target_netcard="$set_modem_netcard"
    set_led "net" $modem_config $set_modem_netcard

    interface=$(uci -q get "network.${interface_name}")
    interfacev6=$(uci -q get "network.${interface6_name}")
    v4_changed=0
    v6_changed=0

    # --- IPv4 lifecycle (only touched when env4=1; cleanly deleted when env4=0) ---
    if [ "$env4" -eq 1 ]; then
        if [ -z "$interface" ]; then
            uci set network.${interface_name}='interface'
            uci set network.${interface_name}.modem_config="${modem_config}"
            uci set network.${interface_name}.proto="${proto}"
            uci set network.${interface_name}.defaultroute='1'
            uci set network.${interface_name}.metric="${metric}"
            uci set network.${interface_name}.ifname="${target_netcard}"
            uci set network.${interface_name}.device="${target_netcard}"
            uci -q delete network.${interface_name}.dns
            if [ -n "$dns_list" ]; then
                uci set network.${interface_name}.peerdns='0'
                for dns in $dns_list; do
                    uci add_list network.${interface_name}.dns="${dns}"
                done
            else
                uci -q delete network.${interface_name}.peerdns
            fi
            v4_changed=1
            network_reload_flag=1
            m_debug "create interface $interface_name with proto $proto and metric $metric"
        else
            if [ "$(uci -q get network.${interface_name}.ifname)" != "$target_netcard" ] || \
               [ "$(uci -q get network.${interface_name}.device)" != "$target_netcard" ] || \
               [ "$(uci -q get network.${interface_name}.proto)" != "$proto" ] || \
               [ "$(uci -q get network.${interface_name}.metric)" != "$metric" ] || \
               [ "$(uci -q get network.${interface_name}.modem_config)" != "$modem_config" ]; then
                uci set network.${interface_name}.ifname="${target_netcard}"
                uci set network.${interface_name}.device="${target_netcard}"
                uci set network.${interface_name}.modem_config="${modem_config}"
                uci set network.${interface_name}.proto="${proto}"
                uci set network.${interface_name}.metric="${metric}"
                v4_changed=1
                interface_update_flag=1
                m_debug "set interface $interface_name to $target_netcard"
            else
                m_debug "interface $interface_name already set to $target_netcard"
            fi
        fi
        local wwan_num=$(uci -q get firewall.$num.network | grep -w "${interface_name}" | wc -l)
        if [ "$wwan_num" = "0" ]; then
            append_to_fw_zone $num ${interface_name}
            firewall_reload_flag=1
        fi
    else
        if [ -n "$interface" ]; then
            uci delete network.${interface_name}
            remove_from_fw_zone "$num" "$interface_name" && firewall_reload_flag=1
            removed=1
            network_reload_flag=1
            m_debug "delete interface $interface_name"
        fi
    fi

    # --- IPv6 lifecycle (ipv4v6 -> @interface_name; ipv6 -> target_netcard; ip -> deleted + dhcp.<v6> deleted) ---
    if [ "$env6" -eq 1 ]; then
        local target_v6_dev="@${interface_name}"
        [ "$env4" -eq 0 ] && target_v6_dev="${target_netcard}"

        if [ -z "$interfacev6" ]; then
            uci set network.${interface6_name}='interface'
            uci set network.${interface6_name}.modem_config="${modem_config}"
            uci set network.${interface6_name}.proto="${protov6}"
            uci set network.${interface6_name}.ifname="${target_v6_dev}"
            uci set network.${interface6_name}.device="${target_v6_dev}"
            uci set network.${interface6_name}.metric="${metric}"
            v6_changed=1
            network_reload_flag=1
            m_debug "create interface $interface6_name with proto $protov6 device $target_v6_dev and metric $metric"
        else
            if [ "$(uci -q get network.${interface6_name}.ifname)" != "$target_v6_dev" ] || \
               [ "$(uci -q get network.${interface6_name}.device)" != "$target_v6_dev" ] || \
               [ "$(uci -q get network.${interface6_name}.proto)" != "$protov6" ] || \
               [ "$(uci -q get network.${interface6_name}.metric)" != "$metric" ] || \
               [ "$(uci -q get network.${interface6_name}.modem_config)" != "$modem_config" ]; then
                uci set network.${interface6_name}.ifname="${target_v6_dev}"
                uci set network.${interface6_name}.device="${target_v6_dev}"
                uci set network.${interface6_name}.modem_config="${modem_config}"
                uci set network.${interface6_name}.proto="${protov6}"
                uci set network.${interface6_name}.metric="${metric}"
                v6_changed=1
                interface_update_flag=1
                m_debug "set interface $interface6_name to $target_v6_dev"
            fi
        fi
        local wwan6_num=$(uci -q get firewall.$num.network | grep -w "${interface6_name}" | wc -l)
        if [ "$wwan6_num" = "0" ]; then
            append_to_fw_zone $num ${interface6_name}
            firewall_reload_flag=1
        fi

        # Relay wins over stale extend_prefix. Prefix extension requires explicit relay opt-out.
        local desired_extend=""
        if [ "$ra_master" = 0 ] && [ "$extend_prefix" = 1 ]; then desired_extend=1; fi
        if [ "$(uci -q get network.${interface6_name}.extendprefix)" != "$desired_extend" ]; then
            if [ -n "$desired_extend" ]; then
                uci set network.${interface6_name}.extendprefix=1
            else
                uci -q delete network.${interface6_name}.extendprefix
            fi
            v6_changed=1
            network_reload_flag=1
        fi
        if [ "$ra_master" = 0 ] || r652_other_master "$interface6_name"; then
            r652_release_relay "$interface6_name"
        elif ! uci -q get "dhcp.$interface6_name" >/dev/null || r652_relay_owned "$interface6_name"; then
            if [ "$(uci -q get dhcp.${interface6_name})" != "dhcp" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.interface)" != "${interface6_name}" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.ra)" != "relay" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.dhcpv6)" != "relay" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.ndp)" != "relay" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.master)" != "1" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.ignore)" != "1" ] || \
               [ "$(uci -q get dhcp.${interface6_name}.r652_owner)" != "$modem_config" ]; then
                uci set dhcp.${interface6_name}='dhcp'
                uci set dhcp.${interface6_name}.interface="${interface6_name}"
                uci set dhcp.${interface6_name}.ra='relay'
                uci set dhcp.${interface6_name}.dhcpv6='relay'
                uci set dhcp.${interface6_name}.ndp='relay'
                uci set dhcp.${interface6_name}.master='1'
                uci set dhcp.${interface6_name}.ignore='1'
                uci set dhcp.${interface6_name}.r652_owner="$modem_config"
                dhcp_reload_flag=1
            fi
            r652_lan_relay on "$interface6_name"
        fi
    else
        r652_release_relay "$interface6_name"
        if [ -n "$interfacev6" ]; then
            uci delete network.${interface6_name}
            remove_from_fw_zone "$num" "$interface6_name" && firewall_reload_flag=1
            removed=1
            network_reload_flag=1
            m_debug "delete interface $interface6_name"
        fi
    fi

    [ "$bridge_qmodem_dirty" -eq 0 ] || uci commit qmodem
    if [ "$network_reload_flag" -eq 1 ] || [ "$interface_update_flag" -eq 1 ] || [ "$bridge_network_dirty" -eq 1 ]; then uci commit network; fi
    [ "$firewall_reload_flag" -eq 0 ] || uci commit firewall
    [ "$dhcp_reload_flag" -eq 0 ] || uci commit dhcp
    qmodem_config_unlock
    if [ "$network_reload_flag" -eq 1 ] || [ "$interface_update_flag" -eq 1 ] || [ "$bridge_network_dirty" -eq 1 ]; then
        if [ "$bridge_network_dirty" -eq 1 ]; then
            /etc/init.d/network restart
        elif [ "$removed" = 1 ] && [ "$v4_changed" = 0 ] && [ "$v6_changed" = 0 ]; then
            ubus call network reload >/dev/null
        else
            [ "$env4" != 1 ] || [ "$v4_changed" != 1 ] || ifup "$interface_name"
            [ "$env6" != 1 ] || [ "$v6_changed" != 1 ] || ifup "$interface6_name"
        fi
    fi
    [ "$firewall_reload_flag" -eq 0 ] || /etc/init.d/firewall restart
    [ "$dhcp_reload_flag" -eq 0 ] || /etc/init.d/odhcpd reload'''

must_replace(DIAL_SH, old_set_if_body, new_set_if_body, "A6 modem_dial.sh idempotent IPv4/IPv6/IPv4v6 set_if lifecycle & Relay ownership")

must_replace(DIAL_SH, '    network_reload_needed=0\n    qmodem_reload_needed=0', '''    local dhcp_reload_flag=0
    network_reload_needed=0
    qmodem_reload_needed=0''', "A6 track relay changes on flush")
must_replace(DIAL_SH, '        uci -q delete dhcp.$network_cfg', '''        if r652_relay_owned "$network_cfg"; then
            r652_release_relay "$network_cfg"
        fi''', "A6 preserve foreign DHCP sections on flush")
must_replace(DIAL_SH, '    uci commit network\n    uci commit dhcp\n    [ "$firewall_reload_flag"', '''    uci commit network
    [ "$dhcp_reload_flag" -eq 0 ] || uci commit dhcp
    [ "$firewall_reload_flag"''', "A6 commit DHCP changes only on owned flush")
must_replace(DIAL_SH, '    qmodem_config_unlock\n    if [ "$firewall_reload_flag" -eq 1 ]; then', '''    qmodem_config_unlock
    [ "$dhcp_reload_flag" -eq 0 ] || /etc/init.d/odhcpd reload
    if [ "$firewall_reload_flag" -eq 1 ]; then''', "A6 reload odhcpd after owned flush")

must_replace(
    DIAL_SH,
    '''                "unisoc")
                    at_command="AT+QNETDEVCTL=1,$pdp_index,1" # +QNETDEVCTL: <cid>,<op>,<state> ''',
    '''                "unisoc")
                    at_command="AT+QNETDEVCTL=$pdp_index,1,1" # A4: AT+QNETDEVCTL=<cid>,<op>,<state>''',
    "A4 modem_dial.sh Quectel Unisoc AT+QNETDEVCTL=$pdp_index,1,1"
)

# Keep FD7 as the process singleton. FD5 spans one action in this shell and is restored on return.
must_replace(DIAL_SH, 'dial(){\n    exec 7>', r'''r652_action()
{
    flock -x 5 || return 1
    "$@"
}

dial(){
    exec 7>''', "A8 short dial action mutex")
for fn, suffix in [('set_if', ' || return 1'), ('flush_if', ''), ('at_auto_dial', '')]:
    must_replace(DIAL_SH, '\n    ' + fn + suffix + '\n',
        '\n    r652_action ' + fn + ' 5>"/var/lock/r652-action-${modem_config}.lock"' + suffix + '\n',
        "A8 guard " + fn)

old_monitor_loop = '''    at_dial
    ipv4_cache=$ipv4
    ipv6_cache=$ipv6
    sleep 5
    while true; do
        check_ip
        case $connection_status in
            0)
                at_dial
                sleep 3
                ;;
            -1)
                unexpected_response_count=$((unexpected_response_count+1))
                if [ $unexpected_response_count -gt 3 ]; then
                    at_dial
                    unexpected_response_count=0
                fi
                sleep 5
                ;;
            *)
                if [ "$ipv4" != "$ipv4_cache" ] || [ "$ipv6" != "$ipv6_cache" ]; then
                    handle_ip_change
                    ipv4_cache=$ipv4
                    ipv6_cache=$ipv6
                fi

                pdp_type=$(echo $pdp_type | tr 'A-Z' 'a-z')
                if [ "$pdp_type" = "ipv4v6" ]; then
                    local ifup_time=$(ubus call network.interface.$interface6_name status 2>/dev/null | jsonfilter -e '@.uptime' 2>/dev/null || echo 0)
                    local origin_device=$(uci -q get network.$interface_name.device 2>/dev/null || echo "")
                    [ "$ifup_time" -lt 5 ] && continue
                    rdisc6 $origin_device &
                    ndisc6 fe80::1 $origin_device &
                fi
                sleep 15
                ;;
        esac
        check_logfile_line
    done'''

new_monitor_loop = r'''    r652_action at_dial 5>"/var/lock/r652-action-${modem_config}.lock"
    ipv4_cache=$ipv4
    ipv6_cache=$ipv6
    no_ip_backoff=5
    sleep 5
    while true; do
        check_ip
        case $connection_status in
            0)
                unexpected_response_count=0
                r652_action at_dial 5>"/var/lock/r652-action-${modem_config}.lock"
                sleep "$no_ip_backoff"
                if [ "$no_ip_backoff" -lt 60 ]; then
                    no_ip_backoff=$((no_ip_backoff * 2))
                    [ "$no_ip_backoff" -gt 60 ] && no_ip_backoff=60
                fi
                ;;
            -1)
                unexpected_response_count=$((unexpected_response_count+1))
                if [ "$unexpected_response_count" -gt 3 ]; then
                    if [ -z "$modem_netcard" ] || \
                       { ! ip -4 route show dev "$modem_netcard" 2>/dev/null | grep -q '^default[[:space:]]' && \
                         ! ip -6 route show dev "$modem_netcard" 2>/dev/null | grep -q '^default[[:space:]]'; }; then
                        r652_action at_dial 5>"/var/lock/r652-action-${modem_config}.lock"
                    else
                        m_debug "AT query failed 4 times but $modem_netcard has active routes; skipping disruptive redial"
                    fi
                    unexpected_response_count=0
                fi
                sleep 5
                ;;
            *)
                unexpected_response_count=0
                no_ip_backoff=5
                if [ "$ipv4" != "$ipv4_cache" ] || [ "$ipv6" != "$ipv6_cache" ]; then
                    handle_ip_change
                    ipv4_cache=$ipv4
                    ipv6_cache=$ipv6
                fi
                sleep 15
                ;;
        esac
        check_logfile_line
    done'''

must_replace(DIAL_SH, old_monitor_loop, new_monitor_loop, "A5 modem_dial.sh reset unexpected_response_count, bounded backoff, no rdisc6/ndisc6")

# ==============================================================================
# 6. generic.sh: SIM PIN2/PUK2 match order before SIM PIN/PUK (Run #9/A7)
# ==============================================================================
GENERIC_SH = "feeds/qmodem/application/qmodem/files/usr/share/qmodem/generic.sh"
old_sim_case = '''        *"SIM PIN"*) 
            sim_status="MT is waiting SIM PIN to be given"
            sim_state_code=2
             ;;
        *"SIM PUK"*) 
            sim_status="MT is waiting SIM PUK to be given"
            sim_state_code=3
            ;;
        *"PH-FSIM PIN"*)
            sim_status="MT is waiting phone-to-SIM card password to be given"
            sim_state_code=4
            ;;
        *"PH-FSIM PIN"*) 
            sim_status="MT is waiting phone-to-very first SIM card password to be given"
            sim_state_code=5
            ;;
        *"PH-FSIM PUK"*) 
            sim_status="MT is waiting phone-to-very first SIM card unblocking password to be given"
            sim_state_code=6
            ;;
        *"SIM PIN2"*) 
            sim_status="MT is waiting SIM PIN2 to be given"
            sim_state_code=7
            ;;
        *"SIM PUK2"*) 
            sim_status="MT is waiting SIM PUK2 to be given" 
            sim_state_code=8
            ;;'''

new_sim_case = '''        *"SIM PIN2"*)
            sim_status="MT is waiting SIM PIN2 to be given"
            sim_state_code=7
            ;;
        *"SIM PUK2"*)
            sim_status="MT is waiting SIM PUK2 to be given"
            sim_state_code=8
            ;;
        *"PH-FSIM PIN"*)
            sim_status="MT is waiting phone-to-SIM card password to be given"
            sim_state_code=4
            ;;
        *"PH-FSIM PUK"*)
            sim_status="MT is waiting phone-to-very first SIM card unblocking password to be given"
            sim_state_code=6
            ;;
        *"SIM PIN"*)
            sim_status="MT is waiting SIM PIN to be given"
            sim_state_code=2
            ;;
        *"SIM PUK"*)
            sim_status="MT is waiting SIM PUK to be given"
            sim_state_code=3
            ;;'''

must_replace(GENERIC_SH, old_sim_case, new_sim_case, "generic.sh SIM PIN2/PUK2 match order")

# ==============================================================================
# 7. qmodem_led & 80-wwan-led (B4 & B5):
#    - B4: do not spawn 5s idle watcher when no enabled LED instances exist
#    - B5: move hotplug logger inside matching HC,HC-G80* board branch
# ==============================================================================
QMODEM_LED_INIT = "feeds/qmodem/application/qmodem/files/etc/init.d/qmodem_led"

must_replace(
    QMODEM_LED_INIT,
    '''\tconfig_get_bool enabled "$section" enabled 1
\t[ "$enabled" = 1 ] || return
\tload_entry_script "$section" || {''',
    '''\tconfig_get_bool enabled "$section" enabled 1
\t[ "$enabled" = 1 ] || return
\tHAS_ENABLED_LED_CFG=1
\tload_entry_script "$section" || {''',
    "B4 qmodem_led mark enabled network_detect instance"
)

must_replace(
    QMODEM_LED_INIT,
    '''\tconfig_get_bool enabled "$section" enabled 1
\t[ "$enabled" = 1 ] || return
\tload_modem_status_config "$section" || {''',
    '''\tconfig_get_bool enabled "$section" enabled 1
\t[ "$enabled" = 1 ] || return
\tHAS_ENABLED_LED_CFG=1
\tload_modem_status_config "$section" || {''',
    "B4 qmodem_led mark enabled modem_status instance"
)

must_replace(
    QMODEM_LED_INIT,
    '''start_service()
{
\tsave_led_state
\tconfig_load qmodem_led
\tconfig_foreach start_network_detect_instance network_detect
\treset_modem_registry
\tconfig_foreach start_modem_status_instance modem_status
\tstart_watcher_instance
}''',
    '''start_service()
{
\tHAS_ENABLED_LED_CFG=0
\tsave_led_state
\tconfig_load qmodem_led
\tconfig_foreach start_network_detect_instance network_detect
\treset_modem_registry
\tconfig_foreach start_modem_status_instance modem_status
	if [ "$HAS_ENABLED_LED_CFG" = 1 ]; then start_watcher_instance; fi
	return 0
}''',
    "B4 qmodem_led skip idle watcher when no enabled LED config exists"
)
must_replace(QMODEM_LED_INIT, '''\tservice_running watcher || return 1
\t[ -s "$LED_STATE_FILE" ] || return 1''', r'''	[ -f "$LED_STATE_FILE" ] || return 1
	if grep -Eq '^(network_detect|modem_status)\|[^|]*\|1\|' "$LED_STATE_FILE"; then
		service_running watcher || return 1
	fi''', "B4 accept an idle LED service without a watcher")

WWAN_LED_HP = "feeds/qmodem/application/qmodem/files/etc/hotplug.d/iface/80-wwan-led"
must_replace(
    WWAN_LED_HP,
    '''logger -t hotplug "QModem WWAN LED: ${DEVICE} / Action: ${ACTION} set led."

case $(board_name) in
  HC,HC-G80*)''',
    '''case $(board_name) in
  HC,HC-G80*)
    logger -t hotplug "QModem WWAN LED: ${DEVICE} / Action: ${ACTION} set led."''',
    "B5 80-wwan-led log only on matching board"
)

# ==============================================================================
# 8. quectel.sh (A2, B2, B3):
#    - B2: unknown NR ARFCN leaves band & scs empty (never guesses 30kHz/band 1);
#          NR5G-NSA SCS supports 12-field EN-DC format ($12) and 11-field format ($11)
#    - B3: in-memory variables for servingcell & neighbourcell (no shared /tmp files!)
#    - A2: 3-stage lock/unlock (AT OK -> multi-line-safe readback -> boot_hook save + SIM ID),
#          PCI=0 allowed, per-RAT partial unlock detection, structured result fields
# ==============================================================================
QUECTEL_SH = "feeds/qmodem/application/qmodem/files/usr/share/qmodem/vendor/quectel.sh"
s = open(QUECTEL_SH, "r", encoding="utf-8").read()
i = s.find("get_neighborcell_unisoc(){")
j = s.find("get_neighborcell(){", i) if i != -1 else -1
if i == -1 or j == -1:
    raise SystemExit(f"ERROR: could not locate get_neighborcell_unisoc in {QUECTEL_SH}")

new_unisoc_scan_fn = r'''nr_arfcn_to_band_scs(){
    # B2: regional hints only. ARFCN alone cannot distinguish overlapping bands or prove SCS.
    local a="$1"
    local b="" s=""
    if [ -n "$a" ] && [ "$a" -eq "$a" ] 2>/dev/null; then
        if [ "$a" -ge 151600 ] && [ "$a" -le 160600 ]; then
            b="28"; s="0"
        elif [ "$a" -ge 173800 ] && [ "$a" -le 178800 ]; then
            b="5"; s="0"
        elif [ "$a" -ge 185000 ] && [ "$a" -le 192000 ]; then
            b="8"; s="0"
        elif [ "$a" -ge 361000 ] && [ "$a" -le 376000 ]; then
            b="3"; s="0"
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
    echo "${b}|${s}"
}

# The response parser is shared with the two boot transports in modem_util.sh.
r652_read_lock(){
    local reply parsed
    reply=$(cmd_qnwlock_query "$at_port" "$1") || { echo 'unknown||||'; return; }
    parsed=$(parse_unisoc_qnwlock_readback "$reply" "$1")
    if [ "${parsed%%|*}" = "unknown" ] && [ "$(qnwlock_cmd_status "$reply")" = "unknown" ]; then
        sleep 1
        reply=$(cmd_qnwlock_query "$at_port" "$1") || { echo 'unknown||||'; return; }
        parsed=$(parse_unisoc_qnwlock_readback "$reply" "$1")
    fi
    printf '%s\n' "$parsed"
}

get_neighborcell_unisoc(){
    local lte_parsed nr_parsed
    local lte_state lte_lock_freq lte_lock_pci lte_pairs lte_human
    local nr_state nr_lock_freq nr_lock_pci nr_pairs nr_human
    local serving_raw neigh_raw

    lte_parsed="$(r652_read_lock common/lte)"
    nr_parsed="$(r652_read_lock common/5g)"

    IFS='|' read -r lte_state lte_lock_freq lte_lock_pci lte_pairs lte_human << EOF
$lte_parsed
EOF
    IFS='|' read -r nr_state nr_lock_freq nr_lock_pci nr_pairs nr_human << EOF
$nr_parsed
EOF

    # B3: Keep QENG responses in request-private memory variables (zero shared /tmp files)
    serving_raw="$(cmd_qeng_servingcell "$at_port")"
    neigh_raw="$(cmd_qeng_neighbourcell "$at_port")"

    json_add_array "NR"
    json_close_array
    json_add_array "LTE"
    json_close_array
    json_add_object "lockcell_status"
    case "$lte_state" in
        locked)
            json_add_string "LTE" "locked"
            json_add_string "LTE_Freq" "$lte_lock_freq"
            json_add_string "LTE_PCI" "$lte_lock_pci"
            [ -n "$lte_human" ] && json_add_string "LTE_List" "$lte_human"
            ;;
        unlocked)
            json_add_string "LTE" "unlock"
            ;;
        *)
            json_add_string "LTE" "unknown"
            ;;
    esac
    case "$nr_state" in
        locked)
            json_add_string "NR" "locked"
            json_add_string "NR_Freq" "$nr_lock_freq"
            json_add_string "NR_PCI" "$nr_lock_pci"
            [ -n "$nr_human" ] && json_add_string "NR_List" "$nr_human"
            ;;
        unlocked)
            json_add_string "NR" "unlock"
            ;;
        *)
            json_add_string "NR" "unknown"
            ;;
    esac
    json_close_object

    local seen_nr=""
    local seen_lte=""

    while IFS= read -r sline; do
        sline=$(printf '%s\n' "$sline" | tr -d '\r')
        case "$sline" in
            *'+QENG:'*'NR5G-SA'*)
                local clean=$(printf '%s\n' "$sline" | sed 's/.*+QENG:[[:space:]]*//' | tr -d '"')
                local s_pci=$(printf '%s\n' "$clean" | awk -F',' '{print $8}' | tr -dc '0-9')
                local s_arfcn=$(printf '%s\n' "$clean" | awk -F',' '{print $10}' | tr -dc '0-9')
                local s_band=$(printf '%s\n' "$clean" | awk -F',' '{print $11}' | tr -dc '0-9')
                local s_rsrp=$(printf '%s\n' "$clean" | awk -F',' '{print $13}' | tr -dc '0-9-')
                local s_rsrq=$(printf '%s\n' "$clean" | awk -F',' '{print $14}' | tr -dc '0-9-')
                local s_scs=$(printf '%s\n' "$clean" | awk -F',' '{print $18}' | tr -dc '0-9')
                local bs=$(nr_arfcn_to_band_scs "$s_arfcn")
                [ -z "$s_band" ] && s_band=$(printf '%s\n' "$bs" | cut -d'|' -f1)
                case "$s_scs" in
                    0|1|2) ;;
                    *) s_scs=$(printf '%s\n' "$bs" | cut -d'|' -f2) ;;
                esac
                if [ -n "$s_arfcn" ] && [ -n "$s_pci" ]; then
                    seen_nr="${seen_nr}|${s_arfcn}:${s_pci}|"
                    json_select "NR"
                    json_add_object ""
                    json_add_string "is_serving" "1"
                    json_add_string "arfcn" "$s_arfcn"
                    json_add_string "pci" "$s_pci"
                    [ -n "$s_band" ] && json_add_string "band" "$s_band"
                    [ -n "$s_scs" ] && json_add_string "scs" "$s_scs"
                    json_add_string "rsrp" "$s_rsrp"
                    json_add_string "rsrq" "$s_rsrq"
                    json_close_object
                    json_select ".."
                fi
                ;;
            *'+QENG:'*'NR5G-NSA'*)
                # Quectel RG500U/RM500U manual EN-DC:
                # 12-field variant: "NR5G-NSA",mcc,mnc,pcid,rsrp,sinr,rsrq,arfcn,band,nr_dl_bw,tac,scs -> $12 is scs
                # 11-field variant: "NR5G-NSA",mcc,mnc,pcid,rsrp,sinr,rsrq,arfcn,band,nr_dl_bw,scs     -> $11 is scs
                local clean=$(printf '%s\n' "$sline" | sed 's/.*+QENG:[[:space:]]*//' | tr -d '"')
                local nf=$(printf '%s\n' "$clean" | awk -F',' '{print NF}')
                local s_pci=$(printf '%s\n' "$clean" | awk -F',' '{print $4}' | tr -dc '0-9')
                local s_rsrp=$(printf '%s\n' "$clean" | awk -F',' '{print $5}' | tr -dc '0-9-')
                local s_rsrq=$(printf '%s\n' "$clean" | awk -F',' '{print $7}' | tr -dc '0-9-')
                local s_arfcn=$(printf '%s\n' "$clean" | awk -F',' '{print $8}' | tr -dc '0-9')
                local s_band=$(printf '%s\n' "$clean" | awk -F',' '{print $9}' | tr -dc '0-9')
                local s_scs=""
                if [ "$nf" -ge 12 ]; then
                    s_scs=$(printf '%s\n' "$clean" | awk -F',' '{print $12}' | tr -dc '0-9')
                elif [ "$nf" -eq 11 ]; then
                    s_scs=$(printf '%s\n' "$clean" | awk -F',' '{print $11}' | tr -dc '0-9')
                fi
                local bs=$(nr_arfcn_to_band_scs "$s_arfcn")
                [ -z "$s_band" ] && s_band=$(printf '%s\n' "$bs" | cut -d'|' -f1)
                case "$s_scs" in
                    0|1|2) ;;
                    *) s_scs=$(printf '%s\n' "$bs" | cut -d'|' -f2) ;;
                esac
                if [ -n "$s_arfcn" ] && [ -n "$s_pci" ]; then
                    seen_nr="${seen_nr}|${s_arfcn}:${s_pci}|"
                    json_select "NR"
                    json_add_object ""
                    json_add_string "is_serving" "1"
                    json_add_string "arfcn" "$s_arfcn"
                    json_add_string "pci" "$s_pci"
                    [ -n "$s_band" ] && json_add_string "band" "$s_band"
                    [ -n "$s_scs" ] && json_add_string "scs" "$s_scs"
                    json_add_string "rsrp" "$s_rsrp"
                    json_add_string "rsrq" "$s_rsrq"
                    json_close_object
                    json_select ".."
                fi
                ;;
            *'+QENG:'*'LTE'*)
                local clean=$(printf '%s\n' "$sline" | sed 's/.*+QENG:[[:space:]]*//' | tr -d '"')
                local f1=$(printf '%s\n' "$clean" | awk -F',' '{print $1}')
                local s_pci="" s_arfcn="" s_band="" s_rsrp="" s_rsrq=""
                if [ "$f1" = "servingcell" ]; then
                    s_pci=$(printf '%s\n' "$clean" | awk -F',' '{print $8}' | tr -dc '0-9')
                    s_arfcn=$(printf '%s\n' "$clean" | awk -F',' '{print $9}' | tr -dc '0-9')
                    s_band=$(printf '%s\n' "$clean" | awk -F',' '{print $10}' | tr -dc '0-9')
                    s_rsrp=$(printf '%s\n' "$clean" | awk -F',' '{print $14}' | tr -dc '0-9-')
                    s_rsrq=$(printf '%s\n' "$clean" | awk -F',' '{print $15}' | tr -dc '0-9-')
                else
                    s_pci=$(printf '%s\n' "$clean" | awk -F',' '{print $6}' | tr -dc '0-9')
                    s_arfcn=$(printf '%s\n' "$clean" | awk -F',' '{print $7}' | tr -dc '0-9')
                    s_band=$(printf '%s\n' "$clean" | awk -F',' '{print $8}' | tr -dc '0-9')
                    s_rsrp=$(printf '%s\n' "$clean" | awk -F',' '{print $12}' | tr -dc '0-9-')
                    s_rsrq=$(printf '%s\n' "$clean" | awk -F',' '{print $13}' | tr -dc '0-9-')
                fi
                if [ -n "$s_arfcn" ] && [ -n "$s_pci" ]; then
                    seen_lte="${seen_lte}|${s_arfcn}:${s_pci}|"
                    json_select "LTE"
                    json_add_object ""
                    json_add_string "is_serving" "1"
                    json_add_string "arfcn" "$s_arfcn"
                    json_add_string "pci" "$s_pci"
                    [ -n "$s_band" ] && json_add_string "band" "$s_band"
                    json_add_string "rsrp" "$s_rsrp"
                    json_add_string "rsrq" "$s_rsrq"
                    json_close_object
                    json_select ".."
                fi
                ;;
        esac
    done << EOF
$serving_raw
EOF

    while IFS= read -r line; do
        line=$(printf '%s\n' "$line" | tr -d '\r')
        if printf '%s\n' "$line" | grep -q "+QENG:"; then
            type=""
            neighbourcell=""
            arfcn=""
            pci=""
            band=""
            scs=""
            rsrp=""
            rsrq=""
            line=$(printf '%s\n' "$line" | sed 's/.*+QENG:[[:space:]]*//g')
            case $line in
                *LTE*)
                    type="LTE"
                    neighbourcell=$(printf '%s\n' "$line" | awk -F',' '{print $1}' | tr -d '"')
                    arfcn=$(printf '%s\n' "$line" | awk -F',' '{print $3}' | tr -dc '0-9')
                    pci=$(printf '%s\n' "$line" | awk -F',' '{print $4}' | tr -dc '0-9')
                    rsrp=$(printf '%s\n' "$line" | awk -F',' '{print $5}' | tr -dc '0-9-')
                    rsrq=$(printf '%s\n' "$line" | awk -F',' '{print $6}' | tr -dc '0-9-')
                    case "$seen_lte" in *"|${arfcn}:${pci}|"*) continue ;; esac
                    seen_lte="${seen_lte}|${arfcn}:${pci}|"
                    ;;
                *NR*)
                    type="NR"
                    arfcn=$(printf '%s\n' "$line" | awk -F',' '{print $3}' | tr -dc '0-9')
                    pci=$(printf '%s\n' "$line" | awk -F',' '{print $4}' | tr -dc '0-9')
                    rsrp=$(printf '%s\n' "$line" | awk -F',' '{print $5}' | tr -dc '0-9-')
                    rsrq=$(printf '%s\n' "$line" | awk -F',' '{print $6}' | tr -dc '0-9-')
                    case "$seen_nr" in *"|${arfcn}:${pci}|"*) continue ;; esac
                    seen_nr="${seen_nr}|${arfcn}:${pci}|"
                    local bs=$(nr_arfcn_to_band_scs "$arfcn")
                    band=$(printf '%s\n' "$bs" | cut -d'|' -f1)
                    scs=$(printf '%s\n' "$bs" | cut -d'|' -f2)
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
    done << EOF
$neigh_raw
EOF
}

'''

s = s[:i] + new_unisoc_scan_fn + s[j:]
open(QUECTEL_SH, "w", encoding="utf-8").write(s)
print("OK [quectel.sh get_neighborcell_unisoc A2/B2/B3] ->", QUECTEL_SH)

old_set_and_lock_unisoc = '''    case $platform in
        "lte12"|\\
        "qualcomm")
            lockcell_qualcomm
            ;;
        "unisoc")
            lockcell_unisoc
            ;;
        "lte")
            lockcell_lte
            ;;
    esac
    json_select "result"
    json_add_string "setlockcell" "$res"
    json_add_string "rat" "$rat"
    json_add_string "pci" "$pci"
    json_add_string "arfcn" "$arfcn"
    json_add_string "band" "$band"
    json_add_string "scs" "$scs"
    if qmodem_bool_enabled "$(uci -q get "qmodem.${config_section}.lockcell_boot_hook_enabled")"; then
        json_add_boolean "boot_hook_enabled" 1
    else
        json_add_boolean "boot_hook_enabled" 0
    fi
    json_close_object'''

must_replace(QUECTEL_SH, '''    rat=$(echo $json_param | jq -r '.rat')
    pci=$(echo $json_param | jq -r '.pci')
    arfcn=$(echo $json_param | jq -r '.arfcn')
    band=$(echo $json_param | jq -r '.band')
    scs=$(echo $json_param | jq -r '.scs')
    en_boot_hook=$(echo $json_param | jq -r '.en_boot_hook // empty')''',
    r'''    local rat pci arfcn band scs en_boot_hook requested_action
    rat=$(printf '%s' "$json_param" | jq -r '.rat')
    pci=$(printf '%s' "$json_param" | jq -r '.pci')
    arfcn=$(printf '%s' "$json_param" | jq -r '.arfcn')
    band=$(printf '%s' "$json_param" | jq -r '.band')
    scs=$(printf '%s' "$json_param" | jq -r '.scs')
    en_boot_hook=$(printf '%s' "$json_param" | jq -r '.en_boot_hook // empty')
    requested_action=$(printf '%s' "$json_param" | jq -r '.action // "lock"')''',
    "A2 explicit unlock intent and local RPC inputs")

new_set_and_lock_unisoc = '''    local lock_action="lock" lock_status="" lock_verified=0 boot_hook_saved=0
    local nr_op_status lte_op_status res="" lockcell_boot_cmd=""
    nr_op_status=""
    lte_op_status=""

    case $platform in
        "lte12"|\\
        "qualcomm")
            lockcell_qualcomm
            ;;
        "unisoc")
            lock_status="busy"
            if mkdir -p /var/lock /var/run/qmodem; then
                lockcell_unisoc 5>"/var/lock/r652-cell-$config_section.lock"
            fi
            ;;
        "lte")
            lockcell_lte
            ;;
    esac
    if [ -z "$lock_status" ]; then
        lock_status="$(qnwlock_at_status "$res")"
        [ "$lock_status" = "ok" ] && { lock_verified=1; boot_hook_saved=1; }
    fi
    if json_is_a result object; then json_select result; else json_add_object result; fi
    json_add_string "setlockcell" "$res"
    json_add_string "action" "$lock_action"
    json_add_string "lock_status" "$lock_status"
    json_add_boolean "verified" "$lock_verified"
    json_add_boolean "boot_hook_saved" "$boot_hook_saved"
    [ -n "$nr_op_status" ] && json_add_string "nr_status" "$nr_op_status"
    [ -n "$lte_op_status" ] && json_add_string "lte_status" "$lte_op_status"
    json_add_string "rat" "$rat"
    json_add_string "pci" "$pci"
    json_add_string "arfcn" "$arfcn"
    json_add_string "band" "$band"
    json_add_string "scs" "$scs"
    if qmodem_bool_enabled "$(uci -q get "qmodem.${config_section}.lockcell_boot_hook_enabled")"; then
        json_add_boolean "boot_hook_enabled" 1
    else
        json_add_boolean "boot_hook_enabled" 0
    fi
    json_close_object'''

must_replace(QUECTEL_SH, old_set_and_lock_unisoc, new_set_and_lock_unisoc, "A2 quectel.sh structured set_neighborcell result fields")

old_lockcell_unisoc = '''lockcell_unisoc(){
    if [ -z "$pci" ] && [ -z "$arfcn" ]; then
        res1=$(cmd_qnwlock_unlock "$at_port" "common/5g")
        res2=$(cmd_qnwlock_unlock "$at_port" "common/lte")
        res=$res1,$res2
        qmodem_lockcell_boot_hook_clear "$config_section"
    else
        lock4g="AT+QNWLOCK=\\"common/lte\\",1,$arfcn,$pci"
        locknr="AT+QNWLOCK=\\"common/5g\\",1,$arfcn,$pci"
        if [ $rat = "1" ]; then
            lockcell_boot_cmd="$locknr"
            res=$(cmd_qnwlock_set "$at_port" "common/5g" "1,$arfcn,$pci")
        else
            lockcell_boot_cmd="$lock4g"
            res=$(cmd_qnwlock_set "$at_port" "common/lte" "1,$arfcn,$pci")
        fi
        qmodem_lockcell_boot_hook_sync "$config_section" "$en_boot_hook" "$lockcell_boot_cmd"
    fi
}'''

new_lockcell_unisoc = r'''lockcell_unisoc(){
    local res1 res2 rb1 rb2 st1 st2 rb_state rb_pairs domain max_pci max_freq cur_imsi token reply
    flock -n 5 || { lock_status="busy"; return 0; }
    if [ "$requested_action" = unlock ] && [ -z "$pci" ] && [ -z "$arfcn" ]; then
        lock_action="unlock"
        res1="$(cmd_qnwlock_unlock "$at_port" "common/5g")" || res1=ERROR
        res2="$(cmd_qnwlock_unlock "$at_port" "common/lte")" || res2=ERROR
        res="${res1},${res2}"
        nr_op_status="$(qnwlock_cmd_status "$res1")"
        lte_op_status="$(qnwlock_cmd_status "$res2")"
        if { [ "$nr_op_status" = "ok" ] || [ "$nr_op_status" = "unknown" ]; } && \
           { [ "$lte_op_status" = "ok" ] || [ "$lte_op_status" = "unknown" ]; }; then
            rb1="$(r652_read_lock common/5g)"
            rb2="$(r652_read_lock common/lte)"
            st1="${rb1%%|*}"
            st2="${rb2%%|*}"
            [ "$nr_op_status" = "unknown" ] && [ "$st1" = "unlocked" ] && nr_op_status="ok"
            [ "$lte_op_status" = "unknown" ] && [ "$st2" = "unlocked" ] && lte_op_status="ok"
            if [ "$nr_op_status" = "ok" ] && [ "$lte_op_status" = "ok" ] && \
               [ "$st1" = "unlocked" ] && [ "$st2" = "unlocked" ]; then
                lock_verified=1
                if r652_cell_config "$config_section" "" ""; then
                    boot_hook_saved=1
                    lock_status="ok"
                else
                    boot_hook_saved=0
                    lock_status="save_failed"
                fi
            elif [ "$nr_op_status" = "ok" ] && [ "$lte_op_status" = "ok" ]; then
                lock_verified=0
                lock_status="unverified"
            elif [ "$nr_op_status" = "ok" ] || [ "$lte_op_status" = "ok" ]; then
                lock_verified=0
                lock_status="partial"
            else
                lock_verified=0
                lock_status="unknown"
            fi
        elif [ "$nr_op_status" = "ok" ] || [ "$lte_op_status" = "ok" ]; then
            lock_verified=0
            lock_status="partial"
        else
            lock_verified=0
            lock_status="$nr_op_status"
        fi
    else
        lock_action="lock"
        [ "$requested_action" = lock ] || { lock_status="invalid_param"; return 0; }
        case "$en_boot_hook" in 0|1) ;; *) lock_status="invalid_param"; return 0;; esac
        # Strict validation: allow PCI=0 (0..1007 for NR, 0..503 for LTE), require positive integer ARFCN
        case "$rat" in 0|1) ;; *) lock_status="invalid_param"; res="INVALID_RAT"; return 0 ;; esac
        case "$arfcn" in ''|*[!0-9]*) lock_status="invalid_param"; res="INVALID_ARFCN"; return 0 ;; esac
        case "$pci" in ''|*[!0-9]*) lock_status="invalid_param"; res="INVALID_PCI"; return 0 ;; esac
        max_pci=503; max_freq=262143
        if [ "$rat" = "1" ]; then max_pci=1007; max_freq=3279165; fi
        if [ "${#arfcn}" -gt 7 ] || [ "${#pci}" -gt 4 ] || [ "$arfcn" -le 0 ] ||
           [ "$arfcn" -gt "$max_freq" ] || [ "$pci" -gt "$max_pci" ]; then
            lock_status="invalid_param"
            res="OUT_OF_RANGE"
            return 0
        fi
        arfcn=$(printf '%s' "$arfcn" | awk '{print $1+0}')
        pci=$(printf '%s' "$pci" | awk '{print $1+0}')
        if [ "$en_boot_hook" = 1 ]; then
            token=$(r652_usb_token "$config_section") || { lock_status="identity_unknown"; return 0; }
            reply=$(at "$at_port" 'AT+CIMI') && cur_imsi=$(r652_imsi "$reply") ||
                { lock_status="identity_unknown"; return 0; }
        fi
        if [ "$rat" = "1" ]; then
            domain="common/5g"
            lockcell_boot_cmd="AT+QNWLOCK=\"common/5g\",1,$arfcn,$pci"
        else
            domain="common/lte"
            lockcell_boot_cmd="AT+QNWLOCK=\"common/lte\",1,$arfcn,$pci"
        fi
        res="$(cmd_qnwlock_set "$at_port" "$domain" "1,$arfcn,$pci")" || res=ERROR
        st1="$(qnwlock_cmd_status "$res")"
        if [ "$st1" != "ok" ] && [ "$st1" != "unknown" ]; then
            lock_verified=0
            lock_status="$st1"
            return 0
        fi
        # Stage 2: Single read-only readback confirmation (never re-sends lock command)
        rb1="$(r652_read_lock "$domain")"
        rb_state="${rb1%%|*}"
        rb_pairs="$(printf '%s\n' "$rb1" | cut -d'|' -f4)"
        if [ "$rb_state" = "locked" ] && [ "$rb_pairs" = "${arfcn}:${pci}" ]; then
            lock_verified=1
            # Stage 3: Persist or clear boot hook only after verified lock
            if qmodem_bool_enabled "$en_boot_hook"; then
                if [ "$(r652_usb_token "$config_section")" = "$token" ] &&
                   reply=$(at "$at_port" 'AT+CIMI') && [ "$(r652_imsi "$reply")" = "$cur_imsi" ] &&
                   r652_cell_config "$config_section" "$lockcell_boot_cmd" "$cur_imsi" &&
                   printf '%s\n' "$token" > "/var/run/qmodem/lockcell_boot_${config_section}.stamp"; then
                    boot_hook_saved=1
                    lock_status="ok"
                else
                    boot_hook_saved=0
                    lock_status="save_failed"
                fi
            else
                if r652_cell_config "$config_section" "" ""; then
                    boot_hook_saved=1
                    lock_status="ok"
                else
                    boot_hook_saved=0
                    lock_status="save_failed"
                fi
            fi
        elif [ "$st1" = "unknown" ]; then
            lock_verified=0
            lock_status="unknown"
        else
            lock_verified=0
            lock_status="unverified"
        fi
    fi
}'''

must_replace(QUECTEL_SH, old_lockcell_unisoc, new_lockcell_unisoc, "A2 quectel.sh 3-stage lockcell_unisoc with readback & boot_hook safety")

# ==============================================================================
# 9. sms.js (A1): add Chinese storage capacity reminder below Auto Delete checkbox
# ==============================================================================
SMS_JS = "feeds/qmodem/luci/luci-app-qmodem-next/htdocs/luci-static/resources/view/qmodem/sms.js"
must_replace(
    SMS_JS,
    '''\tsmsAutoDeleteCell.appendChild(smsAutoDeleteCheckbox);
\tsmsAutoDeleteCell.appendChild(E('span', { 'style': 'margin-left: 5px;' }, 
\t\t_('Automatically delete SMS from SIM card after reading')));
\tsmsAutoDeleteRow.appendChild(smsAutoDeleteLabel);''',
    '''\tsmsAutoDeleteCell.appendChild(smsAutoDeleteCheckbox);
\tsmsAutoDeleteCell.appendChild(E('span', { 'style': 'margin-left: 5px;' }, 
\t\t_('Automatically delete SMS from SIM card after reading')));
\tsmsAutoDeleteCell.appendChild(E('div', { 'style': 'font-size: 12px; color: #666; margin-top: 5px;' },
\t\t'关闭自动删除后，短信原件将保留在 SIM 卡或模组中，请留意存储空间。'));
\tsmsAutoDeleteRow.appendChild(smsAutoDeleteLabel);''',
    "A1 sms.js Chinese storage capacity notice when auto_delete is off"
)

# ==============================================================================
# 10. config_advanced.js (A2, B2):
#     - Add empty '--' option to SCS dropdown so unknown SCS clears old selection on Copy
#     - Preserve PCI=0 on Copy (no `cellInfo.pci || ''` bug!)
#     - Unified 3-stage Chinese status notifications for both Unlock and Apply buttons
#     - Platform-aware NR Band requirement (optional on Unisoc, preserved on Qualcomm)
# ==============================================================================
JS_FILE = "feeds/qmodem/luci/luci-app-qmodem-next/htdocs/luci-static/resources/view/qmodem/config_advanced.js"

must_replace(
    JS_FILE,
    '''\t\tvar scsSelect = E('select', {
\t\t\t'class': 'cbi-input-select',
\t\t\t'id': 'scs_select_' + modem.id
\t\t});
\t\tscsSelect.appendChild(E('option', { 'value': '0' }, '15KHZ'));''',
    '''\t\tvar scsSelect = E('select', {
\t\t\t'class': 'cbi-input-select',
\t\t\t'id': 'scs_select_' + modem.id
\t\t});
\t\tscsSelect.appendChild(E('option', { 'value': '' }, '--'));
\t\tscsSelect.appendChild(E('option', { 'value': '0' }, '15KHZ'));''',
    "B2 config_advanced.js add empty SCS option so unknown SCS clears stale selection"
)

old_buttons_js = '''\t\t\t\tqmodem.setNeighborCell(modem.id, {
\t\t\t\t\trat: '0',
\t\t\t\t\tpci: '',
\t\t\t\t\tarfcn: '',
\t\t\t\t\tband: '',
\t\t\t\t\tscs: '',
\t\t\t\t\ten_boot_hook: '0'
\t\t\t\t}).then(function(result) {
\t\t\t\t\tif (result) {
\t\t\t\t\t\tui.addNotification(null, E('p', _('Cell unlocked successfully')), 'success');
\t\t\t\t\t\t//  Refresh status
\t\t\t\t\t\tself.updateLockCellStatus(modem, statusContent);
\t\t\t\t\t\t
\t\t\t\t\t} else {
\t\t\t\t\t\tui.addNotification(null, E('p', _('Failed to unlock cell')), 'error');
\t\t\t\t\t}
\t\t\t\t\tbtn.disabled = false;
\t\t\t\t\tbtn.textContent = _('Unlock Cell');
\t\t\t\t}).catch(function(e) {
\t\t\t\t\tui.addNotification(null, E('p', _('Error: %s').format(e.message)), 'error');
\t\t\t\t\tbtn.disabled = false;
\t\t\t\t\tbtn.textContent = _('Unlock Cell');
\t\t\t\t});
\t\t\t}
\t\t}, _('Unlock Cell'));
\t\tbuttonField.appendChild(unlockButton);
\t\tvar submitButton = E('button', {
\t\t\t'class': 'btn cbi-button-action',
\t\t\t'id': 'submit_lockcell_' + modem.id,
\t\t\t'click': function() {
\t\t\t\tvar config = {
\t\t\t\t\trat: ratSelect.value,
\t\t\t\t\tpci: pciInput.value.trim(),
\t\t\t\t\tarfcn: arfcnInput.value.trim(),
\t\t\t\t\tband: bandInput.value.trim(),
\t\t\t\t\tscs: scsSelect.value,
\t\t\t\t\ten_boot_hook: bootHookCheckbox.checked ? '1' : '0'
\t\t\t\t};

\t\t\t\tif (!config.pci || !config.arfcn) {
\t\t\t\t\tui.addNotification(null, E('p', _('PCI and ARFCN are required')), 'error');
\t\t\t\t\treturn;
\t\t\t\t}

\t\t\t\tif (config.rat === '1' && !config.band) {
\t\t\t\t\tui.addNotification(null, E('p', _('Band is required for NR')), 'error');
\t\t\t\t\treturn;
\t\t\t\t}

\t\t\t\tsubmitButton.disabled = true;
\t\t\t\tsubmitButton.textContent = _('Applying...');

\t\t\t\tqmodem.setNeighborCell(modem.id, config).then(function(result) {
\t\t\t\t\tif (result) {
\t\t\t\t\t\tui.addNotification(null, E('p', _('Lock cell configuration applied successfully')), 'success');
\t\t\t\t\t\t// Refresh status
\t\t\t\t\t\tself.updateLockCellStatus(modem, statusContent);
\t\t\t\t\t} else {
\t\t\t\t\t\tui.addNotification(null, E('p', _('Failed to apply lock cell configuration')), 'error');
\t\t\t\t\t}'''

new_buttons_js = '''\t\t\t\tqmodem.setNeighborCell(modem.id, {
					action: 'unlock',
\t\t\t\t\trat: '0',
\t\t\t\t\tpci: '',
\t\t\t\t\tarfcn: '',
\t\t\t\t\tband: '',
\t\t\t\t\tscs: '',
\t\t\t\t\ten_boot_hook: '0'
\t\t\t\t}).then(function(result) {
\t\t\t\t\tvar r = result && result.result ? result.result : null;
\t\t\t\t\tvar st = r && r.lock_status ? r.lock_status : '';
\t\t\t\t\tif (st === 'ok' && r.verified === true && r.boot_hook_saved === true && r.action === 'unlock') {
\t\t\t\t\t\tui.addNotification(null, E('p', '小区已解锁并回读确认（开机锁配置已同步清除）。'), 'success');
\t\t\t\t\t} else if (st === 'partial') {
\t\t\t\t\t\tui.addNotification(null, E('p', '部分解锁：5G=' + (r.nr_status || '?') + '，LTE=' + (r.lte_status || '?') + '（原有开机锁已保留，请重试）。'), 'warning');
\t\t\t\t\t} else if (st === 'unverified') {
\t\t\t\t\t\tui.addNotification(null, E('p', '解锁命令已接受，但回读状态待确认（原有开机锁未清除）。'), 'warning');
\t\t\t\t\t} else if (st === 'save_failed') {
\t\t\t\t\t\tui.addNotification(null, E('p', '小区已解锁，但清除开机锁配置保存失败！'), 'warning');
\t\t\t\t\t} else if (st === 'timeout' || st === 'busy') {
\t\t\t\t\t\tui.addNotification(null, E('p', '解锁失败：模组串口超时或忙碌（' + st + '）。'), 'error');
\t\t\t\t\t} else {
\t\t\t\t\t\tui.addNotification(null, E('p', _('Failed to unlock cell') + (st ? ' (' + st + ')' : '')), 'error');
\t\t\t\t\t}
\t\t\t\t\tself.updateLockCellStatus(modem, statusContent);
\t\t\t\t\tbtn.disabled = false;
\t\t\t\t\tbtn.textContent = _('Unlock Cell');
\t\t\t\t}).catch(function(e) {
\t\t\t\t\tui.addNotification(null, E('p', _('Error: %s').format(e.message)), 'error');
\t\t\t\t\tbtn.disabled = false;
\t\t\t\t\tbtn.textContent = _('Unlock Cell');
\t\t\t\t});
\t\t\t}
\t\t}, _('Unlock Cell'));
\t\tbuttonField.appendChild(unlockButton);
\t\tvar submitButton = E('button', {
\t\t\t'class': 'btn cbi-button-action',
\t\t\t'id': 'submit_lockcell_' + modem.id,
\t\t\t'click': function() {
\t\t\t\tvar config = {
					action: 'lock',
\t\t\t\t\trat: ratSelect.value,
\t\t\t\t\tpci: pciInput.value.trim(),
\t\t\t\t\tarfcn: arfcnInput.value.trim(),
\t\t\t\t\tband: bandInput.value.trim(),
\t\t\t\t\tscs: scsSelect.value,
\t\t\t\t\ten_boot_hook: bootHookCheckbox.checked ? '1' : '0'
\t\t\t\t};

\t\t\t\tif (config.pci === '' || config.arfcn === '') {
\t\t\t\t\tui.addNotification(null, E('p', _('PCI and ARFCN are required')), 'error');
\t\t\t\t\treturn;
\t\t\t\t}
					if (!/^[0-9]{1,4}$/.test(config.pci) || !/^[0-9]{1,7}$/.test(config.arfcn) ||
					    !/^[01]$/.test(config.rat) || Number(config.arfcn) <= 0 ||
					    Number(config.arfcn) > (config.rat === '1' ? 3279165 : 262143) ||
					    Number(config.pci) > (config.rat === '1' ? 1007 : 503)) {
						ui.addNotification(null, E('p', '频点或 PCI 无效，LTE PCI 范围 0–503，NR 为 0–1007。'), 'error');
\t\t\t\t\treturn;
\t\t\t\t}
\t\t\t\tvar isUnisoc = !modem.platform || modem.platform === 'unisoc';
\t\t\t\tif (!isUnisoc && config.rat === '1' && !config.band) {
\t\t\t\t\tui.addNotification(null, E('p', _('Band is required for NR')), 'error');
\t\t\t\t\treturn;
\t\t\t\t}

\t\t\t\tsubmitButton.disabled = true;
\t\t\t\tsubmitButton.textContent = _('Applying...');

\t\t\t\tqmodem.setNeighborCell(modem.id, config).then(function(result) {
\t\t\t\t\tvar r = result && result.result ? result.result : null;
\t\t\t\t\tvar st = r && r.lock_status ? r.lock_status : '';
\t\t\t\t\tif (st === 'ok' && r.verified === true && r.boot_hook_saved === true && r.action === 'lock') {
\t\t\t\t\t\tui.addNotification(null, E('p', '锁小区已生效并回读确认' + (config.en_boot_hook === '1' ? '（开机自动锁定已保存）。' : '。')), 'success');
\t\t\t\t\t\tself.updateLockCellStatus(modem, statusContent);
\t\t\t\t\t} else if (st === 'unverified') {
\t\t\t\t\t\tui.addNotification(null, E('p', '锁定命令已接受（OK），但回读状态未确认，未修改原有开机锁配置。'), 'warning');
\t\t\t\t\t\tself.updateLockCellStatus(modem, statusContent);
\t\t\t\t\t} else if (st === 'save_failed') {
\t\t\t\t\t\tui.addNotification(null, E('p', '小区锁定已生效，但保存开机锁配置失败！'), 'warning');
\t\t\t\t\t\tself.updateLockCellStatus(modem, statusContent);
					} else if (st === 'identity_unknown') {
						ui.addNotification(null, E('p', '无法确认当前 SIM 或 USB 设备，未执行开机锁。'), 'warning');
\t\t\t\t\t} else if (st === 'timeout' || st === 'busy') {
\t\t\t\t\t\tui.addNotification(null, E('p', '锁定失败：模组串口超时或忙碌（' + st + '），原有开机锁未修改。'), 'error');
\t\t\t\t\t} else if (st === 'invalid_param') {
\t\t\t\t\t\tui.addNotification(null, E('p', '锁定失败：频点或 PCI 参数超出有效范围。'), 'error');
\t\t\t\t\t} else {
\t\t\t\t\t\tui.addNotification(null, E('p', _('Failed to apply lock cell configuration') + (st ? ' (' + st + ')' : '')), 'error');
\t\t\t\t\t}'''

must_replace(JS_FILE, old_buttons_js, new_buttons_js, "A2 config_advanced.js 3-stage lock & unlock feedback + PCI 0 + platform-aware NR band")

s = open(JS_FILE, "r", encoding="utf-8").read()
i = s.find("createNeighborCellRow:")
j = s.find("updateLockCellStatus:", i) if i != -1 else -1
if i == -1 or j == -1:
    raise SystemExit(f"ERROR: could not locate createNeighborCellRow in {JS_FILE}")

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
				// B2: Preserve PCI = 0 (avoid `0 || ''` turning 0 into empty string) and clear stale SCS when unknown
				inputs.pci.value = (cellInfo.pci !== undefined && cellInfo.pci !== null) ? cellInfo.pci.toString() : '';
				inputs.arfcn.value = (cellInfo.arfcn !== undefined && cellInfo.arfcn !== null) ? cellInfo.arfcn.toString() : '';
				inputs.band.value = (cellInfo.band !== undefined && cellInfo.band !== null) ? cellInfo.band.toString() : '';
				inputs.scs.value = (cellInfo.scs !== undefined && cellInfo.scs !== null && cellInfo.scs !== '') ? cellInfo.scs.toString() : '';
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

open(JS_FILE, "w", encoding="utf-8").write(s[:i] + new_row_fn + s[j:])
print("OK [config_advanced.js createNeighborCellRow B2 PCI=0 & SCS clear] ->", JS_FILE)
PYEOF

echo "=== [diy-part2] Validating shell syntax of all generated/patched scripts ==="
for sh_file in \
  files/usr/bin/r652-led-daemon \
  files/usr/bin/r652-watchcat-recover \
  files/etc/init.d/r652-led \
  files/etc/rc.button/rfkill \
  files/etc/uci-defaults/99-r652-defaults \
  feeds/qmodem/application/qmodem_settings/files/usr/sbin/qmodem-settings \
  feeds/qmodem/application/qmodem/files/usr/share/qmodem/modem_dial.sh \
  feeds/qmodem/application/qmodem/files/usr/share/qmodem/modem_hook.sh \
  feeds/qmodem/application/qmodem/files/usr/share/qmodem/modem_util.sh \
  feeds/qmodem/application/qmodem/files/usr/share/qmodem/generic.sh \
  feeds/qmodem/application/qmodem/files/usr/share/qmodem/vendor/quectel.sh \
  feeds/qmodem/application/qmodem/files/etc/init.d/qmodem_led \
  feeds/qmodem/application/qmodem/files/etc/hotplug.d/iface/80-wwan-led; do
  sh -n "$sh_file"
  echo "SYNTAX OK: $sh_file"
done

echo "=== [diy-part2] Ensuring Argon cascade.css has .alert-message.fade-out transition ==="
ARGON_CSS_FOUND=0
for css in $(find package/luci-theme-argon -name 'cascade.css' 2>/dev/null); do
  ARGON_CSS_FOUND=1
  if ! grep -q 'alert-message\.fade-out' "$css"; then
    printf '\n.alert-message { transition: opacity 0.25s ease; }\n.alert-message.fade-out { opacity: 0; pointer-events: none; }\n' >> "$css"
    echo "Patched Argon cascade.css: $css"
  fi
done
if [ "$ARGON_CSS_FOUND" -eq 0 ]; then
  echo "ERROR: Argon cascade.css not found"
  exit 1
fi

echo "=== [diy-part2] Done ==="
