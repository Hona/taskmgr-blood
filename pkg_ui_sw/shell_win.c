// Native Windows desktop shell for Blood UI (pkg/ui/win/shell_win.c):
// Implements all 48 blood_ui_* host functions from pkg/ui/ui_host_abi.h backed by:
// - pkg/ui/ui_host_table.h (Win32 SRWLOCK + CONDITION_VARIABLE 16-slot ABA-safe handle table)
// - pkg/ui/ui_ime.h (RFC-3629 UTF-8 clamping + UiImeCommitQueue FIFO)
// - pkg/ui/win/d3d12_win.c (owned D3D12 renderer + offline signed DXIL)
// - pkg/ui/win/text_win.c (DirectWrite R8 2048x2048 subpixel glyph atlas)
// - pkg/ui/win/uia_win.c (C23 UI Automation COM provider)
// - DirectComposition (tear-free SwapChainForComposition + DWM Mica/Acrylic & immersive dark mode)
// - Per-Monitor V2 DPI, IMM32 IME, Win32 keyboard/mouse/scroll/cursor/clipboard/hotkeys,
//   and zero-polling MsgWaitForMultipleObjectsEx + PostMessageW(WM_APP + 1) wake.
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#ifndef COBJMACROS
#define COBJMACROS
#endif
#include <windows.h>
#include <objbase.h>
#include <dwmapi.h>
#include <imm.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../ui_host_abi.h"
#include "../ui_host_table.h"
#include "../ui_ime.h"
#include "ui_win.h"

// -----------------------------------------------------------------------------
// Constants & fallback SDK definitions
// -----------------------------------------------------------------------------
#define EV_TICK           1u
#define EV_RESIZE         2u
#define EV_MOVE           3u
#define EV_DOWN           4u
#define EV_UP             5u
#define EV_SCROLL         6u
#define EV_KEY            7u
#define EV_TEXT           8u
#define EV_MENU           9u
#define EV_QUIT           10u

#define INBOX_CAP         256u
#define MAX_HOTKEYS       16u
#define BENCH_MAX         4096u
#define TICK_NS           8333333uLL // ~120 Hz pacing while animating
#define WM_APP_WAKE       (WM_APP + 1u)

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE     38
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR          35
#endif
#ifndef DWMSBT_NONE
#define DWMSBT_NONE                   1
#define DWMSBT_MAINWINDOW             2
#endif
#ifndef WDA_NONE
#define WDA_NONE                      0x00000000u
#endif
#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE        0x00000011u
#endif
#ifndef MOD_NOREPEAT
#define MOD_NOREPEAT                  0x4000u
#endif
#ifndef UNICODE_NOCHAR
#define UNICODE_NOCHAR                0xFFFFu
#endif
#ifndef IS_HIGH_SURROGATE
#define IS_HIGH_SURROGATE(wch)        (((wch) >= 0xD800u) && ((wch) <= 0xDBFFu))
#endif
#ifndef IS_LOW_SURROGATE
#define IS_LOW_SURROGATE(wch)         (((wch) >= 0xDC00u) && ((wch) <= 0xDFFFu))
#endif

static inline int win_lparam_x(LPARAM lp) { return (int)(short)(uint16_t)(lp & 0xFFFFu); }
static inline int win_lparam_y(LPARAM lp) { return (int)(short)(uint16_t)((lp >> 16) & 0xFFFFu); }

// -----------------------------------------------------------------------------
// Pure C23 DirectComposition COM vtables (exact x86_64-pc-windows-msvc layout)
// -----------------------------------------------------------------------------
typedef struct BloodDCompDevice BloodDCompDevice;
typedef struct BloodDCompTarget BloodDCompTarget;
typedef struct BloodDCompVisual BloodDCompVisual;

typedef struct BloodDCompDeviceVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(BloodDCompDevice *, REFIID, void **);
    ULONG   (STDMETHODCALLTYPE *AddRef)(BloodDCompDevice *);
    ULONG   (STDMETHODCALLTYPE *Release)(BloodDCompDevice *);
    HRESULT (STDMETHODCALLTYPE *Commit)(BloodDCompDevice *);
    HRESULT (STDMETHODCALLTYPE *WaitForCommitCompletion)(BloodDCompDevice *);
    HRESULT (STDMETHODCALLTYPE *GetFrameStatistics)(BloodDCompDevice *, void *);
    HRESULT (STDMETHODCALLTYPE *CreateTargetForHwnd)(BloodDCompDevice *, HWND, BOOL, BloodDCompTarget **);
    HRESULT (STDMETHODCALLTYPE *CreateVisual)(BloodDCompDevice *, BloodDCompVisual **);
} BloodDCompDeviceVtbl;

struct BloodDCompDevice {
    const BloodDCompDeviceVtbl *lpVtbl;
};

typedef struct BloodDCompTargetVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(BloodDCompTarget *, REFIID, void **);
    ULONG   (STDMETHODCALLTYPE *AddRef)(BloodDCompTarget *);
    ULONG   (STDMETHODCALLTYPE *Release)(BloodDCompTarget *);
    HRESULT (STDMETHODCALLTYPE *SetRoot)(BloodDCompTarget *, BloodDCompVisual *);
} BloodDCompTargetVtbl;

struct BloodDCompTarget {
    const BloodDCompTargetVtbl *lpVtbl;
};

typedef struct BloodDCompVisualVtbl {
    HRESULT (STDMETHODCALLTYPE *QueryInterface)(BloodDCompVisual *, REFIID, void **);
    ULONG   (STDMETHODCALLTYPE *AddRef)(BloodDCompVisual *);
    ULONG   (STDMETHODCALLTYPE *Release)(BloodDCompVisual *);
    void   *slot3_set_offset_x_0;
    void   *slot4_set_offset_x_1;
    void   *slot5_set_offset_y_0;
    void   *slot6_set_offset_y_1;
    void   *slot7_set_transform_0;
    void   *slot8_set_transform_1;
    void   *slot9_set_transform_parent;
    void   *slot10_set_effect;
    void   *slot11_set_interp_mode;
    void   *slot12_set_border_mode;
    void   *slot13_set_clip_0;
    void   *slot14_set_clip_1;
    HRESULT (STDMETHODCALLTYPE *SetContent)(BloodDCompVisual *, IUnknown *);
} BloodDCompVisualVtbl;

struct BloodDCompVisual {
    const BloodDCompVisualVtbl *lpVtbl;
};

_Static_assert(offsetof(BloodDCompDeviceVtbl, Commit) == 3u * sizeof(void *), "IDCompositionDevice::Commit slot");
_Static_assert(offsetof(BloodDCompDeviceVtbl, CreateTargetForHwnd) == 6u * sizeof(void *), "IDCompositionDevice::CreateTargetForHwnd slot");
_Static_assert(offsetof(BloodDCompDeviceVtbl, CreateVisual) == 7u * sizeof(void *), "IDCompositionDevice::CreateVisual slot");
_Static_assert(offsetof(BloodDCompTargetVtbl, SetRoot) == 3u * sizeof(void *), "IDCompositionTarget::SetRoot slot");
_Static_assert(offsetof(BloodDCompVisualVtbl, SetContent) == 15u * sizeof(void *), "IDCompositionVisual::SetContent slot");

#ifndef BLOOD_UI_SW
static const GUID DCOMP_IID_Device =
    { 0xC37EA93Au, 0xE7AAu, 0x450Du, { 0xB1u, 0x6Fu, 0x97u, 0x46u, 0xCBu, 0x04u, 0x07u, 0xF3u } };

STDAPI DCompositionCreateDevice(IUnknown *dxgiDevice, REFIID iid, void **dcompositionDevice);
#endif

// -----------------------------------------------------------------------------
// Optional dynamic DPI & Shcore helpers (graceful on older Windows builds)
// -----------------------------------------------------------------------------
typedef HRESULT (WINAPI *PFN_GetDpiForMonitor)(HMONITOR, int, UINT *, UINT *);

static INIT_ONCE            g_win_init_once = INIT_ONCE_STATIC_INIT;
static PFN_GetDpiForMonitor g_get_dpi_for_monitor = NULL;
static LARGE_INTEGER        g_qpc_freq = { 0 };
static bool                 g_wndclass_ready = false;

static LRESULT CALLBACK blood_win_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);

static BOOL CALLBACK win_global_init_cb(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once; (void)param; (void)ctx;
    (void)QueryPerformanceFrequency(&g_qpc_freq);
    (void)SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    HMODULE shcore = LoadLibraryW(L"shcore.dll");
    if (shcore) {
        g_get_dpi_for_monitor = (PFN_GetDpiForMonitor)(void *)GetProcAddress(shcore, "GetDpiForMonitor");
    }
    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    // Deliver repeated client clicks as WM_*BUTTONDOWN (EV_DOWN) rather than WM_*BUTTONDBLCLK.
    wc.style = CS_HREDRAW | CS_VREDRAW;
    wc.lpfnWndProc = blood_win_wndproc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = NULL; // Managed per-window in WM_SETCURSOR
#ifdef BLOOD_UI_SW
    // Software GDI DIB path: WM_ERASEBKGND returns 1; black stock brush avoids any white flash.
    wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
#else
    wc.hbrBackground = NULL; // Avoid white GDI flash before first D3D12 frame
#endif
    wc.lpszClassName = L"BloodUiWindowClass";
    ATOM a = RegisterClassExW(&wc);
    g_wndclass_ready = (a != 0) || (GetLastError() == ERROR_CLASS_ALREADY_EXISTS);
    return TRUE;
}

static void ensure_win_init(void) {
    InitOnceExecuteOnce(&g_win_init_once, win_global_init_cb, NULL, NULL);
}

static uint64_t mono_ns(void) {
    ensure_win_init();
    LARGE_INTEGER now = { 0 };
    if (!QueryPerformanceCounter(&now) || g_qpc_freq.QuadPart <= 0) return 0uLL;
    uint64_t ticks = (uint64_t)now.QuadPart;
    uint64_t freq = (uint64_t)g_qpc_freq.QuadPart;
    uint64_t sec = ticks / freq;
    uint64_t rem = ticks % freq;
    return sec * 1000000000uLL + (rem * 1000000000uLL) / freq;
}

// Optional TM_PROFILE=1 startup timing (zero output when unset).
static bool profile_enabled(void) {
    static int cached = -1;
    if (cached < 0) {
        char buf[8];
        DWORD n = GetEnvironmentVariableA("TM_PROFILE", buf, (DWORD)sizeof(buf));
        cached = (n > 0u && n < (DWORD)sizeof(buf) && buf[0] == '1') ? 1 : 0;
    }
    return cached == 1;
}

static uint64_t prof_us(void) {
    LARGE_INTEGER now = { 0 };
    LARGE_INTEGER freq = g_qpc_freq;
    if (freq.QuadPart <= 0 || !QueryPerformanceCounter(&now)) return 0uLL;
    uint64_t ticks = (uint64_t)now.QuadPart;
    uint64_t f = (uint64_t)freq.QuadPart;
    uint64_t sec = ticks / f;
    uint64_t rem = ticks % f;
    return sec * 1000000uLL + (rem * 1000000uLL) / f;
}

static void prof_mark(const char *label, uint64_t t0, uint64_t *last) {
    uint64_t now = prof_us();
    fprintf(stderr, "[profile] %-20s +%6llu us  (t+%6llu us)\n",
        label, (unsigned long long)(now - *last), (unsigned long long)(now - t0));
    *last = now;
}

static bool win_system_prefers_dark(void) {
    HKEY key = NULL;
    if (RegOpenKeyExW(
        HKEY_CURRENT_USER,
        L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
        0u, KEY_READ, &key
    ) != ERROR_SUCCESS || !key) {
        return true;
    }
    DWORD val = 0u;
    DWORD sz = sizeof(val);
    DWORD type = 0u;
    LSTATUS st = RegQueryValueExW(key, L"AppsUseLightTheme", NULL, &type, (LPBYTE)&val, &sz);
    RegCloseKey(key);
    if (st != ERROR_SUCCESS || type != REG_DWORD) return true;
    return val == 0u;
}

static float monitor_dpi_scale(HMONITOR mon, HWND fallback_hwnd) {
    if (mon && g_get_dpi_for_monitor) {
        UINT dx = 96u, dy = 96u;
        // MDT_EFFECTIVE_DPI == 0
        if (SUCCEEDED(g_get_dpi_for_monitor(mon, 0, &dx, &dy)) && dx >= 48u) {
            return (float)dx / 96.0f;
        }
    }
    if (fallback_hwnd) {
        UINT dpi = GetDpiForWindow(fallback_hwnd);
        if (dpi >= 48u) return (float)dpi / 96.0f;
    }
    return 1.0f;
}

// -----------------------------------------------------------------------------
// Shell state & 16-slot ABA-safe handle table
// -----------------------------------------------------------------------------
typedef struct WinHotkeySlot {
    bool     used;
    uint32_t id;
} WinHotkeySlot;

typedef struct WinShell {
    SRWLOCK           mu;
    uint64_t          self_handle;
    HWND              hwnd;
    HANDLE            wake_event;
    bool              wake_signaled;
    atomic_bool       closing;
    atomic_bool       wake_pending;

    // Surface & GPU
    bool              headless;
    bool              headless_daemon;
    bool              custom_headless;
    bool              prefer_warp;
    bool              hidden;
    bool              is_panel;
    bool              is_overlay;
    bool              no_key;
    bool              ignores_mouse;
    bool              uses_dcomp;
    bool              resizing_programmatic;
    bool              fullscreen;
    bool              screen_share_private;
    bool              mouse_tracked;
    bool              focused;
    bool              has_origin;

    uint32_t          w_pt;
    uint32_t          h_pt;
    float             min_w_pt;
    float             min_h_pt;
    float             scale;    // Monitor DPI scale (dpi / 96.0f)
    float             ui_scale; // User logical UI scale (0.75..1.60)
    float             win_x;
    float             win_y;
    WINDOWPLACEMENT   saved_placement;
    DWORD             saved_style;
    HCURSOR           hcursor;
    uint32_t          last_mods;
    uint16_t          pending_high_surrogate;
    char              title[256];

    // DirectComposition & D3D12
    BloodDCompDevice *dcomp_dev;
    BloodDCompTarget *dcomp_target;
    BloodDCompVisual *dcomp_visual;
    void             *bound_swapchain;
    uint64_t          bound_swapchain_gen;
    UiGpu            *gpu;
    UiWinA11y        *a11y;
    bool              com_init;

    // Animation, live --frames limit & headless script
    bool              animating;
    uint64_t          next_tick_ns;
    int               script_step;
    int               script_len;
    int               live_frame_limit;
    uint32_t          live_frames_presented;
    bool              live_quit_sent;
    char              png_buf[4096];
    const char       *png_path;
    uint32_t          last_quads;
    uint32_t          last_runs;
    uint32_t          last_strokes;
    uint32_t          last_images;
    uint32_t          paint_n;
    uint32_t          relayout_n;
    uint32_t          rebuild_n;
    uint64_t          gpu_us[BENCH_MAX];
    uint32_t          gpu_n;
    uint64_t          prof_open_us;
    bool              prof_first_present;
    bool              pending_show;
    uint32_t          cloaked_frames;

    // Hotkeys
    WinHotkeySlot     hotkeys[MAX_HOTKEYS];

    // Event inbox (coalescing ring)
    HostEvent         inbox[INBOX_CAP];
    uint32_t          head;
    uint32_t          tail;

    // IMM32 IME staging
    UiImeCursor       ime_cursor;
    char              ime_preedit[UI_IME_BUF_CAP];
    uint32_t          ime_preedit_len;
    UiImeCommitQueue  ime_commits;
} WinShell;

static UiHostTable g_shells = UI_HOST_TABLE_INIT;

#define BORROW_SHELL(var, host) UI_HOST_BORROW(WinShell, var, &g_shells, (host))

static _Thread_local bool          tl_win_in_live_cb = false;
static _Thread_local UiLiveEventFn tl_win_live_fn = NULL;
static _Thread_local uint64_t      tl_win_live_ctx = 0uLL;
static _Thread_local uint64_t      tl_win_live_host = 0uLL;

// -----------------------------------------------------------------------------
// Inbox, wake & geometry helpers
// -----------------------------------------------------------------------------
static float ui_scale_of(const WinShell *s) {
    return (s && s->ui_scale > 0.0f) ? s->ui_scale : 1.0f;
}

static float effective_scale(const WinShell *s) {
    static float g_scale_override = -1.0f;
    if (g_scale_override < 0.0f) {
        wchar_t buf[32];
        DWORD n = GetEnvironmentVariableW(L"TASKMGR_SCALE", buf, (DWORD)(sizeof(buf) / sizeof(buf[0])));
        float v = 0.0f;
        if (n > 0u && n < (DWORD)(sizeof(buf) / sizeof(buf[0]))) {
            v = wcstof(buf, NULL);
            if (!(v > 0.0f) || !isfinite(v)) v = 0.0f;
            else if (v < 0.75f) v = 0.75f;
            else if (v > 3.0f) v = 3.0f;
        }
        g_scale_override = v;
    }
    float bs = (s && s->scale > 0.0f) ? s->scale : 1.0f;
    float es = bs * ui_scale_of(s);
    if (g_scale_override > 0.0f) es = g_scale_override * ui_scale_of(s);
    return es < 0.5f ? 0.5f : (es > 4.0f ? 4.0f : es);
}

static int32_t clamp_fp16(double v) {
    if (!isfinite(v)) return 0;
    double scaled = v * 16.0;
    if (scaled < -160000000.0) return -160000000;
    if (scaled > 160000000.0) return 160000000;
    return (int32_t)llround(scaled);
}

static float clamp_min_dim_pt(float v) {
    if (!(v > 0.0f)) return 0.0f;
    return v > 16384.0f ? 16384.0f : v;
}

static bool push_locked(WinShell *s, HostEvent ev) {
    if (s->head != s->tail) {
        uint32_t last = (s->tail + INBOX_CAP - 1u) % INBOX_CAP;
        HostEvent *prev = &s->inbox[last];
        if (ev.kind == EV_RESIZE && prev->kind == EV_RESIZE && prev->mods == ev.mods) {
            prev->a = ev.a;
            prev->b = ev.b;
            prev->t_ns = ev.t_ns;
            return true;
        }
        if (ev.kind == EV_MOVE && prev->kind == EV_MOVE && prev->mods == ev.mods) {
            prev->a = ev.a;
            prev->b = ev.b;
            prev->t_ns = ev.t_ns;
            return true;
        }
        if (ev.kind == EV_TICK
            && prev->kind == EV_TICK && prev->mods == ev.mods && prev->a == ev.a && prev->b == ev.b) {
            prev->t_ns = ev.t_ns;
            return true;
        }
    }
    uint32_t next = (s->tail + 1u) % INBOX_CAP;
    if (next == s->head) return false;
    s->inbox[s->tail] = ev;
    s->tail = next;
    return true;
}

static bool push_event_shell(WinShell *s, HostEvent ev) {
    AcquireSRWLockExclusive(&s->mu);
    bool ok = push_locked(s, ev);
    ReleaseSRWLockExclusive(&s->mu);
    return ok;
}

static void signal_wake_post_hwnd(WinShell *s) {
    if (!s || !s->hwnd) return;
    if (!atomic_exchange_explicit(&s->wake_pending, true, memory_order_acq_rel)) {
        if (!PostMessageW(s->hwnd, WM_APP_WAKE, 0u, 0)) {
            atomic_store_explicit(&s->wake_pending, false, memory_order_release);
        }
    }
}

static void signal_wake(WinShell *s) {
    if (!s) return;
    AcquireSRWLockExclusive(&s->mu);
    s->wake_signaled = true;
    if (s->wake_event) (void)SetEvent(s->wake_event);
    ReleaseSRWLockExclusive(&s->mu);
    signal_wake_post_hwnd(s);
}

static void wake_shell_for_close(void *ptr) {
    WinShell *s = (WinShell *)ptr;
    if (!s) return;
    atomic_store_explicit(&s->closing, true, memory_order_release);
    if (s->wake_event) (void)SetEvent(s->wake_event);
    if (s->hwnd) (void)PostMessageW(s->hwnd, WM_APP_WAKE, 0u, 0);
}

static void on_a11y_action(void *ctx, uint32_t action, uint64_t node_id) {
    WinShell *s = (WinShell *)ctx;
    if (!s) return;
    HostEvent ev = {
        .kind = UI_EV_A11Y_ACTION,
        .mods = action,
        .a = (int32_t)(uint32_t)(node_id & 0xFFFFFFFFuLL),
        .b = (int32_t)(uint32_t)(node_id >> 32),
        .t_ns = mono_ns(),
    };
    AcquireSRWLockExclusive(&s->mu);
    bool ok = push_locked(s, ev);
    if (ok && s->wake_event) (void)SetEvent(s->wake_event);
    ReleaseSRWLockExclusive(&s->mu);
    if (ok) signal_wake_post_hwnd(s);
}

// -----------------------------------------------------------------------------
// Keyboard, Modifier & Surrogate-Pair Decoding
// -----------------------------------------------------------------------------
static bool win_is_altgr(void) {
    return ((GetKeyState(VK_CONTROL) & 0x8000) != 0) && ((GetKeyState(VK_RMENU) & 0x8000) != 0);
}

static uint32_t win_current_mods(void) {
    uint32_t m = 0u;
    if ((GetKeyState(VK_CONTROL) & 0x8000) != 0) m |= UI_MOD_CMD;
    if ((GetKeyState(VK_SHIFT) & 0x8000) != 0)   m |= UI_MOD_SHIFT;
    if ((GetKeyState(VK_MENU) & 0x8000) != 0)    m |= UI_MOD_OPT;
    if (((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) != 0) m |= UI_MOD_CTRL;
    return m;
}

bool ui_win_should_accept_char(uint32_t mods, bool is_altgr) {
    if (is_altgr) return true;
    return (mods & (UI_MOD_CMD | UI_MOD_CTRL)) == 0u;
}

int32_t ui_win_vk_to_key(uint32_t vk) {
    switch (vk) {
        case VK_TAB:    return UI_KEY_TAB;
        case VK_RETURN: return UI_KEY_ENTER;
        case VK_ESCAPE: return UI_KEY_ESCAPE;
        case VK_SPACE:  return UI_KEY_SPACE;
        case VK_BACK:   return UI_KEY_BACKSPACE;
        case VK_UP:     return UI_KEY_UP;
        case VK_DOWN:   return UI_KEY_DOWN;
        case VK_LEFT:   return UI_KEY_LEFT;
        case VK_RIGHT:  return UI_KEY_RIGHT;
        case VK_DELETE: return UI_KEY_DELETE;
        case VK_HOME:   return UI_KEY_HOME;
        case VK_END:    return UI_KEY_END;
        case VK_PRIOR:  return UI_KEY_PAGE_UP;
        case VK_NEXT:   return UI_KEY_PAGE_DOWN;
        default:        return 0;
    }
}

uint32_t ui_win_decode_wm_char(uint16_t *pending_high, uint32_t wparam) {
    if (!pending_high) return 0u;
    if (wparam <= 0xFFFFu) {
        uint16_t u = (uint16_t)wparam;
        if (IS_HIGH_SURROGATE(u)) {
            *pending_high = u;
            return 0u;
        }
        if (IS_LOW_SURROGATE(u)) {
            uint16_t hi = *pending_high;
            *pending_high = 0u;
            if (hi == 0u) return 0u;
            return 0x10000u + (((uint32_t)(hi - 0xD800u) << 10) | (uint32_t)(u - 0xDC00u));
        }
        *pending_high = 0u;
        if (u > 0x20u && u != 0x7Fu && (u < 0xF700u || u > 0xF8FFu)) return (uint32_t)u;
        return 0u;
    }
    *pending_high = 0u;
    if (wparam > 0x20u && wparam <= 0x10FFFFu && !(wparam >= 0xD800u && wparam <= 0xDFFFu)
        && wparam != 0x7Fu && (wparam < 0xF700u || wparam > 0xF8FFu)) {
        return wparam;
    }
    return 0u;
}

static void maybe_push_mods(WinShell *s, uint32_t cur_mods, uint64_t ts) {
    if (s->last_mods != cur_mods) {
        s->last_mods = cur_mods;
        (void)push_event_shell(s, (HostEvent){ .kind = UI_EV_MODS, .mods = cur_mods, .t_ns = ts });
    }
}

// -----------------------------------------------------------------------------
// Win32 Clipboard UTF-8 <-> UTF-16 (CF_UNICODETEXT)
// -----------------------------------------------------------------------------
bool ui_win_clipboard_set_utf8(uint64_t host, const uint8_t *utf8, uint64_t len) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->hwnd) return false;
    if (!utf8 && len > 0uLL) return false;
    if (len > (uint64_t)INT32_MAX) return false;
    size_t valid = len > 0uLL ? ui_utf8_clamp(utf8, (size_t)len, (size_t)len) : 0u;
    int wlen = valid > 0u ? MultiByteToWideChar(CP_UTF8, 0u, (const char *)utf8, (int)valid, NULL, 0) : 0;
    if (valid > 0u && wlen <= 0) return false;

    HGLOBAL hmem = GlobalAlloc(GMEM_MOVEABLE, ((size_t)wlen + 1u) * sizeof(wchar_t));
    if (!hmem) return false;
    wchar_t *dst = (wchar_t *)GlobalLock(hmem);
    if (!dst) {
        GlobalFree(hmem);
        return false;
    }
    if (wlen > 0) {
        int written = MultiByteToWideChar(CP_UTF8, 0u, (const char *)utf8, (int)valid, dst, wlen);
        if (written <= 0) {
            GlobalUnlock(hmem);
            GlobalFree(hmem);
            return false;
        }
        dst[written] = L'\0';
    } else {
        dst[0] = L'\0';
    }
    GlobalUnlock(hmem);

    if (!OpenClipboard(s->hwnd)) {
        GlobalFree(hmem);
        return false;
    }
    bool ok = false;
    if (EmptyClipboard() && SetClipboardData(CF_UNICODETEXT, hmem) != NULL) {
        ok = true; // OS owns hmem now
    } else {
        GlobalFree(hmem);
    }
    CloseClipboard();
    return ok;
}

uint64_t ui_win_clipboard_get_utf8(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->hwnd) return 0uLL;
    if (!OpenClipboard(s->hwnd)) return 0uLL;
    uint64_t result = 0uLL;
    HANDLE hdata = GetClipboardData(CF_UNICODETEXT);
    if (hdata) {
        SIZE_T gbytes = GlobalSize(hdata);
        size_t max_wchars = (size_t)(gbytes / sizeof(wchar_t));
        const wchar_t *src = max_wchars > 0u ? (const wchar_t *)GlobalLock(hdata) : NULL;
        if (src) {
            size_t wlen = wcsnlen(src, max_wchars);
            if (wlen > 0u && wlen <= (size_t)INT32_MAX) {
                int need = WideCharToMultiByte(CP_UTF8, 0u, src, (int)wlen, NULL, 0, NULL, NULL);
                if (need > 0) {
                    if (!out || out_cap == 0uLL) {
                        result = (uint64_t)need;
                    } else if ((uint64_t)need <= out_cap) {
                        int got = WideCharToMultiByte(CP_UTF8, 0u, src, (int)wlen, (char *)out, need, NULL, NULL);
                        if (got > 0) {
                            result = (uint64_t)got;
                            if (result < out_cap) out[result] = 0u;
                        }
                    } else {
                        // Truncate cleanly on a UTF-8 scalar boundary.
                        char *tmp = malloc((size_t)need);
                        if (tmp) {
                            int got = WideCharToMultiByte(CP_UTF8, 0u, src, (int)wlen, tmp, need, NULL, NULL);
                            if (got > 0) {
                                size_t clamped = ui_utf8_clamp((const uint8_t *)tmp, (size_t)got, (size_t)out_cap);
                                if (clamped > 0u) memcpy(out, tmp, clamped);
                                if (clamped < (size_t)out_cap) out[clamped] = 0u;
                                result = (uint64_t)clamped;
                            }
                            free(tmp);
                        }
                    }
                }
            }
            GlobalUnlock(hdata);
        }
    }
    CloseClipboard();
    return result;
}

// -----------------------------------------------------------------------------
// DWM, DirectComposition & IMM32 helpers
// -----------------------------------------------------------------------------
static void apply_dwm_attributes(WinShell *s) {
    if (!s || s->headless || !s->hwnd) return;
    BOOL dark = win_system_prefers_dark() ? TRUE : FALSE;
    (void)DwmSetWindowAttribute(s->hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof(dark));

    int backdrop = s->is_overlay ? DWMSBT_NONE : DWMSBT_MAINWINDOW;
    (void)DwmSetWindowAttribute(s->hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, sizeof(backdrop));
#ifdef BLOOD_UI_SW
    if (!s->is_overlay) {
        // Software GDI DIB path: alpha=0 pixels reveal DWM Mica; extend the Mica frame across
        // the entire window and disable any caption tint (DWMWA_COLOR_NONE = 0xFFFFFFFE).
        COLORREF caption = (COLORREF)0xFFFFFFFEu;
        (void)DwmSetWindowAttribute(s->hwnd, DWMWA_CAPTION_COLOR, &caption, sizeof(caption));
        MARGINS m = { -1, -1, -1, -1 };
        (void)DwmExtendFrameIntoClientArea(s->hwnd, &m);
    }
#endif
}

static bool sync_dcomp_swapchain(WinShell *s) {
    if (!s || !s->uses_dcomp || !s->dcomp_dev || !s->dcomp_visual || !s->gpu) return false;
    void *sc = ui_gpu_swapchain(s->gpu);
    uint64_t gen = ui_gpu_swapchain_gen(s->gpu);
    if (!sc || gen == 0uLL) return false;
    if (sc == s->bound_swapchain && gen == s->bound_swapchain_gen) return true;
    HRESULT hr = s->dcomp_visual->lpVtbl->SetContent(s->dcomp_visual, (IUnknown *)sc);
    if (FAILED(hr)) return false;
    hr = s->dcomp_dev->lpVtbl->Commit(s->dcomp_dev);
    if (FAILED(hr)) return false;
    s->bound_swapchain = sc;
    s->bound_swapchain_gen = gen;
    return true;
}

static void sync_ime_windows(WinShell *s) {
    if (!s || s->headless || !s->hwnd) return;
    UiImeCursor cur;
    AcquireSRWLockShared(&s->mu);
    cur = s->ime_cursor;
    ReleaseSRWLockShared(&s->mu);
    if (cur.active == 0u) return;

    HIMC himc = ImmGetContext(s->hwnd);
    if (!himc) return;
    float es = effective_scale(s);
    LONG px = (LONG)llround((double)cur.x * (double)es);
    LONG py = (LONG)llround((double)cur.y * (double)es);
    LONG pw = (LONG)llround((double)(cur.w > 1.0f ? cur.w : 1.0f) * (double)es);
    LONG ph = (LONG)llround((double)(cur.h > 1.0f ? cur.h : 16.0f) * (double)es);

    COMPOSITIONFORM cf;
    memset(&cf, 0, sizeof(cf));
    cf.dwStyle = CFS_POINT;
    cf.ptCurrentPos.x = px;
    cf.ptCurrentPos.y = py;
    (void)ImmSetCompositionWindow(himc, &cf);

    CANDIDATEFORM cand;
    memset(&cand, 0, sizeof(cand));
    cand.dwIndex = 0u;
    cand.dwStyle = CFS_EXCLUDE;
    cand.ptCurrentPos.x = px;
    cand.ptCurrentPos.y = py + ph;
    cand.rcArea.left = px;
    cand.rcArea.top = py;
    cand.rcArea.right = px + pw;
    cand.rcArea.bottom = py + ph;
    (void)ImmSetCandidateWindow(himc, &cand);

    ImmReleaseContext(s->hwnd, himc);
}

static void handle_ime_composition(WinShell *s, LPARAM lp) {
    if (!s || !s->hwnd) return;
    HIMC himc = ImmGetContext(s->hwnd);
    if (!himc) return;
    uint64_t ts = mono_ns();

    if ((lp & GCS_RESULTSTR) != 0) {
        LONG bytes = ImmGetCompositionStringW(himc, GCS_RESULTSTR, NULL, 0u);
        if (bytes > 0) {
            size_t wcount = (size_t)bytes / sizeof(wchar_t);
            wchar_t *wbuf = calloc(wcount + 1u, sizeof(wchar_t));
            if (wbuf) {
                LONG got_b = ImmGetCompositionStringW(himc, GCS_RESULTSTR, wbuf, (DWORD)bytes);
                if (got_b > 0) {
                    int wc = (int)((size_t)got_b / sizeof(wchar_t));
                    int need = WideCharToMultiByte(CP_UTF8, 0u, wbuf, wc, NULL, 0, NULL, NULL);
                    if (need > 0) {
                        uint8_t *u8 = malloc((size_t)need);
                        if (u8) {
                            int n8 = WideCharToMultiByte(CP_UTF8, 0u, wbuf, wc, (char *)u8, need, NULL, NULL);
                            if (n8 > 0) {
                                AcquireSRWLockExclusive(&s->mu);
                                bool composed = s->ime_preedit_len > 0u;
                                uint32_t queued = ui_ime_commit_queue_push(&s->ime_commits, u8, (size_t)n8);
                                if (queued > 0u) {
                                    int32_t first = (int32_t)ui_utf8_first_scalar(u8, queued);
                                    if (!push_locked(s, (HostEvent){
                                        .kind = UI_EV_COMMIT,
                                        .mods = composed ? UI_COMMIT_COMPOSED : 0u,
                                        .a = (int32_t)queued,
                                        .b = first,
                                        .t_ns = ts,
                                    })) {
                                        ui_ime_commit_queue_unpush(&s->ime_commits);
                                    }
                                }
                                s->ime_preedit_len = 0u;
                                s->ime_preedit[0] = '\0';
                                ReleaseSRWLockExclusive(&s->mu);
                            }
                            free(u8);
                        }
                    }
                }
                free(wbuf);
            }
        }
    }

    if ((lp & GCS_COMPSTR) != 0) {
        LONG bytes = ImmGetCompositionStringW(himc, GCS_COMPSTR, NULL, 0u);
        uint32_t pre_len = 0u;
        uint32_t byte_cur = 0u;
        if (bytes > 0) {
            size_t wcount = (size_t)bytes / sizeof(wchar_t);
            wchar_t *wbuf = calloc(wcount + 1u, sizeof(wchar_t));
            if (wbuf) {
                LONG got_b = ImmGetCompositionStringW(himc, GCS_COMPSTR, wbuf, (DWORD)bytes);
                if (got_b > 0) {
                    int wc = (int)((size_t)got_b / sizeof(wchar_t));
                    int need = WideCharToMultiByte(CP_UTF8, 0u, wbuf, wc, NULL, 0, NULL, NULL);
                    if (need > 0) {
                        uint8_t *u8 = malloc((size_t)need);
                        if (u8) {
                            int n8 = WideCharToMultiByte(CP_UTF8, 0u, wbuf, wc, (char *)u8, need, NULL, NULL);
                            if (n8 > 0) {
                                size_t clamped = ui_utf8_clamp(u8, (size_t)n8, UI_IME_BUF_CAP - 1u);
                                AcquireSRWLockExclusive(&s->mu);
                                if (clamped > 0u) memcpy(s->ime_preedit, u8, clamped);
                                s->ime_preedit[clamped] = '\0';
                                s->ime_preedit_len = (uint32_t)clamped;
                                pre_len = s->ime_preedit_len;
                                ReleaseSRWLockExclusive(&s->mu);

                                if ((lp & GCS_CURSORPOS) != 0) {
                                    LONG wcur = ImmGetCompositionStringW(himc, GCS_CURSORPOS, NULL, 0u);
                                    if (wcur > 0) {
                                        int cwc = (int)(wcur > (LONG)wc ? wc : (int)wcur);
                                        int cb = WideCharToMultiByte(CP_UTF8, 0u, wbuf, cwc, NULL, 0, NULL, NULL);
                                        if (cb > 0) {
                                            byte_cur = (uint32_t)cb > pre_len ? pre_len : (uint32_t)cb;
                                        }
                                    }
                                } else {
                                    byte_cur = pre_len;
                                }
                            }
                            free(u8);
                        }
                    }
                }
                free(wbuf);
            }
        } else {
            AcquireSRWLockExclusive(&s->mu);
            s->ime_preedit_len = 0u;
            s->ime_preedit[0] = '\0';
            ReleaseSRWLockExclusive(&s->mu);
        }
        (void)push_event_shell(s, (HostEvent){
            .kind = UI_EV_PREEDIT,
            .mods = pre_len,
            .a = (int32_t)byte_cur,
            .b = (int32_t)byte_cur,
            .t_ns = ts,
        });
    }

    ImmReleaseContext(s->hwnd, himc);
}

static uint64_t toggle_fullscreen_shell(WinShell *s) {
    if (!s || s->headless || s->is_panel || !s->hwnd) return 0uLL;
    if (!s->fullscreen) {
        s->saved_style = (DWORD)GetWindowLongPtrW(s->hwnd, GWL_STYLE);
        s->saved_placement.length = sizeof(WINDOWPLACEMENT);
        (void)GetWindowPlacement(s->hwnd, &s->saved_placement);
        HMONITOR mon = MonitorFromWindow(s->hwnd, MONITOR_DEFAULTTONEAREST);
        MONITORINFO mi;
        memset(&mi, 0, sizeof(mi));
        mi.cbSize = sizeof(mi);
        if (!GetMonitorInfoW(mon, &mi)) return 0uLL;
        SetWindowLongPtrW(s->hwnd, GWL_STYLE, (LONG_PTR)(s->saved_style & ~(DWORD)WS_OVERLAPPEDWINDOW));
        SetWindowPos(
            s->hwnd, HWND_TOP,
            mi.rcMonitor.left, mi.rcMonitor.top,
            mi.rcMonitor.right - mi.rcMonitor.left,
            mi.rcMonitor.bottom - mi.rcMonitor.top,
            SWP_NOOWNERZORDER | SWP_FRAMECHANGED
        );
        s->fullscreen = true;
    } else {
        SetWindowLongPtrW(s->hwnd, GWL_STYLE, (LONG_PTR)s->saved_style);
        (void)SetWindowPlacement(s->hwnd, &s->saved_placement);
        SetWindowPos(
            s->hwnd, NULL, 0, 0, 0, 0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED
        );
        s->fullscreen = false;
    }
    return 1uLL;
}

static void resize_gpu_for_shell(WinShell *s) {
    if (!s || !s->gpu) return;
    (void)ui_gpu_resize(s->gpu, s->w_pt, s->h_pt, effective_scale(s));
    (void)sync_dcomp_swapchain(s);
}

static void resize_hwnd_for_shell(WinShell *s) {
    if (!s || s->headless || !s->hwnd) return;
    float es = effective_scale(s);
    RECT rc = {
        0, 0,
        (LONG)llround((double)s->w_pt * (double)es),
        (LONG)llround((double)s->h_pt * (double)es),
    };
    DWORD style = (DWORD)GetWindowLongPtrW(s->hwnd, GWL_STYLE);
    DWORD ex_style = (DWORD)GetWindowLongPtrW(s->hwnd, GWL_EXSTYLE);
    UINT dpi = GetDpiForWindow(s->hwnd);
    if (dpi < 48u) dpi = 96u;
    (void)AdjustWindowRectExForDpi(&rc, style, FALSE, ex_style, dpi);
    s->resizing_programmatic = true;
    SetWindowPos(s->hwnd, NULL, 0, 0, rc.right - rc.left, rc.bottom - rc.top, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    s->resizing_programmatic = false;
}

// -----------------------------------------------------------------------------
// Win32 Window Procedure
// -----------------------------------------------------------------------------
static LRESULT CALLBACK blood_win_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == WM_NCCREATE) {
        const CREATESTRUCTW *cs = (const CREATESTRUCTW *)lp;
        if (cs && cs->lpCreateParams) {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, (LONG_PTR)cs->lpCreateParams);
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }

    WinShell *s = (WinShell *)(uintptr_t)GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if (!s || atomic_load_explicit(&s->closing, memory_order_acquire)) {
        return DefWindowProcW(hwnd, msg, wp, lp);
    }

    switch (msg) {
        case WM_APP_WAKE:
            atomic_store_explicit(&s->wake_pending, false, memory_order_release);
            return 0;

#ifdef BLOOD_UI_SW
        case WM_ERASEBKGND:
            return 1;

        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            if (s && s->gpu && !s->headless) {
                ui_gpu_paint_hwnd(s->gpu, (void *)hdc,
                                  ps.rcPaint.left, ps.rcPaint.top,
                                  ps.rcPaint.right - ps.rcPaint.left,
                                  ps.rcPaint.bottom - ps.rcPaint.top);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
#endif

        case WM_CLOSE:
            (void)push_event_shell(s, (HostEvent){ .kind = EV_QUIT, .t_ns = mono_ns() });
            return 0;

        case WM_NCHITTEST:
            if (s->ignores_mouse) return HTTRANSPARENT;
            return DefWindowProcW(hwnd, msg, wp, lp);

        case WM_SYSCOMMAND:
            // Suppress menu-less Alt modal freeze while preserving Alt+Space (system menu) and Alt+F4.
            if ((wp & 0xFFF0u) == SC_KEYMENU && lp != (LPARAM)L' ') {
                return 0;
            }
            return DefWindowProcW(hwnd, msg, wp, lp);

        case WM_MENUCHAR:
            // Suppress default Windows warning beep for menu-less Alt+key combinations.
            return MAKELRESULT(0, MNC_CLOSE);

        case WM_GETOBJECT:
            if ((long)lp == -25L && s->a11y) {
                return (LRESULT)ui_win_a11y_handle_get_object(s->a11y, hwnd, (uintptr_t)wp, (intptr_t)lp);
            }
            return DefWindowProcW(hwnd, msg, wp, lp);

        case WM_SETCURSOR:
            if (LOWORD(lp) == HTCLIENT) {
                SetCursor(s->hcursor ? s->hcursor : LoadCursorW(NULL, IDC_ARROW));
                return TRUE;
            }
            return DefWindowProcW(hwnd, msg, wp, lp);

        case WM_GETMINMAXINFO: {
            if (s->min_w_pt > 0.0f || s->min_h_pt > 0.0f) {
                MINMAXINFO *mmi = (MINMAXINFO *)lp;
                float es = effective_scale(s);
                RECT rc = {
                    0, 0,
                    (LONG)llround((double)s->min_w_pt * (double)es),
                    (LONG)llround((double)s->min_h_pt * (double)es),
                };
                DWORD style = (DWORD)GetWindowLongPtrW(hwnd, GWL_STYLE);
                DWORD ex_style = (DWORD)GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
                UINT dpi = GetDpiForWindow(hwnd);
                if (dpi < 48u) dpi = 96u;
                (void)AdjustWindowRectExForDpi(&rc, style, FALSE, ex_style, dpi);
                if (s->min_w_pt > 0.0f) mmi->ptMinTrackSize.x = rc.right - rc.left;
                if (s->min_h_pt > 0.0f) mmi->ptMinTrackSize.y = rc.bottom - rc.top;
                return 0;
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }

        case WM_DPICHANGED: {
            UINT new_dpi = HIWORD(wp);
            if (new_dpi >= 48u) s->scale = (float)new_dpi / 96.0f;
            if (s->a11y) ui_win_a11y_set_scale(s->a11y, s->scale, ui_scale_of(s));
            const RECT *suggested = (const RECT *)lp;
            if (suggested) {
                s->resizing_programmatic = true;
                SetWindowPos(
                    hwnd, NULL,
                    suggested->left, suggested->top,
                    suggested->right - suggested->left,
                    suggested->bottom - suggested->top,
                    SWP_NOZORDER | SWP_NOACTIVATE
                );
                s->resizing_programmatic = false;
            }
            RECT cr = { 0 };
            if (GetClientRect(hwnd, &cr) && cr.right > cr.left && cr.bottom > cr.top) {
                float es = effective_scale(s);
                uint32_t nw = (uint32_t)lroundf((float)(cr.right - cr.left) / es);
                uint32_t nh = (uint32_t)lroundf((float)(cr.bottom - cr.top) / es);
                if (nw < 1u) nw = 1u;
                if (nh < 1u) nh = 1u;
                s->w_pt = nw;
                s->h_pt = nh;
                resize_gpu_for_shell(s);
                (void)push_event_shell(s, (HostEvent){
                    .kind = EV_RESIZE,
                    .a = (int32_t)(nw * 16u),
                    .b = (int32_t)(nh * 16u),
                    .t_ns = mono_ns(),
                });
            }
            return 0;
        }

        case WM_SHOWWINDOW:
            if (lp == 0) s->hidden = (wp == FALSE);
            return DefWindowProcW(hwnd, msg, wp, lp);

        case WM_SIZE: {
            if (wp == SIZE_MINIMIZED) return 0;
            uint32_t px_w = (uint32_t)LOWORD(lp);
            uint32_t px_h = (uint32_t)HIWORD(lp);
            if (px_w == 0u || px_h == 0u) return 0;
            float es = effective_scale(s);
            uint32_t nw = (uint32_t)lroundf((float)px_w / es);
            uint32_t nh = (uint32_t)lroundf((float)px_h / es);
            if (nw < 1u) nw = 1u;
            if (nh < 1u) nh = 1u;
            if (nw > 16384u) nw = 16384u;
            if (nh > 16384u) nh = 16384u;
            s->w_pt = nw;
            s->h_pt = nh;
            resize_gpu_for_shell(s);
            if (!s->resizing_programmatic) {
                HostEvent ev = {
                    .kind = EV_RESIZE,
                    .a = (int32_t)(nw * 16u),
                    .b = (int32_t)(nh * 16u),
                    .t_ns = mono_ns(),
                };
                if (tl_win_live_fn && !tl_win_in_live_cb && tl_win_live_host == s->self_handle &&
                    s->self_handle != 0uLL && !atomic_load_explicit(&s->closing, memory_order_acquire)) {
                    tl_win_in_live_cb = true;
                    uint64_t handled = tl_win_live_fn(s->self_handle, &ev, tl_win_live_ctx);
                    tl_win_in_live_cb = false;
                    if (handled != 0uLL || atomic_load_explicit(&s->closing, memory_order_acquire)) return 0;
                }
                (void)push_event_shell(s, ev);
            }
            return 0;
        }

        case WM_SETTINGCHANGE:
#ifdef BLOOD_UI_SW
            ui_gpu_refresh_cleartype();
#endif
            if (lp != 0 && wcscmp((const wchar_t *)lp, L"ImmersiveColorSet") == 0) {
                apply_dwm_attributes(s);
            }
            return 0;

        case WM_SETFOCUS:
            if (!s->focused) {
                s->focused = true;
                (void)push_event_shell(s, (HostEvent){ .kind = UI_EV_FOCUS, .t_ns = mono_ns() });
            }
            return 0;

        case WM_KILLFOCUS:
            s->pending_high_surrogate = 0u;
            maybe_push_mods(s, 0u, mono_ns());
            if (s->focused) {
                s->focused = false;
                (void)push_event_shell(s, (HostEvent){ .kind = UI_EV_BLUR, .t_ns = mono_ns() });
            }
            return 0;

        case WM_MOUSEMOVE: {
            if (!s->mouse_tracked) {
                TRACKMOUSEEVENT tme = {
                    .cbSize = sizeof(TRACKMOUSEEVENT),
                    .dwFlags = TME_LEAVE,
                    .hwndTrack = hwnd,
                    .dwHoverTime = HOVER_DEFAULT,
                };
                if (TrackMouseEvent(&tme)) s->mouse_tracked = true;
            }
            float es = effective_scale(s);
            double x_pt = (double)win_lparam_x(lp) / (double)es;
            double y_pt = (double)win_lparam_y(lp) / (double)es;
            (void)push_event_shell(s, (HostEvent){
                .kind = EV_MOVE,
                .mods = win_current_mods(),
                .a = clamp_fp16(x_pt),
                .b = clamp_fp16(y_pt),
                .t_ns = mono_ns(),
            });
            return 0;
        }

        case WM_MOUSELEAVE:
            s->mouse_tracked = false;
            return 0;

        case WM_LBUTTONDOWN:
        case WM_RBUTTONDOWN:
        case WM_MBUTTONDOWN: {
            if (msg == WM_LBUTTONDOWN) SetCapture(hwnd);
            float es = effective_scale(s);
            double x_pt = (double)win_lparam_x(lp) / (double)es;
            double y_pt = (double)win_lparam_y(lp) / (double)es;
            (void)push_event_shell(s, (HostEvent){
                .kind = EV_DOWN,
                .mods = win_current_mods(),
                .a = clamp_fp16(x_pt),
                .b = clamp_fp16(y_pt),
                .t_ns = mono_ns(),
            });
            return 0;
        }

        case WM_LBUTTONUP:
        case WM_RBUTTONUP:
        case WM_MBUTTONUP: {
            if (msg == WM_LBUTTONUP && GetCapture() == hwnd) ReleaseCapture();
            float es = effective_scale(s);
            double x_pt = (double)win_lparam_x(lp) / (double)es;
            double y_pt = (double)win_lparam_y(lp) / (double)es;
            (void)push_event_shell(s, (HostEvent){
                .kind = EV_UP,
                .mods = win_current_mods(),
                .a = clamp_fp16(x_pt),
                .b = clamp_fp16(y_pt),
                .t_ns = mono_ns(),
            });
            return 0;
        }

        case WM_MOUSEWHEEL: {
            short delta = (short)HIWORD(wp);
            double dy = ((double)delta / (double)WHEEL_DELTA) * 24.0;
            (void)push_event_shell(s, (HostEvent){
                .kind = EV_SCROLL,
                .mods = win_current_mods(),
                .a = 0,
                .b = clamp_fp16(dy),
                .t_ns = mono_ns(),
            });
            return 0;
        }

        case WM_MOUSEHWHEEL: {
            short delta = (short)HIWORD(wp);
            double dx = -((double)delta / (double)WHEEL_DELTA) * 24.0;
            (void)push_event_shell(s, (HostEvent){
                .kind = EV_SCROLL,
                .mods = win_current_mods(),
                .a = clamp_fp16(dx),
                .b = 0,
                .t_ns = mono_ns(),
            });
            return 0;
        }

        case WM_KEYDOWN:
        case WM_SYSKEYDOWN: {
            uint64_t ts = mono_ns();
            uint32_t vk = (uint32_t)wp;
            uint32_t mods = win_current_mods();
            maybe_push_mods(s, mods, ts);
            if (vk == VK_F4 && (mods & UI_MOD_OPT) != 0u) {
                return DefWindowProcW(hwnd, msg, wp, lp); // Let Alt+F4 trigger WM_CLOSE
            }
            if (vk == VK_SPACE && (mods & UI_MOD_OPT) != 0u) {
                return DefWindowProcW(hwnd, msg, wp, lp); // Let Alt+Space open the Windows system menu
            }
#ifndef BLOOD_UI_SW
            if (vk == VK_F11 && mods == 0u) {
                (void)toggle_fullscreen_shell(s);
                return 0;
            }
#endif
            int32_t named = ui_win_vk_to_key(vk);
            if (named != 0) {
                (void)push_event_shell(s, (HostEvent){
                    .kind = EV_KEY,
                    .mods = mods,
                    .a = named,
                    .t_ns = ts,
                });
                return 0;
            }
            // Skip shortcut chord emission when European AltGr (Ctrl + Right Alt) is typing text.
            if (!win_is_altgr() && (mods & (UI_MOD_CMD | UI_MOD_CTRL)) != 0u) {
                uint32_t ch = 0u;
                if (vk >= 'A' && vk <= 'Z') {
                    ch = vk + 32u;
                } else if (vk >= '0' && vk <= '9') {
                    ch = vk;
                } else {
                    UINT mapped = MapVirtualKeyW(vk, MAPVK_VK_TO_CHAR) & 0xFFFFu;
                    if (mapped >= 'A' && mapped <= 'Z') mapped += 32u;
                    if (mapped >= 32u && mapped < 0xF700u) ch = mapped;
                }
                if (ch != 0u) {
                    (void)push_event_shell(s, (HostEvent){
                        .kind = EV_KEY,
                        .mods = mods,
                        .a = (int32_t)ch,
                        .t_ns = ts,
                    });
                    return 0;
                }
            }
            return msg == WM_SYSKEYDOWN ? DefWindowProcW(hwnd, msg, wp, lp) : 0;
        }

        case WM_KEYUP:
        case WM_SYSKEYUP:
            maybe_push_mods(s, win_current_mods(), mono_ns());
            return msg == WM_SYSKEYUP ? DefWindowProcW(hwnd, msg, wp, lp) : 0;

        case WM_CHAR: {
            uint32_t mods = win_current_mods();
            bool altgr = win_is_altgr();
            if (!ui_win_should_accept_char(mods, altgr)) return 0;
            if (altgr) mods &= ~(UI_MOD_CMD | UI_MOD_OPT);
            uint32_t scalar = ui_win_decode_wm_char(&s->pending_high_surrogate, (uint32_t)wp);
            if (scalar != 0u) {
                (void)push_event_shell(s, (HostEvent){
                    .kind = EV_TEXT,
                    .mods = mods,
                    .b = (int32_t)scalar,
                    .t_ns = mono_ns(),
                });
            }
            return 0;
        }

        case WM_UNICHAR: {
            if (wp == UNICODE_NOCHAR) return TRUE;
            uint32_t mods = win_current_mods();
            bool altgr = win_is_altgr();
            if (!ui_win_should_accept_char(mods, altgr)) return 0;
            if (altgr) mods &= ~(UI_MOD_CMD | UI_MOD_OPT);
            uint32_t scalar = ui_win_decode_wm_char(&s->pending_high_surrogate, (uint32_t)wp);
            if (scalar != 0u) {
                (void)push_event_shell(s, (HostEvent){
                    .kind = EV_TEXT,
                    .mods = mods,
                    .b = (int32_t)scalar,
                    .t_ns = mono_ns(),
                });
            }
            return 0;
        }

        case WM_HOTKEY:
            (void)push_event_shell(s, (HostEvent){
                .kind = UI_EV_HOTKEY,
                .a = (int32_t)wp,
                .t_ns = mono_ns(),
            });
            return 0;

        case WM_IME_STARTCOMPOSITION:
            sync_ime_windows(s);
            return 0;

        case WM_IME_COMPOSITION:
            sync_ime_windows(s);
            handle_ime_composition(s, lp);
            return 0;

        case WM_IME_ENDCOMPOSITION: {
            bool had_preedit = false;
            AcquireSRWLockExclusive(&s->mu);
            if (s->ime_preedit_len > 0u) {
                s->ime_preedit_len = 0u;
                s->ime_preedit[0] = '\0';
                had_preedit = true;
            }
            ReleaseSRWLockExclusive(&s->mu);
            if (had_preedit) {
                (void)push_event_shell(s, (HostEvent){
                    .kind = UI_EV_PREEDIT,
                    .mods = 0u,
                    .a = 0,
                    .b = 0,
                    .t_ns = mono_ns(),
                });
            }
            return 0;
        }

        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

// -----------------------------------------------------------------------------
// Display Metrics & Window Construction / Teardown
// -----------------------------------------------------------------------------
static bool fill_win_display_metrics(HMONITOR mon, HWND fallback_hwnd, UiDisplayMetrics *out) {
    if (!mon || !out) return false;
    MONITORINFO mi;
    memset(&mi, 0, sizeof(mi));
    mi.cbSize = sizeof(mi);
    if (!GetMonitorInfoW(mon, &mi)) return false;

    float scale = monitor_dpi_scale(mon, fallback_hwnd);
    if (!(scale > 0.0f)) scale = 1.0f;

    memset(out, 0, sizeof(*out));
    out->frame = (blood_f32x4){
        (float)mi.rcMonitor.left / scale,
        (float)mi.rcMonitor.top / scale,
        (float)(mi.rcMonitor.right - mi.rcMonitor.left) / scale,
        (float)(mi.rcMonitor.bottom - mi.rcMonitor.top) / scale,
    };
    out->visible = (blood_f32x4){
        (float)mi.rcWork.left / scale,
        (float)mi.rcWork.top / scale,
        (float)(mi.rcWork.right - mi.rcWork.left) / scale,
        (float)(mi.rcWork.bottom - mi.rcWork.top) / scale,
    };
    out->scale = scale;
    out->flags = UI_DISPLAY_TOP_LEFT_ORIGIN
               | ((mi.dwFlags & MONITORINFOF_PRIMARY) != 0u ? UI_DISPLAY_IS_PRIMARY : 0u);
    return true;
}

static bool env_flag_set(const wchar_t *name) {
    wchar_t buf[16];
    DWORD n = GetEnvironmentVariableW(name, buf, 16u);
    return n > 0u && n < 16u && buf[0] != L'0' && buf[0] != L'\0';
}

static void parse_win_cmdline(WinShell *s) {
    const wchar_t *cmd = GetCommandLineW();
    if (!cmd) return;
    // Lightweight token scan without shell32.lib (CommandLineToArgvW) so zero extra DLL imports.
    const wchar_t *p = cmd;
    bool first = true;
    while (*p) {
        while (*p == L' ' || *p == L'\t') p++;
        if (!*p) break;
        wchar_t tok[512];
        size_t tn = 0u;
        bool in_q = false;
        while (*p && (in_q || (*p != L' ' && *p != L'\t'))) {
            if (*p == L'"') {
                in_q = !in_q;
                p++;
                continue;
            }
            if (tn + 1u < 512u) tok[tn++] = *p;
            p++;
        }
        tok[tn] = L'\0';
        if (first) { first = false; continue; }
        if (wcscmp(tok, L"--headless-daemon") == 0) {
            s->headless_daemon = true;
            s->custom_headless = true;
        } else if (wcscmp(tok, L"--headless-render") == 0) {
            while (*p == L' ' || *p == L'\t') p++;
            if (*p) {
                wchar_t arg[1024];
                size_t an = 0u;
                bool aq = false;
                while (*p && (aq || (*p != L' ' && *p != L'\t'))) {
                    if (*p == L'"') { aq = !aq; p++; continue; }
                    if (an + 1u < 1024u) arg[an++] = *p;
                    p++;
                }
                arg[an] = L'\0';
                int n8 = WideCharToMultiByte(CP_UTF8, 0u, arg, (int)an, s->png_buf, (int)sizeof(s->png_buf) - 1, NULL, NULL);
                if (n8 > 0) {
                    s->png_buf[n8] = '\0';
                    s->png_path = s->png_buf;
                }
            }
        } else if (wcscmp(tok, L"--frames") == 0) {
            while (*p == L' ' || *p == L'\t') p++;
            if (*p) {
                wchar_t *endp = NULL;
                long v = wcstol(p, &endp, 10);
                if (endp && endp != p) {
                    s->script_len = v < 16 ? 16 : (v > 100000 ? 100000 : (int)v);
                    s->live_frame_limit = v < 1 ? 1 : (v > 100000 ? 100000 : (int)v);
                    p = endp;
                }
            }
        }
    }
}

static void release_dcomp(WinShell *s) {
    if (!s) return;
    if (s->dcomp_target) {
        (void)s->dcomp_target->lpVtbl->SetRoot(s->dcomp_target, NULL);
    }
    if (s->dcomp_dev) {
        (void)s->dcomp_dev->lpVtbl->Commit(s->dcomp_dev);
    }
    if (s->dcomp_visual) {
        (void)s->dcomp_visual->lpVtbl->Release(s->dcomp_visual);
        s->dcomp_visual = NULL;
    }
    if (s->dcomp_target) {
        (void)s->dcomp_target->lpVtbl->Release(s->dcomp_target);
        s->dcomp_target = NULL;
    }
    if (s->dcomp_dev) {
        (void)s->dcomp_dev->lpVtbl->Release(s->dcomp_dev);
        s->dcomp_dev = NULL;
    }
    s->bound_swapchain = NULL;
    s->bound_swapchain_gen = 0uLL;
    s->uses_dcomp = false;
}

static bool init_windowed_surface(WinShell *s) {
    if (!g_wndclass_ready) return false;

    wchar_t wtitle[256];
    int tn = MultiByteToWideChar(CP_UTF8, 0u, s->title, -1, wtitle, 255);
    if (tn <= 0) wcscpy_s(wtitle, 256u, L"Blood UI");

    DWORD style = s->is_panel ? (DWORD)WS_POPUP : (DWORD)WS_OVERLAPPEDWINDOW;
    DWORD ex_base = 0u;
    if (s->no_key) ex_base |= WS_EX_NOACTIVATE;
    if (s->ignores_mouse) ex_base |= WS_EX_LAYERED | WS_EX_TRANSPARENT;
    if (s->is_panel || s->is_overlay) ex_base |= WS_EX_TOPMOST | WS_EX_TOOLWINDOW;

    bool prof = profile_enabled();
    // Try DirectComposition first for tear-free SwapChainForComposition + vibrancy.
    BloodDCompDevice *dcomp_dev = NULL;
#ifdef BLOOD_UI_SW
    // Software GDI DIB path: standard redirection-bitmap HWND; never touch dcomp.dll.
    bool try_dcomp = false;
#else
    uint64_t prof_dcomp_t0 = prof ? prof_us() : 0u;
    bool try_dcomp = SUCCEEDED(DCompositionCreateDevice(NULL, &DCOMP_IID_Device, (void **)&dcomp_dev)) && dcomp_dev != NULL;
    if (prof) prof_mark("DCompCreateDevice", prof_dcomp_t0, &prof_dcomp_t0);
#endif

    for (int attempt = 0; attempt < 2; attempt++) {
        bool use_dcomp = (attempt == 0) && try_dcomp;
        DWORD ex_style = ex_base | (use_dcomp ? (DWORD)WS_EX_NOREDIRECTIONBITMAP : 0u);

        RECT wr = { 0, 0, (LONG)s->w_pt, (LONG)s->h_pt };
        (void)AdjustWindowRectExForDpi(&wr, style, FALSE, ex_style, 96u);
        HWND hwnd = CreateWindowExW(
            ex_style,
            L"BloodUiWindowClass",
            wtitle,
            style,
            CW_USEDEFAULT, CW_USEDEFAULT,
            wr.right - wr.left,
            wr.bottom - wr.top,
            NULL, NULL, GetModuleHandleW(NULL), s
        );
        if (!hwnd) {
            if (use_dcomp) continue;
            break;
        }
        if (!use_dcomp && s->ignores_mouse) {
            (void)SetLayeredWindowAttributes(hwnd, 0u, 255u, LWA_ALPHA);
        }
        s->hwnd = hwnd;

        UINT dpi = GetDpiForWindow(hwnd);
        s->scale = dpi >= 48u ? (float)dpi / 96.0f : 1.0f;
        if (dpi != 96u) {
            RECT dr = {
                0, 0,
                (LONG)llround((double)s->w_pt * (double)s->scale),
                (LONG)llround((double)s->h_pt * (double)s->scale),
            };
            (void)AdjustWindowRectExForDpi(&dr, style, FALSE, ex_style, dpi);
            s->resizing_programmatic = true;
            SetWindowPos(hwnd, NULL, 0, 0, dr.right - dr.left, dr.bottom - dr.top, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
            s->resizing_programmatic = false;
        }

        apply_dwm_attributes(s);

        if (use_dcomp) {
            BloodDCompTarget *target = NULL;
            BloodDCompVisual *visual = NULL;
            bool dc_ok = SUCCEEDED(dcomp_dev->lpVtbl->CreateTargetForHwnd(dcomp_dev, hwnd, TRUE, &target))
                      && target != NULL
                      && SUCCEEDED(dcomp_dev->lpVtbl->CreateVisual(dcomp_dev, &visual))
                      && visual != NULL
                      && SUCCEEDED(target->lpVtbl->SetRoot(target, visual));
            if (dc_ok) {
                UiWinSurface surf = {
                    .kind = UI_WIN_SURFACE_DCOMP,
                    .hwnd = hwnd,
                    .prefer_warp = s->prefer_warp,
                };
                uint64_t gpu_t0 = prof ? prof_us() : 0u;
                UiGpu *gpu = ui_gpu_create(&surf, s->w_pt, s->h_pt, effective_scale(s));
                if (prof) prof_mark("ui_gpu_create(dcomp)", gpu_t0, &gpu_t0);
                if (gpu) {
                    s->gpu = gpu;
                    s->dcomp_dev = dcomp_dev;
                    s->dcomp_target = target;
                    s->dcomp_visual = visual;
                    s->uses_dcomp = true;
                    dcomp_dev = NULL;
                    uint64_t sync_t0 = prof ? prof_us() : 0u;
                    bool synced = sync_dcomp_swapchain(s);
                    if (prof) prof_mark("dcomp_sync", sync_t0, &sync_t0);
                    if (synced) {
                        return true;
                    }
                    ui_gpu_destroy(s->gpu);
                    s->gpu = NULL;
                    release_dcomp(s);
                } else {
                    (void)visual->lpVtbl->Release(visual);
                    (void)target->lpVtbl->Release(target);
                }
            } else {
                if (visual) (void)visual->lpVtbl->Release(visual);
                if (target) (void)target->lpVtbl->Release(target);
            }
            // DComp bind failed: destroy NOREDIRECTIONBITMAP window and fall back to HWND swapchain.
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            DestroyWindow(hwnd);
            s->hwnd = NULL;
            continue;
        } else {
            UiWinSurface surf = {
                .kind = UI_WIN_SURFACE_HWND,
                .hwnd = hwnd,
                .prefer_warp = s->prefer_warp,
            };
            uint64_t gpu_t0 = prof ? prof_us() : 0u;
            UiGpu *gpu = ui_gpu_create(&surf, s->w_pt, s->h_pt, effective_scale(s));
            if (prof) prof_mark("ui_gpu_create(hwnd)", gpu_t0, &gpu_t0);
            if (gpu) {
                s->gpu = gpu;
                if (dcomp_dev) (void)dcomp_dev->lpVtbl->Release(dcomp_dev);
                return true;
            }
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            DestroyWindow(hwnd);
            s->hwnd = NULL;
        }
    }

    if (dcomp_dev) (void)dcomp_dev->lpVtbl->Release(dcomp_dev);
    return false;
}

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a;
    uint64_t y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static void destroy_shell(WinShell *s, bool save_png) {
    if (!s) return;
    if (save_png && s->headless && s->gpu && !s->headless_daemon && s->png_path) {
        bool ok = ui_gpu_save_png(s->gpu, s->png_path);
        printf("saved PNG: %s (%s)\n", s->png_path, ok ? "ok" : "FAILED");
        printf("ui headless run (Blood + owned D3D12 + DirectWrite R8 atlas):\n");
        printf("  last frame: %u quads, %u text runs, %u strokes, %u images, viewport %ux%u@%.0fx\n",
               s->last_quads, s->last_runs, s->last_strokes, s->last_images, s->w_pt, s->h_pt, (double)s->scale);
        printf("  frames: %u paint, %u relayout, %u rebuild\n", s->paint_n, s->relayout_n, s->rebuild_n);
        if (s->gpu_n > 0u) {
            qsort(s->gpu_us, s->gpu_n, sizeof(uint64_t), cmp_u64);
            printf("  GPU submit: n=%u min=%llu us p50=%llu us p99=%llu us max=%llu us\n",
                   s->gpu_n,
                   (unsigned long long)s->gpu_us[0],
                   (unsigned long long)s->gpu_us[(s->gpu_n * 50u) / 100u],
                   (unsigned long long)s->gpu_us[(s->gpu_n * 99u) / 100u],
                   (unsigned long long)s->gpu_us[s->gpu_n - 1u]);
        }
    }

    if (s->hwnd) {
        for (uint32_t i = 0u; i < MAX_HOTKEYS; i++) {
            if (s->hotkeys[i].used) {
                (void)UnregisterHotKey(s->hwnd, (int)s->hotkeys[i].id);
                s->hotkeys[i].used = false;
            }
        }
    }

    if (s->a11y) {
        ui_win_a11y_destroy(s->a11y);
        s->a11y = NULL;
    }

    release_dcomp(s);

    if (s->gpu) {
        ui_gpu_destroy(s->gpu);
        s->gpu = NULL;
    }

    if (s->hwnd) {
        SetWindowLongPtrW(s->hwnd, GWLP_USERDATA, 0);
        DestroyWindow(s->hwnd);
        s->hwnd = NULL;
    }

    if (s->wake_event) {
        CloseHandle(s->wake_event);
        s->wake_event = NULL;
    }

    if (s->com_init) {
        CoUninitialize();
        s->com_init = false;
    }

    free(s);
}

// -----------------------------------------------------------------------------
// Headless scripted event generator & poll helpers
// -----------------------------------------------------------------------------
static uint64_t headless_next_event(WinShell *s, HostEvent *ev_buf) {
    HostEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.t_ns = 1000000000uLL + (uint64_t)s->script_step * TICK_NS;
    int step = s->script_step++;
    switch (step) {
        case 0: ev.kind = EV_MOVE; ev.a = (int32_t)(s->w_pt * 8u); ev.b = (int32_t)(s->h_pt * 8u); break;
        case 1: ev.kind = EV_KEY;  ev.a = UI_KEY_TAB; break;
        case 2: ev.kind = EV_KEY;  ev.a = UI_KEY_SPACE; break;
        case 3: ev.kind = EV_KEY;  ev.a = UI_KEY_RIGHT; break;
        case 4: ev.kind = EV_KEY;  ev.a = UI_KEY_DOWN; break;
        case 5: ev.kind = EV_TEXT; ev.b = 'a'; break;
        case 6: ev.kind = EV_KEY;  ev.mods = UI_MOD_CMD | UI_MOD_CTRL; ev.a = 'f'; break;
        default: ev.kind = step < s->script_len ? EV_TICK : EV_QUIT; break;
    }
    ev_buf[0] = ev;
    return 1uLL;
}

static DWORD ms_until(uint64_t when, uint64_t now) {
    if (when <= now) return 0u;
    uint64_t ms = (when - now + 999999uLL) / 1000000uLL;
    return ms > 2000uLL ? 2000u : (DWORD)ms;
}

static uint64_t drain_inbox(WinShell *s, HostEvent *ev_buf, uint64_t ev_cap) {
    uint64_t written = 0uLL;
    AcquireSRWLockExclusive(&s->mu);
    while (s->head != s->tail && written < ev_cap) {
        ev_buf[written++] = s->inbox[s->head];
        s->head = (s->head + 1u) % INBOX_CAP;
    }
    ReleaseSRWLockExclusive(&s->mu);
    return written;
}

static void pump_win_messages(void) {
    MSG msg;
    while (PeekMessageW(&msg, NULL, 0u, 0u, PM_REMOVE)) {
        if (msg.message == WM_QUIT) break;
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
}

// -----------------------------------------------------------------------------
// Windows internal helper exports (declared in ui_win.h)
// -----------------------------------------------------------------------------
uint64_t ui_win_post_wake(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    signal_wake(s);
    return 1uLL;
}

uint64_t ui_win_set_cursor(uint64_t host, uint32_t cursor) {
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    LPCWSTR idc = IDC_ARROW;
    switch (cursor) {
        case UI_WIN_CURSOR_IBEAM:       idc = IDC_IBEAM; break;
        case UI_WIN_CURSOR_HAND:        idc = IDC_HAND; break;
        case UI_WIN_CURSOR_SIZE_WE:     idc = IDC_SIZEWE; break;
        case UI_WIN_CURSOR_SIZE_NS:     idc = IDC_SIZENS; break;
        case UI_WIN_CURSOR_WAIT:        idc = IDC_WAIT; break;
        case UI_WIN_CURSOR_CROSS:       idc = IDC_CROSS; break;
        case UI_WIN_CURSOR_NOT_ALLOWED: idc = IDC_NO; break;
        default:                        idc = IDC_ARROW; break;
    }
    s->hcursor = LoadCursorW(NULL, idc);
    if (!s->headless && s->hwnd) {
        SetCursor(s->hcursor);
    }
    return 1uLL;
}

uint64_t ui_win_debug_error_count(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu) return 0uLL;
    return ui_gpu_debug_error_count(s->gpu);
}

void *ui_win_a11y_root_for_host(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || !s->a11y) return NULL;
    return ui_win_a11y_create_root_provider(s->a11y);
}

void *ui_win_hwnd_for_host(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s || s->headless) return NULL;
    return (void *)s->hwnd;
}

// -----------------------------------------------------------------------------
// ALL 48 Unified WindowHost ABI Exports (pkg/ui/ui_host_abi.h)
// -----------------------------------------------------------------------------

// 1. blood_ui_capabilities
uint64_t blood_ui_capabilities(void) {
    return UI_CAP_WIN_ALL;
}

// 2. blood_ui_open
uint64_t blood_ui_open(uint64_t w, uint64_t h, const uint8_t *title, uint64_t title_len, uint64_t kind) {
    ensure_win_init();
    bool prof = profile_enabled();
    uint64_t prof_t0 = 0u, prof_last = 0u;
    if (prof) {
        prof_t0 = prof_us();
        prof_last = prof_t0;
        fprintf(stderr, "[profile] blood_ui_open start\n");
    }
    WinShell *s = calloc(1u, sizeof(WinShell));
    if (!s) return 0uLL;
    if (prof) prof_mark("shell_alloc", prof_t0, &prof_last);

    InitializeSRWLock(&s->mu);
    atomic_init(&s->closing, false);
    atomic_init(&s->wake_pending, false);

    HRESULT com_hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    s->com_init = (com_hr == S_OK || com_hr == S_FALSE);
    if (prof) prof_mark("CoInitializeEx", prof_t0, &prof_last);

    uint64_t base_kind = kind & UI_WINDOW_KIND_MASK;
    s->hidden = (kind & UI_WINDOW_START_HIDDEN) != 0uLL;
    s->is_overlay = (base_kind == UI_WINDOW_OVERLAY_HUD);
    s->is_panel = (base_kind == UI_WINDOW_FLOATING_PANEL) || s->is_overlay;
    s->no_key = ((kind & UI_WINDOW_NO_KEY) != 0uLL) || s->is_overlay;
    s->ignores_mouse = (kind & UI_WINDOW_IGNORES_MOUSE) != 0uLL;
    if ((kind & UI_WINDOW_HEADLESS_DAEMON) != 0uLL) {
        s->headless_daemon = true;
        s->custom_headless = true;
    }

    s->w_pt = (w == 0uLL) ? 800u : (w > 16384uLL ? 16384u : (uint32_t)w);
    s->h_pt = (h == 0uLL) ? 600u : (h > 16384uLL ? 16384u : (uint32_t)h);
    s->ui_scale = 1.0f;
    s->scale = 1.0f;
    s->script_len = 240;
    s->hcursor = LoadCursorW(NULL, IDC_ARROW);
    s->prefer_warp = env_flag_set(L"BLOOD_UI_PREFER_WARP");

    size_t tl = 0u;
    if (title && title_len > 0uLL) {
        size_t max_t = title_len < (uint64_t)(sizeof(s->title) - 1u) ? (size_t)title_len : (sizeof(s->title) - 1u);
        const uint8_t *nul = memchr(title, 0, max_t);
        if (nul) max_t = (size_t)(nul - title);
        tl = ui_utf8_clamp(title, max_t, max_t);
        if (tl > 0u) memcpy(s->title, title, tl);
    }
    if (tl == 0u) {
        snprintf(s->title, sizeof(s->title), "Blood UI");
    }

    parse_win_cmdline(s);
    s->wake_event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!s->wake_event) {
        destroy_shell(s, false);
        return 0uLL;
    }

    s->a11y = ui_win_a11y_create(s->title, on_a11y_action, s);
    if (prof) prof_mark("a11y_create", prof_t0, &prof_last);

    bool ok = false;
    if (s->png_path || s->headless_daemon) {
        s->headless = true;
        s->scale = (kind & UI_WINDOW_SCALE_1X) != 0uLL ? 1.0f : 2.0f;
        UiWinSurface surf = {
            .kind = UI_WIN_SURFACE_HEADLESS,
            .hwnd = NULL,
            .prefer_warp = s->prefer_warp,
        };
        s->gpu = ui_gpu_create(&surf, s->w_pt, s->h_pt, effective_scale(s));
        ok = (s->gpu != NULL);
    } else {
        s->headless = false;
        ok = init_windowed_surface(s);
        if (ok && s->a11y) {
            ui_win_a11y_set_hwnd(s->a11y, s->hwnd);
            ui_win_a11y_set_scale(s->a11y, s->scale, ui_scale_of(s));
        }
    }

    if (!ok) {
        destroy_shell(s, false);
        return 0uLL;
    }
    if (prof) {
        s->prof_open_us = prof_t0;
        prof_mark("surface_init", prof_t0, &prof_last);
    }

    uint64_t handle = ui_host_table_alloc(&g_shells, s);
    if (handle == 0uLL) {
        destroy_shell(s, false);
        return 0uLL;
    }
    s->self_handle = handle;

    if (!s->headless && s->hwnd) {
        // Keep hidden until first non-empty present_frame (even when window_shell.blood opens
        // with UI_WINDOW_HIDDEN and calls set_visible(true) before TmHost.init can strip
        // WS_CAPTION and move/resize the window).
        s->pending_show = true;
    }
    if (prof) prof_mark("ShowWindow", prof_t0, &prof_last);

    return handle;
}

static void close_shell_deferred(void *ptr) {
    destroy_shell((WinShell *)ptr, true);
}

// 3. blood_ui_close
uint64_t blood_ui_close(uint64_t host) {
    // Re-entrant close while this thread holds BORROW_SHELL (e.g. inside WM_SIZE -> tl_win_live_fn)
    // defers teardown until the outermost borrow ends instead of self-deadlocking.
    (void)ui_host_table_close(&g_shells, host, wake_shell_for_close, close_shell_deferred);
    return 0uLL;
}

// 4. blood_ui_set_visible
uint64_t blood_ui_set_visible(uint64_t host, uint64_t visible) {
    BORROW_SHELL(s, host);
    if (!s || s->headless || !s->hwnd) return 0uLL;
    bool want_hidden = (visible == 0uLL);
    if (s->hidden == want_hidden) return 0uLL;
    s->hidden = want_hidden;
    if (want_hidden) {
        s->pending_show = false;
        ShowWindow(s->hwnd, SW_HIDE);
    } else if (s->pending_show) {
        return 1uLL;
    } else {
        ShowWindow(s->hwnd, s->no_key ? SW_SHOWNOACTIVATE : SW_SHOW);
        UpdateWindow(s->hwnd);
    }
    return 1uLL;
}

// 5. blood_ui_set_window_level
uint64_t blood_ui_set_window_level(uint64_t host, uint64_t level) {
    BORROW_SHELL(s, host);
    if (!s || level > UI_WINDOW_LEVEL_SCREEN_SAVER) return 0uLL;
    if (s->headless || !s->hwnd) return 1uLL;
    HWND z = (level == UI_WINDOW_LEVEL_NORMAL) ? HWND_NOTOPMOST : HWND_TOPMOST;
    SetWindowPos(s->hwnd, z, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    return 1uLL;
}

// 6. blood_ui_set_logical_size
void blood_ui_set_logical_size(uint64_t host, uint32_t w_pt, uint32_t h_pt) {
    BORROW_SHELL(s, host);
    if (!s || w_pt < 10u || h_pt < 10u) return;
    if (w_pt > 16384u) w_pt = 16384u;
    if (h_pt > 16384u) h_pt = 16384u;
    uint32_t min_w_u = s->min_w_pt > 0.0f ? (uint32_t)ceilf(s->min_w_pt) : 0u;
    uint32_t min_h_u = s->min_h_pt > 0.0f ? (uint32_t)ceilf(s->min_h_pt) : 0u;
    if (w_pt < min_w_u) w_pt = min_w_u;
    if (h_pt < min_h_u) h_pt = min_h_u;
    if (w_pt > 16384u) w_pt = 16384u;
    if (h_pt > 16384u) h_pt = 16384u;

    s->w_pt = w_pt;
    s->h_pt = h_pt;

    resize_hwnd_for_shell(s);
    resize_gpu_for_shell(s);
}

// 7. blood_ui_set_min_size
uint64_t blood_ui_set_min_size(uint64_t host, float min_w_pt, float min_h_pt) {
    BORROW_SHELL(s, host);
    if (!s || !isfinite(min_w_pt) || !isfinite(min_h_pt)) return 0uLL;
    s->min_w_pt = clamp_min_dim_pt(min_w_pt);
    s->min_h_pt = clamp_min_dim_pt(min_h_pt);
    uint32_t min_w_u = s->min_w_pt > 0.0f ? (uint32_t)ceilf(s->min_w_pt) : 0u;
    uint32_t min_h_u = s->min_h_pt > 0.0f ? (uint32_t)ceilf(s->min_h_pt) : 0u;
    if (min_w_u > s->w_pt || min_h_u > s->h_pt) {
        uint32_t nw = min_w_u > s->w_pt ? min_w_u : s->w_pt;
        uint32_t nh = min_h_u > s->h_pt ? min_h_u : s->h_pt;
        s->w_pt = nw;
        s->h_pt = nh;
        resize_hwnd_for_shell(s);
        resize_gpu_for_shell(s);
    }
    return 1uLL;
}

// 8. blood_ui_toggle_fullscreen
uint64_t blood_ui_toggle_fullscreen(uint64_t host) {
    BORROW_SHELL(s, host);
    return s ? toggle_fullscreen_shell(s) : 0uLL;
}

// 9. blood_ui_post_event
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    HostEvent ev = {
        .kind = (uint32_t)kind,
        .mods = (uint32_t)mods,
        .a = (int32_t)a,
        .b = (int32_t)b,
        .t_ns = mono_ns(),
    };
    AcquireSRWLockExclusive(&s->mu);
    s->custom_headless = true;
    bool ok = push_locked(s, ev);
    if (ok && s->wake_event) (void)SetEvent(s->wake_event);
    ReleaseSRWLockExclusive(&s->mu);
    if (ok) signal_wake_post_hwnd(s);
    return ok ? 1uLL : 0uLL;
}

// 10. blood_ui_poll
static uint64_t poll_internal(uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap) {
    BORROW_SHELL(s, host);
    if (!s || !ev_buf || ev_cap == 0uLL) return 0uLL;

    if (s->headless) {
        AcquireSRWLockExclusive(&s->mu);
        bool custom = s->custom_headless;
        bool empty = (s->head == s->tail);
        bool explicit_wake = s->wake_signaled;
        s->wake_signaled = false;
        if (empty && !explicit_wake && s->wake_event) (void)ResetEvent(s->wake_event);
        ReleaseSRWLockExclusive(&s->mu);
        if (!custom) return headless_next_event(s, ev_buf);
        if (atomic_load_explicit(&s->closing, memory_order_acquire)) return 0uLL;
        if (empty && !explicit_wake && wait_ms > 0uLL && s->wake_event) {
            DWORD timeout = wait_ms > 2000uLL ? 2000u : (DWORD)wait_ms;
            (void)WaitForSingleObject(s->wake_event, timeout);
        }
        return drain_inbox(s, ev_buf, ev_cap);
    }

    if (atomic_load_explicit(&s->closing, memory_order_acquire)) return 0uLL;
    pump_win_messages();
    if (atomic_load_explicit(&s->closing, memory_order_acquire)) return 0uLL;

    uint64_t now = mono_ns();
    AcquireSRWLockExclusive(&s->mu);
    bool empty = (s->head == s->tail);
    bool explicit_wake = s->wake_signaled;
    s->wake_signaled = false;
    if (empty && !explicit_wake && s->wake_event) (void)ResetEvent(s->wake_event);
    ReleaseSRWLockExclusive(&s->mu);

    bool drive_ticks = s->animating || (s->live_frame_limit > 0 && !s->live_quit_sent);
    if (drive_ticks && s->next_tick_ns == 0uLL) {
        s->next_tick_ns = now;
    }
    if (empty && !explicit_wake && !atomic_load_explicit(&s->closing, memory_order_acquire)) {
        DWORD timeout = wait_ms > 2000uLL ? 2000u : (DWORD)wait_ms;
        if (drive_ticks) {
            DWORD t = ms_until(s->next_tick_ns, now);
            if (t < timeout) timeout = t;
        }
        if (timeout > 0u) {
            HANDLE handles[1] = { s->wake_event };
            DWORD n_handles = s->wake_event ? 1u : 0u;
            (void)MsgWaitForMultipleObjectsEx(n_handles, handles, timeout, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        }
        pump_win_messages();
        if (atomic_load_explicit(&s->closing, memory_order_acquire)) return 0uLL;
    }

    now = mono_ns();
    if (drive_ticks && now >= s->next_tick_ns) {
        (void)push_event_shell(s, (HostEvent){ .kind = EV_TICK, .t_ns = now });
        s->next_tick_ns = now + TICK_NS;
    }
    return drain_inbox(s, ev_buf, ev_cap);
}

uint64_t blood_ui_poll(uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap) {
    if (tl_win_in_live_cb) return 0uLL;
    return poll_internal(host, wait_ms, ev_buf, ev_cap);
}

// 11. blood_ui_poll_live
uint64_t blood_ui_poll_live(
    uint64_t host, uint64_t wait_ms, HostEvent *ev_buf, uint64_t ev_cap,
    UiLiveEventFn on_live, uint64_t ctx
) {
    if (!ev_buf || ev_cap == 0uLL || tl_win_in_live_cb) return 0uLL;

    UiLiveEventFn prev_fn = tl_win_live_fn;
    uint64_t prev_ctx = tl_win_live_ctx;
    uint64_t prev_host = tl_win_live_host;
    tl_win_live_fn = on_live;
    tl_win_live_ctx = ctx;
    tl_win_live_host = host;
    uint64_t n = poll_internal(host, wait_ms, ev_buf, ev_cap);
    tl_win_live_fn = prev_fn;
    tl_win_live_ctx = prev_ctx;
    tl_win_live_host = prev_host;

    if (!on_live || n == 0uLL) return n;
    uint64_t dst = 0uLL;
    for (uint64_t i = 0uLL; i < n; i++) {
        HostEvent ev = ev_buf[i];
        if (ev.kind == EV_RESIZE) {
            bool live = false;
            {
                BORROW_SHELL(s, host);
                if (s) {
                    live = true;
                    float rw = (float)ev.a / 16.0f;
                    float rh = (float)ev.b / 16.0f;
                    if (rw < 10.0f) rw = 10.0f;
                    if (rh < 10.0f) rh = 10.0f;
                    if (s->min_w_pt > rw) rw = s->min_w_pt;
                    if (s->min_h_pt > rh) rh = s->min_h_pt;
                    if (rw > 16384.0f) rw = 16384.0f;
                    if (rh > 16384.0f) rh = 16384.0f;
                    uint32_t nw = (uint32_t)lroundf(rw);
                    uint32_t nh = (uint32_t)lroundf(rh);
                    if (nw != s->w_pt || nh != s->h_pt) {
                        s->w_pt = nw;
                        s->h_pt = nh;
                        resize_gpu_for_shell(s);
                    }
                    ev.a = (int32_t)lroundf(rw * 16.0f);
                    ev.b = (int32_t)lroundf(rh * 16.0f);
                }
            }
            if (!live) return dst;
            tl_win_in_live_cb = true;
            uint64_t handled = on_live(host, &ev, ctx);
            tl_win_in_live_cb = false;
            if (handled != 0uLL) continue;
        }
        ev_buf[dst++] = ev;
    }
    return dst;
}

uint64_t blood_ui_gpu_fence(uint64_t host, uint64_t token) {
    BORROW_SHELL(s, host);
    return s ? ui_gpu_pending_fence(s->gpu, token) : 0;
}

// 12. blood_ui_present_frame
uint64_t blood_ui_present_frame(
    uint64_t host, const QuadInst *quads, uint64_t quad_count, const TriInst *tris, uint64_t tri_count,
    const IconRun *icons, uint64_t icon_count, const TextRun *runs, uint64_t run_count,
    const uint8_t *text_bytes, uint64_t text_len, const StrokeInst *strokes, uint64_t stroke_count,
    const ImageInst *images, uint64_t image_count, const ClipRect *clips, uint64_t clip_count,
    uint64_t flags, uint64_t sidebar_w_milli
) {
    (void)icons; (void)icon_count;
    BORROW_SHELL(s, host);
    if (!s || !s->gpu) return 0uLL;
    bool prof = profile_enabled() && !s->prof_first_present;
    uint64_t prof_t0 = prof ? prof_us() : 0u;
    bool offscreen_only = (flags & UI_PRESENT_OFFSCREEN) != 0uLL;
    if (s->hidden && !s->headless && !offscreen_only) return 0uLL;
    if (!offscreen_only) {
        bool active = (flags & 1uLL) != 0uLL;
        if (active && !s->animating) s->next_tick_ns = mono_ns() + TICK_NS;
        s->animating = active;
    }
    uint32_t qn = (uint32_t)(quad_count < UINT32_MAX ? quad_count : UINT32_MAX);
    uint32_t tn = (uint32_t)(tri_count < UINT32_MAX ? tri_count : UINT32_MAX);
    uint32_t rn = (uint32_t)(run_count < UINT32_MAX ? run_count : UINT32_MAX);
    uint32_t sn = (uint32_t)(stroke_count < UINT32_MAX ? stroke_count : UINT32_MAX);
    uint32_t in = (uint32_t)(image_count < UINT32_MAX ? image_count : UINT32_MAX);
    uint32_t cn = (uint32_t)(clip_count < UINT32_MAX ? clip_count : UINT32_MAX);
    bool did_show_cloaked = false;
    if (s->pending_show && qn > 0u && rn > 10u && !offscreen_only && !s->headless && !s->hidden && s->hwnd) {
        BOOL cloak = TRUE, no_trans = TRUE;
        (void)DwmSetWindowAttribute(s->hwnd, 3 /* DWMWA_TRANSITIONS_FORCEDISABLED */, &no_trans, sizeof(no_trans));
        (void)DwmSetWindowAttribute(s->hwnd, 13 /* DWMWA_CLOAK */, &cloak, sizeof(cloak));
        ShowWindow(s->hwnd, s->no_key ? SW_SHOWNOACTIVATE : SW_SHOW);
        s->pending_show = false;
        s->cloaked_frames = 1u;
        did_show_cloaked = true;
    }
    uint64_t us = ui_gpu_render(
        s->gpu,
        quads, qn,
        tris, tn,
        runs, rn, text_bytes, text_len,
        strokes, sn,
        images, in,
        clips, cn,
        (float)sidebar_w_milli / 256.0f,
        flags
    );
    if (!offscreen_only && s->uses_dcomp) {
        (void)sync_dcomp_swapchain(s);
    }
    if (!offscreen_only && !s->headless && s->live_frame_limit > 0) {
        s->live_frames_presented++;
        if (s->live_frames_presented >= (uint32_t)s->live_frame_limit && !s->live_quit_sent) {
            s->live_quit_sent = true;
            (void)push_event_shell(s, (HostEvent){ .kind = EV_QUIT, .t_ns = mono_ns() });
            signal_wake(s);
        }
    }
    if (s->headless) {
        uint64_t kind_bits = flags & 6uLL;
        s->last_quads = qn;
        s->last_runs = rn;
        s->last_strokes = sn;
        s->last_images = in;
        if (kind_bits == 2uLL) s->paint_n++;
        if (kind_bits == 4uLL) s->relayout_n++;
        if (kind_bits == 6uLL) s->rebuild_n++;
        if (s->gpu_n < BENCH_MAX) s->gpu_us[s->gpu_n++] = us;
    }
    if (!offscreen_only && !s->headless && s->hwnd && s->cloaked_frames > 0u) {
        (void)did_show_cloaked;
        if (qn > 0u && rn > 10u) {
            RedrawWindow(s->hwnd, NULL, NULL, RDW_INVALIDATE | RDW_UPDATENOW | RDW_NOERASE);
            GdiFlush();
            (void)DwmFlush();
            s->cloaked_frames++;
            if (s->cloaked_frames < 3u) {
                signal_wake(s);
            } else {
                (void)DwmFlush();
                BOOL cloak = FALSE;
                (void)DwmSetWindowAttribute(s->hwnd, 13 /* DWMWA_CLOAK */, &cloak, sizeof(cloak));
                s->cloaked_frames = 0u;
            }
        }
    }
    if (prof) {
        s->prof_first_present = true;
        uint64_t end = prof_us();
        fprintf(stderr, "[profile] %-20s +%6llu us  (since open +%6llu us, render_us=%llu)\n",
            "first_present_frame",
            (unsigned long long)(end - prof_t0),
            (unsigned long long)(end - s->prof_open_us),
            (unsigned long long)us);
    }
    return us;
}

// 13. blood_ui_font
uint64_t blood_ui_font(uint64_t host, uint64_t face, const uint8_t *spec, uint64_t spec_len, uint64_t weight) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || face > 255uLL) return 0uLL;
    return ui_gpu_register_face(s->gpu, (uint32_t)face, spec, spec_len, (uint32_t)(weight > 4uLL ? 4u : weight)) ? 1uLL : 0uLL;
}

// 14. blood_ui_measure_text
float blood_ui_measure_text(
    uint64_t host, const uint8_t *text, uint64_t text_len, float size_pt, uint64_t weight,
    const uint8_t *family, uint64_t family_len
) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu) return 0.0f;
    return ui_text_measure(
        ui_gpu_text(s->gpu), effective_scale(s), text, text_len, size_pt,
        (uint32_t)(weight < UI_FACE_SLOTS ? weight : 0u), family, family_len
    );
}

// 14b. blood_ui_font_metrics
uint64_t blood_ui_font_metrics(uint64_t host, float size_pt, uint64_t face, float *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || !out || out_cap < 4uLL || face > (uint64_t)UINT32_MAX) return 0uLL;
    UiText *t = ui_gpu_text(s->gpu);
    if (!t) return 0uLL;
    float m[4] = { 0 };
    if (!ui_text_font_metrics(t, size_pt, (uint32_t)face, m)) return 0uLL;
    memcpy(out, m, sizeof m);
    return 4uLL;
}

// 15. blood_ui_image
uint64_t blood_ui_image(uint64_t host, uint64_t image, const uint8_t *rgba, uint64_t rgba_len, uint64_t w, uint64_t h) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || image > UINT32_MAX || w > UINT32_MAX || h > UINT32_MAX) return 0uLL;
    return (uint64_t)ui_gpu_upload_image(s->gpu, (uint32_t)image, rgba, rgba_len, (uint32_t)w, (uint32_t)h);
}

// 16. blood_ui_image_release
uint64_t blood_ui_image_release(uint64_t host, uint64_t image) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || image == 0uLL || image > UINT32_MAX) return 0uLL;
    ui_gpu_release_image(s->gpu, (uint32_t)image);
    return 1uLL;
}

// 17. blood_ui_screenshot
uint64_t blood_ui_screenshot(uint64_t host, const uint8_t *path, uint64_t path_len) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || !path || path_len == 0uLL || path_len >= 4096uLL) return 0uLL;
    if (memchr(path, 0, (size_t)path_len) != NULL) return 0uLL;
    char cpath[4096];
    memcpy(cpath, path, (size_t)path_len);
    cpath[path_len] = '\0';
    return ui_gpu_save_png(s->gpu, cpath) ? 1uLL : 0uLL;
}

// 18. blood_ui_read_pixels
uint64_t blood_ui_read_pixels(uint64_t host, uint8_t *dst, uint64_t dst_cap) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu) return 0uLL;
    return ui_gpu_read_pixels(s->gpu, dst, dst_cap);
}

// 19. blood_ui_display_at_pointer
uint64_t blood_ui_display_at_pointer(uint64_t host, UiDisplayMetrics *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap < 1uLL || s->headless) return 0uLL;
    POINT pt = { 0, 0 };
    HMONITOR mon = NULL;
    if (GetCursorPos(&pt)) {
        mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    }
    if (!mon && s->hwnd) {
        mon = MonitorFromWindow(s->hwnd, MONITOR_DEFAULTTONEAREST);
    }
    return fill_win_display_metrics(mon, s->hwnd, out) ? 1uLL : 0uLL;
}

// 20. blood_ui_window_display
uint64_t blood_ui_window_display(uint64_t host, UiDisplayMetrics *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap < 1uLL || s->headless || !s->hwnd) return 0uLL;
    HMONITOR mon = MonitorFromWindow(s->hwnd, MONITOR_DEFAULTTONEAREST);
    return fill_win_display_metrics(mon, s->hwnd, out) ? 1uLL : 0uLL;
}

// 21. blood_ui_set_ui_scale
uint64_t blood_ui_set_ui_scale(uint64_t host, uint64_t scale_milli) {
    BORROW_SHELL(s, host);
    if (!s || scale_milli == 0uLL) return 0uLL;
    if (scale_milli < 750uLL) scale_milli = 750uLL;
    if (scale_milli > 1600uLL) scale_milli = 1600uLL;
    float next_ui = (float)scale_milli / 1000.0f;
    if (fabsf(next_ui - ui_scale_of(s)) < 0.0005f) return 1uLL;
    s->ui_scale = next_ui;
    if (s->a11y) ui_win_a11y_set_scale(s->a11y, s->scale, next_ui);
    resize_hwnd_for_shell(s);
    resize_gpu_for_shell(s);
    return 1uLL;
}

// 22. blood_ui_ui_scale
float blood_ui_ui_scale(uint64_t host) {
    BORROW_SHELL(s, host);
    return ui_scale_of(s);
}

// 23. blood_ui_register_hotkey
static uint64_t unregister_hotkey_locked_slot(WinShell *s, uint32_t id) {
    for (uint32_t i = 0u; i < MAX_HOTKEYS; i++) {
        if (s->hotkeys[i].used && s->hotkeys[i].id == id) {
            if (!s->headless && s->hwnd) (void)UnregisterHotKey(s->hwnd, (int)id);
            s->hotkeys[i].used = false;
            s->hotkeys[i].id = 0u;
            return 1uLL;
        }
    }
    return 0uLL;
}

uint64_t blood_ui_register_hotkey(uint64_t host, uint64_t id, uint64_t key_code, uint64_t mods) {
    BORROW_SHELL(s, host);
    if (!s || id == 0uLL || id > 0xBFFFuLL || key_code > UINT32_MAX) return 0uLL;
    (void)unregister_hotkey_locked_slot(s, (uint32_t)id);
    int free_i = -1;
    for (int i = 0; i < (int)MAX_HOTKEYS && free_i < 0; i++) {
        if (!s->hotkeys[i].used) free_i = i;
    }
    if (free_i < 0) return 0uLL;
    if (!s->headless && s->hwnd) {
        UINT fs = MOD_NOREPEAT;
        if ((mods & UI_MOD_CMD) != 0uLL)   fs |= MOD_CONTROL;
        if ((mods & UI_MOD_SHIFT) != 0uLL) fs |= MOD_SHIFT;
        if ((mods & UI_MOD_OPT) != 0uLL)   fs |= MOD_ALT;
        if ((mods & UI_MOD_CTRL) != 0uLL)  fs |= MOD_WIN;
        if (!RegisterHotKey(s->hwnd, (int)id, fs, (UINT)key_code)) return 0uLL;
    }
    s->hotkeys[free_i].used = true;
    s->hotkeys[free_i].id = (uint32_t)id;
    return 1uLL;
}

// 24. blood_ui_unregister_hotkey
uint64_t blood_ui_unregister_hotkey(uint64_t host, uint64_t id) {
    BORROW_SHELL(s, host);
    if (!s || id > UINT32_MAX) return 0uLL;
    return unregister_hotkey_locked_slot(s, (uint32_t)id);
}

// 25. blood_ui_set_glass (UI_CAP_GLASS unset until D3D12 implements per-quad QUAD_FROST)
uint64_t blood_ui_set_glass(uint64_t host, const GlassKnobs *knobs, uint64_t count) {
    (void)host; (void)knobs; (void)count;
    return 0uLL;
}

// 26. blood_ui_upload_external_pixels
uint64_t blood_ui_upload_external_pixels(
    uint64_t host, uint64_t slot, const uint8_t *pixels, uint64_t pixels_len,
    uint64_t w, uint64_t h, uint64_t row_bytes, uint64_t order
) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || slot == 0uLL || slot > UI_MAX_EXTERNAL
        || w > UINT32_MAX || h > UINT32_MAX || row_bytes > UINT32_MAX || order > UINT32_MAX) {
        return 0uLL;
    }
    return ui_gpu_upload_external_pixels(
        s->gpu, (uint32_t)slot, pixels, pixels_len,
        (uint32_t)w, (uint32_t)h, (uint32_t)row_bytes, (uint32_t)order
    ) ? 1uLL : 0uLL;
}

// 27. blood_ui_clear_external_texture
uint64_t blood_ui_clear_external_texture(uint64_t host, uint64_t slot) {
    BORROW_SHELL(s, host);
    if (!s || !s->gpu || slot == 0uLL || slot > UI_MAX_EXTERNAL) return 0uLL;
    return ui_gpu_clear_external_texture(s->gpu, (uint32_t)slot) ? 1uLL : 0uLL;
}

// 28. blood_ui_evict_icon (UI_CAP_ICONS unset)
uint64_t blood_ui_evict_icon(uint64_t host, const uint8_t *key, uint64_t key_len) {
    (void)host; (void)key; (void)key_len;
    return 0uLL;
}

// 29. blood_ui_haptic (UI_CAP_HAPTICS unset)
uint64_t blood_ui_haptic(uint64_t host, uint64_t kind) {
    (void)host; (void)kind;
    return 0uLL;
}

// 30. blood_ui_set_screen_share_private
uint64_t blood_ui_set_screen_share_private(uint64_t host, uint64_t hidden) {
    BORROW_SHELL(s, host);
    if (!s || hidden > 1uLL) return 0uLL;
    s->screen_share_private = (hidden != 0uLL);
    if (s->headless || !s->hwnd) return 1uLL;
    return SetWindowDisplayAffinity(s->hwnd, s->screen_share_private ? WDA_EXCLUDEFROMCAPTURE : WDA_NONE) ? 1uLL : 0uLL;
}

// 31. blood_ui_set_dock_icon_visible (UI_CAP_DOCK_ICON unset)
uint64_t blood_ui_set_dock_icon_visible(uint64_t host, uint64_t visible) {
    (void)host; (void)visible;
    return 0uLL;
}

// 32. blood_ui_panel_has_key_focus
uint64_t blood_ui_panel_has_key_focus(uint64_t host) {
    BORROW_SHELL(s, host);
    if (!s) return 0uLL;
    if (s->headless || !s->is_panel || s->hidden || !s->hwnd) return 1uLL;
    return (GetForegroundWindow() == s->hwnd) ? 1uLL : 0uLL;
}

// 33. blood_ui_panel_origin
uint64_t blood_ui_panel_origin(uint64_t host, float *xy_out, uint64_t xy_cap) {
    BORROW_SHELL(s, host);
    if (!s || !xy_out || xy_cap < 2uLL) return 0uLL;
    if (!s->headless && s->hwnd) {
        RECT r = { 0 };
        if (GetWindowRect(s->hwnd, &r)) {
            float sc = s->scale > 0.0f ? s->scale : 1.0f;
            xy_out[0] = (float)r.left / sc;
            xy_out[1] = (float)r.top / sc;
            return 1uLL;
        }
    }
    if (s->has_origin) {
        xy_out[0] = s->win_x;
        xy_out[1] = s->win_y;
        return 1uLL;
    }
    return 0uLL;
}

// 34. blood_ui_set_panel_origin
uint64_t blood_ui_set_panel_origin(uint64_t host, float x, float y) {
    BORROW_SHELL(s, host);
    if (!s || !isfinite(x) || !isfinite(y)) return 0uLL;
    s->has_origin = true;
    s->win_x = x;
    s->win_y = y;
    if (s->headless || !s->hwnd) return 1uLL;
    float sc = s->scale > 0.0f ? s->scale : 1.0f;
    int px = (int)llround((double)x * (double)sc);
    int py = (int)llround((double)y * (double)sc);
    RECT cur = { 0 };
    if (GetWindowRect(s->hwnd, &cur)) {
        RECT want = { px, py, px + (cur.right - cur.left), py + (cur.bottom - cur.top) };
        HMONITOR mon = MonitorFromRect(&want, MONITOR_DEFAULTTONULL);
        if (mon != NULL) {
            SetWindowPos(s->hwnd, NULL, px, py, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
        }
    }
    return 1uLL;
}

// 35. blood_ui_hide_to_app (UI_CAP_HIDE_TO_APP unset)
uint64_t blood_ui_hide_to_app(uint64_t host, int32_t target_pid) {
    (void)host; (void)target_pid;
    return 0uLL;
}

// 36. blood_ui_launch_prev_pid (UI_CAP_HIDE_TO_APP unset)
int32_t blood_ui_launch_prev_pid(uint64_t host) {
    (void)host;
    return 0;
}

// 37. blood_ui_reload_shaders (UI_CAP_SHADER_RELOAD unset)
uint64_t blood_ui_reload_shaders(uint64_t host, const uint8_t *msl_src, uint64_t msl_len) {
    (void)host; (void)msl_src; (void)msl_len;
    return 0uLL;
}

// 38. blood_ui_shader_reload_status (UI_CAP_SHADER_RELOAD unset)
uint64_t blood_ui_shader_reload_status(uint64_t host, uint8_t *msg_out, uint64_t msg_cap) {
    (void)host; (void)msg_out; (void)msg_cap;
    return 0uLL;
}

// 39. blood_ui_a11y_update
uint64_t blood_ui_a11y_update(
    uint64_t host,
    const UiA11yNode *nodes, uint64_t node_count,
    const uint64_t *removed, uint64_t removed_count,
    const uint8_t *text_bytes, uint64_t text_len,
    uint64_t focus_id, uint64_t has_focus
) {
    BORROW_SHELL(s, host);
    if (!s || !s->a11y) return 0uLL;
    return ui_win_a11y_update(
        s->a11y, nodes, node_count, removed, removed_count,
        text_bytes, text_len, focus_id, has_focus != 0uLL
    ) ? 1uLL : 0uLL;
}

// 40. blood_ui_a11y_announce
uint64_t blood_ui_a11y_announce(uint64_t host, const uint8_t *text, uint64_t text_len, uint64_t polite) {
    BORROW_SHELL(s, host);
    if (!s || !s->a11y || !text || text_len == 0uLL) return 0uLL;
    return ui_win_a11y_announce(s->a11y, text, text_len, polite != 0uLL) ? 1uLL : 0uLL;
}

// 41. blood_ui_set_ime_cursor
uint64_t blood_ui_set_ime_cursor(uint64_t host, const UiImeCursor *cursor, uint64_t count) {
    BORROW_SHELL(s, host);
    if (!s || !cursor || count == 0uLL) return 0uLL;
    UiImeCursor next = cursor[0];
    bool deactivated = false;
    AcquireSRWLockExclusive(&s->mu);
    deactivated = (s->ime_cursor.active != 0u && next.active == 0u);
    s->ime_cursor = next;
    if (next.active == 0u) {
        s->ime_preedit_len = 0u;
        s->ime_preedit[0] = '\0';
    }
    ReleaseSRWLockExclusive(&s->mu);

    if (!s->headless && s->hwnd) {
        if (deactivated) {
            HIMC himc = ImmGetContext(s->hwnd);
            if (himc) {
                (void)ImmNotifyIME(himc, NI_COMPOSITIONSTR, CPS_CANCEL, 0u);
                ImmReleaseContext(s->hwnd, himc);
            }
        } else if (next.active != 0u) {
            sync_ime_windows(s);
        }
    }
    return 1uLL;
}

// 42. blood_ui_ime_preedit
uint64_t blood_ui_ime_preedit(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap == 0uLL) return 0uLL;
    size_t cap = out_cap > (uint64_t)UI_IME_BUF_CAP ? (size_t)UI_IME_BUF_CAP : (size_t)out_cap;
    uint64_t n = 0uLL;
    AcquireSRWLockShared(&s->mu);
    if (s->ime_preedit_len > 0u) {
        n = (uint64_t)ui_utf8_clamp((const uint8_t *)s->ime_preedit, s->ime_preedit_len, cap);
        if (n > 0uLL) memcpy(out, s->ime_preedit, (size_t)n);
        if (n < (uint64_t)cap) out[n] = 0u;
    }
    ReleaseSRWLockShared(&s->mu);
    return n;
}

// 43. blood_ui_ime_commit
uint64_t blood_ui_ime_commit(uint64_t host, uint8_t *out, uint64_t out_cap) {
    BORROW_SHELL(s, host);
    if (!s || !out || out_cap == 0uLL) return 0uLL;
    size_t cap = out_cap > (uint64_t)UI_IME_BUF_CAP ? (size_t)UI_IME_BUF_CAP : (size_t)out_cap;
    uint64_t n = 0uLL;
    AcquireSRWLockExclusive(&s->mu);
    n = (uint64_t)ui_ime_commit_queue_pop(&s->ime_commits, out, cap);
    ReleaseSRWLockExclusive(&s->mu);
    return n;
}

// Windows has no native caret map: pkg/ui/field_offsets.blood lays the line out in Blood
// over blood_ui_measure_text when this returns 0.
uint64_t blood_ui_field_offsets(uint64_t host, const uint8_t *text, uint64_t len, float size,
                                uint64_t face, const uint64_t *bytes, uint64_t count,
                                float *out, uint64_t cap) {
    (void)host; (void)text; (void)len; (void)size; (void)face; (void)bytes; (void)count; (void)out; (void)cap;
    return 0uLL;
}

uint64_t blood_ui_clipboard_read(uint64_t host, uint8_t *out, uint64_t cap) {
    return ui_win_clipboard_get_utf8(host, out, cap);
}
uint64_t blood_ui_clipboard_write(uint64_t host, const uint8_t *text, uint64_t len) {
    return ui_win_clipboard_set_utf8(host, text, len) ? 1 : 0;
}
