#!/bin/sh
set -eu

cd "$(dirname "$0")"
patch=../package/mtk/drivers/mt_wifi/patches/043-wapp-ft-diagnostics.patch
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/wapp-ft-driver.XXXXXX")
trap 'rm -rf "$sandbox"' 0
trap 'exit 1' HUP INT TERM

# 直接编译驱动补丁新增的查询函数，测试中不复制另一份统计逻辑。
sed -n '/^+struct ft_diag_counters {/,/^+};/s/^+//p' \
    "$patch" > "$sandbox/ft-counters.inc"
sed -n '/^+\/\* FT_DIAG_BEGIN \*\//,/^+\/\* FT_DIAG_END \*\//s/^+//p' \
    "$patch" > "$sandbox/ft-diag.inc"
for marker in FT_DIAG_BEGIN FT_DIAG_END; do
    [ "$(grep -c "$marker" "$sandbox/ft-diag.inc")" = 1 ] || {
        echo "Missing or duplicate $marker in $patch" >&2
        exit 1
    }
done
"${CC:-gcc}" -std=gnu11 -Wall -Wextra -Werror -I"$sandbox" \
    wapp-ft-driver.c -o "$sandbox/test.exe"
"$sandbox/test.exe"

# 让实际查询结果经过启动脚本的解析器，确保驱动和脚本的字段约定一致。
src=../package/mtk/applications/mtwifi-cfg/files/wapp/startwapp.sh
sed -n '/^read_ft_counts() {$/,/^}$/p' "$src" | sed 's|/usr/bin/timeout|mock_timeout|g' > "$sandbox/parser.sh"
# shellcheck disable=SC1091
. "$sandbox/parser.sh"
mock_timeout() {
    [ "$*" = '-k 1 2 iwpriv rax0 rx ft_diag' ] || return 1
    "$sandbox/test.exe" --sample | tr -d '\r'
}
counts=$(read_ft_counts rax0)
case "$counts" in
    'ft_diag v=1 online=12 authorized=8 ft=5 '*' drv_reply=13') ;;
    *) echo 'FT snapshot contract mismatch' >&2; exit 1 ;;
esac
echo 'FT driver to shell checks passed'
