#!/bin/sh
set -eu
cd "$(dirname "$0")"
patchdir=../package/mtk/drivers/mt_wifi/patches
life=$patchdir/044-ft-cache-lifecycle.patch
sync=$patchdir/045-ft-sync-lifetime.patch
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' 0
trap 'exit 1' HUP INT TERM
extract() {
    awk -v tag="$1" '
        index($0, "+/* " tag "_BEGIN */")==1 { show=1 }
        show && /^\+/ {print substr($0,2)}
        index($0, "+/* " tag "_END */")==1 { show=0 }
    ' "$2"
}
sed -n '/^+struct ft_cache_stats {/,/^+};/s/^+//p' "$life" > "$sandbox/stats.inc"
{
    extract PMK_PERIOD "$life"
    extract PMK_PROFILE "$life"
    extract FT_EXPIRY "$life"
    extract FT_SOURCE "$sync"
    extract FT_CACHE "$life"
} > "$sandbox/functions.inc"
for hz in 100 250 1000; do
    "${CC:-gcc}" -std=gnu11 -Wall -Wextra -Werror -DOS_HZ="$hz" -I"$sandbox" \
        wapp-ft-cache.c -o "$sandbox/check.exe"
    "$sandbox/check.exe"
done
