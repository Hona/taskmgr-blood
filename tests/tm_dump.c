// tests/tm_dump.c — standalone zero-GUI live data snapshot dumper for the Blood
// Task Manager C ABI (apps/taskmgr/c/tm_*.c).
//
// Links against tm_sys.c, tm_meta.c, tm_actions.c and tm_win.c with ZERO GUI
// windows: it provides the two pkg/ui stubs (ui_win_hwnd_for_host /
// ui_win_post_wake), calls tm_init(0, 1200, 900) with TASKMGR_ALLOW_MULTI=1,
// TASKMGR_NO_PERSIST=1 and TASKMGR_KEEP_CONSOLE=1, warms up every tab (0..6),
// waits ~1.5 s for metadata/PDH/SMBIOS/NVML/services/startup/users/history to
// populate, then prints one clean, valid UTF-8 JSON snapshot to stdout.
//
// Build (clang-cl from Visual Studio Build Tools, C23):
//   call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
//   set PATH=C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\Llvm\bin;%PATH%
//   clang-cl /nologo --target=x86_64-pc-windows-msvc /clang:-std=c23 /O2 /W3 tests\tm_dump.c ^
//       apps\taskmgr\c\tm_sys.c apps\taskmgr\c\tm_meta.c ^
//       apps\taskmgr\c\tm_actions.c apps\taskmgr\c\tm_win.c /Fe:tests\tm_dump.exe ^
//       advapi32.lib user32.lib gdi32.lib shell32.lib shlwapi.lib ole32.lib ^
//       oleaut32.lib comctl32.lib comdlg32.lib dwmapi.lib wtsapi32.lib ^
//       version.lib pdh.lib powrprof.lib dxgi.lib ws2_32.lib iphlpapi.lib ^
//       wlanapi.lib ntdll.lib

#define _CRT_SECURE_NO_WARNINGS
#include "../apps/taskmgr/c/tm_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <math.h>
#include <io.h>
#include <fcntl.h>

// ---------------------------------------------------------------------------
// pkg/ui stubs (zero GUI host)
// ---------------------------------------------------------------------------
void *ui_win_hwnd_for_host(uint64_t host) {
    (void)host;
    return NULL;
}

uint64_t ui_win_post_wake(uint64_t host) {
    (void)host;
    return 0;
}

// ---------------------------------------------------------------------------
// UTF-8 sanitising + string getters
// ---------------------------------------------------------------------------
static void sanitize_utf8(const char *in, char *out, size_t cap) {
    if (!out || cap == 0) return;
    size_t o = 0;
    const unsigned char *p = (const unsigned char *)in;
    if (!p) { out[0] = 0; return; }
    while (*p && o + 1 < cap) {
        unsigned char c = *p;
        if (c < 0x80) { out[o++] = (char)c; p++; continue; }
        int len = 0;
        if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        if (len == 0) { out[o++] = '?'; p++; continue; }
        bool ok = true;
        for (int k = 1; k < len; k++) {
            if (p[k] == 0 || (p[k] & 0xC0) != 0x80) { ok = false; break; }
        }
        unsigned cp = 0;
        if (ok) {
            if (len == 2) cp = ((unsigned)(c & 0x1F) << 6) | (unsigned)(p[1] & 0x3F);
            else if (len == 3) cp = ((unsigned)(c & 0x0F) << 12) | ((unsigned)(p[1] & 0x3F) << 6) | (unsigned)(p[2] & 0x3F);
            else cp = ((unsigned)(c & 0x07) << 18) | ((unsigned)(p[1] & 0x3F) << 12) | ((unsigned)(p[2] & 0x3F) << 6) | (unsigned)(p[3] & 0x3F);
            if ((len == 2 && cp < 0x80u) || (len == 3 && cp < 0x800u) || (len == 4 && cp < 0x10000u) ||
                (cp >= 0xD800u && cp <= 0xDFFFu) || cp > 0x10FFFFu) ok = false;
        }
        if (!ok) { out[o++] = '?'; p++; continue; }
        if (o + (size_t)len >= cap) break;
        for (int k = 0; k < len; k++) out[o++] = (char)p[k];
        p += len;
    }
    out[o] = 0;
}

static void get_str_san(uint32_t cat, uint32_t a, uint32_t b, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = 0;
    uint8_t raw[2048];
    raw[0] = 0;
    uint64_t n = tm_get_str(cat, a, b, raw, sizeof(raw) - 1);
    if (n > sizeof(raw) - 1) n = sizeof(raw) - 1;
    raw[n] = 0;
    sanitize_utf8((const char *)raw, out, cap);
}

static void wstr_to_utf8_san(const wchar_t *ws, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = 0;
    char tmp[1024];
    tmp[0] = 0;
    tm_wstr_to_utf8(ws, tmp, sizeof(tmp));
    tmp[sizeof(tmp) - 1] = 0;
    sanitize_utf8(tmp, out, cap);
}

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------
static void json_str(FILE *f, const char *s) {
    fputc('"', f);
    if (s) {
        const unsigned char *p = (const unsigned char *)s;
        for (; *p; p++) {
            unsigned char c = *p;
            switch (c) {
                case '"': fputs("\\\"", f); break;
                case '\\': fputs("\\\\", f); break;
                case '\n': fputs("\\n", f); break;
                case '\r': fputs("\\r", f); break;
                case '\t': fputs("\\t", f); break;
                case '\b': fputs("\\b", f); break;
                case '\f': fputs("\\f", f); break;
                default:
                    if (c < 0x20) fprintf(f, "\\u%04x", (unsigned)c);
                    else fputc((int)c, f);
                    break;
            }
        }
    }
    fputc('"', f);
}

static void j_num(FILE *f, double v) {
    if (!isfinite(v)) v = 0.0;
    fprintf(f, "%.6g", v);
}

// ---------------------------------------------------------------------------
// Snapshot storage
// ---------------------------------------------------------------------------
#define MAX_PROC_ROWS_OUT   1100
#define MAX_DETAIL_CAP      64
#define MAX_SERVICE_CAP     48
#define MAX_STARTUP_CAP     300
#define MAX_USER_CAP        1536
#define MAX_HIST_CAP        300
#define MAX_MEMDESC_OUT     25
#define MAX_FLAT_SAMPLE     25
#define MAX_SEARCH_ROWS     5

typedef struct {
    char cpu[24], mem[24], disk[24], net[24], gpu[24];
    char os_ver[160], bios_time[64], hist_since[256];
    char cpu_brand[192], mem_hdr_right[96], mem_top_scale[64];
} HeadersOut;

typedef struct {
    long long proc_rows, proc_total, apps, bg, win, details, services, startup;
    long long users, history, disks, nets, gpus;
    long long cpu_logical, cpu_cores, cpu_sockets, threads, handles;
} CountsOut;

typedef struct {
    int kind;
    long long pid;
    int child_count;
    int section_id;
    int status_flags;
    int heat_cpu;
    int heat_mem;
    char name[192];
    char exe[128];
    char status[64];
    char cpu[32];
    char mem[48];
    char disk[32];
    char net[32];
    char sec_title[128];
} ProcRowOut;

typedef struct {
    char name[192];
    long long pid;
    char mem[48];
    char cpu[32];
} MemDescRow;

typedef struct {
    char name[192];
    long long pid;
    int kind;
} FlatRow;

typedef struct {
    long long pid;
    char name[128];
    char status[40];
    char user[160];
    char cpu[24];
    char mem[48];
    char arch[32];
    char desc[256];
} DetailOut;

typedef struct {
    char name[128];
    char pid[32];
    char status[40];
    char group[128];
    char desc[512];
} SvcOut;

typedef struct {
    long long orig_idx;
    int enabled;
    int source;
    char name[192];
    char publisher[192];
    char status[40];
    char impact[40];
    char type[40];
    char reg_name[512];
    char reg_path[1024];
    char cmdline[1024];
} StartupOut;

typedef struct {
    int kind;
    long long id;
    char name[160];
    char status[48];
    char cpu[32];
    char mem[48];
} UserOut;

typedef struct {
    char name[256];
    char cpu_time[40];
    char net[40];
    char notifications[40];
} HistOut;

static HeadersOut   g_headers;
static CountsOut    g_counts;
static ProcRowOut   g_proc_rows[MAX_PROC_ROWS_OUT];
static int          g_proc_row_n = 0;
static MemDescRow   g_memdesc[MAX_MEMDESC_OUT];
static int          g_memdesc_n = 0;
static FlatRow      g_flat[MAX_FLAT_SAMPLE];
static int          g_flat_n = 0;
static long long    g_flat_count = 0;
static long long    g_flat_kind0 = 0;

static char g_perf_cpu[15][128];
static char g_perf_mem[11][256];
static float g_mem_comp[4];
static char g_perf_disk[TM_MAX_DISKS][17][192];
static char g_perf_net[TM_MAX_NETS][17][192];
static char g_perf_gpu[TM_MAX_GPUS][17][256];

static DetailOut    g_details[MAX_DETAIL_CAP];
static int          g_detail_n = 0;
static char         g_detail_full_user[5][160];

static SvcOut       g_services[MAX_SERVICE_CAP];
static int          g_service_n = 0;

static StartupOut   g_startup[MAX_STARTUP_CAP];
static int          g_startup_n = 0;

static UserOut      g_users[MAX_USER_CAP];
static int          g_user_n = 0;

static HistOut      g_history[MAX_HIST_CAP];
static int          g_history_n = 0;

static long long    g_search_empty_rows = -1;
static long long    g_search_pid4_proc_count = -1;
static ProcRowOut   g_search_pid4_proc[MAX_SEARCH_ROWS];
static int          g_search_pid4_proc_n = 0;
static int          g_search_pid4_proc_system_found = 0;
static ProcRowOut   g_search_pid4_proc_system;
static long long    g_search_pid4_detail_count = -1;
static DetailOut    g_search_pid4_detail[MAX_SEARCH_ROWS];
static int          g_search_pid4_detail_n = 0;
static int          g_search_pid4_detail_system_found = 0;
static DetailOut    g_search_pid4_detail_system;

// ---------------------------------------------------------------------------
// Capture helpers
// ---------------------------------------------------------------------------
static int64_t wait_count(uint32_t cat, int64_t min_val, DWORD max_ms) {
    DWORD start = GetTickCount();
    for (;;) {
        int64_t v = tm_get_i64(cat, 0, 0);
        if (v >= min_val) return v;
        if (GetTickCount() - start >= max_ms) return v;
        Sleep(25);
    }
}

static int clamp_i(int v, int lo, int hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static void capture_proc_row(int i, ProcRowOut *r) {
    memset(r, 0, sizeof(*r));
    uint32_t a = (uint32_t)i;
    r->kind = (int)tm_get_i64(TM_I_PROC_ROW, a, 0);
    r->pid = (long long)tm_get_i64(TM_I_PROC_ROW, a, 1);
    r->child_count = (int)tm_get_i64(TM_I_PROC_ROW, a, 2);
    r->status_flags = (int)tm_get_i64(TM_I_PROC_ROW, a, 5);
    r->section_id = (int)tm_get_i64(TM_I_PROC_ROW, a, 7);
    r->heat_cpu = (int)tm_get_i64(TM_I_PROC_ROW, a, 8);
    r->heat_mem = (int)tm_get_i64(TM_I_PROC_ROW, a, 9);
    get_str_san(TM_S_PROC_ROW, a, 0, r->name, sizeof(r->name));
    get_str_san(TM_S_PROC_ROW, a, 8, r->exe, sizeof(r->exe));
    get_str_san(TM_S_PROC_ROW, a, 1, r->status, sizeof(r->status));
    get_str_san(TM_S_PROC_ROW, a, 2, r->cpu, sizeof(r->cpu));
    get_str_san(TM_S_PROC_ROW, a, 3, r->mem, sizeof(r->mem));
    get_str_san(TM_S_PROC_ROW, a, 4, r->disk, sizeof(r->disk));
    get_str_san(TM_S_PROC_ROW, a, 5, r->net, sizeof(r->net));
    get_str_san(TM_S_PROC_ROW, a, 12, r->sec_title, sizeof(r->sec_title));
}

static void capture_detail_row(int i, DetailOut *d) {
    memset(d, 0, sizeof(*d));
    uint32_t a = (uint32_t)i;
    d->pid = (long long)tm_get_i64(TM_I_DETAIL_ROW, a, 0);
    get_str_san(TM_S_DETAIL_ROW, a, 0, d->name, sizeof(d->name));
    get_str_san(TM_S_DETAIL_ROW, a, 2, d->status, sizeof(d->status));
    get_str_san(TM_S_DETAIL_ROW, a, 3, d->user, sizeof(d->user));
    get_str_san(TM_S_DETAIL_ROW, a, 4, d->cpu, sizeof(d->cpu));
    get_str_san(TM_S_DETAIL_ROW, a, 5, d->mem, sizeof(d->mem));
    get_str_san(TM_S_DETAIL_ROW, a, 8, d->arch, sizeof(d->arch));
    get_str_san(TM_S_DETAIL_ROW, a, 6, d->desc, sizeof(d->desc));
}

// ---------------------------------------------------------------------------
// Capture phases
// ---------------------------------------------------------------------------
static void capture_headers(void) {
    memset(&g_headers, 0, sizeof(g_headers));
    get_str_san(TM_S_HDR_CPU, 0, 0, g_headers.cpu, sizeof(g_headers.cpu));
    get_str_san(TM_S_HDR_MEM, 0, 0, g_headers.mem, sizeof(g_headers.mem));
    get_str_san(TM_S_HDR_DISK, 0, 0, g_headers.disk, sizeof(g_headers.disk));
    get_str_san(TM_S_HDR_NET, 0, 0, g_headers.net, sizeof(g_headers.net));
    get_str_san(TM_S_HDR_GPU, 0, 0, g_headers.gpu, sizeof(g_headers.gpu));
    get_str_san(TM_S_OS_VERSION, 0, 0, g_headers.os_ver, sizeof(g_headers.os_ver));
    get_str_san(TM_S_BIOS_TIME, 0, 0, g_headers.bios_time, sizeof(g_headers.bios_time));
    get_str_san(TM_S_HISTORY_SINCE, 0, 0, g_headers.hist_since, sizeof(g_headers.hist_since));
    get_str_san(TM_S_CPU_BRAND, 0, 0, g_headers.cpu_brand, sizeof(g_headers.cpu_brand));
    get_str_san(TM_S_MEM_HEADER_RIGHT, 0, 0, g_headers.mem_hdr_right, sizeof(g_headers.mem_hdr_right));
    get_str_san(TM_S_MEM_TOP_SCALE, 0, 0, g_headers.mem_top_scale, sizeof(g_headers.mem_top_scale));
}

static void capture_perf(void) {
    // Active tab must be 1 (Performance) so PDH/GPU sampling is live.
    for (int i = 0; i < 15; i++) get_str_san(TM_S_PERF_CPU, (uint32_t)i, 0, g_perf_cpu[i], sizeof(g_perf_cpu[i]));
    for (int i = 0; i < 11; i++) get_str_san(TM_S_PERF_MEM, (uint32_t)i, 0, g_perf_mem[i], sizeof(g_perf_mem[i]));
    float comp[4] = { 0.25f, 0.02f, 0.30f, 0.43f };
    uint64_t cn = tm_get_f32s(TM_H_MEM_COMP, 0, 0, comp, 4);
    for (int i = 0; i < 4; i++) g_mem_comp[i] = (i < (int)cn) ? comp[i] : 0.0f;

    int disks = clamp_i((int)tm_get_i64(TM_I_DISK_COUNT, 0, 0), 0, TM_MAX_DISKS);
    int nets  = clamp_i((int)tm_get_i64(TM_I_NET_COUNT, 0, 0), 0, TM_MAX_NETS);
    int gpus  = clamp_i((int)tm_get_i64(TM_I_GPU_COUNT, 0, 0), 0, TM_MAX_GPUS);
    g_counts.disks = disks;
    g_counts.nets = nets;
    g_counts.gpus = gpus;
    g_counts.cpu_logical = (long long)tm_get_i64(TM_I_CPU_LOGICAL_COUNT, 0, 0);
    g_counts.cpu_cores = (long long)tm_get_i64(TM_I_CPU_CORE_COUNT, 0, 0);
    g_counts.cpu_sockets = (long long)tm_get_i64(TM_I_CPU_SOCKET_COUNT, 0, 0);
    g_counts.threads = (long long)tm_get_i64(TM_I_TOTAL_THREADS, 0, 0);
    g_counts.handles = (long long)tm_get_i64(TM_I_TOTAL_HANDLES, 0, 0);

    memset(g_perf_disk, 0, sizeof(g_perf_disk));
    memset(g_perf_net, 0, sizeof(g_perf_net));
    memset(g_perf_gpu, 0, sizeof(g_perf_gpu));
    for (int d = 0; d < disks; d++)
        for (int b = 0; b < 17; b++)
            get_str_san(TM_S_PERF_DISK, (uint32_t)d, (uint32_t)b, g_perf_disk[d][b], sizeof(g_perf_disk[d][b]));
    for (int n = 0; n < nets; n++)
        for (int b = 0; b < 17; b++)
            get_str_san(TM_S_PERF_NET, (uint32_t)n, (uint32_t)b, g_perf_net[n][b], sizeof(g_perf_net[n][b]));
    for (int g = 0; g < gpus; g++)
        for (int b = 0; b < 17; b++)
            get_str_san(TM_S_PERF_GPU, (uint32_t)g, (uint32_t)b, g_perf_gpu[g][b], sizeof(g_perf_gpu[g][b]));
}

static void capture_procs_grouped(void) {
    int n = clamp_i((int)tm_get_i64(TM_I_PROC_ROW_COUNT, 0, 0), 0, MAX_PROC_ROWS_OUT);
    g_proc_row_n = n;
    for (int i = 0; i < n; i++) capture_proc_row(i, &g_proc_rows[i]);
    g_counts.proc_rows = n;
    g_counts.proc_total = (long long)tm_get_i64(TM_I_PROC_TOTAL, 0, 0);
    g_counts.apps = (long long)tm_get_i64(TM_I_PROC_APPS_COUNT, 0, 0);
    g_counts.bg = (long long)tm_get_i64(TM_I_PROC_BG_COUNT, 0, 0);
    g_counts.win = (long long)tm_get_i64(TM_I_PROC_WIN_COUNT, 0, 0);
}

static void capture_procs_mem_desc(void) {
    // Grouped mode orders the three fixed sections (Apps, Background, Windows)
    // first and only sorts inside each section, so a global memory-descending
    // proof requires the ungrouped list: switch group_by_type=0, then sort col 3
    // (Memory), asc=0, and dump the first 25 data rows.
    tm_set_opt(TM_OPT_GROUP_BY_TYPE, 0);
    tm_set_opt(TM_OPT_PROC_SORT_COL, 3);
    tm_set_opt(TM_OPT_PROC_SORT_ASC, 0);
    Sleep(40);
    g_memdesc_n = 0;
    int n = clamp_i((int)tm_get_i64(TM_I_PROC_ROW_COUNT, 0, 0), 0, MAX_PROC_ROWS_OUT);
    for (int i = 0; i < n && g_memdesc_n < MAX_MEMDESC_OUT; i++) {
        if (tm_get_i64(TM_I_PROC_ROW, (uint32_t)i, 0) == 0) continue; // skip section headers
        MemDescRow *r = &g_memdesc[g_memdesc_n];
        memset(r, 0, sizeof(*r));
        get_str_san(TM_S_PROC_ROW, (uint32_t)i, 0, r->name, sizeof(r->name));
        r->pid = (long long)tm_get_i64(TM_I_PROC_ROW, (uint32_t)i, 1);
        get_str_san(TM_S_PROC_ROW, (uint32_t)i, 3, r->mem, sizeof(r->mem));
        get_str_san(TM_S_PROC_ROW, (uint32_t)i, 2, r->cpu, sizeof(r->cpu));
        g_memdesc_n++;
    }
}

static void capture_procs_flat(void) {
    // Flat list: group_by_type=0, sort col 0 (Name), ascending.
    tm_set_opt(TM_OPT_GROUP_BY_TYPE, 0);
    tm_set_opt(TM_OPT_PROC_SORT_COL, 0);
    tm_set_opt(TM_OPT_PROC_SORT_ASC, 1);
    Sleep(40);
    int n = clamp_i((int)tm_get_i64(TM_I_PROC_ROW_COUNT, 0, 0), 0, MAX_PROC_ROWS_OUT);
    g_flat_count = n;
    g_flat_kind0 = 0;
    g_flat_n = 0;
    for (int i = 0; i < n; i++) {
        int kind = (int)tm_get_i64(TM_I_PROC_ROW, (uint32_t)i, 0);
        if (kind == 0) g_flat_kind0++;
        if (g_flat_n < MAX_FLAT_SAMPLE) {
            FlatRow *r = &g_flat[g_flat_n];
            memset(r, 0, sizeof(*r));
            r->kind = kind;
            r->pid = (long long)tm_get_i64(TM_I_PROC_ROW, (uint32_t)i, 1);
            get_str_san(TM_S_PROC_ROW, (uint32_t)i, 0, r->name, sizeof(r->name));
            g_flat_n++;
        }
    }
    // Restore grouped default view (Name ascending, group by type).
    tm_set_opt(TM_OPT_GROUP_BY_TYPE, 1);
    tm_set_opt(TM_OPT_PROC_SORT_COL, 0);
    tm_set_opt(TM_OPT_PROC_SORT_ASC, 1);
    Sleep(40);
}

static void capture_search(void) {
    static const char empty_q[] = "zzzz_no_such_9999";
    tm_set_str(TM_STR_SEARCH, (const uint8_t *)empty_q, (uint64_t)(sizeof(empty_q) - 1));
    Sleep(30);
    g_search_empty_rows = (long long)tm_get_i64(TM_I_PROC_ROW_COUNT, 0, 0);

    tm_set_str(TM_STR_SEARCH, (const uint8_t *)"4", 1);
    Sleep(30);
    g_search_pid4_proc_count = (long long)tm_get_i64(TM_I_PROC_ROW_COUNT, 0, 0);
    g_search_pid4_proc_n = 0;
    g_search_pid4_proc_system_found = 0;
    memset(&g_search_pid4_proc_system, 0, sizeof(g_search_pid4_proc_system));
    {
        int n = clamp_i((int)g_search_pid4_proc_count, 0, MAX_PROC_ROWS_OUT);
        ProcRowOut tmp;
        for (int i = 0; i < n; i++) {
            if (tm_get_i64(TM_I_PROC_ROW, (uint32_t)i, 0) == 0) continue;
            capture_proc_row(i, &tmp);
            if (g_search_pid4_proc_n < MAX_SEARCH_ROWS) {
                g_search_pid4_proc[g_search_pid4_proc_n] = tmp;
                g_search_pid4_proc_n++;
            }
            if (tmp.pid == 4) {
                g_search_pid4_proc_system_found = 1;
                g_search_pid4_proc_system = tmp;
            }
        }
    }

    // Search "4" on the Details tab too (active tab 5).
    tm_set_opt(TM_OPT_ACTIVE_TAB, 5);
    Sleep(160);
    g_search_pid4_detail_count = (long long)tm_get_i64(TM_I_DETAIL_COUNT, 0, 0);
    g_search_pid4_detail_n = 0;
    g_search_pid4_detail_system_found = 0;
    memset(&g_search_pid4_detail_system, 0, sizeof(g_search_pid4_detail_system));
    {
        int n = clamp_i((int)g_search_pid4_detail_count, 0, 700);
        DetailOut tmp;
        for (int i = 0; i < n; i++) {
            long long pid = (long long)tm_get_i64(TM_I_DETAIL_ROW, (uint32_t)i, 0);
            if (i < MAX_SEARCH_ROWS || pid == 4) {
                capture_detail_row(i, &tmp);
                if (i < MAX_SEARCH_ROWS) {
                    g_search_pid4_detail[g_search_pid4_detail_n] = tmp;
                    g_search_pid4_detail_n++;
                }
                if (pid == 4) {
                    g_search_pid4_detail_system_found = 1;
                    g_search_pid4_detail_system = tmp;
                }
            }
        }
    }

    // Clear search again (rebuilds the active Details view).
    tm_set_str(TM_STR_SEARCH, (const uint8_t *)"", 0);
    Sleep(60);
}

static void capture_details(void) {
    // Active tab is already 5 (Details).
    Sleep(40);
    g_counts.details = (long long)tm_get_i64(TM_I_DETAIL_COUNT, 0, 0);
    int n = clamp_i((int)g_counts.details, 0, MAX_DETAIL_CAP);
    g_detail_n = (n > 40) ? 40 : n;
    for (int i = 0; i < g_detail_n; i++) capture_detail_row(i, &g_details[i]);

    // show_full_user=1 -> first 5 rows' user must now be DOMAIN\user.
    tm_set_opt(TM_OPT_SHOW_FULL_USER, 1);
    Sleep(40);
    memset(g_detail_full_user, 0, sizeof(g_detail_full_user));
    for (int i = 0; i < 5; i++) {
        if (i < g_detail_n) get_str_san(TM_S_DETAIL_ROW, (uint32_t)i, 3, g_detail_full_user[i], sizeof(g_detail_full_user[i]));
    }
    tm_set_opt(TM_OPT_SHOW_FULL_USER, 0);
    Sleep(30);
}

static void capture_services(void) {
    tm_set_opt(TM_OPT_ACTIVE_TAB, 6);
    Sleep(180);
    g_counts.services = (long long)tm_get_i64(TM_I_SERVICE_COUNT, 0, 0);
    int n = clamp_i((int)g_counts.services, 0, MAX_SERVICE_CAP);
    g_service_n = (n > 30) ? 30 : n;
    for (int i = 0; i < g_service_n; i++) {
        SvcOut *s = &g_services[i];
        memset(s, 0, sizeof(*s));
        uint32_t a = (uint32_t)i;
        get_str_san(TM_S_SERVICE_ROW, a, 0, s->name, sizeof(s->name));
        get_str_san(TM_S_SERVICE_ROW, a, 1, s->pid, sizeof(s->pid));
        get_str_san(TM_S_SERVICE_ROW, a, 3, s->status, sizeof(s->status));
        get_str_san(TM_S_SERVICE_ROW, a, 4, s->group, sizeof(s->group));
        get_str_san(TM_S_SERVICE_ROW, a, 2, s->desc, sizeof(s->desc));
    }
}

static void capture_startup(void) {
    tm_set_opt(TM_OPT_ACTIVE_TAB, 3);
    Sleep(160);
    g_counts.startup = (long long)tm_get_i64(TM_I_STARTUP_COUNT, 0, 0);
    int n = clamp_i((int)g_counts.startup, 0, MAX_STARTUP_CAP);
    g_startup_n = n;
    for (int i = 0; i < n; i++) {
        StartupOut *s = &g_startup[i];
        memset(s, 0, sizeof(*s));
        uint32_t a = (uint32_t)i;
        s->orig_idx = (long long)tm_get_i64(TM_I_STARTUP_ROW, a, 3);
        s->enabled = (int)tm_get_i64(TM_I_STARTUP_ROW, a, 0);
        uint32_t bi = (uint32_t)clamp_i((int)s->orig_idx, 0, 100000);
        get_str_san(TM_S_STARTUP_ROW, a, 0, s->name, sizeof(s->name));
        get_str_san(TM_S_STARTUP_ROW, a, 1, s->publisher, sizeof(s->publisher));
        get_str_san(TM_S_STARTUP_ROW, a, 2, s->status, sizeof(s->status));
        get_str_san(TM_S_STARTUP_ROW, a, 3, s->impact, sizeof(s->impact));
        get_str_san(TM_S_STARTUP_ROW, a, 4, s->type, sizeof(s->type));
        get_str_san(TM_S_STARTUP_ROW, a, 5, s->cmdline, sizeof(s->cmdline));
        bool enabled = false;
        uint32_t source = 0;
        wchar_t w_name[256], w_path[512], w_cmd[1024];
        w_name[0] = w_path[0] = w_cmd[0] = 0;
        if (tm_sys_get_startup_entry(bi, &enabled, &source, w_name, 256, w_path, 512, w_cmd, 1024)) {
            s->source = (int)source;
            wstr_to_utf8_san(w_name, s->reg_name, sizeof(s->reg_name));
            wstr_to_utf8_san(w_path, s->reg_path, sizeof(s->reg_path));
        }
    }
}

static void capture_users(void) {
    tm_set_opt(TM_OPT_ACTIVE_TAB, 4);
    Sleep(160);
    g_counts.users = (long long)tm_get_i64(TM_I_USER_ROW_COUNT, 0, 0);
    int n = clamp_i((int)g_counts.users, 0, MAX_USER_CAP);
    g_user_n = n;
    for (int i = 0; i < n; i++) {
        UserOut *u = &g_users[i];
        memset(u, 0, sizeof(*u));
        uint32_t a = (uint32_t)i;
        u->kind = (int)tm_get_i64(TM_I_USER_ROW, a, 0);
        u->id = (long long)tm_get_i64(TM_I_USER_ROW, a, 1);
        get_str_san(TM_S_USER_ROW, a, 0, u->name, sizeof(u->name));
        get_str_san(TM_S_USER_ROW, a, 1, u->status, sizeof(u->status));
        get_str_san(TM_S_USER_ROW, a, 2, u->cpu, sizeof(u->cpu));
        get_str_san(TM_S_USER_ROW, a, 3, u->mem, sizeof(u->mem));
    }
}

static void capture_history(void) {
    // The Blood app defaults App history to Name ascending (col 0); sync that
    // before switching to the tab so the view is built with the same options.
    tm_set_opt(TM_OPT_HIST_SORT_COL, 0);
    tm_set_opt(TM_OPT_HIST_SORT_ASC, 1);
    tm_set_opt(TM_OPT_ACTIVE_TAB, 2);
    Sleep(200);
    g_counts.history = (long long)tm_get_i64(TM_I_HISTORY_COUNT, 0, 0);
    int n = clamp_i((int)g_counts.history, 0, MAX_HIST_CAP);
    g_history_n = n;
    for (int i = 0; i < n; i++) {
        HistOut *h = &g_history[i];
        memset(h, 0, sizeof(*h));
        uint32_t a = (uint32_t)i;
        get_str_san(TM_S_HISTORY_ROW, a, 0, h->name, sizeof(h->name));
        get_str_san(TM_S_HISTORY_ROW, a, 1, h->cpu_time, sizeof(h->cpu_time));
        get_str_san(TM_S_HISTORY_ROW, a, 2, h->net, sizeof(h->net));
        get_str_san(TM_S_HISTORY_ROW, a, 3, h->notifications, sizeof(h->notifications));
    }
}

// ---------------------------------------------------------------------------
// JSON emission
// ---------------------------------------------------------------------------
static void emit_str_kv(const char *indent, const char *key, const char *val, int comma) {
    fputs(indent, stdout);
    json_str(stdout, key);
    fputs(": ", stdout);
    json_str(stdout, val);
    fputs(comma ? ",\n" : "\n", stdout);
}

static void emit_int_kv(const char *indent, const char *key, long long val, int comma) {
    fputs(indent, stdout);
    json_str(stdout, key);
    fprintf(stdout, ": %lld%s\n", val, comma ? "," : "");
}

static void emit_proc_row_json(const ProcRowOut *r, int comma) {
    fputs("    {\"kind\": ", stdout); fprintf(stdout, "%d", r->kind);
    fputs(", \"pid\": ", stdout); fprintf(stdout, "%lld", r->pid);
    fputs(", \"child_count\": ", stdout); fprintf(stdout, "%d", r->child_count);
    fputs(", \"section_id\": ", stdout); fprintf(stdout, "%d", r->section_id);
    fputs(", \"status_flags\": ", stdout); fprintf(stdout, "%d", r->status_flags);
    fputs(", \"name\": ", stdout); json_str(stdout, r->name);
    fputs(", \"exe\": ", stdout); json_str(stdout, r->exe);
    fputs(", \"status\": ", stdout); json_str(stdout, r->status);
    fputs(", \"cpu\": ", stdout); json_str(stdout, r->cpu);
    fputs(", \"mem\": ", stdout); json_str(stdout, r->mem);
    fputs(", \"disk\": ", stdout); json_str(stdout, r->disk);
    fputs(", \"net\": ", stdout); json_str(stdout, r->net);
    fputs(", \"sec_title\": ", stdout); json_str(stdout, r->sec_title);
    fputs(", \"heat_cpu\": ", stdout); fprintf(stdout, "%d", r->heat_cpu);
    fputs(", \"heat_mem\": ", stdout); fprintf(stdout, "%d", r->heat_mem);
    fputs(comma ? "},\n" : "}\n", stdout);
}

static void emit_detail_json(const DetailOut *d, int comma) {
    fputs("    {\"pid\": ", stdout); fprintf(stdout, "%lld", d->pid);
    fputs(", \"name\": ", stdout); json_str(stdout, d->name);
    fputs(", \"status\": ", stdout); json_str(stdout, d->status);
    fputs(", \"user\": ", stdout); json_str(stdout, d->user);
    fputs(", \"cpu\": ", stdout); json_str(stdout, d->cpu);
    fputs(", \"mem\": ", stdout); json_str(stdout, d->mem);
    fputs(", \"arch\": ", stdout); json_str(stdout, d->arch);
    fputs(", \"desc\": ", stdout); json_str(stdout, d->desc);
    fputs(comma ? "},\n" : "}\n", stdout);
}

static void emit_json(void) {
    fputs("{\n", stdout);

    // headers
    fputs("  \"headers\": {\n", stdout);
    emit_str_kv("    ", "cpu", g_headers.cpu, 1);
    emit_str_kv("    ", "mem", g_headers.mem, 1);
    emit_str_kv("    ", "disk", g_headers.disk, 1);
    emit_str_kv("    ", "net", g_headers.net, 1);
    emit_str_kv("    ", "gpu", g_headers.gpu, 1);
    emit_str_kv("    ", "os_ver", g_headers.os_ver, 1);
    emit_str_kv("    ", "bios_time", g_headers.bios_time, 1);
    emit_str_kv("    ", "hist_since", g_headers.hist_since, 1);
    emit_str_kv("    ", "cpu_brand", g_headers.cpu_brand, 1);
    emit_str_kv("    ", "mem_hdr_right", g_headers.mem_hdr_right, 1);
    emit_str_kv("    ", "mem_top_scale", g_headers.mem_top_scale, 0);
    fputs("  },\n", stdout);

    // counts
    fputs("  \"counts\": {\n", stdout);
    emit_int_kv("    ", "proc_rows", g_counts.proc_rows, 1);
    emit_int_kv("    ", "proc_total", g_counts.proc_total, 1);
    emit_int_kv("    ", "apps", g_counts.apps, 1);
    emit_int_kv("    ", "bg", g_counts.bg, 1);
    emit_int_kv("    ", "win", g_counts.win, 1);
    emit_int_kv("    ", "details", g_counts.details, 1);
    emit_int_kv("    ", "services", g_counts.services, 1);
    emit_int_kv("    ", "startup", g_counts.startup, 1);
    emit_int_kv("    ", "users", g_counts.users, 1);
    emit_int_kv("    ", "history", g_counts.history, 1);
    emit_int_kv("    ", "disks", g_counts.disks, 1);
    emit_int_kv("    ", "nets", g_counts.nets, 1);
    emit_int_kv("    ", "gpus", g_counts.gpus, 1);
    emit_int_kv("    ", "cpu_logical", g_counts.cpu_logical, 1);
    emit_int_kv("    ", "cpu_cores", g_counts.cpu_cores, 1);
    emit_int_kv("    ", "cpu_sockets", g_counts.cpu_sockets, 1);
    emit_int_kv("    ", "threads", g_counts.threads, 1);
    emit_int_kv("    ", "handles", g_counts.handles, 0);
    fputs("  },\n", stdout);

    // proc_rows_grouped
    fputs("  \"proc_rows_grouped\": [\n", stdout);
    for (int i = 0; i < g_proc_row_n; i++) emit_proc_row_json(&g_proc_rows[i], i + 1 < g_proc_row_n);
    fputs("  ],\n", stdout);

    // proc_rows_mem_desc
    fputs("  \"proc_rows_mem_desc\": [\n", stdout);
    for (int i = 0; i < g_memdesc_n; i++) {
        fputs("    {\"name\": ", stdout); json_str(stdout, g_memdesc[i].name);
        fputs(", \"pid\": ", stdout); fprintf(stdout, "%lld", g_memdesc[i].pid);
        fputs(", \"mem\": ", stdout); json_str(stdout, g_memdesc[i].mem);
        fputs(", \"cpu\": ", stdout); json_str(stdout, g_memdesc[i].cpu);
        fputs((i + 1 < g_memdesc_n) ? "},\n" : "}\n", stdout);
    }
    fputs("  ],\n", stdout);

    // proc_rows_flat
    fputs("  \"proc_rows_flat\": {\n", stdout);
    emit_int_kv("    ", "count", g_flat_count, 1);
    emit_int_kv("    ", "kind0_count", g_flat_kind0, 1);
    fputs("    \"rows\": [\n", stdout);
    for (int i = 0; i < g_flat_n; i++) {
        fputs("      {\"kind\": ", stdout); fprintf(stdout, "%d", g_flat[i].kind);
        fputs(", \"pid\": ", stdout); fprintf(stdout, "%lld", g_flat[i].pid);
        fputs(", \"name\": ", stdout); json_str(stdout, g_flat[i].name);
        fputs((i + 1 < g_flat_n) ? "},\n" : "}\n", stdout);
    }
    fputs("    ]\n", stdout);
    fputs("  },\n", stdout);

    // perf_cpu
    fputs("  \"perf_cpu\": [\n", stdout);
    for (int i = 0; i < 15; i++) {
        fputs("    ", stdout); json_str(stdout, g_perf_cpu[i]);
        fputs((i + 1 < 15) ? ",\n" : "\n", stdout);
    }
    fputs("  ],\n", stdout);

    // perf_mem
    fputs("  \"perf_mem\": {\n", stdout);
    fputs("    \"vals\": [\n", stdout);
    for (int i = 0; i < 11; i++) {
        fputs("      ", stdout); json_str(stdout, g_perf_mem[i]);
        fputs((i + 1 < 11) ? ",\n" : "\n", stdout);
    }
    fputs("    ],\n", stdout);
    fputs("    \"comp\": [", stdout);
    for (int i = 0; i < 4; i++) { j_num(stdout, (double)g_mem_comp[i]); fputs((i + 1 < 4) ? ", " : "", stdout); }
    fputs("]\n", stdout);
    fputs("  },\n", stdout);

    // perf_disks
    fputs("  \"perf_disks\": [\n", stdout);
    for (int d = 0; d < g_counts.disks; d++) {
        fputs("    [", stdout);
        for (int b = 0; b < 17; b++) { json_str(stdout, g_perf_disk[d][b]); fputs((b + 1 < 17) ? ", " : "", stdout); }
        fputs((d + 1 < g_counts.disks) ? "],\n" : "]\n", stdout);
    }
    fputs("  ],\n", stdout);

    // perf_nets
    fputs("  \"perf_nets\": [\n", stdout);
    for (int n = 0; n < g_counts.nets; n++) {
        fputs("    [", stdout);
        for (int b = 0; b < 17; b++) { json_str(stdout, g_perf_net[n][b]); fputs((b + 1 < 17) ? ", " : "", stdout); }
        fputs((n + 1 < g_counts.nets) ? "],\n" : "]\n", stdout);
    }
    fputs("  ],\n", stdout);

    // perf_gpus
    fputs("  \"perf_gpus\": [\n", stdout);
    for (int g = 0; g < g_counts.gpus; g++) {
        fputs("    [", stdout);
        for (int b = 0; b < 17; b++) { json_str(stdout, g_perf_gpu[g][b]); fputs((b + 1 < 17) ? ", " : "", stdout); }
        fputs((g + 1 < g_counts.gpus) ? "],\n" : "]\n", stdout);
    }
    fputs("  ],\n", stdout);

    // details
    fputs("  \"details\": [\n", stdout);
    for (int i = 0; i < g_detail_n; i++) emit_detail_json(&g_details[i], i + 1 < g_detail_n);
    fputs("  ],\n", stdout);

    // details_full_user
    fputs("  \"details_full_user\": [", stdout);
    for (int i = 0; i < 5; i++) {
        json_str(stdout, g_detail_full_user[i]);
        fputs((i + 1 < 5) ? ", " : "", stdout);
    }
    fputs("],\n", stdout);

    // services
    fputs("  \"services\": [\n", stdout);
    for (int i = 0; i < g_service_n; i++) {
        const SvcOut *s = &g_services[i];
        fputs("    {\"name\": ", stdout); json_str(stdout, s->name);
        fputs(", \"pid\": ", stdout); json_str(stdout, s->pid);
        fputs(", \"status\": ", stdout); json_str(stdout, s->status);
        fputs(", \"group\": ", stdout); json_str(stdout, s->group);
        fputs(", \"desc\": ", stdout); json_str(stdout, s->desc);
        fputs((i + 1 < g_service_n) ? "},\n" : "}\n", stdout);
    }
    fputs("  ],\n", stdout);

    // startup
    fputs("  \"startup\": [\n", stdout);
    for (int i = 0; i < g_startup_n; i++) {
        const StartupOut *s = &g_startup[i];
        fprintf(stdout, "    {\"orig_idx\": %lld", s->orig_idx);
        fputs(", \"name\": ", stdout); json_str(stdout, s->name);
        fputs(", \"publisher\": ", stdout); json_str(stdout, s->publisher);
        fputs(", \"status\": ", stdout); json_str(stdout, s->status);
        fputs(", \"impact\": ", stdout); json_str(stdout, s->impact);
        fprintf(stdout, ", \"enabled\": %d", s->enabled ? 1 : 0);
        fprintf(stdout, ", \"source\": %d", s->source);
        fputs(", \"type\": ", stdout); json_str(stdout, s->type);
        fputs(", \"reg_name\": ", stdout); json_str(stdout, s->reg_name);
        fputs(", \"reg_path\": ", stdout); json_str(stdout, s->reg_path);
        fputs(", \"cmdline\": ", stdout); json_str(stdout, s->cmdline);
        fputs((i + 1 < g_startup_n) ? "},\n" : "}\n", stdout);
    }
    fputs("  ],\n", stdout);

    // users
    fputs("  \"users\": [\n", stdout);
    for (int i = 0; i < g_user_n; i++) {
        const UserOut *u = &g_users[i];
        fprintf(stdout, "    {\"kind\": %d, \"id\": %lld", u->kind, u->id);
        fputs(", \"name\": ", stdout); json_str(stdout, u->name);
        fputs(", \"status\": ", stdout); json_str(stdout, u->status);
        fputs(", \"cpu\": ", stdout); json_str(stdout, u->cpu);
        fputs(", \"mem\": ", stdout); json_str(stdout, u->mem);
        fputs((i + 1 < g_user_n) ? "},\n" : "}\n", stdout);
    }
    fputs("  ],\n", stdout);

    // history
    fputs("  \"history\": [\n", stdout);
    for (int i = 0; i < g_history_n; i++) {
        const HistOut *h = &g_history[i];
        fputs("    {\"name\": ", stdout); json_str(stdout, h->name);
        fputs(", \"cpu_time\": ", stdout); json_str(stdout, h->cpu_time);
        fputs(", \"net\": ", stdout); json_str(stdout, h->net);
        fputs(", \"notifications\": ", stdout); json_str(stdout, h->notifications);
        fputs((i + 1 < g_history_n) ? "},\n" : "}\n", stdout);
    }
    fputs("  ],\n", stdout);

    // search_empty
    fputs("  \"search_empty\": {\n", stdout);
    fputs("    \"query\": \"zzzz_no_such_9999\",\n", stdout);
    emit_int_kv("    ", "proc_rows", g_search_empty_rows, 0);
    fputs("  },\n", stdout);

    // search_pid4
    fputs("  \"search_pid4\": {\n", stdout);
    fputs("    \"query\": \"4\",\n", stdout);
    emit_int_kv("    ", "proc_count", g_search_pid4_proc_count, 1);
    fputs("    \"proc_rows\": [\n", stdout);
    for (int i = 0; i < g_search_pid4_proc_n; i++) {
        const ProcRowOut *r = &g_search_pid4_proc[i];
        fprintf(stdout, "      {\"kind\": %d, \"pid\": %lld, \"name\": ", r->kind, r->pid);
        json_str(stdout, r->name);
        fputs(", \"exe\": ", stdout); json_str(stdout, r->exe);
        fputs(", \"status\": ", stdout); json_str(stdout, r->status);
        fputs(", \"cpu\": ", stdout); json_str(stdout, r->cpu);
        fputs(", \"mem\": ", stdout); json_str(stdout, r->mem);
        fputs(", \"sec_title\": ", stdout); json_str(stdout, r->sec_title);
        fputs((i + 1 < g_search_pid4_proc_n) ? "},\n" : "}\n", stdout);
    }
    fputs("    ],\n", stdout);
    fprintf(stdout, "    \"system_found\": %s,\n", g_search_pid4_proc_system_found ? "true" : "false");
    if (g_search_pid4_proc_system_found) {
        const ProcRowOut *r = &g_search_pid4_proc_system;
        fprintf(stdout, "    \"system_row\": {\"kind\": %d, \"pid\": %lld, \"name\": ", r->kind, r->pid);
        json_str(stdout, r->name);
        fputs(", \"exe\": ", stdout); json_str(stdout, r->exe);
        fputs(", \"cpu\": ", stdout); json_str(stdout, r->cpu);
        fputs(", \"mem\": ", stdout); json_str(stdout, r->mem);
        fputs("},\n", stdout);
    } else {
        fputs("    \"system_row\": null,\n", stdout);
    }
    emit_int_kv("    ", "detail_count", g_search_pid4_detail_count, 1);
    fputs("    \"detail_rows\": [\n", stdout);
    for (int i = 0; i < g_search_pid4_detail_n; i++) {
        const DetailOut *d = &g_search_pid4_detail[i];
        fprintf(stdout, "      {\"pid\": %lld, \"name\": ", d->pid);
        json_str(stdout, d->name);
        fputs(", \"status\": ", stdout); json_str(stdout, d->status);
        fputs(", \"user\": ", stdout); json_str(stdout, d->user);
        fputs(", \"mem\": ", stdout); json_str(stdout, d->mem);
        fputs((i + 1 < g_search_pid4_detail_n) ? "},\n" : "}\n", stdout);
    }
    fputs("    ],\n", stdout);
    fprintf(stdout, "    \"detail_system_found\": %s,\n", g_search_pid4_detail_system_found ? "true" : "false");
    if (g_search_pid4_detail_system_found) {
        const DetailOut *d = &g_search_pid4_detail_system;
        fprintf(stdout, "    \"detail_system_row\": {\"pid\": %lld, \"name\": ", d->pid);
        json_str(stdout, d->name);
        fputs(", \"status\": ", stdout); json_str(stdout, d->status);
        fputs(", \"user\": ", stdout); json_str(stdout, d->user);
        fputs("}\n", stdout);
    } else {
        fputs("    \"detail_system_row\": null\n", stdout);
    }
    fputs("  }\n", stdout);

    fputs("}\n", stdout);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
int main(void) {
    _setmode(_fileno(stdout), _O_BINARY);

    SetEnvironmentVariableW(L"TASKMGR_ALLOW_MULTI", L"1");
    SetEnvironmentVariableW(L"TASKMGR_NO_PERSIST", L"1");
    SetEnvironmentVariableW(L"TASKMGR_KEEP_CONSOLE", L"1");
    SetEnvironmentVariableW(L"TASKMGR_TAB", NULL);
    SetEnvironmentVariableW(L"TASKMGR_SUB", NULL);
    SetEnvironmentVariableW(L"TASKMGR_NAV", NULL);
    SetEnvironmentVariableW(L"TASKMGR_OPAQUE", NULL);
    SetEnvironmentVariableW(L"TASKMGR_POS", NULL);
    SetEnvironmentVariableW(L"TASKMGR_SIZE", NULL);

    uint64_t flags = tm_init(0, 1200, 900);
    if (flags & TM_INIT_ALREADY_RUNNING) {
        fprintf(stderr, "tm_dump: tm_init returned TM_INIT_ALREADY_RUNNING\n");
        return 2;
    }

    // Warm up across all tabs (0..6) so every lazy table populates:
    // metadata/PDH/SMBIOS/NVML on the sampler thread, history/startup/users/
    // details/services on their tabs. Total wait ~1.5 s when tables are fast.
    Sleep(200);
    tm_set_opt(TM_OPT_ACTIVE_TAB, 1); Sleep(300);                                     // Performance (PDH/NVML/GPU)
    tm_set_opt(TM_OPT_ACTIVE_TAB, 2); wait_count(TM_I_HISTORY_COUNT, 1, 500); Sleep(80);   // App history
    tm_set_opt(TM_OPT_ACTIVE_TAB, 3); wait_count(TM_I_STARTUP_COUNT, 1, 800); Sleep(60);   // Startup apps
    tm_set_opt(TM_OPT_ACTIVE_TAB, 4); wait_count(TM_I_USER_ROW_COUNT, 1, 800); Sleep(60);  // Users
    tm_set_opt(TM_OPT_ACTIVE_TAB, 5); wait_count(TM_I_DETAIL_COUNT, 1, 500); Sleep(60);    // Details
    tm_set_opt(TM_OPT_ACTIVE_TAB, 6); wait_count(TM_I_SERVICE_COUNT, 1, 2000); Sleep(60);  // Services
    Sleep(150);

    // 1) Performance + headers (tab 1 keeps PDH/GPU sampling live).
    tm_set_opt(TM_OPT_ACTIVE_TAB, 1);
    Sleep(300);
    capture_headers();
    capture_perf();

    // 2) Processes: grouped default view, Memory-desc proof, flat proof.
    tm_set_opt(TM_OPT_ACTIVE_TAB, 0);
    Sleep(180);
    capture_procs_grouped();
    capture_procs_mem_desc();
    capture_procs_flat();

    // 3) Search behavior (and Details view for PID 4 search).
    capture_search();

    // 4) Details (active tab is 5, search cleared).
    capture_details();

    // 5) Services, Startup apps, Users, App history.
    capture_services();
    capture_startup();
    capture_users();
    capture_history();

    tm_shutdown();

    emit_json();
    fflush(stdout);
    return 0;
}
