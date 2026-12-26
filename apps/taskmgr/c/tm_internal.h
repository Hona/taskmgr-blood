#pragma once
#include "tm_abi.h"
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
#include <stdatomic.h>

#ifdef __cplusplus
extern "C" {
#endif

// Provided by pkg/ui/win/shell_win.c
extern void    *ui_win_hwnd_for_host(uint64_t host);
extern uint64_t ui_win_post_wake(uint64_t host);

// Provided by tm_win.c
HWND     tm_win_hwnd(void);
uint64_t tm_win_host(void);
void     tm_win_wake(void);
void     tm_win_update_tray(double cpu_pct);
void     tm_win_set_last_msg(const char *msg);
void     tm_win_set_last_msg_ex(const char *msg, int is_err);
void     tm_win_get_last_msg(char *out, size_t cap);
void     tm_win_set_browse_result(const char *path);
void     tm_win_get_browse_result(char *out, size_t cap);

// Shared native sample record; never exposed over the Blood FFI.
typedef struct TmProc {
    uint32_t pid, ppid, session_id;
    uint64_t create_time;
    int64_t  cpu_time_100ns;
    uint32_t threads, handles;
    int32_t  base_priority;
    uint32_t status;          // 0 Running, 1 Suspended, 2 Not responding
    uint32_t status_flags;    // bit0 efficiency, bit1 suspended
    uint32_t priority_class;  // 0 Realtime .. 5 Low
    uint32_t is_app;
    uint32_t section_id;
    uint32_t icon_slot;
    uint32_t exe_icon_slot;
    uint32_t is_uwp;
    uint32_t gdi_objects, user_objects;
    double   cpu_pct;
    uint64_t mem_private, mem_ws, mem_peak_ws, mem_commit;
    uint64_t paged_pool, nonpaged_pool, page_faults, page_faults_delta;
    uint64_t io_reads, io_writes, io_other;
    uint64_t io_read_bytes, io_write_bytes, io_other_bytes;
    uint64_t mem_ws_delta;
    double   disk_bps, net_bps, gpu_pct;
    char name[64];
    char display[96];
    char pkg[96];
    char pkg_desc[96];
    char win_title[128];
    char desc[96];
    char pub[64];
    char exe_path[260];
    char user[64];
    char arch[12];
    char gpu_engine[32];
} TmProc;

// Provided by tm_meta.c
void     tm_meta_init(void);
void     tm_meta_stop(void);
void     tm_meta_request(uint32_t pid, const wchar_t *exe_name);
bool     tm_meta_try_request(uint32_t pid, const wchar_t *exe_name);
uint32_t tm_meta_icon_for_aumid(const wchar_t *aumid);
void     tm_meta_get_cmd_w(uint32_t pid, wchar_t *out, size_t cap);
void     tm_meta_fill_proc(TmProc *p);
void     tm_meta_get_command(uint32_t pid, char *out, size_t cap);
uint32_t tm_meta_icon_for_path(const wchar_t *path);
uint32_t tm_meta_icon_for_path_small(const wchar_t *path);
uint32_t tm_meta_icon_rev(uint32_t slot);
void     tm_meta_get_path_w(uint32_t pid, wchar_t *out, size_t cap);
void     tm_meta_prioritize(uint32_t pid);
bool     tm_meta_aumid_display(const wchar_t *aumid, char *out, size_t cap);
typedef void (*TmUwpAppCb)(const char *name, uint32_t icon_slot, void *ctx);
void     tm_meta_enum_uwp_apps(TmUwpAppCb cb, void *ctx);
bool     tm_meta_find_aumid_by_pfn(const wchar_t *pfn, wchar_t *aumid_out, size_t acap, char *name_out, size_t ncap);
void     tm_meta_uwp_prefetch_start(void);
void     tm_meta_uwp_enum_bg(void);
uint32_t tm_meta_uwp_icon_for_name(const char *name);
uint32_t tm_meta_uwp_icon_cached(const char *name);
uint32_t tm_meta_icon_blank_doc(void);

// Provided by tm_sys.c
void     tm_sys_start(uint64_t host);
void     tm_sys_stop(void);
void     tm_sys_force_refresh(void);
int64_t  tm_get_i64_sys(uint32_t cat, uint32_t a, uint32_t b);
void     tm_set_opt_sys(uint32_t key, int64_t val);
int64_t  tm_sys_action(uint32_t act, uint64_t a, uint64_t b, const char *text);
void     tm_sys_get_perf_summary(uint32_t sub, char *out, size_t cap);
bool     tm_sys_get_startup_entry(uint32_t orig_idx, bool *enabled, uint32_t *source,
                                  wchar_t *reg_name, size_t rn_cap,
                                  wchar_t *reg_path, size_t rp_cap,
                                  wchar_t *cmd, size_t cmd_cap);
void     tm_sys_refresh_startup_and_services(void);
void     tm_sys_delete_history(void);
void     tm_sys_mark_eff_dirty(void);
bool     tm_sys_is_pid_explorer(uint32_t pid);
bool     tm_sys_get_startup_entry_ex(uint32_t orig_idx, bool *enabled, uint32_t *source,
                                     bool *is_hklm,
                                     wchar_t *reg_name, size_t rn_cap,
                                     wchar_t *reg_path, size_t rp_cap,
                                     wchar_t *cmd, size_t cmd_cap);

// Provided by tm_actions.c
int64_t  tm_action_sys(uint32_t act, uint64_t a, uint64_t b, const uint8_t *text, uint64_t len);
int64_t  tm_actions_get_i64(uint32_t cat, uint32_t a, uint32_t b);
uint64_t tm_actions_get_str(uint32_t cat, uint32_t a, uint32_t b, uint8_t *out, uint64_t cap);

// Shared UTF-8 / string formatting helpers (defined in tm_win.c)
size_t   tm_wstr_to_utf8(const wchar_t *ws, char *out, size_t cap);
size_t   tm_utf8_to_wstr(const char *s, size_t len, wchar_t *out, size_t cap);
uint64_t tm_copy_str(const char *src, uint8_t *out, uint64_t cap);
void     tm_fmt_u64_commas(uint64_t v, char *out, size_t cap);
void     tm_fmt_f64_commas1(double v, char *out, size_t cap);
bool     tm_str_icontains(const char *hay, const char *needle);

#ifdef __cplusplus
}
#endif