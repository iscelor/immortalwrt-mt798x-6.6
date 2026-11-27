#!/bin/sh
#
# Start wapp/bs20 when at least one radio actually needs them, then push the
# 802.11v neighbour list down.
#
# Requirements are derived from the configuration instead of a single hardcoded
# UCI section name, so 2.4G-only steering, MT7988 and renamed radios all work:
#
#   - wifi-device: wapp=1 or bandsteering=1
#   - wifi-iface:  steeringthresold < 0
#
#   - enabled AP wifi-iface: ieee80211r=1 (wapp carries FT key exchanges)
#
# The script is idempotent: a state file records the interfaces wapp was
# started for, and a repeated hotplug event for an unchanged configuration
# does not restart the daemon.
#

LOG_TAG="wapp"
STATE_FILE="/var/run/wapp.state"
LOCK="/var/run/startwapp.flock"

log_i() {
    logger -t "$LOG_TAG" "INFO: $*"
}

log_e() {
    logger -t "$LOG_TAG" "ERROR: $*"
}

run_cmd() {
    log_i "exec: $*"
    "$@"
    local rc=$?
    if [ "$rc" -eq 0 ]; then
        log_i "ok($rc): $*"
    else
        log_e "fail($rc): $*"
    fi
    return "$rc"
}

run_bg() {
    log_i "exec(bg): $*"
    "$@" 9>&- >/dev/null 2>&1 &
    log_i "started pid=$!: $*"
}

# Band of a wifi-device, normalised to 2g/5g/6g.
dev_band() {
    local dev="$1" band hw

    band="$(uci -q get wireless.$dev.band)"
    if [ -z "$band" ]; then
        hw="$(uci -q get wireless.$dev.hwmode)"
        case "$hw" in
            11a|11ac|11ax) band="5g" ;;
            11g|11b|11bg) band="2g" ;;
        esac
    fi

    case "$band" in
        2g|2.4g) echo "2g" ;;
        5g) echo "5g" ;;
        6g) echo "6g" ;;
    esac
}

# Match socket inodes to wapp so unrelated listeners cannot satisfy the check.
ft_ready() {
    local bridge_index pid fd socket inodes=""
    bridge_index="$(cat /sys/class/net/br-lan/ifindex 2>/dev/null)" || return 1
    [ -n "$bridge_index" ] || return 1

    for pid in $(pidof wapp); do
        for fd in /proc/"$pid"/fd/*; do
            socket="$(readlink "$fd" 2>/dev/null)" || continue
            case "$socket" in
                socket:\[*\])
                    socket=${socket#socket:\[}
                    inodes="$inodes ${socket%\]}"
                    ;;
            esac
        done
    done
    [ -n "$inodes" ] || return 1

    awk -v bridge="$bridge_index" -v inodes="$inodes" '
        BEGIN {
            count = split(inodes, list, " ")
            for (i = 1; i <= count; i++) owned[list[i]] = 1
        }
        FILENAME == "/proc/net/packet" && tolower($4) == "eeee" &&
            $5 == bridge && $6 == 1 && ($9 in owned) { packet = 1 }
        FILENAME != "/proc/net/packet" && toupper($2) ~ /:0DBD$/ &&
            $4 == "07" && ($10 in owned) { udp = 1 }
        END { exit !(packet && udp) }
    ' /proc/net/packet /proc/net/udp
}

wapp_ready() {
    [ "$(pidof wapp 2>/dev/null | wc -w)" -eq 2 ] &&
        [ -S /tmp/wapp_ctrl ] &&
        { [ "$need_ft" -eq 0 ] || ft_ready; }
}

# All callers use this lock, including direct calls from mtwifi and watchdog.
# Background daemons must not inherit the lock descriptor.
exec 9>"$LOCK" || exit 1
flock -x 9 || exit 1

need_2g=0
need_5g=0
need_ft=0

for dev in $(uci -q show wireless | sed -n 's/^wireless\.\([^.]*\)=wifi-device$/\1/p'); do
    [ "$(uci -q get wireless.$dev.type)" = "mtwifi" ] || continue
    [ "$(uci -q get wireless.$dev.disabled)" != "1" ] || continue

    band="$(dev_band "$dev")"
    [ -n "$band" ] || continue

    want=0
    [ "$(uci -q get wireless.$dev.wapp)" = "1" ] && want=1
    [ "$(uci -q get wireless.$dev.bandsteering)" = "1" ] && want=1

    for iface in $(uci -q show wireless | sed -n 's/^wireless\.\([^.]*\)=wifi-iface$/\1/p'); do
        [ "$(uci -q get wireless.$iface.device)" = "$dev" ] || continue

        [ "$(uci -q get wireless.$iface.disabled)" != "1" ] || continue
        if [ "$band" != "6g" ] && [ "$(uci -q get wireless.$iface.mode)" = "ap" ] &&
           [ "$(uci -q get wireless.$iface.ieee80211r)" = "1" ]; then
            want=1
            need_ft=1
        fi

        thres="$(uci -q get wireless.$iface.steeringthresold)"
        case "$thres" in
            ''|0) ;;
            -*) want=1 ;;
        esac
    done

    [ "$want" = "1" ] || continue

    case "$band" in
        2g) need_2g=1 ;;
        5g) need_5g=1 ;;
        6g) log_i "radio $dev is 6GHz, wapp has no 6GHz control interface, ignored" ;;
    esac
done

want_state="ra0=${need_2g} rax0=${need_5g} ft=${need_ft}"

if [ "$need_2g" = "0" ] && [ "$need_5g" = "0" ]; then
    if [ -f "$STATE_FILE" ] || pidof wapp bs20 >/dev/null 2>&1; then
        log_i "no radio needs wapp, stopping wapp and bs20"
        rm -f "$STATE_FILE"
        killall bs20 wapp 2>/dev/null
    fi
    exit 0
fi

if [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE")" = "$want_state" ] &&
   wapp_ready && pidof bs20 >/dev/null 2>&1; then
    exit 0
fi

# Hotplug may run before the LAN bridge or AP interfaces are ready.
# The watchdog retries after the devices appear.
if [ "$need_ft" -eq 1 ]; then
    [ -r /sys/class/net/br-lan/ifindex ] || exit 0
    [ "$need_2g" -eq 0 ] || [ -d /sys/class/net/ra0 ] || exit 0
    [ "$need_5g" -eq 0 ] || [ -d /sys/class/net/rax0 ] || exit 0
fi

log_i "starting wapp with $want_state"
rm -f "$STATE_FILE"
run_cmd sh -c "killall bs20 2>/dev/null || true"
run_cmd sh -c "killall wapp 2>/dev/null || true"
# A killed wapp leaves its unix sockets behind, and a stale /tmp/wapp_ctrl makes
# every later wappctrl fail with "Connect to server address fail".
rm -f /tmp/wapp_ctrl /tmp/wapp_server

br0_mac="$(cat /sys/class/net/br-lan/address 2>/dev/null)"
ctrlr_al_mac="$br0_mac"
agent_al_mac="$br0_mac"

log_i "bridge mac: ${br0_mac:-<none>}"

if [ -n "$br0_mac" ] && [ -f /etc/map/1905d.cfg ]; then
    run_cmd sed -i "s/map_controller_alid=.*/map_controller_alid=${ctrlr_al_mac}/g" /etc/map/1905d.cfg
    run_cmd sed -i "s/map_agent_alid=.*/map_agent_alid=${agent_al_mac}/g" /etc/map/1905d.cfg
fi

sleep 2

if [ "$need_2g" = "1" ] && [ "$need_5g" = "1" ]; then
    run_bg wapp -d1 -v2 -cra0 -crax0
elif [ "$need_2g" = "1" ]; then
    run_bg wapp -d1 -v2 -cra0
else
    run_bg wapp -d1 -v2 -crax0
fi

wait_i=0
until [ -S /tmp/wapp_ctrl ]; do
    if [ "$wait_i" -ge 15 ]; then
        log_e "wapp control socket not ready within 15s ($want_state)"
        exit 1
    fi
    sleep 1
    wait_i=$((wait_i + 1))
done

for dev in ra0 rax0; do
    [ -d "/sys/class/net/$dev" ] || continue
    run_cmd iwpriv "$dev" set mapR2Enable=0
    run_cmd iwpriv "$dev" set mapTSEnable=0
    run_cmd iwpriv "$dev" set mapR3Enable=0
    run_cmd iwpriv "$dev" set DppEnable=0
    run_cmd iwpriv "$dev" set mapEnable=2
done

run_bg bs20

[ -d /sys/class/net/rax0 ] && run_cmd wappctrl rax0 mbo reset_default
[ -d /sys/class/net/ra0 ] && run_cmd wappctrl ra0 mbo reset_default

for iface in $(uci -q show wireless | sed -n 's/^wireless\.\([^.]*\)=wifi-iface$/\1/p'); do
    bssid_list="$(uci -q get wireless.$iface.steeringbssid)"
    [ -n "$bssid_list" ] || continue

    case "$(dev_band "$(uci -q get wireless.$iface.device)")" in
        2g) target=ra0 ;;
        5g) target=rax0 ;;
        *) continue ;;
    esac

    [ -d "/sys/class/net/$target" ] || continue
    run_cmd /sbin/setbssid "$target" "$bssid_list"
done

wait_i=0
until wapp_ready && pidof bs20 >/dev/null 2>&1; do
    if [ "$wait_i" -ge 15 ]; then
        log_e "wapp or bs20 not ready ($want_state)"
        exit 1
    fi
    sleep 1
    wait_i=$((wait_i + 1))
done

printf '%s\n' "$want_state" > "$STATE_FILE"

log_i "startwapp.sh done"
