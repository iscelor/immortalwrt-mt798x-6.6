#!/bin/sh
# 只由 procd 事件和看门狗执行检查。直接调用仍支持同步检查一次。
RUNDIR=/var/run
STATE_FILE="$RUNDIR/wapp.state"
STARTING="$RUNDIR/wapp.starting"
HEALTH="$RUNDIR/wapp.health"
NEIGHBORS="$RUNDIR/wapp.neighbors"
FT_START="$RUNDIR/wapp.ft-start"

save() (
    umask 077
    printf '%s\n' "$2" > "$1.$$" && mv -f "$1.$$" "$1"
)

report() {
    local last=
    [ ! -f "$HEALTH" ] || read -r last < "$HEALTH"
    [ "$last" != "$1" ] || return 0
    logger -t wapp "$1"
    save "$HEALTH" "$1"
}

# 使用开机秒数，避免联网校时提前解除冷却。整组和 bs20 单独恢复各自限速。
allow_attempt() {
    local file="$RUNDIR/wapp.$1.attempts" now first=-600 last=-600 rest
    read -r now rest < /proc/uptime || return 1
    now=${now%%.*}
    if [ -f "$file" ]; then
        read -r first last < "$file" || return 1
    fi
    [ "$((now - first))" -ge 600 ] && [ "$((now - last))" -ge 15 ] || return 1
    save "$file" "$last $now"
}

ctrl_socket_exists() {
    [ -S /tmp/wapp_ctrl ]
}

# 对照本进程持有的套接字，不能用同端口的其他服务或残留文件充当就绪证据。
socket_ready() {
    local pid fd socket owners=""
    iapp_pid=
    ctrl_socket_exists || return 1
    for pid in "$@"; do
        for fd in /proc/"$pid"/fd/*; do
            socket="$(readlink "$fd" 2>/dev/null)" || continue
            case "$socket" in
                socket:\[*\])
                    socket=${socket#socket:\[}
                    owners="$owners $pid:${socket%\]}"
                    ;;
            esac
        done
    done

    set -- /proc/net/unix
    if [ "$need_ft" = 1 ]; then
        set -- "$@" /proc/net/packet /proc/net/udp /proc/net/tcp
    fi
    iapp_pid="$(awk -v bridge="$bridge_index" -v ft="$need_ft" -v owners="$owners" '
        FILENAME == "/proc/net/unix" && $8 == "/tmp/wapp_ctrl" { control[$7] = 1 }
        FILENAME == "/proc/net/packet" && tolower($4) == "eeee" &&
            $5 == bridge && $6 == 1 { ether[$9] = 1 }
        toupper($2) ~ /:0DBD$/ {
            if (FILENAME == "/proc/net/udp" && $4 == "07") datagram[$10] = 1
            if (FILENAME == "/proc/net/tcp" && $4 == "0A") listener[$10] = 1
        }
        END {
            # fork 后一个 inode 可能有多个持有者，逐个按 PID 归并。
            n = split(owners, list, " ")
            for (i = 1; i <= n; i++) {
                split(list[i], pair, ":")
                p = pair[1]; inode = pair[2]
                if (inode in control) ctrl = 1
                if (inode in ether) packet[p] = 1
                if (inode in datagram) udp[p] = 1
                if (inode in listener) tcp[p] = 1
            }
            for (p in packet) if (udp[p] && tcp[p]) { ready++; owner = p }
            # 归属不唯一时跳过盘点，不能因此重启健康进程。
            if (ft && ready == 1) print owner
            exit !(ctrl && (!ft || ready))
        }
    ' "$@")"
}

ft_instance() {
    local start part
    [ -n "$iapp_pid" ] || return 1
    # 去掉进程名（可能含空格和括号），原第 22 字段是进程启动时刻。
    start="$(awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$iapp_pid/stat")" || return 1
    case "$start" in ''|*[!0-9]*) return 1 ;; esac
    set --
    for part in $binding; do
        case "$part" in ra0=*,ft1|rax0=*,ft1) set -- "$@" "${part%%,*}" ;; esac
    done
    [ "$#" -gt 0 ] || return 1
    printf 'iapp_pid=%s start_ticks=%s bridge_index=%s %s\n' "$iapp_pid" "$start" "$bridge_index" "$*"
}

read_ft_counts() {
    local reply
    reply="$(/usr/bin/timeout -k 1 2 iwpriv "$1" rx ft_diag 2>/dev/null)" || return 1
    # iwpriv 会加接口前缀。只接收完整的 v1 计数，不保存错误回显或未知字段。
    printf '%s\n' "$reply" | awk -v dev="$1" '
        BEGIN {
            fields = "online authorized ft ft_psk ft_reassoc ft_prior ft_unknown cache_live cache_due drv_epoch drv_assoc drv_reassoc"
            fields = fields " drv_expired drv_req drv_no_sta drv_no_cache drv_no_initial drv_lookup_ok drv_query drv_reply"
            n = split(fields, names, " ")
        }
        NR == 1 && (!NF || (NF == 2 && $1 == dev && $2 == "rx:")) { next }
        {
            if (row || NF != n+2 || $1 != "ft_diag" || $2 != "v=1") { bad=1; exit }
            row = "ft_diag v=1"
            for (i=1; i<=n; i++) {
                if (split($(i+2), kv, "=") != 2 || kv[1] != names[i] ||
                    kv[2] !~ /^[0-9]+$/ || length(kv[2]) > 10 || kv[2]+0 > 4294967295) { bad=1; exit }
                row = row " " names[i] "=" kv[2]
            }
        }
        END { if (bad || !row) exit 1; print row }
    '
}

observe_ft_start() {
    local instance previous="" part dev reply result now rest
    if [ "$binding" = off ] || [ "$need_ft" = 0 ]; then
        [ ! -f "$FT_START" ] || rm -f "$FT_START"
        return 0
    fi
    instance="$(ft_instance)" || instance=unknown
    [ ! -f "$FT_START" ] || read -r previous < "$FT_START"
    [ "$instance" != "$previous" ] || return 0
    # 先占位再释放服务锁，失败保持未知，同一实例不在每次巡检时反复查询。
    save "$FT_START" "$instance
status=unknown" || return 1
    [ "$instance" != unknown ] || return 0
    exec 9>&-
    sleep 1
    same_binding && wapp_ready && [ "$(ft_instance)" = "$instance" ] || return 1
    read -r now rest < /proc/uptime || return 1
    result="$instance
uptime_s=${now%%.*}"
    for part in $instance; do
        case "$part" in ra0=*|rax0=*) dev=${part%%=*} ;; *) continue ;; esac
        reply="$(read_ft_counts "$dev")" || reply=unknown
        result="$result
$dev $reply"
    done
    # 盘点期间可能发生接口重配、外部进程替换或服务退出，旧结果不能覆盖新实例。
    same_binding && wapp_ready && [ "$(ft_instance)" = "$instance" ] || return 1
    (
        exec 9>"$RUNDIR/startwapp.flock"
        flock -n 9 && read -r previous < "$FT_START" && [ "$previous" = "$instance" ] &&
            save "$FT_START" "$result"
    )
}

owns_pid() {
    case "$2" in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ "$(readlink "/proc/$2/exe" 2>/dev/null)" = "/sbin/$1" ]
}

wapp_ready() {
    # shellcheck disable=SC2046
    set -- $(pidof wapp 2>/dev/null)
    [ "$#" = 2 ] && owns_pid wapp "$1" && owns_pid wapp "$2" && socket_ready "$@"
}

bs_ready() {
    # shellcheck disable=SC2046
    set -- $(pidof bs20 2>/dev/null)
    [ "$#" = 1 ] && owns_pid bs20 "$1"
}

wait_ready() {
    local left=15
    until "$1"; do
        [ "$left" -gt 0 ] || return 1
        sleep 1
        left=$((left - 1))
    done
}

stop_component() {
    local name="$1" pids pid left=5
    pids="$(pidof "$name" 2>/dev/null)" || return 0
    for pid in $pids; do
        owns_pid "$name" "$pid" || return 1
    done
    for pid in $pids; do
        # 父进程退出时可能已经带走子进程，发信号前再次确认路径和 PID。
        if owns_pid "$name" "$pid"; then kill -TERM "$pid" 2>/dev/null || :; fi
    done
    while pidof "$name" >/dev/null 2>&1; do
        [ "$left" -gt 0 ] || return 1
        sleep 1
        left=$((left - 1))
    done
}

clear_stale_sockets() {
    local path
    for path in /tmp/wapp_ctrl /tmp/wapp_server; do
        [ ! -L "$path" ] || return 1
        [ -e "$path" ] || continue
        [ -S "$path" ] || return 1
        awk -v path="$path" '$8 == path { found=1 } END { exit found }' /proc/net/unix || return 1
        rm -f "$path" || return 1
    done
}

update_map() {
    local file=/etc/map/1905d.cfg
    [ -f "$file" ] || return 0
    if grep -Fxq "map_controller_alid=$bridge_mac" "$file" &&
       grep -Fxq "map_agent_alid=$bridge_mac" "$file"; then
        return 0
    fi
    sed -i -e "s/^map_controller_alid=.*/map_controller_alid=$bridge_mac/" \
           -e "s/^map_agent_alid=.*/map_agent_alid=$bridge_mac/" "$file"
}

launch() {
    # 常驻进程不能继承检查锁或触发脚本的标准输入。
    "$@" 9>&- </dev/null >/dev/null 2>&1 &
}

start_wapp() {
    local dev option
    reason=stop-timeout
    stop_component bs20 && stop_component wapp || return 1
    reason=control-path-busy
    clear_stale_sockets || return 1
    reason=map-config
    update_map || return 1

    set -- /sbin/wapp -d1 -v2
    if [ "$need_2g" = 1 ]; then set -- "$@" -cra0; fi
    if [ "$need_5g" = 1 ]; then set -- "$@" -crax0; fi
    launch "$@"
    reason=control-timeout
    wait_ready ctrl_socket_exists || return 1

    for dev in ra0 rax0; do
        case "$dev:$need_2g:$need_5g" in ra0:1:*|rax0:*:1) ;; *) continue ;; esac
        for option in mapR2Enable=0 mapTSEnable=0 mapR3Enable=0 DppEnable=0 mapEnable=2; do
            # 部分驱动未编译可选功能。记录失败，避免可选开关触发反复拉起。
            /usr/bin/timeout -k 1 3 iwpriv "$dev" set "$option" >/dev/null 2>&1 ||
                logger -t wapp "driver warning $dev $option"
        done
    done
    reason=wapp-sockets
    wait_ready wapp_ready
}

start_bs() {
    reason=bs20-stop
    stop_component bs20 || return 1
    launch /sbin/bs20
    reason=bs20-start
    wait_ready bs_ready
}

push_neighbors() {
    local channel list
    channel=${2%% *}
    list=${2#* }
    if [ "$2" = - ]; then
        /usr/bin/timeout -k 1 3 /sbin/wappctrl "$1" mbo reset_default >/dev/null 2>&1
    else
        /usr/bin/timeout -k 1 10 /sbin/setbssid "$1" "$list" "$channel" >/dev/null 2>&1
    fi
}

refresh_neighbors() {
    local wanted="$peers2|$peers5"
    [ ! -f "$NEIGHBORS" ] || [ "$(cat "$NEIGHBORS")" != "$wanted" ] || return 0
    reason=neighbor-cooldown
    allow_attempt neighbors || return 1
    reason=neighbor-update
    if [ "$need_2g" = 1 ]; then push_neighbors ra0 "$peers2" || return 1; fi
    if [ "$need_5g" = 1 ]; then push_neighbors rax0 "$peers5" || return 1; fi
    save "$NEIGHBORS" "$wanted" && rm -f "$RUNDIR/wapp.neighbors.attempts"
}

same_binding() {
    local expected="$binding"
    snapshot || return 1
    reason=interfaces-changing
    [ "$binding" = "$expected" ]
}

# 只在状态发生变化或检测到故障时复采。单次采样失败不动已有进程。
action_needed() {
    action=none
    if [ "$binding" = off ]; then
        if [ -f "$STATE_FILE" ] || [ -f "$STARTING" ] || pidof wapp bs20 >/dev/null 2>&1; then action=stop; fi
    elif [ -f "$STARTING" ] && [ "$(cat "$STARTING")" = "$binding" ] && wapp_ready; then
        action=confirm
    elif [ ! -f "$STATE_FILE" ] || [ "$(cat "$STATE_FILE")" != "$binding" ]; then
        action=rebind
    elif ! wapp_ready; then
        action=wapp
    elif ! bs_ready; then
        action=bs20
    fi
}

reconcile() {
    local action old_action
    snapshot || return 1
    # 缺少检查手段不能判定服务损坏，更不能先停掉已有进程。
    if [ "$binding" != off ]; then
        reason=missing-runtime
        [ -x /sbin/wapp ] && [ -x /sbin/bs20 ] && [ -x /usr/bin/timeout ] || return 1
        reason="socket-tables"
        [ -r /proc/net/unix ] || return 1
        if [ "$need_ft" = 1 ]; then
            [ -r /proc/net/packet ] && [ -r /proc/net/udp ] && [ -r /proc/net/tcp ] || return 1
        fi
    fi
    action_needed
    if [ "$action" != none ]; then
        old_action=$action
        sleep 1
        same_binding || return 1
        action_needed
        if [ "$action" != "$old_action" ]; then reason=service-changing; return 1; fi
    fi

    case "$action" in
        stop)
            reason=stop-timeout
            stop_component bs20 && stop_component wapp || return 1
            rm -f "$FT_START" || :
            rm -f "$STATE_FILE" "$STARTING" "$NEIGHBORS" || return 1
            ;;
        rebind|wapp)
            reason=wapp-cooldown
            allow_attempt wapp || return 1
            logger -t wapp "starting wapp ($action), existing FT clients unverified"
            rm -f "$FT_START" || :
            rm -f "$STATE_FILE" "$STARTING" "$NEIGHBORS" || return 1
            start_wapp || return 1
            # 启动后的链路采样可能暂时失败，保留待核对的绑定，避免下轮重复重启。
            reason="state-write"
            save "$STARTING" "$binding" && same_binding || return 1
            ;;
    esac

    if [ "$binding" = off ]; then report disabled; return; fi
    if [ "$action" != none ]; then
        if [ "$action" = bs20 ]; then
            reason=bs20-cooldown
            allow_attempt bs20 || return 1
        else
            # 整组恢复已经扣过 wapp 的预算，不能停完 bs20 再被独立冷却拦下。
            reason="state-write"
            wapp_ready && mv -f "$STARTING" "$STATE_FILE" || return 1
        fi
        logger -t wapp "starting bs20 ($action)"
        rm -f "$NEIGHBORS" || return 1
        start_bs && same_binding || return 1
        reason=service-postcheck
        wapp_ready && bs_ready || return 1
    fi
    refresh_neighbors || return 1
    report ready
}

main() {
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    case "${1:-}" in
        --event)
            # netifd 只通知 procd，后台进程不会继承无线配置的管道和锁。
            ubus -t 2 call service event '{"type":"mtwifi.wapp","data":{}}'
            return
            ;;
        --dispatch)
            # procd 的脚本队列由全系统共用，等待链路及套接字放到队列外。
            /sbin/startwapp.sh </dev/null >/dev/null 2>&1 &
            return 0
            ;;
        '') ;;
        *) return 2 ;;
    esac

    exec 9>"$RUNDIR/startwapp.flock" || return 1
    flock -n 9 || return 0
    # shellcheck disable=SC1091
    . /lib/functions.sh
    # shellcheck source=wapp-interfaces.sh
    . /lib/mtwifi/wapp-interfaces.sh
    if ! reconcile; then
        report "pending $reason"
        return 1
    fi
    observe_ft_start 2>/dev/null || :
}

main "$@"
