// tests/c_fuzz.c — standalone multi-threaded hostile C23 fuzz/stress harness for
// the Blood Task Manager C ABI (apps/taskmgr/c/tm_*.c).
//
// Links against tm_sys.c, tm_meta.c, tm_actions.c and tm_win.c with ZERO GUI
// windows: it provides the two pkg/ui stubs (ui_win_hwnd_for_host /
// ui_win_post_wake) and calls tm_init(0, 1200, 900) with
// TASKMGR_ALLOW_MULTI=1 / TASKMGR_KEEP_CONSOLE=1 so no mutex, tray or window is
// created.
//
// Build (clang-cl from Visual Studio Build Tools, C23):
//   call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
//   set PATH=C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\Llvm\bin;%PATH%
//   clang-cl /nologo --target=x86_64-pc-windows-msvc /clang:-std=c23 /O2 /W3 tests\c_fuzz.c ^
//       apps\taskmgr\c\tm_sys.c apps\taskmgr\c\tm_meta.c ^
//       apps\taskmgr\c\tm_actions.c apps\taskmgr\c\tm_win.c /Fe:tests\c_fuzz.exe ^
//       advapi32.lib user32.lib gdi32.lib shell32.lib shlwapi.lib ole32.lib ^
//       oleaut32.lib comctl32.lib comdlg32.lib dwmapi.lib wtsapi32.lib ^
//       version.lib pdh.lib powrprof.lib dxgi.lib ws2_32.lib iphlpapi.lib ^
//       wlanapi.lib ntdll.lib
//
// Usage:
//   c_fuzz.exe [-iters N] [-seconds S] [-threads N] [-seed N]
// Defaults: -iters 20000 (total across 4 threads), -threads 4, deterministic
// seed 0xC0FFEE123456789. Example: c_fuzz.exe -seconds 5 -threads 4.
// -seconds S runs a wall-clock stress pass (stop at S seconds, or earlier if
// -iters was also given and reached).
//
// Safety: it NEVER passes a real user PID to destructive actions. The only PIDs
// it can hand to TM_ACT_END_TASK / TM_ACT_END_TREE / TM_ACT_WAIT_CHAIN are
// 0, 4 and 999999.
//
// Expected result: on a correct tree this prints PASS and exits 0. On the
// current tree (in-place rebuild_view on the live snapshot raced against the
// lock-free getters in tm_sys.c — see DROPIN_GAPS.md P0-1) multi-threaded runs
// FAIL within milliseconds with a torn-row diagnostic, while -threads 1 passes.
// The harness checks UTF-8 (RFC 3629, no surrogates/overlongs/embedded NUL),
// finite floats, MEM_COMP sum in [0.95,1.05], per-row kind/icon/heat invariants
// (section header rows kind=0 have icon_slot=0; rows kind=1/2 have icon_slot
// in 1..TM_ICON_SLOTS-1), CPU "0%" formatting, and status vocabulary.

#define _CRT_SECURE_NO_WARNINGS
#include <windows.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include <math.h>

#include "../apps/taskmgr/c/tm_abi.h"

// ---------------------------------------------------------------------------
// pkg/ui stubs (see tm_internal.h) — required to link tm_win.c / tm_sys.c with
// no UI host and no GUI window.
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
// Harness state
// ---------------------------------------------------------------------------
typedef struct {
    uint64_t iters;
    uint64_t checks;
    uint64_t i64_calls;
    uint64_t f64_calls;
    uint64_t f32_calls;
    uint64_t str_calls;
    uint64_t icon_calls;
    uint64_t actions;
} Stats;

typedef struct {
    uint64_t s;
} Rng;

static uint64_t rng_u64(Rng *r) {
    uint64_t x = r->s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    r->s = x;
    return x * 2685821657736338717ULL;
}

static uint32_t rng_mod(Rng *r, uint32_t n) {
    return n ? (uint32_t)(rng_u64(r) % (uint64_t)n) : 0u;
}

static CRITICAL_SECTION g_log;
static volatile LONG g_fail_count = 0;
static volatile LONG g_stop = 0;

static bool g_time_mode = false;
static LARGE_INTEGER g_deadline;
static double g_qpc_freq = 1.0;
static double g_seconds = 0.0;

static bool fail_msg(int tid, uint64_t iter, const char *fmt, ...) {
    EnterCriticalSection(&g_log);
    LONG idx = InterlockedIncrement(&g_fail_count);
    if (idx <= 25) {
        fprintf(stderr, "FAIL [tid=%d iter=%llu]: ", tid, (unsigned long long)iter);
        va_list ap;
        va_start(ap, fmt);
        vfprintf(stderr, fmt, ap);
        va_end(ap);
        fputc('\n', stderr);
        fflush(stderr);
    }
    InterlockedExchange(&g_stop, 1);
    LeaveCriticalSection(&g_log);
    return false;
}

static bool expired(void) {
    if (!g_time_mode) return false;
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    return now.QuadPart >= g_deadline.QuadPart;
}

static bool stop_requested(void) {
    return InterlockedCompareExchange(&g_stop, 0, 0) != 0;
}

// ---------------------------------------------------------------------------
// Strict UTF-8 validation (RFC 3629: no overlongs, no surrogates, <= U+10FFFF)
// ---------------------------------------------------------------------------
static bool utf8_valid(const uint8_t *s, uint64_t n) {
    uint64_t i = 0;
    while (i < n) {
        uint8_t c = s[i];
        if (c < 0x80u) { i++; continue; }
        if (c >= 0xC2u && c <= 0xDFu) {
            if (i + 1 >= n) return false;
            if ((s[i + 1] & 0xC0u) != 0x80u) return false;
            i += 2; continue;
        }
        if (c == 0xE0u) {
            if (i + 2 >= n) return false;
            if (s[i + 1] < 0xA0u || s[i + 1] > 0xBFu) return false;
            if ((s[i + 2] & 0xC0u) != 0x80u) return false;
            i += 3; continue;
        }
        if ((c >= 0xE1u && c <= 0xECu) || c == 0xEEu || c == 0xEFu) {
            if (i + 2 >= n) return false;
            if ((s[i + 1] & 0xC0u) != 0x80u || (s[i + 2] & 0xC0u) != 0x80u) return false;
            i += 3; continue;
        }
        if (c == 0xEDu) { // reject UTF-16 surrogates U+D800..U+DFFF
            if (i + 2 >= n) return false;
            if (s[i + 1] < 0x80u || s[i + 1] > 0x9Fu) return false;
            if ((s[i + 2] & 0xC0u) != 0x80u) return false;
            i += 3; continue;
        }
        if (c == 0xF0u) {
            if (i + 3 >= n) return false;
            if (s[i + 1] < 0x90u || s[i + 1] > 0xBFu) return false;
            if ((s[i + 2] & 0xC0u) != 0x80u || (s[i + 3] & 0xC0u) != 0x80u) return false;
            i += 4; continue;
        }
        if (c >= 0xF1u && c <= 0xF3u) {
            if (i + 3 >= n) return false;
            if ((s[i + 1] & 0xC0u) != 0x80u || (s[i + 2] & 0xC0u) != 0x80u || (s[i + 3] & 0xC0u) != 0x80u) return false;
            i += 4; continue;
        }
        if (c == 0xF4u) {
            if (i + 3 >= n) return false;
            if (s[i + 1] < 0x80u || s[i + 1] > 0x8Fu) return false;
            if ((s[i + 2] & 0xC0u) != 0x80u || (s[i + 3] & 0xC0u) != 0x80u) return false;
            i += 4; continue;
        }
        return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Buffers with guard bytes
// ---------------------------------------------------------------------------
#define STR_MAX 4096u
#define ICON_BYTES_EXPECTED 2304u

typedef struct {
    uint8_t pre[16];
    uint8_t data[STR_MAX];
    uint8_t post[16];
} StrBuf;

typedef struct {
    uint8_t pre[16];
    uint8_t data[ICON_BYTES_EXPECTED];
    uint8_t post[16];
} IconBuf;

typedef struct {
    float pre[8];
    float data[128];
    float post[8];
} F32Buf;

static bool guards_ok(const uint8_t *pre, const uint8_t *post) {
    for (int i = 0; i < 16; i++) {
        if (pre[i] != 0xA5u || post[i] != 0xA5u) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Low-level counted getters
// ---------------------------------------------------------------------------
static int64_t gi(Stats *st, uint32_t cat, uint32_t a, uint32_t b) {
    st->i64_calls++;
    return tm_get_i64(cat, a, b);
}

static double gf64(Stats *st, uint32_t cat, uint32_t a, uint32_t b) {
    st->f64_calls++;
    return tm_get_f64(cat, a, b);
}

static uint64_t gf32(Stats *st, uint32_t cat, uint32_t a, uint32_t b, float *out, uint64_t cap) {
    st->f32_calls++;
    return tm_get_f32s(cat, a, b, out, cap);
}

static uint64_t gstr(Stats *st, uint32_t cat, uint32_t a, uint32_t b, uint8_t *out, uint64_t cap) {
    st->str_calls++;
    return tm_get_str(cat, a, b, out, cap);
}

static uint64_t gicon(Stats *st, uint32_t slot, uint8_t *out, uint64_t cap) {
    st->icon_calls++;
    return tm_get_icon(slot, out, cap);
}

static int64_t gact(Stats *st, uint32_t act, uint64_t a, uint64_t b, const uint8_t *text, uint64_t len) {
    st->actions++;
    return tm_action(act, a, b, text, len);
}

// ---------------------------------------------------------------------------
// String semantics
// ---------------------------------------------------------------------------
static bool ascii_ieq_n(const char *a, const uint8_t *s, uint64_t n) {
    size_t al = strlen(a);
    if ((uint64_t)al != n) return false;
    for (size_t i = 0; i < al; i++) {
        unsigned char x = (unsigned char)a[i];
        unsigned char y = s[i];
        if (x >= 'A' && x <= 'Z') x = (unsigned char)(x + 32);
        if (y >= 'A' && y <= 'Z') y = (unsigned char)(y + 32);
        if (x != y) return false;
    }
    return true;
}

static bool contains_ci(const uint8_t *s, uint64_t n, const char *needle) {
    size_t nl = strlen(needle);
    if (nl == 0 || n < nl) return false;
    for (uint64_t i = 0; i + nl <= n; i++) {
        size_t k = 0;
        while (k < nl) {
            unsigned char x = s[i + k];
            unsigned char y = (unsigned char)needle[k];
            if (x >= 'A' && x <= 'Z') x = (unsigned char)(x + 32);
            if (y >= 'A' && y <= 'Z') y = (unsigned char)(y + 32);
            if (x != y) break;
            k++;
        }
        if (k == nl) return true;
    }
    return false;
}

static bool valid_cpu_str(int tid, uint64_t iter, uint32_t row, const uint8_t *s, uint64_t n) {
    char tmp[48];
    if (n == 0 || n >= sizeof(tmp)) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) CPU string length %llu invalid", row, (unsigned long long)n);
    }
    memcpy(tmp, s, (size_t)n);
    tmp[n] = 0;
    if (strcmp(tmp, "0.0%") == 0 || strcmp(tmp, "-0.0%") == 0) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) CPU zero formatted as \"%s\" (must be \"0%%\")", row, tmp);
    }
    if (tmp[0] == '-' || tmp[0] == '+' || tmp[0] == ' ') {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) CPU string has sign/space \"%s\"", row, tmp);
    }
    if (tmp[n - 1] != '%') {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) CPU string missing %%: \"%s\"", row, tmp);
    }
    char *end = NULL;
    double v = strtod(tmp, &end);
    if (end != tmp + (n - 1) || !isfinite(v) || v < 0.0 || v > 100.0) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) CPU string malformed: \"%s\"", row, tmp);
    }
    if (v == 0.0 && strcmp(tmp, "0%") != 0) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) zero CPU is \"%s\", expected \"0%%\"", row, tmp);
    }
    return true;
}

static bool check_status_bytes(int tid, uint64_t iter, uint32_t row, const uint8_t *s, uint64_t n) {
    if (n == 0) return true;
    if (ascii_ieq_n("Suspended", s, n) || ascii_ieq_n("Efficiency mode", s, n) ||
        ascii_ieq_n("Not responding", s, n)) {
        return true;
    }
    if (ascii_ieq_n("Running", s, n)) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=1) Status is \"Running\" (must be empty/Suspended/Efficiency mode/Not responding)", row);
    }
    char tmp[64];
    uint64_t c = n < sizeof(tmp) - 1 ? n : sizeof(tmp) - 1;
    memcpy(tmp, s, (size_t)c);
    tmp[c] = 0;
    return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=1) Status has unexpected value \"%s\" (len=%llu)", row, tmp, (unsigned long long)n);
}

static bool valid_metric_str(int tid, uint64_t iter, uint32_t cat, uint32_t a, uint32_t b, const uint8_t *s, uint64_t n) {
    char tmp[96];
    if (n == 0 || n >= sizeof(tmp)) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=%u) metric string length %llu invalid", a, b, (unsigned long long)n);
    }
    memcpy(tmp, s, (size_t)n);
    tmp[n] = 0;
    if (!(tmp[0] >= '0' && tmp[0] <= '9')) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=%u) metric string bad start: \"%s\"", a, b, tmp);
    }
    if (contains_ci(s, n, "nan") || contains_ci(s, n, "inf") || strchr(tmp, '-') != NULL) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=%u) metric string non-finite/negative: \"%s\"", a, b, tmp);
    }
    if (tmp[n - 1] == '%') {
        char *end = NULL;
        double v = strtod(tmp, &end);
        if (end != tmp + (n - 1) || !isfinite(v) || v < 0.0 || v > 100.0) {
            return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=%u) percent metric malformed: \"%s\"", a, b, tmp);
        }
        if (strcmp(tmp, "0.0%") == 0) {
            return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=%u) percent metric \"0.0%%\"", a, b);
        }
    }
    (void)cat;
    return true;
}

static bool valid_header_pct(int tid, uint64_t iter, uint32_t cat, const uint8_t *s, uint64_t n) {
    if (n == 0 || n > 5 || s[n - 1] != '%') {
        return fail_msg(tid, iter, "TM_S_* header cat=%u malformed percent string", cat);
    }
    uint64_t v = 0;
    for (uint64_t i = 0; i + 1 < n; i++) {
        if (s[i] < '0' || s[i] > '9') {
            return fail_msg(tid, iter, "TM_S_* header cat=%u malformed percent string", cat);
        }
        v = v * 10u + (uint64_t)(s[i] - '0');
    }
    if (v > 100) {
        return fail_msg(tid, iter, "TM_S_* header cat=%u percent %llu > 100", cat, (unsigned long long)v);
    }
    return true;
}

static bool str_semantics(int tid, uint64_t iter, uint32_t cat, uint32_t a, uint32_t b, const uint8_t *s, uint64_t n) {
    if (n == 0) return true;
    if (cat == TM_S_PROC_ROW) {
        if (b == 1) return check_status_bytes(tid, iter, a, s, n);
        if (b == 2) return valid_cpu_str(tid, iter, a, s, n);
        if (b >= 3 && b <= 6) return valid_metric_str(tid, iter, cat, a, b, s, n);
    } else if (cat >= TM_S_HDR_CPU && cat <= TM_S_HDR_GPU) {
        return valid_header_pct(tid, iter, cat, s, n);
    }
    return true;
}

// ---------------------------------------------------------------------------
// tm_get_str checks: full buffer + guard, UTF-8, no embedded NUL, small caps
// ---------------------------------------------------------------------------
static bool str_read_cap(int tid, uint64_t iter, Stats *st, uint32_t cat, uint32_t a, uint32_t b,
                         StrBuf *sb, uint64_t cap, uint64_t *out_n) {
    memset(sb, 0xA5, sizeof(*sb));
    uint64_t n = gstr(st, cat, a, b, sb->data, cap);
    *out_n = 0;
    if (n > cap) {
        return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) returned %llu > cap",
                        cat, a, b, (unsigned long long)cap, (unsigned long long)n);
    }
    if (!guards_ok(sb->pre, sb->post)) {
        return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) overwrote guard bytes (buffer overflow)",
                        cat, a, b, (unsigned long long)cap);
    }
    uint64_t end = cap + 32u;
    if (end > STR_MAX) end = STR_MAX;
    for (uint64_t i = cap; i < end; i++) {
        if (sb->data[i] != 0xA5u) {
            return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) wrote past cap at offset %llu",
                            cat, a, b, (unsigned long long)cap, (unsigned long long)i);
        }
    }
    if (n > 0) {
        if (memchr(sb->data, 0, (size_t)n) != NULL) {
            return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) returned embedded NUL in %llu bytes",
                            cat, a, b, (unsigned long long)cap, (unsigned long long)n);
        }
        if (!utf8_valid(sb->data, n)) {
            return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) returned invalid/truncated UTF-8 (%llu bytes, last byte 0x%02X)",
                            cat, a, b, (unsigned long long)cap, (unsigned long long)n, (unsigned)(sb->data[n - 1]));
        }
    }
    *out_n = n;
    return true;
}

static bool str_read_full(int tid, uint64_t iter, Stats *st, uint32_t cat, uint32_t a, uint32_t b,
                          StrBuf *sb, uint64_t *out_n, Rng *rng) {
    if (!str_read_cap(tid, iter, st, cat, a, b, sb, STR_MAX, out_n)) return false;
    st->checks++;
    if (!str_semantics(tid, iter, cat, a, b, sb->data, *out_n)) return false;
    if (rng && (rng_u64(rng) & 7u) == 0u) {
        static const uint64_t caps[] = {0u, 1u, 2u, 3u, 5u, 7u, 8u, 15u, 16u, 31u, 32u, 63u, 64u, 127u, 128u, 255u, 256u, 512u};
        uint64_t cap = caps[rng_mod(rng, (uint32_t)(sizeof(caps) / sizeof(caps[0])))];
        StrBuf sb2;
        uint64_t n2 = 0;
        if (!str_read_cap(tid, iter, st, cat, a, b, &sb2, cap, &n2)) return false;
        st->checks++;
        // Live data can change between the two reads (sliding row / new sample),
        // so only per-call contracts are checked here: length, guards, valid UTF-8,
        // no embedded NUL, and cell semantics.
        if (n2 > 0) {
            if (memchr(sb2.data, 0, (size_t)n2) != NULL) {
                return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) small-cap embedded NUL",
                                cat, a, b, (unsigned long long)cap);
            }
            if (!utf8_valid(sb2.data, n2)) {
                return fail_msg(tid, iter, "tm_get_str(cat=%u,a=%u,b=%u,cap=%llu) truncated string is invalid UTF-8 (%llu bytes, last byte 0x%02X)",
                                cat, a, b, (unsigned long long)cap, (unsigned long long)n2, (unsigned)(sb2.data[n2 - 1]));
            }
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// tm_get_f64 checks
// ---------------------------------------------------------------------------
static bool check_f64_call(int tid, uint64_t iter, Stats *st, uint32_t cat, uint32_t a, uint32_t b) {
    double v = gf64(st, cat, a, b);
    st->checks++;
    if (!isfinite(v) || isnan(v)) {
        return fail_msg(tid, iter, "tm_get_f64(cat=%u,a=%u,b=%u) returned non-finite %g", cat, a, b, v);
    }
    bool pct = (cat == TM_F_CPU_TOTAL || cat == TM_F_CPU_KERNEL || cat == TM_F_MEM_PCT ||
                cat == TM_F_DISK_TOTAL_PCT || cat == TM_F_DISK_PCT || cat == TM_F_NET_TOTAL_PCT ||
                cat == TM_F_GPU_TOTAL_PCT || cat == TM_F_GPU_PCT);
    if (pct && (v < -1e-6 || v > 100.000001)) {
        return fail_msg(tid, iter, "tm_get_f64(cat=%u,a=%u,b=%u) = %.6f outside [0,100]", cat, a, b, v);
    }
    if (cat == TM_F_DPI_SCALE) {
        if (v < 0.25 || v > 16.0) {
            return fail_msg(tid, iter, "tm_get_f64(TM_F_DPI_SCALE) = %.6f out of range", v);
        }
    } else if (v < -1e-9) {
        return fail_msg(tid, iter, "tm_get_f64(cat=%u,a=%u,b=%u) = %.6f is negative", cat, a, b, v);
    }
    return true;
}

static bool sweep_f64(int tid, uint64_t iter, Stats *st, Rng *rng) {
    static const uint32_t cats[] = {
        TM_F_CPU_TOTAL, TM_F_CPU_KERNEL, TM_F_CPU_GHZ, TM_F_CPU_BASE_GHZ,
        TM_F_MEM_PCT, TM_F_MEM_USED_GB, TM_F_MEM_TOTAL_GB, TM_F_MEM_AVAIL_GB,
        TM_F_DISK_TOTAL_PCT, TM_F_DISK_PCT, TM_F_DISK_READ_MBPS, TM_F_DISK_WRITE_MBPS,
        TM_F_DISK_RESP_MS, TM_F_DISK_XFER_SCALE,
        TM_F_NET_TOTAL_PCT, TM_F_NET_SEND_KBPS, TM_F_NET_RECV_KBPS, TM_F_NET_SCALE_KBPS,
        TM_F_GPU_TOTAL_PCT, TM_F_GPU_PCT, TM_F_GPU_DED_USED_GB, TM_F_GPU_DED_TOT_GB,
        TM_F_GPU_SHR_USED_GB, TM_F_GPU_SHR_TOT_GB, TM_F_DPI_SCALE, TM_F_UPTIME_SEC
    };
    static const uint32_t bad_cats[] = {0u, 5u, 9u, 14u, 19u, 26u, 29u, 34u, 39u, 46u, 49u, 52u, 100u, 999u, 999999u, 0xFFFFFFFEu, 0xFFFFFFFFu};
    static const uint32_t args[] = {0u, 1u, 2u, 3u, 4u, 7u, 8u, 15u, 16u, 999999u, 0xFFFFFFFEu, 0xFFFFFFFFu};

    uint32_t n = (uint32_t)(sizeof(cats) / sizeof(cats[0]));
    for (uint32_t k = 0; k < 4u; k++) {
        uint32_t cat = cats[rng_mod(rng, n)];
        uint32_t a = args[rng_mod(rng, (uint32_t)(sizeof(args) / sizeof(args[0])))];
        uint32_t b = args[rng_mod(rng, (uint32_t)(sizeof(args) / sizeof(args[0])))];
        if (!check_f64_call(tid, iter, st, cat, a, b)) return false;
    }
    uint32_t bad = bad_cats[rng_mod(rng, (uint32_t)(sizeof(bad_cats) / sizeof(bad_cats[0])))];
    uint32_t a = args[rng_mod(rng, (uint32_t)(sizeof(args) / sizeof(args[0])))];
    if (!check_f64_call(tid, iter, st, bad, a, a ^ 0xFFFFFFFFu)) return false;
    return true;
}

// ---------------------------------------------------------------------------
// tm_get_f32s checks
// ---------------------------------------------------------------------------
static bool check_f32_call(int tid, uint64_t iter, Stats *st, uint32_t cat, uint32_t a, uint32_t b,
                           F32Buf *fb, uint64_t cap) {
    for (int i = 0; i < 8; i++) { fb->pre[i] = 12345.5f; fb->post[i] = 54321.5f; }
    for (int i = 0; i < 128; i++) fb->data[i] = 67890.5f;
    uint64_t cnt = gf32(st, cat, a, b, fb->data, cap);
    st->checks++;
    if (cnt > cap) {
        return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u,cap=%llu) returned count %llu > cap",
                        cat, a, b, (unsigned long long)cap, (unsigned long long)cnt);
    }
    if (cnt > 128u) {
        return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u,cap=%llu) returned count %llu > backing buffer 128",
                        cat, a, b, (unsigned long long)cap, (unsigned long long)cnt);
    }
    for (int i = 0; i < 8; i++) {
        if (fb->pre[i] != 12345.5f || fb->post[i] != 54321.5f) {
            return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u,cap=%llu) overwrote guard floats (buffer overflow)",
                            cat, a, b, (unsigned long long)cap);
        }
    }
    for (uint64_t i = cnt; i < 128u; i++) {
        if (fb->data[i] != 67890.5f) {
            return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u,cap=%llu) wrote past returned count at index %llu",
                            cat, a, b, (unsigned long long)cap, (unsigned long long)i);
        }
    }
    if (cat == TM_H_MEM_COMP) {
        if (cnt > 4u) {
            return fail_msg(tid, iter, "tm_get_f32s(TM_H_MEM_COMP) returned %llu > 4 floats", (unsigned long long)cnt);
        }
        double sum = 0.0;
        for (uint64_t i = 0; i < cnt; i++) {
            double v = (double)fb->data[i];
            if (!isfinite(v) || v < 0.0 || v > 1.0) {
                return fail_msg(tid, iter, "tm_get_f32s(TM_H_MEM_COMP) float[%llu] = %g outside [0,1]", (unsigned long long)i, v);
            }
            sum += v;
        }
        if (cnt == 4u) {
            if (sum < 0.95 || sum > 1.05) {
                return fail_msg(tid, iter, "tm_get_f32s(TM_H_MEM_COMP) 4 fractions sum to %.6f (expected 0.95..1.05)", sum);
            }
        }
        return true;
    }
    if (cnt > 60u) {
        return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u) returned %llu > 60 floats",
                        cat, a, b, (unsigned long long)cnt);
    }
    for (uint64_t i = 0; i < cnt; i++) {
        double v = (double)fb->data[i];
        if (!isfinite(v) || isnan(v)) {
            return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u) float[%llu] = %g is NaN/Inf",
                            cat, a, b, (unsigned long long)i, v);
        }
        if (v < -0.01 || v > 100.01) {
            return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u) float[%llu] = %g outside [0,100]",
                            cat, a, b, (unsigned long long)i, v);
        }
    }
    return true;
}

static bool probe_f32_valid(int tid, uint64_t iter, Stats *st, uint32_t cat, uint32_t a, uint32_t b, Rng *rng) {
    F32Buf fb;
    uint64_t cap = (cat == TM_H_MEM_COMP) ? 4u : 60u;
    if (!check_f32_call(tid, iter, st, cat, a, b, &fb, cap)) return false;
    if (cat == TM_H_MEM_COMP) {
        // also check with lpcap=8 and full 12? (cap beyond 4 must clamp)
        F32Buf fb2;
        if (!check_f32_call(tid, iter, st, cat, a, b, &fb2, 8u)) return false;
    }
    uint64_t r = rng_u64(rng);
    if ((r & 7u) == 0u) {
        uint64_t cnt0 = gf32(st, cat, a, b, NULL, 60u);
        if (cnt0 != 0) {
            return fail_msg(tid, iter, "tm_get_f32s(cat=%u,a=%u,b=%u,out=NULL,cap=60) returned %llu, expected 0",
                            cat, a, b, (unsigned long long)cnt0);
        }
    }
    if ((r & 3u) == 0u) {
        static const uint64_t caps[] = {0u, 1u, 3u, 4u, 59u, 60u, 61u, 1000u, 0xFFFFFFFFFFFFFFFFULL};
        uint64_t c2 = caps[rng_mod(rng, (uint32_t)(sizeof(caps) / sizeof(caps[0])))];
        F32Buf fb3;
        if (!check_f32_call(tid, iter, st, cat, a, b, &fb3, c2)) return false;
    }
    return true;
}

static bool sweep_f32(int tid, uint64_t iter, Stats *st, Rng *rng) {
    int64_t disks = gi(st, TM_I_DISK_COUNT, 0, 0);
    int64_t nets = gi(st, TM_I_NET_COUNT, 0, 0);
    int64_t gpus = gi(st, TM_I_GPU_COUNT, 0, 0);
    int64_t cores = gi(st, TM_I_CPU_LOGICAL_COUNT, 0, 0);
    uint32_t dn = (disks > 0 && disks <= (int64_t)TM_MAX_DISKS) ? (uint32_t)disks : 1u;
    uint32_t nn = (nets > 0 && nets <= (int64_t)TM_MAX_NETS) ? (uint32_t)nets : 1u;
    uint32_t gn = (gpus > 0 && gpus <= (int64_t)TM_MAX_GPUS) ? (uint32_t)gpus : 1u;
    uint32_t cn = (cores > 0 && cores <= (int64_t)TM_MAX_CORES) ? (uint32_t)cores : 1u;
    static const uint32_t oob[] = {999999u, 0xFFFFFFFEu, 0xFFFFFFFFu};

    // MEM_COMP always: full 4-float sum + OOB
    if (!probe_f32_valid(tid, iter, st, TM_H_MEM_COMP, oob[rng_mod(rng, 3)], oob[rng_mod(rng, 3)], rng)) return false;
    // Plain hists
    if (!probe_f32_valid(tid, iter, st, TM_H_CPU_TOTAL, oob[rng_mod(rng, 3)], oob[rng_mod(rng, 3)], rng)) return false;
    if (!probe_f32_valid(tid, iter, st, TM_H_CPU_KERNEL, 0u, oob[rng_mod(rng, 3)], rng)) return false;
    if (!probe_f32_valid(tid, iter, st, TM_H_MEM, 0u, 0u, rng)) return false;
    // CPU core: valid, edge, OOB
    {
        static const uint32_t extra[] = {TM_MAX_CORES, TM_MAX_CORES + 1u};
        uint32_t a;
        switch (rng_mod(rng, 5)) {
            case 0: a = rng_mod(rng, cn); break;
            case 1: a = (uint32_t)cores; break;
            case 2: a = extra[rng_mod(rng, 2)]; break;
            case 3: a = 127u; break;
            default: a = oob[rng_mod(rng, 3)]; break;
        }
        if (!probe_f32_valid(tid, iter, st, TM_H_CPU_CORE, a, rng_mod(rng, 3), rng)) return false;
    }
    // Disks
    {
        uint32_t a;
        switch (rng_mod(rng, 4)) {
            case 0: a = rng_mod(rng, dn); break;
            case 1: a = dn; break;
            case 2: a = TM_MAX_DISKS + rng_mod(rng, 2); break;
            default: a = oob[rng_mod(rng, 3)]; break;
        }
        uint32_t cat = TM_H_DISK_ACTIVE + rng_mod(rng, 3);
        if (!probe_f32_valid(tid, iter, st, cat, a, 0u, rng)) return false;
    }
    // Nets
    {
        uint32_t a;
        switch (rng_mod(rng, 4)) {
            case 0: a = rng_mod(rng, nn); break;
            case 1: a = nn; break;
            case 2: a = TM_MAX_NETS + rng_mod(rng, 2); break;
            default: a = oob[rng_mod(rng, 3)]; break;
        }
        uint32_t cat = (rng_u64(rng) & 1u) ? TM_H_NET_RECV : TM_H_NET_SEND;
        if (!probe_f32_valid(tid, iter, st, cat, a, 0u, rng)) return false;
    }
    // GPUs
    {
        uint32_t a;
        switch (rng_mod(rng, 4)) {
            case 0: a = rng_mod(rng, gn); break;
            case 1: a = gn; break;
            case 2: a = TM_MAX_GPUS + rng_mod(rng, 2); break;
            default: a = oob[rng_mod(rng, 3)]; break;
        }
        static const uint32_t gcats[] = {TM_H_GPU_UTIL, TM_H_GPU_ENG, TM_H_GPU_DED, TM_H_GPU_SHR};
        uint32_t cat = gcats[rng_mod(rng, 4)];
        uint32_t b = (cat == TM_H_GPU_ENG) ? (uint32_t)(rng_u64(rng) % 6u) : oob[rng_mod(rng, 3)];
        if (!probe_f32_valid(tid, iter, st, cat, a, b, rng)) return false;
    }
    // Invalid cats and boundary engine indices
    {
        static const uint32_t badcats[] = {0u, 15u, 16u, 17u, 99u, 999u, 999999u, 0xFFFFFFFEu, 0xFFFFFFFFu};
        uint32_t cat = badcats[rng_mod(rng, (uint32_t)(sizeof(badcats) / sizeof(badcats[0])))];
        if (!probe_f32_valid(tid, iter, st, cat, oob[rng_mod(rng, 3)], oob[rng_mod(rng, 3)], rng)) return false;
    }
    // GPU engine b=0..3 valid, b=4 OOB
    if (!probe_f32_valid(tid, iter, st, TM_H_GPU_ENG, 0u, rng_mod(rng, 5), rng)) return false;
    return true;
}

// ---------------------------------------------------------------------------
// tm_get_icon checks
// ---------------------------------------------------------------------------
static bool probe_icons(int tid, uint64_t iter, Stats *st, Rng *rng) {
    static const uint32_t slots[] = {0u, 1u, 2u, 3u, 4u, 7u, 16u, 99u, 198u, 199u, 200u, 201u, 0xFFFFFFFEu, 0xFFFFFFFFu};
    static const uint64_t caps[] = {0u, 1u, 16u, 1024u, 2303u, 2304u, 2305u, 4096u, 0xFFFFFFFFFFFFFFFFULL};
    uint32_t slot = slots[rng_mod(rng, (uint32_t)(sizeof(slots) / sizeof(slots[0])))];
    uint64_t cap = caps[rng_mod(rng, (uint32_t)(sizeof(caps) / sizeof(caps[0])))];
    IconBuf ib;
    memset(&ib, 0xA5, sizeof(ib));
    uint64_t packed = gicon(st, slot, ib.data, cap);
    st->checks++;
    if (!guards_ok(ib.pre, ib.post)) {
        return fail_msg(tid, iter, "tm_get_icon(slot=%u,cap=%llu) overwrote guard bytes (buffer overflow)",
                        slot, (unsigned long long)cap);
    }
    uint64_t allowed = cap < ICON_BYTES_EXPECTED ? cap : ICON_BYTES_EXPECTED;
    for (uint64_t i = allowed; i < ICON_BYTES_EXPECTED; i++) {
        if (ib.data[i] != 0xA5u) {
            return fail_msg(tid, iter, "tm_get_icon(slot=%u,cap=%llu) wrote past min(cap,2304) at offset %llu",
                            slot, (unsigned long long)cap, (unsigned long long)i);
        }
    }
    if (slot >= TM_ICON_SLOTS) {
        if (packed != 0) {
            return fail_msg(tid, iter, "tm_get_icon(slot=%u) OOB slot returned packed 0x%llX, expected 0",
                            slot, (unsigned long long)packed);
        }
    } else if (slot == 1u || slot == 2u) {
        if (packed == 0) {
            return fail_msg(tid, iter, "tm_get_icon(slot=%u) built-in icon returned 0", slot);
        }
        uint64_t w = packed & 0xFFFFu;
        uint64_t h = (packed >> 16) & 0xFFFFu;
        uint64_t rev = packed >> 32;
        if (w != 24u || h != 24u || rev == 0u) {
            return fail_msg(tid, iter, "tm_get_icon(slot=%u) packed=0x%llX (w=%llu h=%llu rev=%llu), expected 24x24 rev>=1",
                            slot, (unsigned long long)packed, (unsigned long long)w, (unsigned long long)h, (unsigned long long)rev);
        }
    } else if (slot == 0u && packed != 0) {
        return fail_msg(tid, iter, "tm_get_icon(slot=0) returned packed 0x%llX, expected 0 (slot 0 is not an icon)", (unsigned long long)packed);
    }
    if ((rng_u64(rng) & 7u) == 0u) {
        uint64_t p2 = gicon(st, slot, NULL, 2304u);
        if (slot >= TM_ICON_SLOTS && p2 != 0) {
            return fail_msg(tid, iter, "tm_get_icon(slot=%u,out=NULL) OOB slot returned 0x%llX, expected 0", slot, (unsigned long long)p2);
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Process row invariants and strings
// ---------------------------------------------------------------------------
static bool validate_proc_row_deep(int tid, uint64_t iter, Stats *st, uint32_t row, Rng *rng) {
    int64_t kind = gi(st, TM_I_PROC_ROW, row, 0);
    st->checks++;
    if (kind < 0 || kind > 2) {
        return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=0) kind=%lld not in 0..2", row, (long long)kind);
    }
    if (kind == 0) return true;

    StrBuf sb;
    uint64_t n = 0;

    // CPU cell: must never be "0.0%" / "-0.0%", and 0 must be "0%".
    if (!str_read_full(tid, iter, st, TM_S_PROC_ROW, row, 2, &sb, &n, rng)) return false;
    if (n == 0) {
        return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=2) CPU string is empty for kind=%lld row", row, (long long)kind);
    }
    // Status cell: only "", "Suspended", "Efficiency mode", "Not responding".
    if (!str_read_full(tid, iter, st, TM_S_PROC_ROW, row, 1, &sb, &n, rng)) return false;
    // Memory / Disk / Network / GPU cells.
    for (uint32_t b = 3u; b <= 6u; b++) {
        if (!str_read_full(tid, iter, st, TM_S_PROC_ROW, row, b, &sb, &n, rng)) return false;
        if (n == 0) {
            return fail_msg(tid, iter, "TM_S_PROC_ROW(a=%u,b=%u) metric string is empty for kind=%lld row", row, b, (long long)kind);
        }
    }
    st->checks++;
    return true;
}

static bool sweep_proc_rows(int tid, uint64_t iter, Stats *st, Rng *rng, bool deep) {
    int64_t count = gi(st, TM_I_PROC_ROW_COUNT, 0, 0);
    st->checks++;
    if (count < 0 || count > 100000) {
        return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW_COUNT = %lld out of range", (long long)count);
    }
    uint32_t rc = (uint32_t)count;

    // OOB row probe: row index 999999 / UINT32_MAX must return 0 and empty strings.
    if ((rng_u64(rng) & 3u) == 0u) {
        uint32_t bad = (rng_u64(rng) & 1u) ? 0xFFFFFFFFu : 999999u;
        for (uint32_t b = 0; b <= 12u; b++) {
            int64_t v = gi(st, TM_I_PROC_ROW, bad, b);
            if (v != 0) {
                return fail_msg(tid, iter, "tm_get_i64(TM_I_PROC_ROW,a=%u,b=%u) OOB returned %lld, expected 0",
                                bad, b, (long long)v);
            }
        }
        StrBuf sb;
        uint64_t n = 0;
        if (!str_read_full(tid, iter, st, TM_S_PROC_ROW, bad, rng_mod(rng, 13u), &sb, &n, rng)) return false;
    }

    uint32_t deep_row = rc > 0 ? rng_mod(rng, rc) : 0u;
    bool do_deep = deep && rc > 0;

    for (uint32_t r = 0; r < rc; r++) {
        if (stop_requested() || expired()) return true;
        int64_t kind = gi(st, TM_I_PROC_ROW, r, 0);
        int64_t icon = gi(st, TM_I_PROC_ROW, r, 4);
        st->checks++;
        if (kind < 0 || kind > 2) {
            return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=0) kind=%lld not in 0..2", r, (long long)kind);
        }
        if (kind == 0) {
            if (icon != 0) {
                return fail_msg(tid, iter, "invariant: section header row %u has icon_slot=%lld, expected 0", r, (long long)icon);
            }
        } else {
            if (icon < 1 || icon >= (int64_t)TM_ICON_SLOTS) {
                return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=4) kind=%lld icon_slot=%lld not in 1..%u",
                                r, (long long)kind, (long long)icon, (unsigned)TM_ICON_SLOTS - 1u);
            }
            int64_t exp = gi(st, TM_I_PROC_ROW, r, 3);
            if (exp != 0 && exp != 1) {
                return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=3) expanded=%lld not 0/1", r, (long long)exp);
            }
            int64_t sf = gi(st, TM_I_PROC_ROW, r, 5);
            if ((sf & ~3LL) != 0) {
                return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=5) status_flags=%lld has unknown bits", r, (long long)sf);
            }
            int64_t sid = gi(st, TM_I_PROC_ROW, r, 7);
            if (sid < 0 || sid > 2) {
                return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=7) section_id=%lld not in 0..2", r, (long long)sid);
            }
            int64_t cc = gi(st, TM_I_PROC_ROW, r, 2);
            if (cc < 0) {
                return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=2) child_count=%lld < 0", r, (long long)cc);
            }
        }
        for (uint32_t b = 8u; b <= 12u; b++) {
            int64_t h = gi(st, TM_I_PROC_ROW, r, b);
            if (h < 0 || h > 4) {
                return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW(a=%u,b=%u) heat=%lld not in 0..4", r, b, (long long)h);
            }
        }
        if (do_deep && r == deep_row) {
            if (!validate_proc_row_deep(tid, iter, st, r, rng)) return false;
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Header / Perf / table string sweeps
// ---------------------------------------------------------------------------
static bool sweep_headers(int tid, uint64_t iter, Stats *st, Rng *rng) {
    StrBuf sb;
    uint64_t n;
    for (uint32_t cat = TM_S_HDR_CPU; cat <= TM_S_MEM_TOP_SCALE; cat++) {
        if (!str_read_full(tid, iter, st, cat, 0u, 0u, &sb, &n, rng)) return false;
    }
    // OOB a/b on headers
    if (!str_read_full(tid, iter, st, TM_S_HDR_CPU, 0xFFFFFFFFu, 0xFFFFFFFFu, &sb, &n, rng)) return false;
    // Perf page cells (some contain non-ASCII degree signs)
    for (int k = 0; k < 4; k++) {
        if (!str_read_full(tid, iter, st, TM_S_PERF_SIDE, rng_mod(rng, 44u), rng_mod(rng, 4u), &sb, &n, rng)) return false;
    }
    for (int k = 0; k < 3; k++) {
        if (!str_read_full(tid, iter, st, TM_S_PERF_CPU, rng_mod(rng, 17u), rng_mod(rng, 3u), &sb, &n, rng)) return false;
    }
    for (int k = 0; k < 3; k++) {
        if (!str_read_full(tid, iter, st, TM_S_PERF_MEM, rng_mod(rng, 12u), rng_mod(rng, 3u), &sb, &n, rng)) return false;
    }
    int64_t disks = gi(st, TM_I_DISK_COUNT, 0, 0);
    int64_t nets = gi(st, TM_I_NET_COUNT, 0, 0);
    int64_t gpus = gi(st, TM_I_GPU_COUNT, 0, 0);
    uint32_t dn = (disks > 0 && disks <= (int64_t)TM_MAX_DISKS) ? (uint32_t)disks : 0u;
    uint32_t nn = (nets > 0 && nets <= (int64_t)TM_MAX_NETS) ? (uint32_t)nets : 0u;
    uint32_t gn = (gpus > 0 && gpus <= (int64_t)TM_MAX_GPUS) ? (uint32_t)gpus : 0u;
    for (int k = 0; k < 3; k++) {
        uint32_t a = (dn > 0 && (rng_u64(rng) & 1u)) ? rng_mod(rng, dn) : (dn + rng_mod(rng, 4u));
        if (!str_read_full(tid, iter, st, TM_S_PERF_DISK, a, rng_mod(rng, 14u), &sb, &n, rng)) return false;
        a = (nn > 0 && (rng_u64(rng) & 1u)) ? rng_mod(rng, nn) : (nn + rng_mod(rng, 4u));
        if (!str_read_full(tid, iter, st, TM_S_PERF_NET, a, rng_mod(rng, 13u), &sb, &n, rng)) return false;
        a = (gn > 0 && (rng_u64(rng) & 1u)) ? rng_mod(rng, gn) : (gn + rng_mod(rng, 4u));
        if (!str_read_full(tid, iter, st, TM_S_PERF_GPU, a, rng_mod(rng, 19u), &sb, &n, rng)) return false;
    }
    // OOB perf indices
    if (!str_read_full(tid, iter, st, TM_S_PERF_DISK, 0xFFFFFFFFu, 0xFFFFFFFFu, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_PERF_NET, 0xFFFFFFFFu, 0xFFFFFFFFu, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_PERF_GPU, 0xFFFFFFFFu, 0xFFFFFFFFu, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_PERF_CPU, 0xFFFFFFFFu, 0u, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_PERF_MEM, 0xFFFFFFFFu, 0u, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_PERF_SIDE, 0xFFFFFFFFu, 0xFFFFFFFFu, &sb, &n, rng)) return false;
    // Wait-chain + misc string cats
    if (!str_read_full(tid, iter, st, TM_S_WAIT_CHAIN, rng_mod(rng, 70u), 0u, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_HISTORY_SINCE, 0u, 0u, &sb, &n, rng)) return false;
    if (!str_read_full(tid, iter, st, TM_S_BIOS_TIME, 0u, 0u, &sb, &n, rng)) return false;
    return true;
}

static bool sweep_table_strings(int tid, uint64_t iter, Stats *st, Rng *rng) {
    StrBuf sb;
    uint64_t n;

    // Details
    int64_t dc = gi(st, TM_I_DETAIL_COUNT, 0, 0);
    if (dc < 0) return fail_msg(tid, iter, "invariant: TM_I_DETAIL_COUNT = %lld < 0", (long long)dc);
    for (int k = 0; k < 5; k++) {
        uint32_t a = ((dc > 0) && (rng_u64(rng) & 1u)) ? rng_mod(rng, (uint32_t)dc) : (uint32_t)dc + 1u;
        uint32_t b = rng_mod(rng, 21u);
        if (!str_read_full(tid, iter, st, TM_S_DETAIL_ROW, a, b, &sb, &n, rng)) return false;
        if (a < (uint32_t)dc) {
            int64_t pid = gi(st, TM_I_DETAIL_ROW, a, 0);
            int64_t icon = gi(st, TM_I_DETAIL_ROW, a, 1);
            int64_t status = gi(st, TM_I_DETAIL_ROW, a, 2);
            int64_t prio = gi(st, TM_I_DETAIL_ROW, a, 6);
            if (icon < 0 || icon >= (int64_t)TM_ICON_SLOTS) {
                return fail_msg(tid, iter, "TM_I_DETAIL_ROW(a=%u,b=1) icon_slot=%lld out of range", a, (long long)icon);
            }
            if (status < 0 || status > 2) {
                return fail_msg(tid, iter, "TM_I_DETAIL_ROW(a=%u,b=2) status=%lld not in 0..2", a, (long long)status);
            }
            if (prio < 0 || prio > 5) {
                return fail_msg(tid, iter, "TM_I_DETAIL_ROW(a=%u,b=6) priority=%lld not in 0..5", a, (long long)prio);
            }
            (void)pid;
        }
    }
    if (gi(st, TM_I_DETAIL_ROW, 0xFFFFFFFFu, 0u) != 0) {
        return fail_msg(tid, iter, "TM_I_DETAIL_ROW(a=UINT32_MAX) OOB returned nonzero");
    }

    // Services
    int64_t sc = gi(st, TM_I_SERVICE_COUNT, 0, 0);
    if (sc < 0) return fail_msg(tid, iter, "invariant: TM_I_SERVICE_COUNT = %lld < 0", (long long)sc);
    for (int k = 0; k < 4; k++) {
        uint32_t a = ((sc > 0) && (rng_u64(rng) & 1u)) ? rng_mod(rng, (uint32_t)sc) : (uint32_t)sc + 1u;
        uint32_t b = rng_mod(rng, 7u);
        if (!str_read_full(tid, iter, st, TM_S_SERVICE_ROW, a, b, &sb, &n, rng)) return false;
        if (a < (uint32_t)sc) {
            int64_t status = gi(st, TM_I_SERVICE_ROW, a, 1);
            if (status < 0 || status > 3) {
                return fail_msg(tid, iter, "TM_I_SERVICE_ROW(a=%u,b=1) status=%lld not in 0..3", a, (long long)status);
            }
        }
    }
    if (gi(st, TM_I_SERVICE_ROW, 0xFFFFFFFFu, 1u) != 0) {
        return fail_msg(tid, iter, "TM_I_SERVICE_ROW(a=UINT32_MAX) OOB returned nonzero");
    }

    // Startup
    int64_t stc = gi(st, TM_I_STARTUP_COUNT, 0, 0);
    if (stc < 0) return fail_msg(tid, iter, "invariant: TM_I_STARTUP_COUNT = %lld < 0", (long long)stc);
    for (int k = 0; k < 4; k++) {
        uint32_t a = ((stc > 0) && (rng_u64(rng) & 1u)) ? rng_mod(rng, (uint32_t)stc) : (uint32_t)stc + 1u;
        uint32_t b = rng_mod(rng, 7u);
        if (!str_read_full(tid, iter, st, TM_S_STARTUP_ROW, a, b, &sb, &n, rng)) return false;
        if (a < (uint32_t)stc) {
            int64_t impact = gi(st, TM_I_STARTUP_ROW, a, 1);
            int64_t en = gi(st, TM_I_STARTUP_ROW, a, 0);
            if (impact < 0 || impact > 3) {
                return fail_msg(tid, iter, "TM_I_STARTUP_ROW(a=%u,b=1) impact=%lld not in 0..3", a, (long long)impact);
            }
            if (en != 0 && en != 1) {
                return fail_msg(tid, iter, "TM_I_STARTUP_ROW(a=%u,b=0) enabled=%lld not 0/1", a, (long long)en);
            }
        }
    }
    if (gi(st, TM_I_STARTUP_ROW, 0xFFFFFFFFu, 0u) != 0) {
        return fail_msg(tid, iter, "TM_I_STARTUP_ROW(a=UINT32_MAX) OOB returned nonzero");
    }

    // Users
    int64_t uc = gi(st, TM_I_USER_ROW_COUNT, 0, 0);
    if (uc < 0) return fail_msg(tid, iter, "invariant: TM_I_USER_ROW_COUNT = %lld < 0", (long long)uc);
    for (int k = 0; k < 4; k++) {
        uint32_t a = ((uc > 0) && (rng_u64(rng) & 1u)) ? rng_mod(rng, (uint32_t)uc) : (uint32_t)uc + 1u;
        uint32_t b = rng_mod(rng, 10u);
        if (!str_read_full(tid, iter, st, TM_S_USER_ROW, a, b, &sb, &n, rng)) return false;
        if (a < (uint32_t)uc) {
            int64_t kind = gi(st, TM_I_USER_ROW, a, 0);
            int64_t exp = gi(st, TM_I_USER_ROW, a, 2);
            if (kind != 0 && kind != 1) {
                return fail_msg(tid, iter, "TM_I_USER_ROW(a=%u,b=0) kind=%lld not 0/1", a, (long long)kind);
            }
            if (exp != 0 && exp != 1) {
                return fail_msg(tid, iter, "TM_I_USER_ROW(a=%u,b=2) expanded=%lld not 0/1", a, (long long)exp);
            }
        }
    }
    if (gi(st, TM_I_USER_ROW, 0xFFFFFFFFu, 0u) != 0) {
        return fail_msg(tid, iter, "TM_I_USER_ROW(a=UINT32_MAX) OOB returned nonzero");
    }

    // App history
    int64_t hc = gi(st, TM_I_HISTORY_COUNT, 0, 0);
    if (hc < 0) return fail_msg(tid, iter, "invariant: TM_I_HISTORY_COUNT = %lld < 0", (long long)hc);
    for (int k = 0; k < 4; k++) {
        uint32_t a = ((hc > 0) && (rng_u64(rng) & 1u)) ? rng_mod(rng, (uint32_t)hc) : (uint32_t)hc + 1u;
        uint32_t b = rng_mod(rng, 7u);
        if (!str_read_full(tid, iter, st, TM_S_HISTORY_ROW, a, b, &sb, &n, rng)) return false;
        if (a < (uint32_t)hc) {
            int64_t h1 = gi(st, TM_I_HISTORY_ROW, a, 1);
            int64_t h2 = gi(st, TM_I_HISTORY_ROW, a, 2);
            if (h1 < 0 || h1 > 4 || h2 < 0 || h2 > 4) {
                return fail_msg(tid, iter, "TM_I_HISTORY_ROW(a=%u) heat out of 0..4 (%lld,%lld)", a, (long long)h1, (long long)h2);
            }
        }
    }
    if (gi(st, TM_I_HISTORY_ROW, 0xFFFFFFFFu, 0u) != 0) {
        return fail_msg(tid, iter, "TM_I_HISTORY_ROW(a=UINT32_MAX) OOB returned nonzero");
    }
    st->checks++;
    return true;
}

// ---------------------------------------------------------------------------
// tm_get_i64 invariant / OOB sweep
// ---------------------------------------------------------------------------
static bool sweep_i64(int tid, uint64_t iter, Stats *st, Rng *rng) {
    static const uint32_t nonneg_cats[] = {
        TM_I_PROC_ROW_COUNT, TM_I_PROC_TOTAL, TM_I_PROC_APPS_COUNT, TM_I_PROC_BG_COUNT,
        TM_I_PROC_WIN_COUNT, TM_I_DETAIL_COUNT, TM_I_SERVICE_COUNT, TM_I_STARTUP_COUNT,
        TM_I_USER_ROW_COUNT, TM_I_HISTORY_COUNT, TM_I_DISK_COUNT, TM_I_NET_COUNT,
        TM_I_GPU_COUNT, TM_I_CPU_LOGICAL_COUNT, TM_I_CPU_CORE_COUNT, TM_I_CPU_SOCKET_COUNT,
        TM_I_TOTAL_THREADS, TM_I_TOTAL_HANDLES, TM_I_ICON_DIRTY_COUNT
    };
    static const uint32_t probe_cats[] = {
        0u, 13u, 14u, 15u, 16u, 17u, 18u, 19u, 20u, 23u, 24u, 25u, 99u, 120u, 199u,
        260u, 299u, 307u, 308u, 309u, 313u, 314u, 317u, 318u, 319u, 323u, 399u, 65535u, 999999u,
        0xFFFFFFFEu, 0xFFFFFFFFu
    };

    uint32_t c = nonneg_cats[rng_mod(rng, (uint32_t)(sizeof(nonneg_cats) / sizeof(nonneg_cats[0])))];
    int64_t v = gi(st, c, 0u, 0u);
    st->checks++;
    if (v < 0) return fail_msg(tid, iter, "invariant: tm_get_i64(cat=%u) = %lld < 0", c, (long long)v);
    if (c == TM_I_PROC_ROW_COUNT && v > 100000) {
        return fail_msg(tid, iter, "invariant: TM_I_PROC_ROW_COUNT = %lld absurd", (long long)v);
    }
    if (c == TM_I_ICON_DIRTY_COUNT && v >= (int64_t)TM_ICON_SLOTS) {
        return fail_msg(tid, iter, "invariant: TM_I_ICON_DIRTY_COUNT = %lld >= %u", (long long)v, (unsigned)TM_ICON_SLOTS);
    }
    if (c == TM_I_CPU_LOGICAL_COUNT && v > (int64_t)TM_MAX_CORES) {
        return fail_msg(tid, iter, "invariant: TM_I_CPU_LOGICAL_COUNT = %lld > %u", (long long)v, (unsigned)TM_MAX_CORES);
    }

    uint32_t pc = probe_cats[rng_mod(rng, (uint32_t)(sizeof(probe_cats) / sizeof(probe_cats[0])))];
    (void)gi(st, pc, (uint32_t)rng_u64(rng), (uint32_t)rng_u64(rng));

    // OOB row categories must return 0.
    static const uint32_t rowcats[] = {
        TM_I_PROC_ROW, TM_I_DETAIL_ROW, TM_I_SERVICE_ROW, TM_I_STARTUP_ROW,
        TM_I_USER_ROW, TM_I_HISTORY_ROW
    };
    static const uint32_t bad_rows[] = {999999u, 0xFFFFFFFEu, 0xFFFFFFFFu};
    uint32_t rc = rowcats[rng_mod(rng, (uint32_t)(sizeof(rowcats) / sizeof(rowcats[0])))];
    uint32_t br = bad_rows[rng_mod(rng, 3u)];
    uint32_t rb = rng_mod(rng, 14u);
    int64_t rv = gi(st, rc, br, rb);
    if (rv != 0) {
        return fail_msg(tid, iter, "tm_get_i64(cat=%u,a=%u,b=%u) OOB returned %lld, expected 0",
                        rc, br, rb, (long long)rv);
    }

    // Simple scalar invariants.
    int64_t dark = gi(st, TM_I_DARK_MODE, 0u, 0u);
    if (dark != 0 && dark != 1) return fail_msg(tid, iter, "TM_I_DARK_MODE = %lld not 0/1", (long long)dark);
    int64_t top = gi(st, TM_I_ALWAYS_ON_TOP, 0u, 0u);
    if (top != 0 && top != 1) return fail_msg(tid, iter, "TM_I_ALWAYS_ON_TOP = %lld not 0/1", (long long)top);
    int64_t dpi = gi(st, TM_I_DPI_PERCENT, 0u, 0u);
    if (dpi < 50 || dpi > 1000) return fail_msg(tid, iter, "TM_I_DPI_PERCENT = %lld out of range", (long long)dpi);
    if (gi(st, TM_I_OS_BUILD, 0u, 0u) < 0) return fail_msg(tid, iter, "TM_I_OS_BUILD < 0");

    // Icons: slot 0 = global generation >= 1; built-ins 1/2 present; OOB slots = 0.
    int64_t gen = gi(st, TM_I_ICON_REV, 0u, 0u);
    if (gen < 1) return fail_msg(tid, iter, "tm_get_i64(TM_I_ICON_REV,a=0) global icon gen = %lld < 1", (long long)gen);
    int64_t r1 = gi(st, TM_I_ICON_REV, 1u, 0u);
    int64_t r2 = gi(st, TM_I_ICON_REV, 2u, 0u);
    if (r1 < 1 || r2 < 1) {
        return fail_msg(tid, iter, "built-in icon revs slot1=%lld slot2=%lld (expected >= 1)", (long long)r1, (long long)r2);
    }
    if (gi(st, TM_I_ICON_REV, TM_ICON_SLOTS, 0u) != 0 || gi(st, TM_I_ICON_REV, 0xFFFFFFFFu, 0u) != 0) {
        return fail_msg(tid, iter, "tm_get_i64(TM_I_ICON_REV) OOB slot returned nonzero");
    }
    st->checks++;
    return true;
}

// ---------------------------------------------------------------------------
// Option / search / action mutators (safe only)
// ---------------------------------------------------------------------------
static uint8_t g_big_search[4096];

static void do_opts_search(int tid, uint64_t iter, Stats *st, Rng *rng) {
    (void)tid;
    (void)iter;

    // --- tm_set_str(TM_STR_SEARCH, ...) ---
    switch (rng_mod(rng, 16u)) {
        case 0:
            tm_set_str(TM_STR_SEARCH, NULL, 0u);
            break;
        case 1: {
            static const uint8_t empty[1] = {0};
            tm_set_str(TM_STR_SEARCH, empty, 0u);
            break;
        }
        case 2: {
            static const uint8_t s[] = "svc";
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 3: {
            static const uint8_t s[] = "4"; // PID search
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 4: {
            // UTF-8 for Japanese + fire emoji (escaped bytes)
            static const uint8_t s[] = "\xE6\x97\xA5" "\xE6\x9C\xAC" "\xE8\xAA\x9E" "\xF0\x9F\x94\xA5";
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 5: {
            static const uint8_t s[] = {'a', 0, 'b', 'c'}; // embedded NUL
            tm_set_str(TM_STR_SEARCH, s, sizeof(s));
            break;
        }
        case 6: {
            static const uint8_t s[] = ".*[](){}^$+?\\|"; // regex metachars
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 7: {
            static const uint8_t s[] = "\"'\x60"; // quotes + backtick
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 8: {
            static const uint8_t s[] = "; DROP TABLE x; -- $(rm -rf /) && | > < & %PATH%";
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 9:
            // 4096-byte string
            tm_set_str(TM_STR_SEARCH, g_big_search, 4096u);
            break;
        case 10: {
            // 126..129 byte strings
            static uint8_t s[200];
            memset(s, 'x', sizeof(s));
            uint64_t len = 126u + rng_mod(rng, 4u);
            tm_set_str(TM_STR_SEARCH, s, len);
            break;
        }
        case 11:
            // NULL pointer with non-zero length; must be safe.
            tm_set_str(TM_STR_SEARCH, NULL, 4096u);
            break;
        case 12: {
            // Invalid keys
            static const uint8_t s[] = "abc";
            static const uint32_t badkeys[] = {0u, 2u, 99u, 999u, 0xFFFFFFFFu};
            tm_set_str(badkeys[rng_mod(rng, 5u)], s, sizeof(s) - 1u);
            break;
        }
        case 13: {
            static const uint8_t s[] = "  svchost  ";
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        case 14: {
            static const uint8_t s[] = "SYSTEM";
            tm_set_str(TM_STR_SEARCH, s, sizeof(s) - 1u);
            break;
        }
        default:
            tm_set_str(TM_STR_SEARCH, NULL, 0u);
            break;
    }

    // --- tm_set_opt: every sort column, asc/desc, tab 0..7, toggles, invalid values ---
    static const int64_t sort_vals[] = {0, 1, 2, 3, 4, 5, 6, 7, 8, -1, 999, INT64_MIN, INT64_MAX};
    tm_set_opt(TM_OPT_PROC_SORT_COL, sort_vals[rng_mod(rng, (uint32_t)(sizeof(sort_vals) / sizeof(sort_vals[0])))]);
    tm_set_opt(TM_OPT_PROC_SORT_ASC, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_GROUP_BY_TYPE, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_PROC_SHOW_VALUES, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_SHOW_FULL_USER, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_SHOW_KERNEL_TIMES, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_SHOW_LOGICAL_CPU, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_SHOW_ALL_HIST, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_ALWAYS_ON_TOP, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_MINIMIZE_ON_USE, (rng_u64(rng) & 1u) ? 1 : 0);
    tm_set_opt(TM_OPT_HIDE_MINIMIZED, (rng_u64(rng) & 1u) ? 1 : 0);
    static const int64_t tab_vals[] = {0, 1, 2, 3, 4, 5, 6, 7, -1, 8, 999, INT64_MIN, INT64_MAX};
    tm_set_opt(TM_OPT_ACTIVE_TAB, tab_vals[rng_mod(rng, (uint32_t)(sizeof(tab_vals) / sizeof(tab_vals[0])))]);

    // Other table sorts + invalid keys / extreme values.
    static const int64_t extreme[] = {0, 1, 5, 19, 20, 999, -1, INT64_MIN, INT64_MAX};
    tm_set_opt(TM_OPT_DETAIL_SORT_COL, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_DETAIL_SORT_ASC, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_SVC_SORT_COL, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_SVC_SORT_ASC, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_STARTUP_SORT_COL, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_STARTUP_SORT_ASC, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_USER_SORT_COL, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_USER_SORT_ASC, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_HIST_SORT_COL, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_HIST_SORT_ASC, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_SEARCH_X, extreme[rng_mod(rng, 9u)]);
    tm_set_opt(TM_OPT_SEARCH_W, extreme[rng_mod(rng, 9u)]);
    static const uint32_t bad_keys[] = {0u, 29u, 30u, 99u, 65535u, 0xFFFFFFFFu};
    tm_set_opt(bad_keys[rng_mod(rng, 6u)], extreme[rng_mod(rng, 9u)]);

    // Update speed: mostly live values so the sampler keeps swapping snapshots;
    // occasionally extreme / paused values, then restore a live cadence.
    static const int64_t speed_vals[] = {500, 500, 500, 1000, 1000, 4000, 0, 100, -5, INT64_MIN, INT64_MAX};
    tm_set_opt(TM_OPT_UPDATE_SPEED_MS, speed_vals[rng_mod(rng, (uint32_t)(sizeof(speed_vals) / sizeof(speed_vals[0])))]);
    if ((rng_u64(rng) & 3u) != 0u) tm_set_opt(TM_OPT_UPDATE_SPEED_MS, 500);
    st->checks++;
}

static void do_actions(int tid, uint64_t iter, Stats *st, Rng *rng) {
    (void)tid;
    static const uint64_t safe_pids[] = {0u, 4u, 999999u};
    static const uint64_t sess_ids[] = {0u, 1u, 2u, 999u, 0xFFFFFFFFu};
    static const uint32_t bad_acts[] = {0u, 9u, 15u, 19u, 99u, 999u, 65535u, 0xFFFFFFFFu};
    uint32_t pick = rng_mod(rng, 14u);
    switch (pick) {
        case 0:
            gact(st, TM_ACT_TOGGLE_PROC_GRP, 0u, 0u, NULL, 0u);
            break;
        case 1:
            gact(st, TM_ACT_TOGGLE_PROC_GRP, rng_u64(rng), rng_u64(rng), NULL, 0u);
            break;
        case 2: {
            // Toggle a real visible group id (if any).
            int64_t rc = tm_get_i64(TM_I_PROC_ROW_COUNT, 0u, 0u);
            uint64_t gid = 1u;
            if (rc > 0) {
                uint32_t r = rng_mod(rng, (uint32_t)rc);
                int64_t k = tm_get_i64(TM_I_PROC_ROW, r, 0);
                if (k == 1) {
                    int64_t g = tm_get_i64(TM_I_PROC_ROW, r, 6);
                    if (g > 0) gid = (uint64_t)g;
                }
            }
            gact(st, TM_ACT_TOGGLE_PROC_GRP, gid, 0u, NULL, 0u);
            break;
        }
        case 3:
            gact(st, TM_ACT_TOGGLE_USER, sess_ids[rng_mod(rng, 5u)], 0u, NULL, 0u);
            break;
        case 4:
            gact(st, TM_ACT_COLLAPSE_ALL_GRP, 0u, 0u, NULL, 0u);
            break;
        case 5:
            gact(st, TM_ACT_EXPAND_ALL_GRP, 0u, 0u, NULL, 0u);
            break;
        case 6:
            if ((iter & 15u) == 0u) gact(st, TM_ACT_FORCE_REFRESH, 0u, 0u, NULL, 0u);
            break;
        case 7:
            // WAIT_CHAIN on PID 0 / 4 / 999999 only.
            if ((iter & 31u) == 7u) {
                gact(st, TM_ACT_WAIT_CHAIN, safe_pids[rng_mod(rng, 3u)], 0u, NULL, 0u);
            }
            break;
        case 8:
            // END_TASK on PID 0 / 4 / 999999 only - never a real user PID.
            if ((iter & 31u) == 8u) {
                gact(st, TM_ACT_END_TASK, safe_pids[rng_mod(rng, 3u)], 0u, NULL, 0u);
            }
            break;
        case 9: {
            static const uint8_t junk[] = "not a real action";
            gact(st, bad_acts[rng_mod(rng, 8u)], rng_u64(rng), rng_u64(rng), junk, sizeof(junk) - 1u);
            break;
        }
        case 10:
            // WAIT_CHAIN on PID 0 keeps the wait-chain string category non-empty ("Invalid process.").
            if ((iter & 63u) == 10u) {
                gact(st, TM_ACT_WAIT_CHAIN, 0u, 0u, NULL, 0u);
            }
            break;
        case 11:
            gact(st, TM_ACT_TOGGLE_USER, sess_ids[rng_mod(rng, 5u)], 0u, NULL, 0u);
            break;
        case 12:
            if ((iter & 15u) == 12u) gact(st, TM_ACT_WAIT_CHAIN, 999999u, 0u, NULL, 0u);
            break;
        default:
            if ((iter & 31u) == 13u) gact(st, TM_ACT_END_TASK, 999999u, 0u, NULL, 0u);
            break;
    }
}

// ---------------------------------------------------------------------------
// Workers
// ---------------------------------------------------------------------------
typedef struct {
    int tid;
    int role;
    uint64_t quota; // iterations assigned (ignored when unlimited != 0)
    int unlimited;  // time mode without an explicit -iters cap
    uint64_t seed;
    Stats st;
} Worker;

static DWORD WINAPI worker_proc(LPVOID param) {
    Worker *w = (Worker *)param;
    Rng rng;
    rng.s = w->seed ? w->seed : 0x9E3779B97F4A7C15ULL;

    for (uint64_t it = 0;; it++) {
        if (stop_requested()) break;
        if (!w->unlimited && it >= w->quota) break;
        if (g_time_mode && expired()) break;

        (void)tm_snap_begin();
        bool ok = true;
        switch (w->role) {
            case 0: // row reader / deep string & invariant validator
                ok = sweep_proc_rows(w->tid, it, &w->st, &rng, true);
                if (ok) ok = sweep_i64(w->tid, it, &w->st, &rng);
                if (ok && (it & 3u) == 0u) ok = sweep_f64(w->tid, it, &w->st, &rng);
                if (ok && (it & 7u) == 0u) ok = sweep_headers(w->tid, it, &w->st, &rng);
                break;
            case 1: // concurrent mutator: options, search, safe actions, then re-check
                do_opts_search(w->tid, it, &w->st, &rng);
                if (stop_requested()) break;
                do_actions(w->tid, it, &w->st, &rng);
                if (stop_requested()) break;
                ok = sweep_proc_rows(w->tid, it, &w->st, &rng, (it & 3u) == 0u);
                if (ok && (it & 3u) == 0u) ok = sweep_f32(w->tid, it, &w->st, &rng);
                break;
            case 2: // hostile OOB / buffers / icons / floats
                ok = sweep_i64(w->tid, it, &w->st, &rng);
                if (ok) ok = sweep_f64(w->tid, it, &w->st, &rng);
                if (ok) ok = sweep_f32(w->tid, it, &w->st, &rng);
                if (ok) ok = probe_icons(w->tid, it, &w->st, &rng);
                if (ok && (it & 1u) == 0u) ok = sweep_headers(w->tid, it, &w->st, &rng);
                break;
            default: // mixed: tables, perf strings, occasional options/actions
                ok = sweep_table_strings(w->tid, it, &w->st, &rng);
                if (ok) ok = sweep_headers(w->tid, it, &w->st, &rng);
                if (ok) ok = sweep_proc_rows(w->tid, it, &w->st, &rng, (it & 1u) == 0u);
                if (ok && (it & 3u) == 0u) do_opts_search(w->tid, it, &w->st, &rng);
                if (ok && (it & 7u) == 0u) do_actions(w->tid, it, &w->st, &rng);
                break;
        }
        if (!ok) break;
        if (stop_requested() || expired()) break;
        w->st.iters++;
    }
    return 0;
}

// ---------------------------------------------------------------------------
// Shutdown watchdog
// ---------------------------------------------------------------------------
static HANDLE g_shutdown_done_event = NULL;

static DWORD WINAPI shutdown_watchdog_proc(LPVOID param) {
    (void)param;
    DWORD wr = WaitForSingleObject(g_shutdown_done_event, 20000u);
    if (wr == WAIT_TIMEOUT) {
        fprintf(stderr, "FAIL: tm_shutdown() hung for >20s (deadlock)\n");
        fflush(stderr);
        ExitProcess(3);
    }
    return 0;
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
static uint64_t parse_u64(const wchar_t *s) {
    if (!s || !*s) return 0;
    wchar_t *end = NULL;
    unsigned long long v = wcstoull(s, &end, 0);
    return (uint64_t)v;
}

int wmain(int argc, wchar_t **argv) {
    uint64_t iters = 20000u;
    bool iters_set = false;
    double seconds = 0.0;
    int threads = 4;
    uint64_t seed = 0xC0FFEE123456789ULL;

    for (int i = 1; i < argc; i++) {
        if (wcscmp(argv[i], L"-iters") == 0 && i + 1 < argc) {
            iters = parse_u64(argv[++i]);
            iters_set = true;
        } else if (wcscmp(argv[i], L"-seconds") == 0 && i + 1 < argc) {
            seconds = wcstod(argv[++i], NULL);
            if (seconds < 0.0) seconds = 0.0;
        } else if (wcscmp(argv[i], L"-threads") == 0 && i + 1 < argc) {
            threads = (int)parse_u64(argv[++i]);
            if (threads < 1) threads = 1;
            if (threads > 32) threads = 32;
        } else if (wcscmp(argv[i], L"-seed") == 0 && i + 1 < argc) {
            seed = parse_u64(argv[++i]);
        } else if (wcscmp(argv[i], L"-h") == 0 || wcscmp(argv[i], L"--help") == 0) {
            printf("Usage: c_fuzz.exe [-iters N] [-seconds S] [-threads N] [-seed N]\n");
            return 0;
        } else {
            fprintf(stderr, "Unknown argument: %ls\n", argv[i]);
            return 2;
        }
    }

    InitializeCriticalSection(&g_log);
    memset(g_big_search, 'A', sizeof(g_big_search));

    LARGE_INTEGER freq;
    QueryPerformanceFrequency(&freq);
    g_qpc_freq = (freq.QuadPart > 0) ? (double)freq.QuadPart : 1.0;

    if (seconds > 0.0) {
        g_time_mode = true;
        g_seconds = seconds;
        if (!iters_set) iters = 0u; // unlimited unless -iters was passed explicitly
        LARGE_INTEGER now;
        QueryPerformanceCounter(&now);
        g_deadline.QuadPart = now.QuadPart + (LONGLONG)(seconds * g_qpc_freq);
    }

    // Bypass single-instance mutex and keep our console visible; host == 0 and
    // the ui_win stubs above guarantee zero GUI windows.
    SetEnvironmentVariableW(L"TASKMGR_ALLOW_MULTI", L"1");
    SetEnvironmentVariableW(L"TASKMGR_KEEP_CONSOLE", L"1");

    LARGE_INTEGER t0, t1;
    QueryPerformanceCounter(&t0);

    uint64_t flags = tm_init(0u, 1200u, 900u);
    if ((flags & TM_INIT_ALREADY_RUNNING) != 0u) {
        fprintf(stderr, "FAIL: tm_init returned TM_INIT_ALREADY_RUNNING even with TASKMGR_ALLOW_MULTI=1\n");
        return 1;
    }

    // Wait briefly for the baseline snapshot to be populated (tm_sys_start does a
    // synchronous sample today; tolerate a future async sampler).
    for (int i = 0; i < 500; i++) {
        if (tm_get_i64(TM_I_PROC_ROW_COUNT, 0u, 0u) > 0) break;
        if (i > 20 && tm_get_i64(TM_I_CPU_LOGICAL_COUNT, 0u, 0u) > 0) break;
        Sleep(10);
    }

    int nthreads = threads;
    if (nthreads < 1) nthreads = 1;
    Worker *workers = (Worker *)calloc((size_t)nthreads, sizeof(Worker));
    HANDLE *handles = (HANDLE *)calloc((size_t)nthreads, sizeof(HANDLE));
    if (!workers || !handles) {
        fprintf(stderr, "FAIL: out of memory allocating workers\n");
        tm_shutdown();
        return 1;
    }

    uint64_t base = nthreads ? (iters / (uint64_t)nthreads) : 0u;
    uint64_t rem = nthreads ? (iters % (uint64_t)nthreads) : 0u;
    int created = 0;
    for (int t = 0; t < nthreads; t++) {
        workers[t].tid = t;
        workers[t].role = t % 4;
        workers[t].quota = base + ((uint64_t)t < rem ? 1u : 0u);
        workers[t].unlimited = (g_time_mode && iters == 0u) ? 1 : 0;
        workers[t].seed = seed ^ ((uint64_t)(t + 1) * 0x9E3779B97F4A7C15ULL);
        handles[t] = CreateThread(NULL, 0, worker_proc, &workers[t], 0, NULL);
        if (handles[t]) created++;
    }
    if (created != nthreads) {
        fprintf(stderr, "FAIL: only created %d/%d worker threads\n", created, nthreads);
    }

    DWORD wait = WaitForMultipleObjects((DWORD)nthreads, handles, TRUE, 600000u);
    if (wait == WAIT_TIMEOUT) {
        fprintf(stderr, "FAIL: worker threads hung for 600s (deadlock or livelock)\n");
        fflush(stderr);
        ExitProcess(2);
    }
    for (int t = 0; t < nthreads; t++) {
        if (handles[t]) CloseHandle(handles[t]);
    }

    QueryPerformanceCounter(&t1);
    double elapsed = (double)(t1.QuadPart - t0.QuadPart) / g_qpc_freq;

    Stats total;
    memset(&total, 0, sizeof(total));
    printf("c_fuzz: seed=0x%llX threads=%d mode=%s\n", (unsigned long long)seed, nthreads,
           g_time_mode ? "time" : "iters");
    for (int t = 0; t < nthreads; t++) {
        printf("  tid=%d role=%d iters=%llu checks=%llu i64=%llu f64=%llu f32=%llu str=%llu icon=%llu actions=%llu\n",
               workers[t].tid, workers[t].role,
               (unsigned long long)workers[t].st.iters,
               (unsigned long long)workers[t].st.checks,
               (unsigned long long)workers[t].st.i64_calls,
               (unsigned long long)workers[t].st.f64_calls,
               (unsigned long long)workers[t].st.f32_calls,
               (unsigned long long)workers[t].st.str_calls,
               (unsigned long long)workers[t].st.icon_calls,
               (unsigned long long)workers[t].st.actions);
        total.iters += workers[t].st.iters;
        total.checks += workers[t].st.checks;
        total.i64_calls += workers[t].st.i64_calls;
        total.f64_calls += workers[t].st.f64_calls;
        total.f32_calls += workers[t].st.f32_calls;
        total.str_calls += workers[t].st.str_calls;
        total.icon_calls += workers[t].st.icon_calls;
        total.actions += workers[t].st.actions;
    }

    // Always run tm_shutdown cleanly, guarded by a 20s deadlock watchdog.
    g_shutdown_done_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    HANDLE wd = g_shutdown_done_event ? CreateThread(NULL, 0, shutdown_watchdog_proc, NULL, 0, NULL) : NULL;
    LARGE_INTEGER s0, s1;
    QueryPerformanceCounter(&s0);
    tm_shutdown();
    QueryPerformanceCounter(&s1);
    double shutdown_ms = (double)(s1.QuadPart - s0.QuadPart) * 1000.0 / g_qpc_freq;
    if (g_shutdown_done_event) SetEvent(g_shutdown_done_event);
    if (wd) {
        WaitForSingleObject(wd, 5000u);
        CloseHandle(wd);
    }

    QueryPerformanceCounter(&t1);
    double total_elapsed = (double)(t1.QuadPart - t0.QuadPart) / g_qpc_freq;

    LONG failures = InterlockedCompareExchange(&g_fail_count, 0, 0);
    if (failures > 0) {
        fprintf(stderr, "FAIL: %ld failure(s); iterations=%llu checks=%llu elapsed=%.2fs shutdown=%.1fms\n",
                failures, (unsigned long long)total.iters, (unsigned long long)total.checks,
                total_elapsed, shutdown_ms);
        free(workers);
        free(handles);
        DeleteCriticalSection(&g_log);
        return 1;
    }

    printf("PASS: %llu iterations across %d threads, %llu checks "
           "(i64=%llu f64=%llu f32=%llu str=%llu icon=%llu actions=%llu), "
           "seed=0x%llX, elapsed=%.2fs, shutdown=%.1fms\n",
           (unsigned long long)total.iters, nthreads, (unsigned long long)total.checks,
           (unsigned long long)total.i64_calls, (unsigned long long)total.f64_calls,
           (unsigned long long)total.f32_calls, (unsigned long long)total.str_calls,
           (unsigned long long)total.icon_calls, (unsigned long long)total.actions,
           (unsigned long long)seed, total_elapsed, shutdown_ms);
    (void)elapsed;

    free(workers);
    free(handles);
    DeleteCriticalSection(&g_log);
    return 0;
}
