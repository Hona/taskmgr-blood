#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

// ============================================================================
// Deterministic mock data loader for the Task Manager replica.
//
// When TASKMGR_MOCK_JSON is set (handled by tm_win.c), tm_mock_load() parses a
// frozen snapshot JSON (<= 4 MB) plus optional cropped 16/24/32px RGBA icons
// (slot_1.rgba .. slot_199.rgba in icons_dir) and answers the usual tm_*
// query categories from that frozen data. No sampler, no tray icon, no disk
// writes. Every getter is crash-proof on missing/hostile data and truncates
// strings on UTF-8 code-point boundaries without ever emitting an embedded NUL.
//
// Extra UI-state categories answered by tm_mock_get_i64():
//   500 active (always 1 while loaded)      508 show_kernel_times (0)
//   501 sort_col (0)                        509 show_values (1)
//   502 sort_asc (1)                        510 show_full_user (0)
//   503 group_by_type (1)                   511 scroll_pos (0)
//   504 sel_row (-1)                        512 total virtual rows for the
//   505 hover_x (-100)                           active tab (see *_override)
//   506 hover_y (-100)                      513 accent_rgb override (0=default)
//   507 show_logical_cpu (0)                514 detail_sel_pid (0)
// ============================================================================

#ifdef __cplusplus
extern "C" {
#endif

bool     tm_mock_load(const wchar_t *json_path, const wchar_t *icons_dir);
void     tm_mock_free(void);
bool     tm_mock_active(void);
uint64_t tm_mock_gen(void);
int64_t  tm_mock_get_i64(uint32_t cat, uint32_t a, uint32_t b);
double   tm_mock_get_f64(uint32_t cat, uint32_t a, uint32_t b);
uint64_t tm_mock_get_str(uint32_t cat, uint32_t a, uint32_t b, uint8_t *out, uint64_t cap);
uint64_t tm_mock_get_f32s(uint32_t cat, uint32_t a, uint32_t b, float *out, uint64_t cap);
uint64_t tm_mock_get_icon(uint32_t slot, uint8_t *out, uint64_t cap);
uint32_t tm_mock_icon_rev(uint32_t slot);
void     tm_mock_set_opt(uint32_t key, int64_t val);
void     tm_mock_set_str(uint32_t key, const uint8_t *s, uint64_t len);
int64_t  tm_mock_action(uint32_t act, uint64_t a, uint64_t b, const uint8_t *text, uint64_t len);

#ifdef __cplusplus
}
#endif
