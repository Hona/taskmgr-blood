// tests/mica_dib_probe.c — standalone Win32 probe for Windows 11 Mica + GDI DIB BitBlt.
// Question: does SRCCOPY BitBlt of a 32-bit top-down premultiplied BGRA8 DIBSection onto a
// standard HWND with DWMWA_SYSTEMBACKDROP_TYPE = DWMSBT_MAINWINDOW + DwmExtendFrameIntoClientArea(-1)
// + DWMWA_CAPTION_COLOR = 0xFFFFFFFE preserve bit-exact Mica on alpha=0 pixels and opaque #191919
// on alpha=255 pixels?
// Build (x64 Native Tools):  clang-cl /std:c23 /W4 mica_dib_probe.c dwmapi.lib user32.lib gdi32.lib
// Run on an interactive Windows 11 desktop. Exit: 0 = PASS, 1 = FAIL, 2 = no DWM backdrop support.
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
#include <windows.h>
#include <dwmapi.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif
#ifndef DWMWA_CAPTION_COLOR
#define DWMWA_CAPTION_COLOR 35
#endif
#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE 38
#endif
#ifndef DWMSBT_MAINWINDOW
#define DWMSBT_MAINWINDOW 2
#endif

enum { DIB_W = 240, DIB_H = 120, ALPHA0_W = 80, OPAQUE_W = 80, PAINT_W = ALPHA0_W + OPAQUE_W };

static HDC g_memdc;
static int g_phase; // 0 = reference (client untouched), 1 = WM_PAINT blits alpha=0 + opaque rects

static LRESULT CALLBACK probe_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    (void)wp;
    switch (msg) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT ps;
            HDC hdc = BeginPaint(hwnd, &ps);
            if (g_phase >= 1 && g_memdc) {
                (void)BitBlt(hdc, 0, 0, PAINT_W, DIB_H, g_memdc, 0, 0, SRCCOPY);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

static void pump_ms(DWORD ms) {
    ULONGLONG end = GetTickCount64() + ms;
    for (;;) {
        MSG m;
        while (PeekMessageW(&m, NULL, 0, 0, PM_REMOVE)) {
            if (m.message == WM_QUIT) return;
            TranslateMessage(&m);
            DispatchMessageW(&m);
        }
        if (GetTickCount64() >= end) break;
        Sleep(10);
    }
    (void)DwmFlush();
}

static int snap_client(HWND hwnd, int cx, int cy, uint8_t rgb[3]) {
    POINT pt = { cx, cy };
    if (!ClientToScreen(hwnd, &pt)) return 0;
    HDC sdc = GetDC(NULL);
    if (!sdc) return 0;
    COLORREF c = GetPixel(sdc, pt.x, pt.y);
    ReleaseDC(NULL, sdc);
    if (c == CLR_INVALID) return 0;
    rgb[0] = (uint8_t)(c & 0xFFu);          // R
    rgb[1] = (uint8_t)((c >> 8) & 0xFFu);   // G
    rgb[2] = (uint8_t)((c >> 16) & 0xFFu);  // B
    return 1;
}

static int eq3(const uint8_t a[3], const uint8_t b[3]) {
    return a[0] == b[0] && a[1] == b[1] && a[2] == b[2];
}

int main(void) {
    (void)SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

    BITMAPINFO bi;
    memset(&bi, 0, sizeof bi);
    bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth = DIB_W;
    bi.bmiHeader.biHeight = -DIB_H; // top-down
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;

    HDC sdc0 = GetDC(NULL);
    uint8_t *bits = NULL;
    HBITMAP dib = CreateDIBSection(sdc0, &bi, DIB_RGB_COLORS, (void **)&bits, NULL, 0);
    if (sdc0) ReleaseDC(NULL, sdc0);
    g_memdc = CreateCompatibleDC(NULL);
    if (!dib || !bits || !g_memdc) { puts("FAIL: DIB setup"); return 1; }
    (void)SelectObject(g_memdc, dib);
    for (int y = 0; y < DIB_H; y++) {
        uint8_t *row = bits + (size_t)y * (size_t)DIB_W * 4u;
        memset(row, 0, (size_t)ALPHA0_W * 4u); // premultiplied BGRA8 alpha=0: (0,0,0,0)
        for (int x = ALPHA0_W; x < PAINT_W; x++) {
            row[x * 4 + 0] = 0x19u; // B
            row[x * 4 + 1] = 0x19u; // G
            row[x * 4 + 2] = 0x19u; // R
            row[x * 4 + 3] = 0xFFu; // A: opaque #191919
        }
    }

    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof wc);
    wc.cbSize = sizeof wc;
    wc.lpfnWndProc = probe_wndproc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.hbrBackground = NULL;
    wc.lpszClassName = L"MicaDibProbeWnd";
    if (!RegisterClassExW(&wc)) { puts("FAIL: RegisterClassExW"); return 1; }

    HWND hwnd = CreateWindowExW(0, wc.lpszClassName, L"Mica DIB probe", WS_OVERLAPPEDWINDOW,
                                120, 120, 520, 380, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd) { puts("FAIL: CreateWindowExW"); return 1; }

    BOOL dark = TRUE;
    HRESULT hr_dark = DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, sizeof dark);
    int backdrop = DWMSBT_MAINWINDOW;
    HRESULT hr_backdrop = DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, sizeof backdrop);
    COLORREF caption = (COLORREF)0xFFFFFFFEu; // DWMWA_COLOR_NONE
    HRESULT hr_caption = DwmSetWindowAttribute(hwnd, DWMWA_CAPTION_COLOR, &caption, sizeof caption);
    MARGINS margins = { -1, -1, -1, -1 };
    HRESULT hr_margins = DwmExtendFrameIntoClientArea(hwnd, &margins);

    ShowWindow(hwnd, SW_SHOW);
    (void)SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    (void)SetForegroundWindow(hwnd);
    g_phase = 0;
    (void)InvalidateRect(hwnd, NULL, FALSE);
    (void)UpdateWindow(hwnd);
    pump_ms(150);

    uint8_t mica_ref[3] = {0}, opaque_pos_ref[3] = {0}, untouched_ref[3] = {0};
    int ok0 = snap_client(hwnd, ALPHA0_W / 2, DIB_H / 2, mica_ref)
           && snap_client(hwnd, ALPHA0_W + OPAQUE_W / 2, DIB_H / 2, opaque_pos_ref)
           && snap_client(hwnd, PAINT_W + 40, DIB_H / 2, untouched_ref);

    g_phase = 1;
    (void)InvalidateRect(hwnd, NULL, FALSE);
    (void)UpdateWindow(hwnd);
    pump_ms(150);

    uint8_t mica_after[3] = {0}, opaque_after[3] = {0}, untouched_after[3] = {0};
    int ok1 = snap_client(hwnd, ALPHA0_W / 2, DIB_H / 2, mica_after)
           && snap_client(hwnd, ALPHA0_W + OPAQUE_W / 2, DIB_H / 2, opaque_after)
           && snap_client(hwnd, PAINT_W + 40, DIB_H / 2, untouched_after);

    printf("dwm: dark=0x%08lX backdrop=0x%08lX caption=0x%08lX margins=0x%08lX\n",
           (unsigned long)hr_dark, (unsigned long)hr_backdrop,
           (unsigned long)hr_caption, (unsigned long)hr_margins);
    printf("ref    : alpha0=%02X%02X%02X opaquePos=%02X%02X%02X untouched=%02X%02X%02X\n",
           mica_ref[0], mica_ref[1], mica_ref[2], opaque_pos_ref[0], opaque_pos_ref[1],
           opaque_pos_ref[2], untouched_ref[0], untouched_ref[1], untouched_ref[2]);
    printf("painted: alpha0=%02X%02X%02X opaque=%02X%02X%02X untouched=%02X%02X%02X\n",
           mica_after[0], mica_after[1], mica_after[2], opaque_after[0], opaque_after[1],
           opaque_after[2], untouched_after[0], untouched_after[1], untouched_after[2]);

    if (FAILED(hr_backdrop)) { puts("UNSUPPORTED: DWMWA_SYSTEMBACKDROP_TYPE"); return 2; }
    if (!ok0 || !ok1) { puts("FAIL: screen capture failed"); return 1; }

    int opaque_ok = opaque_after[0] == 0x19u && opaque_after[1] == 0x19u && opaque_after[2] == 0x19u;
    int ref_nonblack = mica_ref[0] != 0u || mica_ref[1] != 0u || mica_ref[2] != 0u;
    int mica_ok = ref_nonblack && eq3(mica_after, mica_ref);
    int untouched_ok = eq3(untouched_after, untouched_ref);
    int pass = opaque_ok && mica_ok && untouched_ok;
    printf("checks: opaque_191919=%s alpha0_mica_bit_exact=%s (ref_nonblack=%s) untouched_stable=%s\n",
           opaque_ok ? "ok" : "BAD", mica_ok ? "ok" : "BAD", ref_nonblack ? "ok" : "BAD",
           untouched_ok ? "ok" : "BAD");
    puts(pass ? "PASS" : "FAIL");

    DestroyWindow(hwnd);
    DeleteObject(dib);
    DeleteDC(g_memdc);
    return pass ? 0 : 1;
}
