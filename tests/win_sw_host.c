// Headless Windows UI regression: link with the same four C sources as the software package.
#include <assert.h>
#include <stdlib.h>
#include <windows.h>
#include "ui_win.h"
#include "ui_clips.h"

static void check_input(uint64_t host) {
    // Enter must route as a named key, never as a second text commit.
    int32_t key = ui_win_vk_to_key(VK_RETURN);
    uint16_t pending = 0u;
    assert(key == UI_KEY_ENTER && !ui_win_decode_wm_char(&pending, '\r'));
    assert(!ui_win_decode_wm_char(&pending, 0xD83Du));
    assert(ui_win_decode_wm_char(&pending, 0xDE00u) == 0x1F600u);
    uint16_t space = ' ';
    assert(ui_win_classify_space_key(0, false, true, 1, &space, 1) == UI_WIN_SPACE_SKIP_TRANSLATE);
    assert(ui_win_classify_space_key(0, false, true, -1, NULL, 0) == UI_WIN_SPACE_SKIP_DISPATCH);
    HostEvent ev[2];
    assert(blood_ui_post_event(host, 7u, ui_win_repeat_mod(1uLL << 30), key, 28));
    assert(blood_ui_post_event(host, UI_EV_KEY_UP, 0u, key, 28));
    assert(blood_ui_poll(host, 0, ev, 2) == 2);
    assert(ev[0].kind == 7 && ev[0].a == UI_KEY_ENTER && ev[0].mods == UI_MOD_REPEAT);
    assert(ev[1].kind == UI_EV_KEY_UP && ev[1].b == 28 && !ev[1].mods);
}

// Draw only the last graph's primitives. The same pixels must survive a
// direct frame and a band reorder with invalid clips on the fallback path.
static void check_dense_graphs(uint64_t host, uint32_t *pixels, uint32_t w, uint32_t h) {
    enum { NS = 128 * 59, NT = NS * 2 };
    TriInst *tris = calloc(NT, sizeof(*tris));
    StrokeInst *lines = calloc(NS, sizeof(*lines));
    assert(tris && lines);
    for (unsigned i = 0; i < NT; ++i) tris[i].meta[0] = UI_NO_CLIP;
    for (unsigned i = 0; i < NS; ++i) lines[i].meta[0] = UI_NO_CLIP;
    blood_f16x4 green = ui_f16x4(0, 1, 0, 1);
    tris[NT - 1] = (TriInst){ .a = {4,4}, .b = {56,4}, .c = {4,44},
        .ink_a = green, .ink_b = green, .ink_c = green, .meta = {UI_NO_CLIP} };
    lines[NS - 1] = (StrokeInst){ .ctrl = {66,24,94,24}, .end_w = {122,24,3,56},
        .arc = ui_f16x4(0,1,0,0), .ink = ui_f16x4(0,0,1,1), .meta = {UI_NO_CLIP} };
    size_t bytes = (size_t)w * h * 4;
    for (unsigned pass = 0; pass < 2; ++pass) {
        if (pass) {
            tris[0].meta[1] = 2u << UI_TRI_BAND_SHIFT;
            lines[0].meta[2] = UI_STROKE_OVERLAY;
            tris[1] = tris[NT - 1];
            tris[1].meta[0] = 0; // no frame clips
            tris[1].meta[1] = UI_FLAG_OVERLAY;
            tris[1].ink_a = tris[1].ink_b = tris[1].ink_c = ui_f16x4(1,0,0,1);
        }
        blood_ui_present_frame(host, NULL, 0, tris, NT, NULL, 0, NULL, 0, NULL, 0,
                               lines, NS, NULL, 0, NULL, 0, UI_PRESENT_OFFSCREEN, 0);
        assert(blood_ui_read_pixels(host, (uint8_t *)pixels, bytes) == bytes);
        assert(pixels[(h / 4) * w + w / 8] == 0xFF00FF00u);
        assert(pixels[(h / 2) * w + 3 * w / 4] == 0xFF0000FFu);
    }
    free(lines);
    free(tris);
}

int main(void) {
    uint64_t host = blood_ui_open(128, 48, NULL, 0, UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
    assert(host);
    check_input(host);
    uint64_t dims = blood_ui_read_pixels(host, NULL, 0);
    uint32_t w = (uint32_t)(dims >> 32), h = (uint32_t)dims;
    size_t bytes = (size_t)w * h * 4u;
    uint32_t *pixels = malloc(bytes);
    assert(pixels && w && h);
    const uint8_t text[] = "gearABC";
    IconRun icon = { .rect = { 4, 4, 36, 36 }, .kind = UI_ICON_SYMBOL, .byte_len = 4,
                     .rgba = {255, 255, 255, 255} };
    TextRun run = { .rect = { 64, 4, 60, 36 }, .byte_off = 4, .byte_len = 3, .size_milli = 16 * 14,
                    .align = UI_RUN_BANDED | UI_RUN_CLIP_INDEX | UI_RUN_TRIM_CAP,
                    .rgba = {255, 255, 255, 255} };
    uint32_t style[] = { UI_NO_CLIP, 3u };
    memcpy(&run.clip, style, sizeof(style));
    run.clip[2] = 1.25f;
    run.clip[3] = 1.5f;
    QuadInst q[3] = {
        { .rect = { 60, 0, 68, 48 }, .flags = 2u << UI_FLAG_DRAW_BAND_SHIFT, .fill = ui_f16x4(0,0,1,1) },
        { .rect = { 0, 0, 128, 48 }, .fill = ui_f16x4(1,0,0,1) },
        { .rect = { 0, 0, 128, 48 }, .flags = UI_FLAG_CLIP_INDEX, .fill = ui_f16x4(0,1,0,1) },
    };
    for (unsigned pass = 0; pass < 2; pass++) {
        // An invalid clip must not alias the icon's newly appended slot. Moving
        // the blue quad past the text band should then hide all the lettering.
        if (pass) q[0].flags = 4u << UI_FLAG_DRAW_BAND_SHIFT;
        blood_ui_present_frame(host, q, 3, NULL, 0, &icon, 1, &run, 1, text, sizeof(text)-1,
                               NULL, 0, NULL, 0, NULL, 0, UI_PRESENT_OFFSCREEN, 0);
        assert(blood_ui_read_pixels(host, (uint8_t *)pixels, bytes) == bytes);
        assert(pixels[0] == 0xFFFF0000u && pixels[w-1] == 0xFF0000FFu);
        bool saw_icon = false, saw_text = false;
        for (uint32_t y = 0; y < h; y++) {
            for (uint32_t x = 0; x < w; x++) {
                if (!(pixels[(size_t)y * w + x] & 0xFF00u)) continue;
                if (x < w / 2) saw_icon = true;
                else saw_text = true;
            }
        }
        assert(saw_icon && saw_text == !pass);
    }
    check_dense_graphs(host, pixels, w, h);
    free(pixels);
    return (int)blood_ui_close(host);
}
