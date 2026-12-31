#!/bin/sh
set -eu

cd "$(dirname "$0")"
source_file=../package/mtk/applications/mtwifi-cfg/files/wapp/startwapp.sh
origin=$PWD
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/wapp-test.XXXXXX")
trap 'cd "$origin" && rm -rf "$sandbox"' 0
trap 'exit 1' HUP INT TERM
cp "$source_file" "$sandbox/source.sh"
cd "$sandbox"

# 旧版脚本在顶层直接控制服务，找不到独立入口时绝不加载。
grep -Fxq 'main "$@"' source.sh || { echo 'Missing main entry point' >&2; exit 1; }
sed -e '/^main "\$@"$/,$d' -e 's|/proc/|./proc/|g' -e 's|/tmp/wapp_|./tmp/wapp_|g' \
    -e 's|/var/run|./run|g' source.sh > functions.sh
# shellcheck disable=SC1091
. ./functions.sh

# 用普通文件模拟套接字和文件描述符，兼容无软链接权限的 Git Bash。
mkdir -p tmp proc/net proc/101/fd proc/202/fd proc/303/fd
: > tmp/wapp_ctrl
ctrl_socket_exists() { [ -f ./tmp/wapp_ctrl ]; }
readlink() {
    case "$1" in ./proc/*/fd/*) IFS= read -r target < "$1" && printf '%s\n' "$target" ;; *) return 1 ;; esac
}
printf 'socket:[1001]\n' > proc/101/fd/3
printf 'socket:[1002]\n' > proc/101/fd/4
for n in 1 2 3 4; do printf 'socket:[200%s]\n' "$n" > "proc/202/fd/$n"; done
printf 'socket:[9999]\n' > proc/303/fd/3

check() {
    printf '0: 2 0 0 0002 01 %s %s\n' "${ctrl:-1001}" "${path:-./tmp/wapp_ctrl}" > proc/net/unix
    printf '0 3 3 %s %s %s 0 0 %s\n' "${proto:-EEEE}" "${bridge:-17}" "${running:-1}" "${packet:-2001}" > proc/net/packet
    printf '0: 00000000:%s 0:0 %s 0 0 0 0 0 %s\n' "${udp_port:-0DBD}" "${udp_state:-07}" "${udp:-2002}" > proc/net/udp
    printf '0: 00000000:%s 0:0 %s 0 0 0 0 0 %s\n' "${tcp_port:-0DBD}" "${tcp_state:-0A}" "${tcp:-2003}" > proc/net/tcp
    if bridge_index=17 need_ft="$1" socket_ready 101 202; then result=yes; else result=no; fi
    [ "$result" = "$2" ] || { echo "FAIL $3: expected $2, got $result" >&2; exit 1; }
}

check 1 yes separate_ctrl_owner
[ "$iapp_pid" = 202 ]
ctrl=2004 check 1 yes same_ctrl_owner
ctrl=9999 check 1 no unrelated_ctrl
path=./tmp/wapp_other check 1 no wrong_ctrl_path
packet=9999 check 1 no unrelated_packet
udp=9999 check 1 no unrelated_udp
tcp=9999 check 1 no unrelated_tcp
tcp=1002 check 1 no split_ft_owners
bridge=18 check 1 no wrong_bridge
running=0 check 1 no stopped_packet
proto=0800 check 1 no wrong_protocol
udp_port=0DBE check 1 no wrong_udp_port
udp_state=01 check 1 no wrong_udp_state
tcp_port=0DBE check 1 no wrong_tcp_port
tcp_state=01 check 1 no wrong_tcp_state
packet=9999 udp=9999 tcp=9999 check 0 yes non_ft_ctrl_only
[ -z "$iapp_pid" ]
ctrl=9999 check 0 no non_ft_unrelated_ctrl
# 101 同时持有三项，后遍历的 202 只共享 packet，不能覆盖 101 的归属。
cp proc/202/fd/1 proc/101/fd/5
printf 'socket:[1003]\n' > proc/101/fd/6
udp=1002 tcp=1003 check 1 yes shared_packet_owner
[ "$iapp_pid" = 101 ]
# 两个进程都持有完整套接字时，不猜测由谁负责 FT。
cp proc/202/fd/2 proc/101/fd/7
cp proc/202/fd/3 proc/101/fd/8
check 1 yes ambiguous_owner
[ -z "$iapp_pid" ]
rm ./tmp/wapp_ctrl
check 1 no ft_missing_ctrl
check 0 no non_ft_missing_ctrl
echo 'wapp socket checks passed'
