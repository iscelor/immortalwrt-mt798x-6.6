/* Host fixture for the read-only FT diagnostic handler, no kernel or radio required. */
#include <assert.h>
#include <stdint.h>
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
	struct { struct { BOOLEAN Dot11rFtEnable; } FtCapFlag; } FtCfg;
};
typedef struct {
	struct wifi_dev *wdev;
	UINT16 wcid, tr_tb_idx;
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
	UCHAR Valid, is_ft, Mbssidx;
	ULONG RefreshTime;
} AP_BSSID_INFO, *PAP_BSSID_INFO;
#include <ft-counters.inc>
typedef struct {
	OS_COOKIE *OS_Cookie;
	int MacTabLock;
	struct { MAC_TABLE_ENTRY Content[MAX_LEN_OF_MAC_TABLE]; } MacTab;
	struct { STA_TR_ENTRY tr_entry[MAX_LEN_OF_TR_TABLE]; } tr_ctl;
	struct {
		unsigned int BssidNum;
		struct { struct wifi_dev wdev; ULONG PMKCachePeriod; } MBSSID[2];
		struct { AP_BSSID_INFO BSSIDInfo[MAX_PMKID_COUNT]; } PMKIDCache;
		struct { struct ft_diag_counters diag; } FtTab;
	} ApCfg;
} RTMP_ADAPTER;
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

#include <ft-diag.inc>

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

static void query(char *arg, int ok)
{
	static RTMP_ADAPTER before;

	memcpy(&before, &ad, sizeof(ad));
	memset(output, 0, sizeof(output));
	req.u.data.length = sizeof(output);
	assert(Show_Ft_Diag(&ad, arg, &req) == ok);
	assert(memcmp(&before, &ad, sizeof(ad)) == 0);
	assert(req.u.data.length == (ok ? strlen(output) + 1 : 0));
	assert(ok || !output[0]);
}

int main(int argc, char **argv)
{
	struct wifi_dev *main_ap = &ad.ApCfg.MBSSID[0].wdev;
	struct wifi_dev *guest = &ad.ApCfg.MBSSID[1].wdev;
	AP_BSSID_INFO *slots = ad.ApCfg.PMKIDCache.BSSIDInfo;
	struct ft_diag_counters *d = &ad.ApCfg.FtTab.diag;

	main_ap->if_dev = "rax0";
	guest->if_dev = "rax1";
	ad.ApCfg.BssidNum = 2;
	ad.ApCfg.MBSSID[0].PMKCachePeriod = ad.ApCfg.MBSSID[1].PMKCachePeriod = 100;
	query(NULL, FALSE); /* FT disabled */
	main_ap->FtCfg.FtCapFlag.Dot11rFtEnable = guest->FtCfg.FtCapFlag.Dot11rFtEnable = TRUE;
	*d = (struct ft_diag_counters){3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13};
	station(1, 0, 1, 3);
	station(2, 0, 2, 4)->IsReassocSta = TRUE;
	station(3, 0, 4, 0);
	station(4, 0, 8, 9);
	station(MAX_LEN_OF_MAC_TABLE - 1, 0, 1, 1);
	station(5, 0, 0, 3);
	station(6, 0, 1, 3)->MdIeInfo.Len = 0;
	station(7, 0, 1, 3)->RSNIE_Len = 0;
	station(8, 0, 1, 3);
	ad.tr_ctl.tr_entry[8].PortSecured = 0;
	station(9, 0, 1, 3)->tr_tb_idx = MAX_LEN_OF_TR_TABLE;
	station(10, 0, 1, 3);
	ad.tr_ctl.tr_entry[10].wcid = 2;
	station(11, 0, 1, 3);
	ad.tr_ctl.tr_entry[11].wdev = guest;
	station(12, 0, 1, 3)->EntryType = 2;
	station(13, 0, 1, 3)->Sst = 0;
	station(14, 1, 1, 4);
	slots[0] = (AP_BSSID_INFO){1, 1, 0, 901};
	slots[1] = (AP_BSSID_INFO){1, 1, 0, 900};
	slots[2] = (AP_BSSID_INFO){1, 1, 0, 899};
	slots[3] = (AP_BSSID_INFO){1, 1, 1, 888};
	slots[4] = (AP_BSSID_INFO){0, 1, 0, 999};
	slots[5] = (AP_BSSID_INFO){1, 0, 0, 999};

	/* 白名单比对完整输出，额外字段、设备名或标识泄露都会使测试失败。 */
	query(NULL, TRUE);
	assert(!strcmp(output, "\nft_diag v=1 online=12 authorized=8 ft=5 ft_psk=2 ft_reassoc=1"
	       " ft_prior=2 ft_unknown=2 cache_live=2 cache_due=1"
	       " drv_epoch=3 drv_assoc=4 drv_reassoc=5 drv_expired=6"
	       " drv_req=7 drv_no_sta=8 drv_no_cache=9 drv_no_initial=10"
	       " drv_lookup_ok=11 drv_query=12 drv_reply=13\n"));
	if (argc == 2 && !strcmp(argv[1], "--sample")) {
		printf("rax0      rx:%s", output);
		return 0;
	}
	query("reset", FALSE);
	copy_error = 1;
	query(NULL, FALSE);
	copy_error = 0;
	drift = 2;
	query(NULL, FALSE);
	d->epoch = 0;
	query(NULL, TRUE);
	assert(strstr(output, "ft_prior=0 ft_unknown=5 "));
	d->epoch = 3;
	cookie = (OS_COOKIE){INT_APCLI, 0};
	query(NULL, FALSE);
	cookie = (OS_COOKIE){INT_MBSSID, 2};
	query(NULL, FALSE);
	cookie.ioctl_if = 1;
	query(NULL, FALSE); /* stale interface name */
	strcpy(req.ifr_ifrn.ifrn_name, "rax1");
	query(NULL, TRUE);
	assert(strstr(output, "online=1 authorized=1 ft=1 ft_psk=1 ft_reassoc=0"
	       " ft_prior=0 ft_unknown=0 cache_live=0 cache_due=1 drv_epoch=3 drv_assoc=4 "));
	puts("FT driver diagnostics passed");
	return 0;
}
