#!/bin/sh
# 以下函数和状态由测试沙箱中的恢复脚本调用。
# shellcheck disable=SC2034,SC2329
set -eu
cd "$(dirname "$0")"
origin=$PWD
src=../package/mtk/applications/mtwifi-cfg/files/wapp
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/wapp-life.XXXXXX")
trap 'cd "$origin" && rm -rf "$sandbox"' 0
trap 'exit 1' HUP INT TERM

# 去掉入口并隔离所有设备路径和发信号操作。仅执行恢复决策，不调用系统服务。
grep -Fxq 'main "$@"' "$src/startwapp.sh"
sed -e '/^main "\$@"$/,$d' -e 's|/var/run|./run|g' -e 's|/proc/|./proc/|g' \
    -e 's|/tmp/wapp_|./tmp/wapp_|g' -e 's|/etc/|./etc/|g' -e 's|/sbin/|./sbin/|g' \
    -e 's|/usr/bin/timeout|mock_timeout|g' -e 's|kill -TERM|mock_kill -TERM|g' \
    "$src/startwapp.sh" > "$sandbox/functions.sh"
cp "$src/setbssid" "$sandbox/setbssid"
cd "$sandbox"
mkdir -p run proc/net tmp sbin
: > proc/net/unix
for file in sbin/wapp sbin/bs20 mock_timeout; do
    printf '#!/bin/sh\nexit 1\n' > "$file"
    chmod +x "$file"
done
# shellcheck disable=SC1091
. ./functions.sh

fail() { echo "FAIL $*" >&2; exit 1; }
expect() { [ "$1" = "$2" ] || fail "$3 expected $2, got $1"; }
logger() { :; }
sleep() { :; }
pidof() { return 1; }
mock_kill() { fail unexpected_signal; }
mock_timeout() { fail unexpected_child; }
clock() { printf '%s.00 0.00\n' "$1" > proc/uptime; }
reset_samples() { sample=0; change_at=0; fail_at=0; }
snapshot() {
    sample=$((sample + 1))
    if [ "$sample" = "$fail_at" ]; then reason="link"; return 1; fi
    binding="$desired"
    if [ "$sample" = "$change_at" ]; then binding=changed; fi
    need_ft=0 need_2g=0 need_5g=1 peers2=- peers5=$peers
}
wapp_ready() { [ "$wapp" = up ]; }
bs_ready() { [ "$bs" = up ]; }
stop_component() {
    case "$1" in wapp) wapp=down ;; bs20) bs=down ;; *) fail bad_component ;; esac
}
start_wapp() {
    starts=$((starts + 1))
    bs=down wapp=up
    if [ "$break_start" = 1 ]; then wapp=down; reason="wapp-sockets"; return 1; fi
}
start_bs() {
    bs_starts=$((bs_starts + 1))
    bs=up
    if [ "$break_bs" = 1 ]; then bs=down; reason=bs20-start; return 1; fi
}
push_neighbors() { pushes=$((pushes + 1)); [ "$bad_list" = 0 ]; }

run() {
    clock "$1"
    if reconcile; then got=ready; else got="$reason"; fi
    expect "$got" "$2" "time $1"
    expect "$starts,$bs_starts,$pushes" "$3" "wapp,bs20,neighbors at $1"
    reset_samples
}

starts=0 bs_starts=0 pushes=0 wapp=down bs=down desired=A peers=-
break_start=0 break_bs=0 bad_list=0
reset_samples
fail_at=1 run 1 link 0,0,0
change_at=2 run 2 interfaces-changing 0,0,0
run 3 ready 1,1,1
rm proc/net/unix
run 4 socket-tables 1,1,1
: > proc/net/unix
run 4 ready 1,1,1
peers='36 02:00:00:00:00:aa'
run 5 ready 1,1,2
peers=-
bad_list=1 run 6 neighbor-update 1,1,3
run 7 neighbor-cooldown 1,1,3
run 22 ready 1,1,4

# bs20 单独用完两次恢复机会后，整组重绑仍须成对启动。
bs=down
run 23 ready 1,2,5
bs=down
run 40 ready 1,3,6
desired=B
run 41 ready 2,4,7
wapp=down
run 60 wapp-cooldown 2,4,7
run 602 wapp-cooldown 2,4,7
run 603 ready 3,5,8
run 604 ready 3,5,8

# 启动后暂时读不到链路，下一轮确认刚才的实例，不得再重启。
desired=C
fail_at=3 run 641 link 4,5,8
[ -f "$STARTING" ] && [ ! -f "$STATE_FILE" ] || fail premature_commit
run 642 ready 4,6,9
expect "$(cat "$STATE_FILE")" C confirmed_binding
desired=D
break_start=1 run 1203 wapp-sockets 5,6,9
[ ! -f "$STATE_FILE" ] || fail failed_start_committed
run 1204 wapp-cooldown 5,6,9
break_bs=1 run 1241 bs20-start 6,7,9
run 1242 ready 6,8,10
desired=off
run 1243 ready 6,8,10
expect "$wapp,$bs" down,down stopped
expect "$(cat "$HEALTH")" disabled disabled

# 已知候选列表通过校验才可清空旧列表，wappctrl 的失败必须向上传递。
pidof() { [ "$1" = wapp ]; }
wappctrl() { echo "$3" >> commands; [ "$3" != "${reject:-}" ]; }
apply_list() ( set -- rax0 "$1" "$2"; . ./setbssid )
if apply_list '02:00:00:00:00:aa bad' 36; then fail invalid_list; fi
[ ! -f commands ] || fail reset_before_validation
apply_list '02:00:00:00:00:aa/02:00:00:00:00:bb' 36
expect "$(wc -l < commands | tr -d ' ')" 6 two_neighbors
if reject=nebor_bssid apply_list '02:00:00:00:00:aa' -; then fail command_failure; fi
echo 'wapp lifecycle checks passed'
