/* Host fixture for the read-only FT diagnostic handler, no kernel or radio required. */
#include <assert.h>
#include <stdint.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

typedef uint8_t UCHAR, BOOLEAN;
typedef uint16_t UINT16;
typedef uint32_t UINT32;
typedef unsigned long ULONG;
typedef int INT, atomic_t;
typedef char RTMP_STRING;

#define CONFIG_AP_SUPPORT
#define DOT11R_FT_SUPPORT
#define IAPP_SUPPORT
#define TRUE 1
#define FALSE 0
#define READ_ONCE(x) (x)
#define MAX_LEN_OF_MAC_TABLE 288
#define MAX_LEN_OF_TR_TABLE MAX_LEN_OF_MAC_TABLE
#define IS_ENTRY_CLIENT(e) ((e)->EntryType == 1)
#define IS_FT_RSN_STA(e) (IS_ENTRY_CLIENT(e) && (e)->MdIeInfo.Len && (e)->RSNIE_Len)
#define IS_TR_WCID_VALID(ad, i) ((i) < MAX_LEN_OF_TR_TABLE)
#define IS_AKM_FT_WPA2PSK(a) ((a) & 1U)
#define IS_AKM_FT_WPA2(a) ((a) & 2U)
#define IS_AKM_FT_SAE_SHA256(a) ((a) & 4U)
#define IS_AKM_FT_WPA2_SHA384(a) ((a) & 8U)
#define MAX_PMKID_COUNT 6
#define MAX_BEACON_NUM 2
#define PF_TO_BSS_IDX(ad,i) ((ad)->ApCfg.map[i])
#define WRITE_ONCE(x,v) ((x)=(v))
#define MAC_ADDR_EQUAL(x,y) (!memcmp(x,y,6))
#define IFNAMSIZ 16
#define VALID_MBSS(ad, idx) ((idx) < 2)
#define RTMP_OS_NETDEV_GET_DEVNAME(dev) (dev)
#define RTMP_TIME_AFTER(a, b) ((long)((b) - (a)) < 0)
#define NdisGetSystemUpTime(p) (*(p) = ticks)
#define NdisAcquireSpinLock(p) do { assert(!*(p)); *(p) = 1; } while (0)
#define NdisReleaseSpinLock(p) do { assert(*(p)); *(p) = 0; } while (0)

enum { INT_MAIN = 1, INT_MBSSID, INT_APCLI, SST_ASSOC, WPA_802_1X_PORT_SECURED };
typedef struct { INT ioctl_if_type, ioctl_if; } OS_COOKIE, *POS_COOKIE;
struct wifi_dev {
	const char *if_dev;
	struct { ULONG PMKCachePeriod; } SecConfig;
	struct { struct { BOOLEAN Dot11rFtEnable; } FtCapFlag; } FtCfg;
};
typedef struct {
	struct wifi_dev *wdev;
	UINT16 wcid, tr_tb_idx;
	UCHAR Addr[6];
	UINT32 EntryType, ft_assoc_stamp;
	UCHAR Sst, IsReassocSta, RSNIE_Len;
	struct { UINT32 AKMMap; } SecConfig;
	struct { UCHAR Len; } MdIeInfo;
} MAC_TABLE_ENTRY;
typedef struct {
	struct wifi_dev *wdev;
	UINT16 wcid;
	UCHAR PortSecured;
} STA_TR_ENTRY;
typedef struct {
	UCHAR Valid, is_ft, Mbssidx, MAC[6];
	ULONG RefreshTime;
} AP_BSSID_INFO, *PAP_BSSID_INFO;
#include "stats.inc"
struct ft_diag_counters {atomic_t epoch;};
typedef struct {struct wifi_dev wdev; ULONG PMKCachePeriod;} BSS_STRUCT;
typedef struct {
	OS_COOKIE *OS_Cookie;
	int MacTabLock;
	struct { MAC_TABLE_ENTRY Content[MAX_LEN_OF_MAC_TABLE]; } MacTab;
	struct { STA_TR_ENTRY tr_entry[MAX_LEN_OF_TR_TABLE]; } tr_ctl;
	struct {
		unsigned int BssidNum;
		BSS_STRUCT MBSSID[2];
		unsigned int map[2];
		ULONG FtPeriodAtAdd[MAX_PMKID_COUNT];
		struct { AP_BSSID_INFO BSSIDInfo[MAX_PMKID_COUNT]; } PMKIDCache;
		struct { struct ft_diag_counters diag; struct ft_cache_stats cache_stats; ULONG FT_R1khEntryTabSize; } FtTab;
	} ApCfg;
} RTMP_ADAPTER, *PRTMP_ADAPTER;
typedef struct {
	struct { char ifrn_name[IFNAMSIZ]; } ifr_ifrn;
	struct { struct { void *pointer; unsigned int length; } data; } u;
} RTMP_IOCTL_INPUT_STRUCT;

static OS_COOKIE cookie = {INT_MAIN, 0};
static RTMP_ADAPTER ad = {.OS_Cookie = &cookie};
static char output[640];
static RTMP_IOCTL_INPUT_STRUCT req = {{"rax0"}, {{output, sizeof(output)}}};
static ULONG ticks = 1000;
static int drift, copy_error;

static int atomic_read(const atomic_t *p)
{
	if (p == &ad.ApCfg.FtTab.diag.epoch && drift && --drift == 0)
		return *p + 1;
	return *p;
}

static int copy_to_user(void *dst, const void *src, size_t len)
{
	assert(!ad.MacTabLock && dst == output && len <= sizeof(output));
	if (!copy_error)
		memcpy(dst, src, len);
	return copy_error;
}

#include "functions.inc"
static MAC_TABLE_ENTRY *station(unsigned int i, unsigned int bss, UINT32 akm, UINT32 stamp)
{
	MAC_TABLE_ENTRY *e = &ad.MacTab.Content[i];

	e->wdev = &ad.ApCfg.MBSSID[bss].wdev;
	e->EntryType = 1;
	e->wcid = e->tr_tb_idx = i;
	e->Sst = SST_ASSOC;
	e->RSNIE_Len = e->MdIeInfo.Len = 1;
	e->SecConfig.AKMMap = akm;
	e->ft_assoc_stamp = stamp;
	ad.tr_ctl.tr_entry[i] = (STA_TR_ENTRY){e->wdev, i, WPA_802_1X_PORT_SECURED};
	return e;
}


static int parse(const char *val)
{
	char buf[128];
	assert(strlen(val) < sizeof(buf));
	strcpy(buf, val);
	return mtk_pmk_read_profile(&ad, buf);
}

int main(void)
{
	BSS_STRUCT *b = ad.ApCfg.MBSSID;
	AP_BSSID_INFO *s = ad.ApCfg.PMKIDCache.BSSIDInfo;
	MAC_TABLE_ENTRY *sta;
	ULONG ttl = 600UL * OS_HZ;
	UCHAR peer[6] = {2,1,2,3,4,5};
	RTMP_ADAPTER snapshot;

	ad.ApCfg.BssidNum = 2;
	ad.ApCfg.map[0] = 1;
	ad.ApCfg.map[1] = 0;
	assert(parse("5;10;"));
	assert(b[0].PMKCachePeriod == ttl && b[1].PMKCachePeriod == ttl/2);
	assert(b[0].wdev.SecConfig.PMKCachePeriod == ttl);
	assert(!parse("9;bad") && !parse("10;;10") && !parse("4;5;6"));
	assert(!parse("") && !parse("-1") && !parse("2147483647"));
	assert(b[0].PMKCachePeriod == ttl && b[1].PMKCachePeriod == ttl/2);
	ad.ApCfg.map[1] = 3;
	assert(!parse("6;7") && b[1].PMKCachePeriod == ttl/2);
	ad.ApCfg.map[1] = 1;
	assert(!parse("6;7") && b[1].PMKCachePeriod == ttl/2);
	ad.ApCfg.map[1] = 0;
	assert(parse("10;") && b[0].PMKCachePeriod == ttl && b[1].PMKCachePeriod == ttl);
	assert(parse("0") && !b[0].PMKCachePeriod && !b[1].wdev.SecConfig.PMKCachePeriod);
	assert(parse("10;10;"));
	b[0].wdev.if_dev = "rax0";
	b[0].wdev.FtCfg.FtCapFlag.Dot11rFtEnable = TRUE;
	s[0] = (AP_BSSID_INFO){.is_ft=1,.Valid=1,.RefreshTime=10};
	memcpy(s[0].MAC, peer, 6);
	sta = station(1, 0, 1, 1);
	memcpy(sta->Addr, peer, 6);
	assert(ft_cache_online(&ad, s->Mbssidx, s->MAC));
	ad.tr_ctl.tr_entry[1].PortSecured = 0;
	assert(!ft_cache_online(&ad, s->Mbssidx, s->MAC));
	ad.tr_ctl.tr_entry[1].PortSecured = WPA_802_1X_PORT_SECURED;
	s[0].Mbssidx = 1;
	assert(!ft_cache_online(&ad, s->Mbssidx, s->MAC));
	s[0].Mbssidx = 0;
	sta->tr_tb_idx = MAX_LEN_OF_TR_TABLE;
	assert(!ft_cache_online(&ad, s->Mbssidx, s->MAC));
	sta->tr_tb_idx = 1;
	assert(!ad.MacTabLock);
	ticks = 10;
	assert(ft_source_remaining(s, 0, peer, 10, ttl) == 600);
	assert(!ft_source_remaining(s, 0, peer, 10, 0));
	assert(!ft_source_remaining(s, 1, peer, 10, ttl));
	assert(!ft_source_remaining(s, 0, peer, 9, ttl));
	ticks = 10 + ttl - OS_HZ;
	assert(ft_source_remaining(s, 0, peer, 10, ttl) == 1);
	ticks++;
	assert(!ft_source_remaining(s, 0, peer, 10, ttl));
	ticks = 10 + ttl;
	assert(!ft_source_remaining(s, 0, peer, 10, ttl));
	ticks++;
	assert(!ft_source_remaining(s, 0, peer, 10, ttl));
	s[0].RefreshTime = ULONG_MAX - 19;
	ticks = ttl - 20;
	assert(!ft_source_remaining(s, 0, peer, ULONG_MAX - 19, ttl));
	ticks = OS_HZ - 20;
	assert(ft_source_remaining(s, 0, peer, ULONG_MAX - 19, ttl) == 599);

	ticks = ttl + 10;
	s[0].RefreshTime = ticks - OS_HZ;
	s[1] = s[0]; s[1].RefreshTime = 10;
	s[2] = s[0]; s[2].Mbssidx = 1;
	s[3] = s[0]; s[3].is_ft = 0;
	s[4] = s[0]; s[4].Valid = 0;
	ad.ApCfg.FtTab.cache_stats.expired_online = 1;
	ad.ApCfg.FtPeriodAtAdd[0] = ttl;
	ad.ApCfg.FtPeriodAtAdd[1] = ttl;
	snapshot = ad;
	assert(Show_Ft_Cache(&ad, NULL, &req));
	assert(!memcmp(&snapshot, &ad, sizeof(ad)));
	assert(strstr(output, "ft_cache v=1 cfg_s=600 effective_s=600 r0_live=1 r0_due=1 min_s=599 "));
	assert(strstr(output, "drv_exp_online=1 drv_exp_other=0"));
	assert(!strchr(output, ':') && req.u.data.length == strlen(output)+1);
	assert(!Show_Ft_Cache(&ad, "arg", &req) && !req.u.data.length);
	cookie.ioctl_if_type = INT_APCLI;
	assert(!Show_Ft_Cache(&ad, NULL, &req));
	cookie.ioctl_if_type = INT_MAIN; cookie.ioctl_if = 4;
	assert(!Show_Ft_Cache(&ad, NULL, &req));
	cookie.ioctl_if = 0; drift = 2;
	assert(!Show_Ft_Cache(&ad, NULL, &req));
	copy_error = 1;
	assert(!Show_Ft_Cache(&ad, NULL, &req) && !req.u.data.length);
	printf("FT lifecycle checks passed (HZ=%d)\n", OS_HZ);
	return 0;
}
