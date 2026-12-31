#!/bin/sh
# 这些函数由 startwapp.sh 在持锁期间调用。配置只在子 shell 中加载，
# 避免同名 UCI 节中已删除的选项污染下一次采样。

valid_mac() {
    case "$1" in
        00:00:00:00:00:00) return 1 ;;
        [[:xdigit:]][02468aAcCeE]:[[:xdigit:]][[:xdigit:]]:[[:xdigit:]][[:xdigit:]]:[[:xdigit:]][[:xdigit:]]:[[:xdigit:]][[:xdigit:]]:[[:xdigit:]][[:xdigit:]]) return 0 ;;
        *) return 1 ;;
    esac
}

collect_ap() {
    local dev disabled mode ft threshold mac list channel
    config_get dev "$1" device
    [ "$dev" = "$radio" ] || return 0
    have_iface=1
    config_get_bool disabled "$1" disabled 0
    config_get mode "$1" mode
    [ "$disabled" = 0 ] && [ "$mode" = ap ] || return 0

    # 只用主 BSS 的固定地址核对 ra0/rax0，不能拿访客网络的地址比较。
    if [ "$have_ap" = 0 ]; then
        config_get mac "$1" macaddr
        case "$mac" in
            ''|auto|random) pin=- ;;
            *) if valid_mac "$mac"; then pin="$mac"; else invalid=1; fi ;;
        esac
        have_ap=1
    fi

    config_get_bool ft "$1" ieee80211r 0
    if [ "$ft" = 1 ]; then want=1; radio_ft=1; fi
    config_get threshold "$1" steeringthresold
    case "$threshold" in
        -[1-9]*) case "${threshold#-}" in *[!0-9]*) ;; *) want=1 ;; esac ;;
    esac

    config_get list "$1" steeringbssid
    [ -n "$list" ] || return 0
    config_get channel "$1" steeringtargetch
    case "$channel" in ''|auto|0) channel=- ;; esac
    # 每个控制接口只支持一条候选信道。无效输入交给邻居刷新单独报告。
    case "$channel" in -) ;; *[!0-9]*) list=invalid; channel=- ;; esac
    case "$list" in *[!a-fA-F0-9:,\ /]*) list=invalid ;; esac
    if [ "$target_ch" != - ] && [ "$channel" != - ] && [ "$channel" != "$target_ch" ]; then
        list=invalid
    fi
    if [ "$channel" != - ]; then target_ch="$channel"; fi
    candidates="$candidates $list"
}

collect_radio() {
    local radio="$1" type disabled band hw want steering
    local have_ap=0 have_iface=0 radio_ft=0 pin=- candidates="" target_ch=-
    config_get type "$radio" type
    [ "$type" = mtwifi ] || return 0
    seen=1
    config_get_bool disabled "$radio" disabled 0
    [ "$disabled" = 0 ] || return 0
    config_get band "$radio" band
    if [ -z "$band" ]; then
        config_get hw "$radio" hwmode
        case "$hw" in
            11a|11ac|11ax) band=5g ;;
            11g|11b|11bg) band=2g ;;
        esac
    fi
    case "$band" in
        2g|2.4g|5g) ;;
        6g) return 0 ;; # wapp 没有 6 GHz 控制接口
        *) invalid=1; return 0 ;;
    esac
    config_get_bool want "$radio" wapp 0
    config_get_bool steering "$radio" bandsteering 0
    if [ "$steering" = 1 ]; then want=1; fi
    config_foreach collect_ap wifi-iface
    if [ "$have_iface" = 0 ]; then invalid=1; fi
    [ "$have_ap" = 1 ] && [ "$want" = 1 ] || return 0
    case "$band" in
        2g|2.4g) plan2="1 $radio_ft $pin"; peers2="$target_ch$candidates" ;;
        5g)      plan5="1 $radio_ft $pin"; peers5="$target_ch$candidates" ;;
    esac
}

radio_plan() {
    local seen=0 invalid=0 plan2="0 0 -" plan5="0 0 -" peers2=- peers5=-
    config_load wireless || return 1
    config_foreach collect_radio wifi-device
    [ "$seen" = 1 ] && [ "$invalid" = 0 ] || return 1
    printf '%s %s\n%s\n%s\n' "$plan2" "$plan5" "$peers2" "$peers5" | tr A-F a-f
}

link_info() {
    local dir="/sys/class/net/$1" carrier state
    reason="$1-link"
    read -r link_index 2>/dev/null < "$dir/ifindex" || return 1
    case "$link_index" in ''|0|*[!0-9]*) return 1 ;; esac
    read -r carrier < "$dir/carrier" || return 1
    [ "$carrier" = 1 ] || return 1
    read -r state < "$dir/operstate" || return 1
    # MTK 无线驱动即使已经可用，operstate 也可能一直是 unknown。
    case "$state" in up|unknown) ;; *) return 1 ;; esac
    reason="$1-address"
    read -r link_mac < "$dir/address" && valid_mac "$link_mac"
}

check_ap() {
    link_info "$1" || return 1
    reason="$1-bssid"
    [ "$2" = - ] || [ "$link_mac" = "$2" ] || return 1
    if [ "$3" = 1 ]; then
        reason="$1-bridge"
        [ -d "/sys/class/net/br-lan/brif/$1" ] || return 1
    fi
    binding="$binding $1=$link_index,$link_mac,ft$3"
}

snapshot() {
    local plan pin2 pin5 ft2 ft5 link_index link_mac ip4=-
    # LAN 热插拔、定时巡检也可能撞上无线重配。只探测 netifd 的锁，绝不持锁等待。
    reason=wireless-busy
    if [ -f /tmp/mtwifi.lock ]; then
        flock -s -n 8 8</tmp/mtwifi.lock || return 1
    fi
    reason=wireless-config
    plan="$(radio_plan)" || return 1
    {
        read -r need_2g ft2 pin2 need_5g ft5 pin5
        read -r peers2
        read -r peers5
    } <<EOF
$plan
EOF
    need_ft=$((ft2 | ft5))
    binding=off
    [ "$need_2g$need_5g" != 00 ] || return 0
    link_info br-lan || return 1
    bridge_index=$link_index
    bridge_mac=$link_mac
    if [ "$need_ft" = 1 ]; then
        reason=br-lan-ipv4
        ip4="$(ip -4 addr show dev br-lan 2>/dev/null | awk '
            $1 == "inet" && $2 !~ /^0[.]/ && /scope global/ && !/ tentative/ {
                print $2; exit
            }')"
        [ -n "$ip4" ] || return 1
    fi
    binding="br-lan=$bridge_index,$bridge_mac,$ip4"
    if [ "$need_2g" = 1 ]; then check_ap ra0 "$pin2" "$ft2" || return 1; fi
    if [ "$need_5g" = 1 ]; then check_ap rax0 "$pin5" "$ft5" || return 1; fi
}
