#!/bin/sh
# 生产脚本通过沙箱里的钩子读取模拟状态。
# shellcheck disable=SC2034,SC2329
set -eu
cd "$(dirname "$0")"
origin=$PWD
src=../package/mtk/applications/mtwifi-cfg/files/wapp/startwapp.sh
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/wapp-observe.XXXXXX")
trap 'cd "$origin" && rm -rf "$sandbox"' 0
trap 'exit 1' HUP INT TERM
grep -Fxq 'main "$@"' "$src"
sed -e '/^main "\$@"$/,$d' -e '/^[[:space:]]*\. \/lib\//d' -e '/export PATH=/d' \
    -e 's|/var/run|./run|g' -e 's|/proc/|./proc/|g' -e 's|/sbin/|./sbin/|g' \
    -e 's|/usr/bin/timeout|mock_timeout|g' -e 's|kill -TERM|mock_kill -TERM|g' \
    "$src" > "$sandbox/functions.sh"
cd "$sandbox"
mkdir -p run proc/202 proc/303
# shellcheck disable=SC1091
. ./functions.sh
printf '999.25 0.00\n' > proc/uptime
: > calls

# proc stat 的第二字段有空格及右括号。进程号不变但启动时间变化也算新实例。
start() { printf '%s (wapp ) worker) S 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 %s 23\n' "$1" "$2" > "proc/$1/stat"; }
start 202 33
start 303 44
bridge_index=17
iapp_pid=202
need_ft=1
single='br-lan=17,02:00:00:00:00:01,192.0.2.1/24 ra0=8,02:00:00:00:00:02,ft0 rax0=9,02:00:00:00:00:03,ft1'
binding=$single
valid='ft_diag v=1 online=3 authorized=2 ft=2 ft_psk=2 ft_reassoc=0 ft_prior=1 ft_unknown=0 cache_live=1 cache_due=0 drv_epoch=1 drv_assoc=2 drv_reassoc=0 drv_expired=0 drv_req=2 drv_no_sta=0 drv_no_cache=0 drv_no_initial=0 drv_lookup_ok=2 drv_query=0 drv_reply=4294967295'

flock() { [ "$*" = "-n 9" ]; }
reconcile() { printf 'ready\n' > "$HEALTH"; }
sleep() { :; }
same_binding() { [ ! -f changed ]; }
wapp_ready() { [ "${stable:-1}" = 1 ]; }
mock_timeout() {
    # 查询期间不得持有服务锁。
    if ( : >&9 ) 2>/dev/null; then echo inherited >> calls; return 1; fi
    [ "$*" = "-k 1 2 iwpriv $5 rx ft_diag" ] || return 1
    echo "$5" >> calls
    printf '%s      rx:\n%s\n' "$5" "${response-$valid}"
    case "${mode:-ok}" in
        timeout) return 124 ;;
        change) : > changed ;;
        replaced) echo 'another worker' > "$FT_START" ;;
    esac
}
run() ( main; grep -qx ready "$HEALTH" )
check_calls() { [ "$(tr '\n' ' ' < calls)" = "$1" ] || { cat calls >&2; exit 1; }; }
run
grep -Fxq 'iapp_pid=202 start_ticks=33 bridge_index=17 rax0=9' "$FT_START"
grep -Fxq 'uptime_s=999' "$FT_START"
grep -Fxq "rax0 $valid" "$FT_START"
if grep -Eq ':|192[.]0[.]2' "$FT_START"; then exit 1; fi
peers5=changed run
check_calls 'rax0 '
start 202 34
mode="timeout" run
grep -Fxq 'rax0 unknown' "$FT_START"
run
check_calls 'rax0 rax0 '
iapp_pid=303
binding=$(printf '%s' "$single" | sed 's/ft0/ft1/')
run
grep -Fxq "ra0 $valid" "$FT_START"
grep -Fxq "rax0 $valid" "$FT_START"
check_calls 'rax0 rax0 ra0 rax0 '
binding=$single
response="$valid extra=private" run
grep -Fxq 'rax0 unknown' "$FT_START"
if grep -q private "$FT_START"; then exit 1; fi
for bad in "${valid% *}" "${valid%4294967295}4294967296" "${valid%4294967295}-1" "$valid
$valid"; do
    if response="$bad" read_ft_counts rax0 >/dev/null; then exit 1; fi
done
start 303 45
mode=change run
grep -Fxq 'status=unknown' "$FT_START"
rm changed
start 303 46
mode=replaced run
grep -Fxq 'another worker' "$FT_START"
iapp_pid='' run
grep -Fxq 'status=unknown' "$FT_START"
need_ft=0 run
[ ! -f "$FT_START" ]
echo 'wapp FT observation checks passed'
