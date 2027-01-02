"""Exercise the real cache writer and timer from an already patched driver tree."""
from pathlib import Path as P
import os
import subprocess
import sys
import tempfile

if len(sys.argv) != 2:
    sys.exit("Usage: python3 tests/wapp-ft-cache-timer.py PATCHED_DRIVER_ROOT")
p = P(sys.argv[1]) / 'mt_wifi/embedded'
t = P(__file__).with_name('wapp-ft-cache.c').read_text(encoding='utf-8')
s=(p/'ap/ap_sec.c').read_text(encoding='utf-8')
start=s.index("INT RTMPAddPMKIDCache(")
end=s.index('INT RTMPSearchPMKIDCacheByPmkId',start)
a=s[start:end]
b=s[s.index('VOID RTMPDeletePMKIDCache('):s.index('UCHAR is_rsne_pmkid_cache_match(')]
header=(p/'include/ft_cmm.h').read_text(encoding='utf-8')
stats=header[header.index('struct ft_cache_stats {'):header.index('typedef struct __FT_TAB')]
t=t[:t.index("static int drift, copy_error;")].replace('#include "stats.inc"',stats)
t=t.replace('atomic_t epoch;', 'atomic_t epoch, expired;').replace('ULONG FtPeriodAtAdd','int FtCacheLock; ULONG FtPeriodAtAdd')
t=t.replace('UCHAR Valid, is_ft, Mbssidx, MAC[6];','UCHAR Valid, is_ft, Mbssidx, MAC[6], PMKID[16], PMK[32];')
t=t.replace('struct { AP_BSSID_INFO BSSIDInfo[MAX_PMKID_COUNT]; } PMKIDCache;', 'NDIS_AP_802_11_PMKID PMKIDCache;').replace('struct ft_diag_counters {', 'typedef struct { AP_BSSID_INFO BSSIDInfo[MAX_PMKID_COUNT]; } NDIS_AP_802_11_PMKID;\nstruct ft_diag_counters {')
t=t[:t.index('static char output')]+'''static ULONG ticks;
#define IN
#define VOID void
#define UINT8 UCHAR
#define MAC_ADDR_LEN 6
#define LEN_PMKID 16
#define COPY_MAC_ADDR(dst,src) memcpy(dst,src,6)
#define NdisMoveMemory memcpy
#define MTWF_DBG(...)
#define MTWF_LOG(...)
#define INVALID_PMKID_IDX -1
#define atomic_inc(x) (++*(x))
INT RTMPSearchPMKIDCache(NDIS_AP_802_11_PMKID *,INT,UCHAR *,UCHAR);
'''+a+b
t+='''
int main(void){
 UCHAR opaque[32]={0},id[6]={2};
 struct wifi_dev *w=&ad.ApCfg.MBSSID[0].wdev;
 MAC_TABLE_ENTRY *sta=&ad.MacTab.Content[0];
 struct ft_cache_stats *stats=&ad.ApCfg.FtTab.cache_stats;
 AP_BSSID_INFO *slots=ad.ApCfg.PMKIDCache.BSSIDInfo;
 ad.ApCfg.BssidNum=2;
 ad.ApCfg.MBSSID[0].PMKCachePeriod=600UL*OS_HZ;
 sta->EntryType=1;sta->wdev=w;sta->MdIeInfo.Len=sta->RSNIE_Len=1;sta->Sst=SST_ASSOC;
 memcpy(sta->Addr,id,6);
 ad.tr_ctl.tr_entry[0]=(STA_TR_ENTRY){w,0,WPA_802_1X_PORT_SECURED};
 #define ADD(ft) RTMPAddPMKIDCache(&ad,0,id,opaque,opaque,ft,32)
 ticks=20;assert(ADD(1)==0);
 assert(stats->created==1);
 ticks+=5*OS_HZ;assert(ADD(1)==0);assert(stats->renewed==1);
 ticks+=600UL*OS_HZ;
 RTMPMaintainPMKIDCache(&ad);
 assert(slots[0].Valid);
 ad.ApCfg.MBSSID[0].PMKCachePeriod=1200UL*OS_HZ;
 ticks++;RTMPMaintainPMKIDCache(&ad);
 assert(!slots[0].Valid && stats->expired_online==1 && !stats->expired_other);
 assert(!ad.MacTabLock && !ad.ApCfg.FtCacheLock);
 RTMPMaintainPMKIDCache(&ad);
 assert(ad.ApCfg.FtTab.diag.expired==1);
 assert(ADD(1)==0);sta->Sst=0;ad.ApCfg.MBSSID[0].PMKCachePeriod=600UL*OS_HZ;
 ticks+=600UL*OS_HZ+1;RTMPMaintainPMKIDCache(&ad);
 assert(stats->expired_other==1 && !slots[0].Valid);
 assert(ADD(0)==0);ticks+=600UL*OS_HZ+1;RTMPMaintainPMKIDCache(&ad);
 assert(!slots[0].Valid && ad.ApCfg.FtTab.diag.expired==2);
 for(int k=0;k<MAX_PMKID_COUNT;k++){id[5]=k;ticks++;assert(ADD(1)==k);}
 id[5]=55;assert(ADD(0)==0 && stats->evicted==1);
 assert(!ad.MacTabLock && !ad.ApCfg.FtCacheLock);
 printf("PASS cache writer + maintenance HZ=%d\\n",OS_HZ);
 return 0;
}
'''
with tempfile.TemporaryDirectory() as tmp:
    src = P(tmp) / 'timer.c'
    exe = P(tmp) / 'timer.exe'
    src.write_text(t)
    for hz in (100, 250, 1000):
        subprocess.run([os.environ.get('CC', 'gcc'), '-std=gnu11', '-Wall', '-Wextra',
                        '-Werror', f'-DOS_HZ={hz}', str(src), '-o', str(exe)], check=True)
        subprocess.run([str(exe)], check=True)
