// Software-specific extensions to Blood's Windows host interface.
#pragma once
#include "ui_win.h"

uint64_t tm_finish_capture(uint64_t host);
const uint8_t *ui_text_atlas_rgb(const UiText *t);
void ui_gpu_refresh_cleartype(UiGpu *g);
void ui_gpu_paint_hwnd(UiGpu *g, void *hdc, int x, int y, int w, int h);