#!/bin/sh
set -eu

cd "$(dirname "$0")"
origin=$PWD
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/wapp-ifaces.XXXXXX")
trap 'cd "$origin" && rm -rf "$sandbox"' 0
trap 'exit 1' HUP INT TERM
sed -e 's|/sys/class/net/|./net/|g' -e 's|/tmp/mtwifi.lock|./wifi.lock|g' \
    ../package/mtk/applications/mtwifi-cfg/files/wapp/wapp-interfaces.sh > "$sandbox/interfaces.sh"
cd "$sandbox"
# shellcheck disable=SC1091
. ./interfaces.sh

# 与 OpenWrt 一样，回调按声明顺序执行，config_get 写入调用者指定的变量。
config_load() { [ "$1" = wireless ] && [ "${load_ok:-1}" = 1 ]; }
config_foreach() {
    case "$2" in
        wifi-device) "$1" radio2; "$1" radio5 ;;
        wifi-iface) "$1" ap2; "$1" ap5; "$1" guest ;;
        *) return 1 ;;
    esac
}
config_get() {
    case "$2.$3" in
        radio2.type|radio5.type) value=mtwifi ;;
        radio2.band) value=2g ;;
        radio5.band) value=${band5-5g} ;;
        radio5.hwmode) value=11ac ;;
        radio2.wapp) value=${wapp2:-0} ;;
        radio5.disabled) value=${off5:-0} ;;
        ap2.device) value=radio2 ;;
        ap5.device|guest.device) value=${parent5:-radio5} ;;
        ap2.mode|guest.mode) value=ap ;;
        ap5.mode) value=${mode5:-ap} ;;
        ap5.disabled) value=${skip5:-0} ;;
        ap5.ieee80211r) value=${ft5:-1} ;;
        ap5.macaddr) value=${pin5_cfg-} ;;
        ap5.steeringthresold) value=${threshold5:-0} ;;
        ap5.steeringbssid) value=${neighbor-} ;;
        ap5.steeringtargetch) value=36 ;;
        guest.disabled) value=${skip_guest:-1} ;;
        guest.macaddr) value=02:00:00:00:00:cc ;;
        *) value=${4-} ;;
    esac
    IFS= read -r "$1" <<EOF
$value
EOF
}
config_get_bool() { config_get "$@"; }
ip() {
    [ "$*" = '-4 addr show dev br-lan' ] || return 1
    printf '%s\n' "${ipv4-inet 192.0.2.1/24 scope global br-lan}"
}
link() {
    mkdir -p "net/$1"
    printf '%s\n' "$2" > "net/$1/ifindex"
    printf '%s\n' "$3" > "net/$1/address"
    printf '%s\n' "${4:-up}" > "net/$1/operstate"
    printf '%s\n' "${5:-1}" > "net/$1/carrier"
}
check() {
    binding='' reason='' peers5=''
    if snapshot; then actual=$binding; else actual="err:$reason"; fi
    [ "$actual" = "$1" ] || { echo "FAIL $2: expected $1, got $actual" >&2; exit 1; }
}

bridge=02:00:00:00:00:01
wifi=02:00:00:00:00:aa
lan="br-lan=8,$bridge,192.0.2.1/24"
plain="br-lan=8,$bridge,-"
five="rax0=9,$wifi,ft1"
two='ra0=7,02:00:00:00:00:bb,ft0'
link br-lan 8 "$bridge"
link ra0 7 02:00:00:00:00:bb
link rax0 9 "$wifi" unknown
flock() { [ "${busy:-0}" = 0 ]; }
: > wifi.lock
busy=1 check err:wireless-busy setup_pending
check err:rax0-bridge ft_not_in_lan
ft5=0 threshold5=-70 ipv4='' check "$plain rax0=9,$wifi,ft0" no_ft_required
mkdir -p net/br-lan/brif/rax0
check "$lan $five" unknown_with_carrier
wapp2=1 check "$lan $two $five" dual_band
wapp2=1 off5=1 check "$plain $two" only_2g
off5=1 check off disabled_radio
skip5=1 check off disabled_iface
mode5=sta check off station_only
ft5=0 check off no_service
band5='' check "$lan $five" hwmode_fallback
pin5_cfg=02:00:00:00:00:AA skip_guest=0 check "$lan $five" primary_bssid
pin5_cfg=02:00:00:00:00:bb check err:rax0-bssid stale_pin
pin5_cfg=bad check err:wireless-config invalid_pin
parent5=missing check err:wireless-config missing_iface
band5=bogus check err:wireless-config unknown_band
load_ok=0 check err:wireless-config unreadable_uci
ipv4='' check err:br-lan-ipv4 missing_ip
ipv4='inet 192.0.2.1/24 scope global tentative' check err:br-lan-ipv4 tentative
ipv4='inet 192.0.2.2/24 scope global' check "br-lan=8,$bridge,192.0.2.2/24 $five" ip_changed
ipv4='inet 192.0.2.1/25 scope global' check "br-lan=8,$bridge,192.0.2.1/25 $five" prefix_changed
neighbor=02:00:00:00:00:DD check "$lan $five" neighbor_only
[ "$peers5" = '36 02:00:00:00:00:dd' ]
check "$lan $five" neighbor_removed
[ "$peers5" = - ]
link rax0 9 "$wifi" unknown 0
check err:rax0-link no_carrier
link rax0 9 "$wifi" down
check err:rax0-link down
link rax0 0 "$wifi"
check err:rax0-link invalid_ifindex
link rax0 9 00:00:00:00:00:00
check err:rax0-address zero_address
link rax0 9 01:00:00:00:00:01
check err:rax0-address multicast
link rax0 9 02:00:00:00:00:ee
check "$lan rax0=9,02:00:00:00:00:ee,ft1" mac_changed
link rax0 10 "$wifi"
check "$lan rax0=10,$wifi,ft1" radio_recreated
link br-lan 11 "$bridge"
check "br-lan=11,$bridge,192.0.2.1/24 rax0=10,$wifi,ft1" bridge_recreated
echo 'wapp interface checks passed'
