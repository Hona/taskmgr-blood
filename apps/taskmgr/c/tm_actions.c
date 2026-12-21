#define _CRT_SECURE_NO_WARNINGS
#include "tm_internal.h"
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <wchar.h>
#include <shellapi.h>
#include <commdlg.h>
#include <tlhelp32.h>
#include <winsvc.h>
#include <wtsapi32.h>
#include <winreg.h>

#ifndef PROCESS_QUERY_LIMITED_INFORMATION
#define PROCESS_QUERY_LIMITED_INFORMATION 0x1000
#endif
#ifndef PROCESS_SUSPEND_RESUME
#define PROCESS_SUSPEND_RESUME 0x0800
#endif

#define TM_PATH_CAP 2048
#define TM_SVC_NAME_CAP 512

#ifndef TM_ACT_END_GROUP
#define TM_ACT_END_GROUP 72
#endif
#ifndef TM_ACT_SWITCH_TO
#define TM_ACT_SWITCH_TO 73
#endif

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------
static void wcopy_n(wchar_t *dst, size_t cap, const wchar_t *src) {
    if (!dst || cap == 0) return;
    if (!src) { dst[0] = 0; return; }
    size_t i = 0;
    while (i + 1 < cap && src[i]) {
        dst[i] = src[i];
        i++;
    }
    dst[i] = 0;
}

// Shrink a byte length so it never ends in the middle of a UTF-8 sequence.
// s[n] is the first excluded byte; if it is a continuation byte, the
// character that owns it started earlier, so drop the whole character.
static size_t utf8_trim_partial(const char *s, size_t n) {
    if (!s) return 0;
    while (n > 0 && ((unsigned char)s[n] & 0xC0) == 0x80) n--;
    return n;
}

static size_t copy_text_utf8(const uint8_t *text, uint64_t len, char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    out[0] = 0;
    if (!text || len == 0) return 0;
    size_t total = (size_t)len;
    size_t n = total;
    bool truncated = false;
    if (n >= cap) { n = cap - 1; truncated = true; }
    memcpy(out, text, n);
    out[n] = 0;
    if (truncated) {
        n = utf8_trim_partial(out, n);
        out[n] = 0;
    }
    while (n > 0 && out[n - 1] == 0) out[--n] = 0;
    return n;
}

static void trim_utf8(char *s) {
    if (!s) return;
    char *p = s;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    size_t len = strlen(p);
    if (p != s) memmove(s, p, len + 1);
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\r' || s[len - 1] == '\n')) s[--len] = 0;
}

static void trim_ws_w(wchar_t *s) {
    if (!s) return;
    wchar_t *p = s;
    while (*p == L' ' || *p == L'\t' || *p == L'\r' || *p == L'\n') p++;
    size_t len = wcslen(p);
    if (p != s) memmove(s, p, (len + 1) * sizeof(wchar_t));
    while (len > 0 && (s[len - 1] == L' ' || s[len - 1] == L'\t' || s[len - 1] == L'\r' || s[len - 1] == L'\n')) s[--len] = 0;
}

static const wchar_t *skip_ws_w(const wchar_t *p) {
    while (*p == L' ' || *p == L'\t') p++;
    return p;
}

static bool file_exists_w(const wchar_t *path) {
    if (!path || !path[0]) return false;
    DWORD a = GetFileAttributesW(path);
    return a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY);
}

static bool wstr_icontains(const wchar_t *hay, const wchar_t *needle) {
    if (!hay || !needle) return false;
    if (!needle[0]) return true;
    size_t nl = wcslen(needle);
    for (const wchar_t *p = hay; *p; ++p) {
        if (_wcsnicmp(p, needle, nl) == 0) return true;
    }
    return false;
}

static void basename_w(const wchar_t *path, wchar_t *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = 0;
    if (!path) return;
    const wchar_t *base = path;
    for (const wchar_t *p = path; *p; ++p) {
        if (*p == L'\\' || *p == L'/') base = p + 1;
    }
    wcopy_n(out, cap, base);
}

static void format_win_error_utf8(DWORD err, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = 0;
    wchar_t wbuf[512];
    memset(wbuf, 0, sizeof(wbuf));
    DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                             NULL, err, 0, wbuf, 512, NULL);
    if (n > 0) {
        while (n > 0 && (wbuf[n - 1] == L'\r' || wbuf[n - 1] == L'\n' ||
                         wbuf[n - 1] == L' ' || wbuf[n - 1] == L'.')) {
            wbuf[--n] = 0;
        }
        tm_wstr_to_utf8(wbuf, out, cap);
    }
    if (!out[0]) snprintf(out, cap, "error %lu", (unsigned long)err);
}

static bool get_proc_ptr(HMODULE mod, const char *name, void *fn_out, size_t fn_size) {
    if (!mod || !fn_out || fn_size == 0) return false;
    FARPROC p = GetProcAddress(mod, name);
    if (!p) return false;
    memset(fn_out, 0, fn_size);
    size_t n = sizeof(p) < fn_size ? sizeof(p) : fn_size;
    memcpy(fn_out, &p, n);
    return true;
}

// ---------------------------------------------------------------------------
// User-visible status / error toasts
// ---------------------------------------------------------------------------
static const char *win_err_short_name(DWORD err) {
    switch (err) {
        case 5: return "Access denied";
        case 2: return "File not found";
        case 87: return "Invalid parameter";
        case 1056: return "Service already running";
        case 1062: return "Service not started";
        case 1223: return "Cancelled by user";
        default: return NULL;
    }
}

static void set_err_msg(const char *msg) {
    tm_win_set_last_msg_ex(msg ? msg : "", 1);
    tm_win_wake();
}

static void set_info_msg(const char *msg) {
    tm_win_set_last_msg_ex(msg ? msg : "", 0);
    tm_win_wake();
}

static void set_err_gle(const char *prefix, DWORD err) {
    char reason[64];
    const char *nm = win_err_short_name(err);
    if (nm) snprintf(reason, sizeof(reason), "%s", nm);
    else snprintf(reason, sizeof(reason), "Error %lu", (unsigned long)err);
    char buf[512];
    if (prefix && prefix[0]) snprintf(buf, sizeof(buf), "%s: %s", prefix, reason);
    else snprintf(buf, sizeof(buf), "%s", reason);
    tm_win_set_last_msg_ex(buf, 1);
    tm_win_wake();
}

static DWORD ntstatus_to_win32(LONG status) {
    typedef ULONG (WINAPI *tm_fn_rtl_nt_to_dos)(LONG);
    HMODULE nt = GetModuleHandleW(L"ntdll.dll");
    if (nt) {
        tm_fn_rtl_nt_to_dos fn = NULL;
        if (get_proc_ptr(nt, "RtlNtStatusToDosError", &fn, sizeof(fn)) && fn) {
            ULONG e = fn(status);
            if (e != 0) return (DWORD)e;
        }
    }
    return (DWORD)status;
}

// ---------------------------------------------------------------------------
// Process helpers
// ---------------------------------------------------------------------------
static bool get_pid_path(uint32_t pid, wchar_t *out, size_t cap) {
    if (!out || cap == 0) return false;
    out[0] = 0;
    if (pid == 0) return false;
    tm_meta_get_path_w(pid, out, cap);
    out[cap - 1] = 0;
    if (out[0]) return true;
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return false;
    DWORD len = (DWORD)(cap - 1);
    BOOL ok = QueryFullProcessImageNameW(h, 0, out, &len);
    CloseHandle(h);
    if (!ok) {
        out[0] = 0;
        return false;
    }
    out[len < cap ? len : cap - 1] = 0;
    return true;
}

static bool terminate_pid_ex(uint32_t pid, DWORD *err_out) {
    if (err_out) *err_out = 0;
    if (pid == 0) {
        if (err_out) *err_out = ERROR_INVALID_PARAMETER;
        return false;
    }
    HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
    if (!h) {
        if (err_out) *err_out = GetLastError();
        return false;
    }
    BOOL ok = TerminateProcess(h, 1);
    DWORD e = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok && err_out) *err_out = e ? e : ERROR_GEN_FAILURE;
    return ok != FALSE;
}

typedef struct TmProcEnt {
    uint32_t pid;
    uint32_t ppid;
} TmProcEnt;

static void terminate_descendants(uint32_t pid, const TmProcEnt *procs, int n, int depth,
                                  bool *any_killed, bool *all_killed, DWORD *last_err) {
    if (depth > 32) return;
    for (int i = 0; i < n; ++i) {
        if (procs[i].pid == 0 || procs[i].pid == pid) continue;
        if (procs[i].ppid == pid) {
            terminate_descendants(procs[i].pid, procs, n, depth + 1, any_killed, all_killed, last_err);
        }
    }
    if (pid != 0) {
        DWORD err = 0;
        if (terminate_pid_ex(pid, &err)) *any_killed = true;
        else {
            *all_killed = false;
            if (last_err && err) *last_err = err;
        }
    }
}

static int64_t end_process_tree(uint32_t pid) {
    if (pid == 0) {
        set_err_gle("Could not end process tree", ERROR_INVALID_PARAMETER);
        return 0;
    }
    bool any_killed = false;
    bool all_killed = true;
    bool snapshot_ok = false;
    DWORD last_err = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap != INVALID_HANDLE_VALUE && snap != NULL) {
        const int max_procs = 4096;
        TmProcEnt *procs = (TmProcEnt *)malloc((size_t)max_procs * sizeof(TmProcEnt));
        int n = 0;
        if (procs) {
            PROCESSENTRY32W pe;
            memset(&pe, 0, sizeof(pe));
            pe.dwSize = sizeof(pe);
            if (Process32FirstW(snap, &pe)) {
                do {
                    if (n < max_procs) {
                        procs[n].pid = pe.th32ProcessID;
                        procs[n].ppid = pe.th32ParentProcessID;
                        n++;
                    }
                } while (Process32NextW(snap, &pe));
            }
            terminate_descendants(pid, procs, n, 0, &any_killed, &all_killed, &last_err);
            snapshot_ok = true;
            free(procs);
        }
        CloseHandle(snap);
    }
    if (!snapshot_ok) {
        if (terminate_pid_ex(pid, &last_err)) any_killed = true;
        else all_killed = false;
    }
    int64_t result = (all_killed && any_killed) ? 1 : 0;
    if (result) {
        tm_sys_force_refresh();
    } else {
        set_err_gle("Could not end process tree", last_err ? last_err : ERROR_ACCESS_DENIED);
    }
    return result;
}

static bool auto_restart_shell_enabled(void) {
    HKEY k = NULL;
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Winlogon",
                      0, KEY_QUERY_VALUE, &k) != ERROR_SUCCESS) {
        return true; // Windows default is enabled
    }
    DWORD v = 1, type = 0, sz = sizeof(v);
    bool enabled = true;
    if (RegQueryValueExW(k, L"AutoRestartShell", NULL, &type, (LPBYTE)&v, &sz) == ERROR_SUCCESS && type == REG_DWORD) {
        enabled = v != 0;
    }
    RegCloseKey(k);
    return enabled;
}

static bool explorer_respawned(uint32_t old_pid, bool have_session, DWORD session_id) {
    bool found = false;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE || snap == NULL) return false;
    PROCESSENTRY32W pe;
    memset(&pe, 0, sizeof(pe));
    pe.dwSize = sizeof(pe);
    if (Process32FirstW(snap, &pe)) {
        do {
            if (pe.th32ProcessID == old_pid) continue;
            if (_wcsicmp(pe.szExeFile, L"explorer.exe") != 0) continue;
            if (!have_session) { found = true; break; }
            DWORD sid = 0;
            if (ProcessIdToSessionId(pe.th32ProcessID, &sid) && sid == session_id) {
                found = true;
                break;
            }
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
    return found;
}

static void split_command_w(const wchar_t *cmd, wchar_t *exe, size_t exe_cap,
                            wchar_t *args, size_t args_cap) {
    if (exe && exe_cap) exe[0] = 0;
    if (args && args_cap) args[0] = 0;
    if (!cmd || !exe || exe_cap == 0) return;
    const wchar_t *c = skip_ws_w(cmd);
    if (!*c) return;
    if (*c == L'"') {
        c++;
        const wchar_t *end = wcschr(c, L'"');
        size_t len = end ? (size_t)(end - c) : wcslen(c);
        if (len >= exe_cap) len = exe_cap - 1;
        wmemcpy(exe, c, len);
        exe[len] = 0;
        if (end && args && args_cap) {
            wcopy_n(args, args_cap, skip_ws_w(end + 1));
        }
        return;
    }
    if (file_exists_w(c)) {
        wcopy_n(exe, exe_cap, c);
        return;
    }
    size_t len = wcslen(c);
    bool found = false;
    for (size_t i = len; i >= 1; --i) {
        if (i < len && c[i] != L' ' && c[i] != L'\t') continue;
        size_t cl = i;
        while (cl > 0 && (c[cl - 1] == L' ' || c[cl - 1] == L'\t')) cl--;
        if (cl == 0 || cl >= 1024) continue;
        wchar_t cand[1024];
        wmemcpy(cand, c, cl);
        cand[cl] = 0;
        if (file_exists_w(cand)) {
            wcopy_n(exe, exe_cap, cand);
            if (args && args_cap) wcopy_n(args, args_cap, skip_ws_w(c + i));
            found = true;
            break;
        }
    }
    if (found) return;
    const wchar_t *sp = c;
    while (*sp && *sp != L' ' && *sp != L'\t') sp++;
    size_t el = (size_t)(sp - c);
    if (el >= exe_cap) el = exe_cap - 1;
    wmemcpy(exe, c, el);
    exe[el] = 0;
    while (el > 0 && exe[el - 1] == L'"') exe[--el] = 0;
    if (args && args_cap) wcopy_n(args, args_cap, skip_ws_w(sp));
}

static int64_t restart_process(uint32_t pid) {
    if (pid == 0) {
        set_err_gle("Could not restart process", ERROR_INVALID_PARAMETER);
        return 0;
    }
    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    get_pid_path(pid, path, TM_PATH_CAP);

    // Detect explorer.exe by cached/direct path OR the shared sys helper
    // (works even when the full image path is not cached yet).
    bool is_explorer = false;
    if (path[0]) {
        wchar_t base[256];
        base[0] = 0;
        basename_w(path, base, 256);
        if (_wcsicmp(base, L"explorer.exe") == 0) is_explorer = true;
    }
    if (!is_explorer && tm_sys_is_pid_explorer(pid)) is_explorer = true;

    // Read the original command line before terminating (non-explorer only).
    wchar_t cmdw[1024];
    cmdw[0] = 0;
    if (!is_explorer) {
        tm_meta_get_cmd_w(pid, cmdw, 1024);
        cmdw[1023] = 0;
        trim_ws_w(cmdw);
    }

    DWORD target_session = 0;
    bool have_session = false;
    if (is_explorer) {
        DWORD sid = 0;
        if (ProcessIdToSessionId(pid, &sid)) {
            target_session = sid;
            have_session = true;
        }
    }
    HANDLE wait_h = is_explorer ? OpenProcess(SYNCHRONIZE, FALSE, pid) : NULL;
    DWORD term_err = 0;
    if (!terminate_pid_ex(pid, &term_err)) {
        if (wait_h) CloseHandle(wait_h);
        set_err_gle("Could not stop process", term_err ? term_err : ERROR_ACCESS_DENIED);
        return 0;
    }

    bool ok = false;
    if (is_explorer) {
        if (wait_h) {
            WaitForSingleObject(wait_h, 1500);
            CloseHandle(wait_h);
        } else {
            // Process handle unavailable: poll until the old PID exits (up to 1500 ms).
            for (int i = 0; i < 15; i++) {
                HANDLE hp = OpenProcess(SYNCHRONIZE, FALSE, pid);
                if (!hp) break;
                DWORD w = WaitForSingleObject(hp, 100);
                CloseHandle(hp);
                if (w == WAIT_OBJECT_0) break;
            }
        }
        bool respawned = false;
        int attempts = auto_restart_shell_enabled() ? 15 : 1;
        for (int i = 0; i < attempts; i++) {
            if (explorer_respawned(pid, have_session, target_session)) {
                respawned = true;
                break;
            }
            if (i + 1 < attempts) Sleep(100);
        }
        if (respawned) {
            // Windows AutoRestartShell already brought explorer back; do not launch a duplicate.
            tm_sys_force_refresh();
            return 1;
        }
        DWORD launch_err = 0;
        HINSTANCE r = ShellExecuteW(NULL, L"open", L"explorer.exe", NULL, NULL, SW_SHOWNORMAL);
        if ((INT_PTR)r > 32) {
            ok = true;
        } else {
            STARTUPINFOW si;
            PROCESS_INFORMATION pi;
            memset(&si, 0, sizeof(si));
            memset(&pi, 0, sizeof(pi));
            si.cb = sizeof(si);
            if (CreateProcessW(L"explorer.exe", NULL, NULL, NULL, FALSE, 0, NULL, NULL, &si, &pi)) {
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
                ok = true;
            } else {
                launch_err = GetLastError();
            }
        }
        if (!ok) set_err_gle("Could not restart explorer", launch_err ? launch_err : ERROR_GEN_FAILURE);
    } else {
        Sleep(150);
        wchar_t exe[TM_PATH_CAP];
        wchar_t args[1536];
        exe[0] = 0;
        args[0] = 0;
        if (cmdw[0]) split_command_w(cmdw, exe, TM_PATH_CAP, args, 1536);

        wchar_t file_w[TM_PATH_CAP];
        file_w[0] = 0;
        if (path[0]) wcopy_n(file_w, TM_PATH_CAP, path);
        else if (exe[0]) wcopy_n(file_w, TM_PATH_CAP, exe);

        DWORD launch_err = 0;
        if (file_w[0]) {
            wchar_t cwd[TM_PATH_CAP];
            wcopy_n(cwd, TM_PATH_CAP, file_w);
            wchar_t *slash = wcsrchr(cwd, L'\\');
            if (!slash) slash = wcsrchr(cwd, L'/');
            if (slash) *slash = 0;
            const wchar_t *cwd_p = slash ? cwd : NULL;

            wchar_t cmdbuf[TM_PATH_CAP + 1600];
            if (args[0]) {
                swprintf(cmdbuf, TM_PATH_CAP + 1600, L"\"%ls\" %ls", file_w, args);
            } else {
                swprintf(cmdbuf, TM_PATH_CAP + 1600, L"\"%ls\"", file_w);
            }
            cmdbuf[TM_PATH_CAP + 1599] = 0;

            HINSTANCE r = ShellExecuteW(NULL, L"open", file_w,
                                        args[0] ? args : NULL, cwd_p, SW_SHOWNORMAL);
            if ((INT_PTR)r > 32) {
                ok = true;
            } else {
                STARTUPINFOW si;
                PROCESS_INFORMATION pi;
                memset(&si, 0, sizeof(si));
                memset(&pi, 0, sizeof(pi));
                si.cb = sizeof(si);
                if (CreateProcessW(file_w, cmdbuf, NULL, NULL, FALSE, 0, NULL, cwd_p, &si, &pi)) {
                    CloseHandle(pi.hThread);
                    CloseHandle(pi.hProcess);
                    ok = true;
                } else {
                    launch_err = GetLastError();
                }
            }
        } else {
            launch_err = ERROR_FILE_NOT_FOUND;
        }
        if (!ok) set_err_gle("Could not restart process", launch_err ? launch_err : ERROR_GEN_FAILURE);
    }
    tm_sys_force_refresh();
    return ok ? 1 : 0;
}

// ---------------------------------------------------------------------------
// Efficiency mode (with original priority class LRU)
// ---------------------------------------------------------------------------
typedef struct TmPowerThrottlingState {
    ULONG Version;
    ULONG ControlMask;
    ULONG StateMask;
} TmPowerThrottlingState;

#define TM_EFF_LRU_CAP 64
typedef struct TmEffSave {
    bool used;
    uint32_t pid;
    DWORD prev_prio;
    uint64_t stamp;
} TmEffSave;

static TmEffSave g_eff_saves[TM_EFF_LRU_CAP];
static uint64_t g_eff_stamp = 0;
static SRWLOCK g_eff_lock = SRWLOCK_INIT;

static void eff_save_prio(uint32_t pid, DWORD prio) {
    AcquireSRWLockExclusive(&g_eff_lock);
    g_eff_stamp++;
    int found = -1;
    int free_i = -1;
    for (int i = 0; i < TM_EFF_LRU_CAP; ++i) {
        if (g_eff_saves[i].used && g_eff_saves[i].pid == pid) { found = i; break; }
        if (!g_eff_saves[i].used && free_i < 0) free_i = i;
    }
    int idx;
    if (found >= 0) {
        idx = found;
    } else if (free_i >= 0) {
        idx = free_i;
    } else {
        int oldest = 0;
        for (int i = 1; i < TM_EFF_LRU_CAP; ++i) {
            if (g_eff_saves[i].stamp < g_eff_saves[oldest].stamp) oldest = i;
        }
        idx = oldest;
    }
    g_eff_saves[idx].used = true;
    g_eff_saves[idx].pid = pid;
    g_eff_saves[idx].prev_prio = prio;
    g_eff_saves[idx].stamp = g_eff_stamp;
    ReleaseSRWLockExclusive(&g_eff_lock);
}

static DWORD eff_restore_prio(uint32_t pid) {
    DWORD prio = NORMAL_PRIORITY_CLASS;
    AcquireSRWLockExclusive(&g_eff_lock);
    g_eff_stamp++;
    for (int i = 0; i < TM_EFF_LRU_CAP; ++i) {
        if (g_eff_saves[i].used && g_eff_saves[i].pid == pid) {
            prio = g_eff_saves[i].prev_prio;
            g_eff_saves[i].used = false;
            break;
        }
    }
    ReleaseSRWLockExclusive(&g_eff_lock);
    return prio;
}

static int64_t set_efficiency_mode(uint32_t pid, bool on) {
    const char *prefix = on ? "Could not enable efficiency mode" : "Could not disable efficiency mode";
    if (pid == 0) {
        set_err_gle(prefix, ERROR_INVALID_PARAMETER);
        return 0;
    }
    HANDLE h = OpenProcess(PROCESS_SET_INFORMATION | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) h = OpenProcess(PROCESS_SET_INFORMATION | PROCESS_QUERY_INFORMATION, FALSE, pid);
    if (!h) {
        set_err_gle(prefix, GetLastError());
        return 0;
    }
    DWORD err = 0;
    BOOL ok_throttle = FALSE;
    BOOL ok_prio = FALSE;
    TmPowerThrottlingState pt;
    pt.Version = 1; // PROCESS_POWER_THROTTLING_CURRENT_VERSION
    pt.ControlMask = 0x1UL; // PROCESS_POWER_THROTTLING_EXECUTION_SPEED
    if (on) {
        DWORD cur = GetPriorityClass(h);
        if (cur != 0 && cur != IDLE_PRIORITY_CLASS) eff_save_prio(pid, cur);
        pt.StateMask = 0x1UL;
        ok_throttle = SetProcessInformation(h, (PROCESS_INFORMATION_CLASS)4, &pt, (DWORD)sizeof(pt));
        if (!ok_throttle) err = GetLastError();
        ok_prio = SetPriorityClass(h, IDLE_PRIORITY_CLASS);
        if (!ok_prio && err == 0) err = GetLastError();
    } else {
        pt.StateMask = 0UL;
        ok_throttle = SetProcessInformation(h, (PROCESS_INFORMATION_CLASS)4, &pt, (DWORD)sizeof(pt));
        if (!ok_throttle) err = GetLastError();
        DWORD restore = eff_restore_prio(pid);
        ok_prio = SetPriorityClass(h, restore);
        if (!ok_prio && err == 0) err = GetLastError();
    }
    CloseHandle(h);
    if (!ok_throttle || !ok_prio) {
        set_err_gle(prefix, err ? err : ERROR_GEN_FAILURE);
        return 0;
    }
    tm_sys_mark_eff_dirty();
    tm_sys_force_refresh();
    return 1;
}

static DWORD priority_index_to_class(uint64_t idx) {
    switch (idx) {
        case 0: return REALTIME_PRIORITY_CLASS;
        case 1: return HIGH_PRIORITY_CLASS;
        case 2: return ABOVE_NORMAL_PRIORITY_CLASS;
        case 3: return NORMAL_PRIORITY_CLASS;
        case 4: return BELOW_NORMAL_PRIORITY_CLASS;
        case 5: return IDLE_PRIORITY_CLASS;
        default: return NORMAL_PRIORITY_CLASS;
    }
}

static int64_t set_process_priority(uint32_t pid, uint64_t idx) {
    if (pid == 0) {
        set_err_gle("Could not change priority", ERROR_INVALID_PARAMETER);
        return 0;
    }
    HANDLE h = OpenProcess(PROCESS_SET_INFORMATION, FALSE, pid);
    if (!h) {
        set_err_gle("Could not change priority", GetLastError());
        return 0;
    }
    BOOL ok = SetPriorityClass(h, priority_index_to_class(idx));
    DWORD err = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        set_err_gle("Could not change priority", err ? err : ERROR_GEN_FAILURE);
        return 0;
    }
    tm_sys_force_refresh();
    return 1;
}

static int64_t set_process_affinity(uint32_t pid, uint64_t mask) {
    if (pid == 0 || mask == 0) {
        set_err_gle("Could not change affinity", ERROR_INVALID_PARAMETER);
        return 0;
    }
    HANDLE h = OpenProcess(PROCESS_SET_INFORMATION, FALSE, pid);
    if (!h) {
        set_err_gle("Could not change affinity", GetLastError());
        return 0;
    }
    BOOL ok = SetProcessAffinityMask(h, (DWORD_PTR)mask);
    DWORD err = ok ? 0 : GetLastError();
    CloseHandle(h);
    if (!ok) {
        set_err_gle("Could not change affinity", err ? err : ERROR_GEN_FAILURE);
        return 0;
    }
    tm_sys_force_refresh();
    return 1;
}

typedef BOOL (NTAPI *tm_fn_nt_resume_process)(HANDLE);
typedef BOOL (NTAPI *tm_fn_nt_suspend_process)(HANDLE);

static int64_t suspend_or_resume(uint32_t pid, bool suspend) {
    const char *prefix = suspend ? "Could not suspend process" : "Could not resume process";
    if (pid == 0) {
        set_err_gle(prefix, ERROR_INVALID_PARAMETER);
        return 0;
    }
    HMODULE nt = GetModuleHandleW(L"ntdll.dll");
    if (!nt) nt = LoadLibraryW(L"ntdll.dll");
    if (!nt) {
        set_err_gle(prefix, ERROR_MOD_NOT_FOUND);
        return 0;
    }
    HANDLE h = OpenProcess(PROCESS_SUSPEND_RESUME, FALSE, pid);
    if (!h) {
        set_err_gle(prefix, GetLastError());
        return 0;
    }
    LONG status = (LONG)0xC0000001L; // STATUS_UNSUCCESSFUL
    if (suspend) {
        tm_fn_nt_suspend_process fn = NULL;
        if (get_proc_ptr(nt, "NtSuspendProcess", &fn, sizeof(fn)) && fn) status = fn(h);
        else status = (LONG)0xC0000139L; // STATUS_ENTRYPOINT_NOT_FOUND
    } else {
        tm_fn_nt_resume_process fn = NULL;
        if (get_proc_ptr(nt, "NtResumeProcess", &fn, sizeof(fn)) && fn) status = fn(h);
        else status = (LONG)0xC0000139L;
    }
    CloseHandle(h);
    if (status != 0) {
        set_err_gle(prefix, ntstatus_to_win32(status));
        return 0;
    }
    tm_sys_force_refresh();
    return 1;
}

// ---------------------------------------------------------------------------
// Shell actions
// ---------------------------------------------------------------------------
static int64_t shell_open_target(const wchar_t *target, const char *err_prefix) {
    HINSTANCE r = ShellExecuteW(NULL, L"open", target, NULL, NULL, SW_SHOWNORMAL);
    if ((INT_PTR)r > 32) return 1;
    DWORD err = GetLastError();
    set_err_gle(err_prefix, err ? err : ERROR_FILE_NOT_FOUND);
    return 0;
}

static int64_t open_pid_location(uint32_t pid) {
    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (!get_pid_path(pid, path, TM_PATH_CAP)) {
        set_err_gle("Could not open file location", ERROR_FILE_NOT_FOUND);
        return 0;
    }
    wchar_t params[TM_PATH_CAP + 64];
    swprintf(params, TM_PATH_CAP + 64, L"/select,\"%ls\"", path);
    params[TM_PATH_CAP + 63] = 0;
    HINSTANCE r = ShellExecuteW(NULL, L"open", L"explorer.exe", params, NULL, SW_SHOWNORMAL);
    if ((INT_PTR)r > 32) return 1;
    DWORD err = GetLastError();
    set_err_gle("Could not open file location", err ? err : ERROR_GEN_FAILURE);
    return 0;
}

static int64_t open_pid_properties(uint32_t pid) {
    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (!get_pid_path(pid, path, TM_PATH_CAP)) {
        set_err_gle("Could not open properties", ERROR_FILE_NOT_FOUND);
        return 0;
    }
    SHELLEXECUTEINFOW sei;
    memset(&sei, 0, sizeof(sei));
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_INVOKEIDLIST;
    sei.hwnd = tm_win_hwnd();
    sei.lpVerb = L"properties";
    sei.lpFile = path;
    sei.nShow = SW_SHOW;
    if (!ShellExecuteExW(&sei)) {
        DWORD err = GetLastError();
        set_err_gle("Could not open properties", err ? err : ERROR_GEN_FAILURE);
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------------------
// Window lookup (Win32 + UWP ApplicationFrameHost)
// ---------------------------------------------------------------------------
typedef HRESULT (WINAPI *tm_fn_dwm_get_window_attribute)(HWND, DWORD, PVOID, DWORD);

static bool is_window_cloaked(HWND hwnd) {
    static tm_fn_dwm_get_window_attribute fn = NULL;
    static bool initialized = false;
    if (!initialized) {
        initialized = true;
        HMODULE dwm = GetModuleHandleW(L"dwmapi.dll");
        if (!dwm) dwm = LoadLibraryW(L"dwmapi.dll");
        if (dwm) get_proc_ptr(dwm, "DwmGetWindowAttribute", &fn, sizeof(fn));
    }
    if (!fn) return false;
    DWORD cloaked = 0;
    if (fn(hwnd, 14u /* DWMWA_CLOAKED */, &cloaked, sizeof(cloaked)) == 0) return cloaked != 0;
    return false;
}

typedef struct TmWinFindCtx {
    uint32_t pid;
    HWND found;
    HWND frame;
    HWND child;
} TmWinFindCtx;

static BOOL CALLBACK find_pid_window_cb(HWND hwnd, LPARAM lp) {
    TmWinFindCtx *ctx = (TmWinFindCtx *)lp;
    if (!IsWindowVisible(hwnd)) return TRUE;
    if (is_window_cloaked(hwnd)) return TRUE;
    DWORD wpid = 0;
    GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx->pid) return TRUE;
    ctx->found = hwnd;
    return FALSE;
}

static BOOL CALLBACK find_uwp_child_cb(HWND child, LPARAM lp) {
    TmWinFindCtx *ctx = (TmWinFindCtx *)lp;
    DWORD wpid = 0;
    GetWindowThreadProcessId(child, &wpid);
    if (wpid != ctx->pid) return TRUE;
    wchar_t cls[64];
    cls[0] = 0;
    if (GetClassNameW(child, cls, 64) > 0 && wcscmp(cls, L"Windows.UI.Core.CoreWindow") == 0) {
        ctx->child = child;
        return FALSE;
    }
    return TRUE;
}

static BOOL CALLBACK find_afw_window_cb(HWND hwnd, LPARAM lp) {
    TmWinFindCtx *ctx = (TmWinFindCtx *)lp;
    if (!IsWindowVisible(hwnd)) return TRUE;
    if (is_window_cloaked(hwnd)) return TRUE;
    wchar_t cls[64];
    cls[0] = 0;
    if (GetClassNameW(hwnd, cls, 64) == 0 || wcscmp(cls, L"ApplicationFrameWindow") != 0) return TRUE;
    ctx->child = NULL;
    EnumChildWindows(hwnd, find_uwp_child_cb, lp);
    if (ctx->child) {
        ctx->frame = hwnd;
        return FALSE;
    }
    return TRUE;
}

static HWND find_window_for_pid(uint32_t pid) {
    if (pid == 0) return NULL;
    TmWinFindCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.pid = pid;
    EnumWindows(find_pid_window_cb, (LPARAM)&ctx);
    if (ctx.found) return ctx.found;
    ctx.child = NULL;
    ctx.frame = NULL;
    EnumWindows(find_afw_window_cb, (LPARAM)&ctx);
    return ctx.frame;
}

static bool bring_window_to_front(HWND hw) {
    if (!hw || !IsWindow(hw)) return false;
    if (IsIconic(hw)) ShowWindow(hw, SW_RESTORE);
    else ShowWindow(hw, SW_SHOW);
    AllowSetForegroundWindow(ASFW_ANY);
    SetForegroundWindow(hw);
    HWND fg = GetForegroundWindow();
    if (!(fg == hw || (fg && GetAncestor(fg, GA_ROOT) == hw))) {
        DWORD fg_tid = fg ? GetWindowThreadProcessId(fg, NULL) : 0;
        DWORD my_tid = GetCurrentThreadId();
        BOOL attached = (fg_tid && fg_tid != my_tid) ? AttachThreadInput(my_tid, fg_tid, TRUE) : FALSE;
        BringWindowToTop(hw);
        SetForegroundWindow(hw);
        if (attached) AttachThreadInput(my_tid, fg_tid, FALSE);
        fg = GetForegroundWindow();
    }
    return fg == hw || (fg && GetAncestor(fg, GA_ROOT) == hw);
}

static int64_t switch_to_pid(uint32_t pid) {
    if (pid == 0) {
        set_err_msg("No visible window found for this process.");
        return 0;
    }
    HWND hw = find_window_for_pid(pid);
    if (!hw) {
        set_err_msg("No visible window found for this process.");
        return 0;
    }
    if (!bring_window_to_front(hw)) {
        set_err_msg("Could not switch to process window.");
        return 0;
    }
    return 1;
}

static int64_t proc_window_command(uint32_t pid, uint64_t cmd) {
    if (pid == 0) {
        set_err_msg("No visible window found for this process.");
        return 0;
    }
    HWND hw = find_window_for_pid(pid);
    if (!hw) {
        set_err_msg("No visible window found for this process.");
        return 0;
    }
    if (cmd == 1) {
        ShowWindow(hw, SW_MINIMIZE);
        return 1;
    }
    if (cmd == 2) {
        ShowWindow(hw, SW_MAXIMIZE);
        return 1;
    }
    if (!bring_window_to_front(hw)) {
        set_err_msg("Could not bring process window to front.");
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------------------
// Search online (UTF-8-safe truncation before URL encoding)
// ---------------------------------------------------------------------------
static int64_t search_online_name(const char *name) {
    if (!name || !name[0]) {
        set_err_gle("Could not open web search", ERROR_INVALID_PARAMETER);
        return 0;
    }
    static const char hex[] = "0123456789ABCDEF";
    char enc[1024];
    size_t o = 0;
    size_t total = strlen(name);
    size_t i = 0;
    while (i < total) {
        unsigned char c = (unsigned char)name[i];
        size_t seq = 1;
        if (c < 0x80) seq = 1;
        else if ((c & 0xE0) == 0xC0) seq = 2;
        else if ((c & 0xF0) == 0xE0) seq = 3;
        else if ((c & 0xF8) == 0xF0) seq = 4;
        if (i + seq > total) break; // incomplete sequence at end
        bool valid = true;
        for (size_t k = 1; k < seq; ++k) {
            if (((unsigned char)name[i + k] & 0xC0) != 0x80) { valid = false; break; }
        }
        if (!valid) seq = 1; // encode the stray byte as %XX
        // Never split a multi-byte sequence across the output boundary.
        if (o + seq * 3 + 1 > sizeof(enc)) break;
        if (seq == 1 && ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                         (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~')) {
            enc[o++] = (char)c;
        } else {
            for (size_t k = 0; k < seq; ++k) {
                unsigned char b = (unsigned char)name[i + k];
                enc[o++] = '%';
                enc[o++] = hex[b >> 4];
                enc[o++] = hex[b & 15];
            }
        }
        i += seq;
    }
    enc[o] = 0;
    char url_u8[1400];
    snprintf(url_u8, sizeof(url_u8), "https://www.bing.com/search?q=%s", enc);
    wchar_t url_w[1400];
    tm_utf8_to_wstr(url_u8, strlen(url_u8), url_w, 1400);
    HINSTANCE r = ShellExecuteW(NULL, L"open", url_w, NULL, NULL, SW_SHOWNORMAL);
    if ((INT_PTR)r > 32) return 1;
    DWORD err = GetLastError();
    set_err_gle("Could not open web search", err ? err : ERROR_GEN_FAILURE);
    return 0;
}

// ---------------------------------------------------------------------------
// Memory dump (dynamic dbghelp!MiniDumpWriteDump)
// ---------------------------------------------------------------------------
typedef BOOL (WINAPI *tm_fn_minidump_write_dump)(HANDLE hProcess, DWORD pid, HANDLE hFile,
                                                 DWORD dumpType, void *exceptionParam,
                                                 void *userStreamParam, void *callbackParam);

static HMODULE g_dbghelp = NULL;

static tm_fn_minidump_write_dump get_minidump_fn(void) {
    if (!g_dbghelp) g_dbghelp = LoadLibraryW(L"dbghelp.dll");
    if (!g_dbghelp) return NULL;
    tm_fn_minidump_write_dump fn = NULL;
    if (!get_proc_ptr(g_dbghelp, "MiniDumpWriteDump", &fn, sizeof(fn))) return NULL;
    return fn;
}

static void sanitize_file_stem_w(wchar_t *s) {
    if (!s) return;
    size_t tl = wcslen(s);
    for (size_t i = 0; i < tl; ++i) {
        wchar_t c = s[i];
        if (c < 32 || c == L'<' || c == L'>' || c == L':' || c == L'"' ||
            c == L'/' || c == L'\\' || c == L'|' || c == L'?' || c == L'*') {
            s[i] = L'_';
        }
    }
    while (tl > 0 && (s[tl - 1] == L' ' || s[tl - 1] == L'.')) s[--tl] = 0;
}

typedef struct TmDumpJob {
    uint32_t pid;
    tm_fn_minidump_write_dump dump_fn;
    wchar_t full[TM_PATH_CAP];
} TmDumpJob;

static DWORD WINAPI dump_worker_proc(LPVOID arg) {
    TmDumpJob *job = (TmDumpJob *)arg;
    char msg[1024];
    char err_u8[256];
    char path_u8[4096];
    HANDLE hp = NULL;
    HANDLE hf = INVALID_HANDLE_VALUE;
    BOOL ok = FALSE;
    DWORD err = 0;

    hp = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, FALSE, job->pid);
    if (!hp) {
        err = GetLastError();
        goto finish;
    }
    hf = CreateFileW(job->full, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) {
        err = GetLastError();
        goto finish;
    }
    ok = job->dump_fn(hp, job->pid, hf, 2 /* MiniDumpWithFullMemory */, NULL, NULL, NULL);
    if (!ok) {
        CloseHandle(hf);
        hf = CreateFileW(job->full, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hf != INVALID_HANDLE_VALUE) {
            ok = job->dump_fn(hp, job->pid, hf, 0 /* MiniDumpNormal */, NULL, NULL, NULL);
        }
    }
    if (!ok) err = GetLastError();

finish:
    if (hf != INVALID_HANDLE_VALUE) CloseHandle(hf);
    if (hp) CloseHandle(hp);
    if (ok) {
        tm_wstr_to_utf8(job->full, path_u8, sizeof(path_u8));
        snprintf(msg, sizeof(msg), "Dump saved to %s", path_u8);
    } else {
        DeleteFileW(job->full);
        format_win_error_utf8(err ? err : ERROR_GEN_FAILURE, err_u8, sizeof(err_u8));
        snprintf(msg, sizeof(msg), "Failed to create dump: %s", err_u8);
    }
    tm_win_set_last_msg_ex(msg, ok ? 0 : 1);
    tm_win_wake();
    free(job);
    return 0;
}

static int64_t create_dump_for_pid(uint32_t pid, const uint8_t *text, uint64_t len) {
    if (pid == 0) {
        set_err_msg("Failed to create dump: invalid process");
        return 0;
    }
    if (pid == GetCurrentProcessId()) {
        set_err_msg("Failed to create dump: cannot dump this process");
        return 0;
    }
    tm_fn_minidump_write_dump dump_fn = get_minidump_fn();
    if (!dump_fn) {
        set_err_msg("Failed to create dump: dbghelp.dll is unavailable");
        return 0;
    }
    TmDumpJob *job = (TmDumpJob *)calloc(1, sizeof(TmDumpJob));
    if (!job) {
        set_err_msg("Failed to create dump: out of memory");
        return 0;
    }
    job->pid = pid;
    job->dump_fn = dump_fn;

    wchar_t exe_path[TM_PATH_CAP];
    exe_path[0] = 0;
    get_pid_path(pid, exe_path, TM_PATH_CAP);

    wchar_t stem[128];
    stem[0] = 0;
    char given_u8[512];
    copy_text_utf8(text, len, given_u8, sizeof(given_u8));
    trim_utf8(given_u8);
    if (given_u8[0]) {
        tm_utf8_to_wstr(given_u8, strlen(given_u8), stem, 128);
        sanitize_file_stem_w(stem);
    }
    if (!stem[0] && exe_path[0]) {
        const wchar_t *base = exe_path;
        for (const wchar_t *p = exe_path; *p; ++p) {
            if (*p == L'\\' || *p == L'/') base = p + 1;
        }
        size_t tl = 0;
        while (base[tl] && base[tl] != L'.' && tl + 1 < 128) {
            stem[tl] = base[tl];
            tl++;
        }
        stem[tl] = 0;
        sanitize_file_stem_w(stem);
    }
    if (!stem[0]) wcopy_n(stem, 128, L"process");

    wchar_t tmpdir[1024];
    tmpdir[0] = 0;
    DWORD tn = GetTempPathW(1024, tmpdir);
    if (tn == 0 || tn >= 1024) wcopy_n(tmpdir, 1024, L".");
    tmpdir[1023] = 0;
    size_t dl = wcslen(tmpdir);
    if (dl > 0 && (tmpdir[dl - 1] == L'\\' || tmpdir[dl - 1] == L'/')) {
        swprintf(job->full, TM_PATH_CAP, L"%ls%ls_%lu.dmp", tmpdir, stem, (unsigned long)pid);
    } else {
        swprintf(job->full, TM_PATH_CAP, L"%ls\\%ls_%lu.dmp", tmpdir, stem, (unsigned long)pid);
    }
    job->full[TM_PATH_CAP - 1] = 0;

    set_info_msg("Creating memory dump file...");
    HANDLE th = CreateThread(NULL, 0, dump_worker_proc, job, 0, NULL);
    if (!th) {
        DWORD e = GetLastError();
        free(job);
        set_err_gle("Failed to create dump: could not start worker thread", e);
        return 0;
    }
    CloseHandle(th); // detached worker; job frees itself
    return 1;
}

// ---------------------------------------------------------------------------
// Live kernel dump (async, dynamic ntdll!NtSystemDebugControl)
// ---------------------------------------------------------------------------
typedef struct TmSysDbgLiveDumpControl {
    ULONG Version;
    ULONG BugCheckCode;
    ULONG_PTR BugCheckParam1;
    ULONG_PTR BugCheckParam2;
    ULONG_PTR BugCheckParam3;
    ULONG_PTR BugCheckParam4;
    HANDLE DumpFileHandle;
    HANDLE CancelEventHandle;
    ULONG Flags;
    ULONG AddPagesControl;
    PVOID SelectiveControl;
} TmSysDbgLiveDumpControl;

#ifdef _WIN64
_Static_assert(offsetof(TmSysDbgLiveDumpControl, DumpFileHandle) == 40, "live dump struct offset");
_Static_assert(offsetof(TmSysDbgLiveDumpControl, CancelEventHandle) == 48, "live dump struct offset");
_Static_assert(offsetof(TmSysDbgLiveDumpControl, Flags) == 56, "live dump struct offset");
_Static_assert(offsetof(TmSysDbgLiveDumpControl, AddPagesControl) == 60, "live dump struct offset");
_Static_assert(offsetof(TmSysDbgLiveDumpControl, SelectiveControl) == 64, "live dump struct offset");
_Static_assert(sizeof(TmSysDbgLiveDumpControl) == 72, "live dump struct size");
#endif

typedef LONG (NTAPI *tm_fn_nt_system_debug_control)(ULONG, PVOID, ULONG, PVOID, ULONG, PULONG);

typedef struct TmLiveDumpJob {
    int mode; // 0 = full, 1 = kernel stacks (mini)
    wchar_t path[TM_PATH_CAP];
} TmLiveDumpJob;

static bool enable_debug_privilege(void) {
    HANDLE tok = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, &tok)) return false;
    LUID luid;
    bool ok = false;
    if (LookupPrivilegeValueW(NULL, SE_DEBUG_NAME, &luid)) {
        TOKEN_PRIVILEGES tp;
        memset(&tp, 0, sizeof(tp));
        tp.PrivilegeCount = 1;
        tp.Privileges[0].Luid = luid;
        tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED;
        if (AdjustTokenPrivileges(tok, FALSE, &tp, sizeof(tp), NULL, NULL)) {
            ok = GetLastError() != ERROR_NOT_ALL_ASSIGNED;
        }
    }
    CloseHandle(tok);
    return ok;
}

static void live_dump_fail(unsigned long status, const wchar_t *path) {
    if (path && path[0]) DeleteFileW(path);
    char msg[512];
    snprintf(msg, sizeof(msg),
             "Live kernel dump failed (requires SeDebugPrivilege / administrator): 0x%08X",
             (unsigned int)status);
    set_err_msg(msg);
}

static DWORD WINAPI live_dump_worker_proc(LPVOID arg) {
    TmLiveDumpJob *job = (TmLiveDumpJob *)arg;
    (void)enable_debug_privilege();
    HANDLE hf = CreateFileW(job->path, GENERIC_READ | GENERIC_WRITE, 0, NULL, CREATE_ALWAYS,
                            FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) {
        unsigned long err = (unsigned long)(unsigned int)GetLastError();
        live_dump_fail(err, NULL);
        free(job);
        return 0;
    }
    HMODULE nt = GetModuleHandleW(L"ntdll.dll");
    if (!nt) nt = LoadLibraryW(L"ntdll.dll");
    tm_fn_nt_system_debug_control fn = NULL;
    if (nt) get_proc_ptr(nt, "NtSystemDebugControl", &fn, sizeof(fn));
    if (!fn) {
        CloseHandle(hf);
        live_dump_fail(0xC0000002UL, job->path); // STATUS_NOT_IMPLEMENTED
        free(job);
        return 0;
    }
    TmSysDbgLiveDumpControl ctrl;
    memset(&ctrl, 0, sizeof(ctrl));
    ctrl.Version = 1;
    ctrl.BugCheckCode = 0x161; // LIVE_SYSTEM_DUMP
    ctrl.DumpFileHandle = hf;
    ctrl.CancelEventHandle = NULL;
    // Full: compress pages, no dump storage stack. Mini (kernel stacks): defaults.
    ctrl.Flags = (job->mode == 0) ? 0x2u : 0u;
    ctrl.AddPagesControl = 0;
    ctrl.SelectiveControl = NULL;
    LONG status = fn(37u /* SysDbgGetLiveKernelDump */, &ctrl, (ULONG)sizeof(ctrl), NULL, 0, NULL);
    CloseHandle(hf);
    if (status < 0) {
        live_dump_fail((unsigned long)status, job->path);
    } else {
        char path_u8[4096];
        char msg[4608];
        tm_wstr_to_utf8(job->path, path_u8, sizeof(path_u8));
        snprintf(msg, sizeof(msg), "Live kernel dump saved to %s", path_u8);
        set_info_msg(msg);
    }
    free(job);
    return 0;
}

static bool ensure_dir_tree(const wchar_t *dir) {
    wchar_t tmp[TM_PATH_CAP];
    wcopy_n(tmp, TM_PATH_CAP, dir);
    size_t len = wcslen(tmp);
    for (size_t i = 1; i < len; ++i) {
        if (tmp[i] != L'\\' && tmp[i] != L'/') continue;
        if (i == 2 && tmp[1] == L':') continue;
        wchar_t saved = tmp[i];
        tmp[i] = 0;
        if (!CreateDirectoryW(tmp, NULL)) {
            DWORD e = GetLastError();
            if (e != ERROR_ALREADY_EXISTS) {
                DWORD a = GetFileAttributesW(tmp);
                if (a == INVALID_FILE_ATTRIBUTES || !(a & FILE_ATTRIBUTE_DIRECTORY)) {
                    tmp[i] = saved;
                    SetLastError(e);
                    return false;
                }
            }
        }
        tmp[i] = saved;
    }
    if (CreateDirectoryW(tmp, NULL)) return true;
    DWORD e = GetLastError();
    if (e == ERROR_ALREADY_EXISTS) return true;
    DWORD a = GetFileAttributesW(tmp);
    if (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY)) return true;
    SetLastError(e);
    return false;
}

static int64_t create_live_kernel_dump(uint64_t mode) {
    wchar_t base[1024];
    base[0] = 0;
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", base, 1024);
    if (n == 0 || n >= 1024) {
        wchar_t tmp[1024];
        tmp[0] = 0;
        DWORD tn = GetTempPathW(1024, tmp);
        if (tn > 0 && tn < 1024) wcopy_n(base, 1024, tmp);
        else wcopy_n(base, 1024, L".");
    }
    base[1023] = 0;
    size_t bl = wcslen(base);
    while (bl > 0 && (base[bl - 1] == L'\\' || base[bl - 1] == L'/')) base[--bl] = 0;

    wchar_t dir[TM_PATH_CAP];
    swprintf(dir, TM_PATH_CAP, L"%ls\\Microsoft\\Windows\\TaskManager\\LiveKernelDumps", base);
    dir[TM_PATH_CAP - 1] = 0;
    if (!ensure_dir_tree(dir)) {
        DWORD e = GetLastError();
        set_err_gle("Live kernel dump failed", e ? e : ERROR_ACCESS_DENIED);
        return 0;
    }
    TmLiveDumpJob *job = (TmLiveDumpJob *)calloc(1, sizeof(TmLiveDumpJob));
    if (!job) {
        set_err_gle("Live kernel dump failed", ERROR_OUTOFMEMORY);
        return 0;
    }
    job->mode = mode != 0 ? 1 : 0;
    SYSTEMTIME st;
    GetLocalTime(&st);
    swprintf(job->path, TM_PATH_CAP, L"%ls\\livekernel_%04u%02u%02u_%02u%02u%02u.dmp",
             dir, (unsigned)st.wYear, (unsigned)st.wMonth, (unsigned)st.wDay,
             (unsigned)st.wHour, (unsigned)st.wMinute, (unsigned)st.wSecond);
    job->path[TM_PATH_CAP - 1] = 0;

    set_info_msg("Creating live kernel memory dump...");
    HANDLE th = CreateThread(NULL, 0, live_dump_worker_proc, job, 0, NULL);
    if (!th) {
        DWORD e = GetLastError();
        free(job);
        set_err_gle("Failed to start live kernel dump worker", e);
        return 0;
    }
    CloseHandle(th); // detached worker; job frees itself
    return 1;
}

// ---------------------------------------------------------------------------
// Wait chain analysis (dynamic advapi32 WCT APIs)
// ---------------------------------------------------------------------------
#define TM_WCT_MAX_NODES 16u
#define TM_WC_MAX_LINES 64
#define TM_WC_LINE_LEN 160
#define TM_WCT_MAX_THREADS 256

typedef struct TmWctLockObject {
    wchar_t ObjectName[128];
    LONGLONG Timeout;
    LONG Alertable;
} TmWctLockObject;

typedef struct TmWctThreadObject {
    DWORD ProcessId;
    DWORD ThreadId;
    DWORD WaitTime;
    DWORD ContextSwitches;
} TmWctThreadObject;

typedef union TmWctObjectInfo {
    TmWctLockObject LockObject;
    TmWctThreadObject ThreadObject;
} TmWctObjectInfo;

typedef struct TmWaitChainNodeInfo {
    DWORD ObjectType;
    DWORD ObjectStatus;
    TmWctObjectInfo Anonymous;
} TmWaitChainNodeInfo;

_Static_assert(sizeof(TmWaitChainNodeInfo) == 280, "wait chain node layout mismatch");

typedef void * (WINAPI *tm_fn_open_wct)(DWORD flags, void *callback);
typedef BOOL (WINAPI *tm_fn_get_wct)(void *wct, DWORD_PTR context, DWORD flags, DWORD thread_id,
                                     LPDWORD node_count, TmWaitChainNodeInfo *nodes, LPBOOL is_cycle);
typedef void (WINAPI *tm_fn_close_wct)(void *wct);

static SRWLOCK g_wc_lock = SRWLOCK_INIT;
static char g_wc_lines[TM_WC_MAX_LINES][TM_WC_LINE_LEN];
static int g_wc_count = 0;
static int g_wc_deadlock = 0;

static const char *wct_type_label(DWORD t) {
    switch (t) {
        case 1: return "Critical section";
        case 2: return "Send message";
        case 3: return "Mutex";
        case 4: return "ALPC";
        case 5: return "COM";
        case 6: return "Thread wait";
        case 7: return "Process wait";
        case 8: return "Thread";
        case 9: return "COM activation";
        case 10: return "Unknown";
        case 11: return "Socket I/O";
        case 12: return "SMB I/O";
        default: return "Unknown";
    }
}

static const char *wct_status_label(DWORD s) {
    switch (s) {
        case 1: return "No access";
        case 2: return "Running";
        case 3: return "Blocked";
        case 4: return "PID only";
        case 5: return "PID only (RPCSS)";
        case 6: return "Owned";
        case 7: return "Not owned";
        case 8: return "Abandoned";
        case 9: return "Unknown";
        case 10: return "Error";
        default: return "Unknown";
    }
}

static void wc_publish(char lines[TM_WC_MAX_LINES][TM_WC_LINE_LEN], int n, int deadlock) {
    if (n < 0) n = 0;
    if (n > TM_WC_MAX_LINES) n = TM_WC_MAX_LINES;
    AcquireSRWLockExclusive(&g_wc_lock);
    for (int i = 0; i < n; ++i) {
        size_t l = strnlen(lines[i], TM_WC_LINE_LEN - 1);
        memcpy(g_wc_lines[i], lines[i], l);
        g_wc_lines[i][l] = 0;
    }
    g_wc_count = n;
    g_wc_deadlock = deadlock ? 1 : 0;
    ReleaseSRWLockExclusive(&g_wc_lock);
}

static void wc_publish_message(const char *msg) {
    char lines[1][TM_WC_LINE_LEN];
    memset(lines, 0, sizeof(lines));
    if (msg) {
        size_t l = strlen(msg);
        if (l >= TM_WC_LINE_LEN) l = TM_WC_LINE_LEN - 1;
        memcpy(lines[0], msg, l);
        lines[0][l] = 0;
    }
    wc_publish((char (*)[TM_WC_LINE_LEN])lines, 1, 0);
}

static int64_t analyze_wait_chain(uint32_t pid) {
    if (pid == 0) {
        wc_publish_message("Invalid process.");
        set_err_gle("Could not analyze wait chains", ERROR_INVALID_PARAMETER);
        return 0;
    }
    HMODULE adv = GetModuleHandleW(L"advapi32.dll");
    if (!adv) adv = LoadLibraryW(L"advapi32.dll");
    tm_fn_open_wct open_fn = NULL;
    tm_fn_get_wct get_fn = NULL;
    tm_fn_close_wct close_fn = NULL;
    bool have = adv &&
        get_proc_ptr(adv, "OpenThreadWaitChainSession", &open_fn, sizeof(open_fn)) &&
        get_proc_ptr(adv, "GetThreadWaitChain", &get_fn, sizeof(get_fn)) &&
        get_proc_ptr(adv, "CloseThreadWaitChainSession", &close_fn, sizeof(close_fn));
    if (!have || !open_fn || !get_fn || !close_fn) {
        wc_publish_message("Wait chain analysis is unavailable.");
        set_err_gle("Wait chain analysis is unavailable", ERROR_PROC_NOT_FOUND);
        return 0;
    }

    DWORD tids[TM_WCT_MAX_THREADS];
    int ntids = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    if (snap != INVALID_HANDLE_VALUE && snap != NULL) {
        THREADENTRY32 te;
        memset(&te, 0, sizeof(te));
        te.dwSize = sizeof(te);
        if (Thread32First(snap, &te)) {
            do {
                if (te.th32OwnerProcessID == pid) {
                    bool dup = false;
                    for (int i = 0; i < ntids; ++i) {
                        if (tids[i] == te.th32ThreadID) { dup = true; break; }
                    }
                    if (!dup && ntids < TM_WCT_MAX_THREADS) tids[ntids++] = te.th32ThreadID;
                }
            } while (Thread32Next(snap, &te) && ntids < TM_WCT_MAX_THREADS);
        }
        CloseHandle(snap);
    }

    void *session = open_fn(0, NULL);
    if (!session) {
        wc_publish_message("Wait chain analysis is unavailable.");
        set_err_gle("Wait chain analysis is unavailable", GetLastError());
        return 0;
    }

    char lines[TM_WC_MAX_LINES][TM_WC_LINE_LEN];
    memset(lines, 0, sizeof(lines));
    int n = 0;
    int deadlock = 0;
    bool any_ok = false;

    // WCT_OUT_OF_PROC_COM_FLAG (0x1) | WCT_OUT_OF_PROC_CS_FLAG (0x2)
    const DWORD wct_flags = 0x1u | 0x2u;
    for (int i = 0; i < ntids; ++i) {
        TmWaitChainNodeInfo nodes[TM_WCT_MAX_NODES];
        memset(nodes, 0, sizeof(nodes));
        DWORD node_count = TM_WCT_MAX_NODES;
        BOOL is_cycle = FALSE;
        if (!get_fn(session, 0, wct_flags, tids[i], &node_count, nodes, &is_cycle)) continue;
        any_ok = true;
        DWORD count = node_count;
        if (count > TM_WCT_MAX_NODES) count = TM_WCT_MAX_NODES;
        if (count == 0) continue;
        bool cycle = is_cycle != FALSE;
        bool blocked = cycle;
        for (DWORD j = 0; j < count; ++j) {
            if (nodes[j].ObjectStatus == 3 /* WCT_STATUS_BLOCKED */) { blocked = true; break; }
        }
        if (!blocked) continue;
        if (cycle) deadlock = 1;

        for (DWORD j = 0; j < count && n < TM_WC_MAX_LINES; ++j) {
            char name[192];
            DWORD node_pid = pid;
            DWORD node_tid = tids[i];
            if (nodes[j].ObjectType == 8 /* WCT_OBJECT_THREAD */) {
                node_pid = nodes[j].Anonymous.ThreadObject.ProcessId;
                node_tid = nodes[j].Anonymous.ThreadObject.ThreadId;
                snprintf(name, sizeof(name), "Thread %lu", (unsigned long)node_tid);
            } else {
                wchar_t wname[129];
                memcpy(wname, nodes[j].Anonymous.LockObject.ObjectName, 128 * sizeof(wchar_t));
                wname[128] = 0;
                char obj_u8[160];
                obj_u8[0] = 0;
                tm_wstr_to_utf8(wname, obj_u8, sizeof(obj_u8));
                const char *type = wct_type_label(nodes[j].ObjectType);
                if (obj_u8[0]) snprintf(name, sizeof(name), "%s: %s", type, obj_u8);
                else snprintf(name, sizeof(name), "%s", type);
            }
            const char *state = wct_status_label(nodes[j].ObjectStatus);
            snprintf(lines[n], TM_WC_LINE_LEN, "%s (PID: %lu, TID: %lu) \xE2\x80\x94 %s",
                     name, (unsigned long)node_pid, (unsigned long)node_tid, state);
            lines[n][TM_WC_LINE_LEN - 1] = 0;
            n++;
        }
    }
    close_fn(session);

    if (n == 0) {
        const char *msg;
        if (!any_ok) msg = "Access denied: unable to inspect thread wait chains.";
        else msg = "Process is running normally.";
        size_t l = strlen(msg);
        memcpy(lines[0], msg, l);
        lines[0][l] = 0;
        n = 1;
    }
    wc_publish(lines, n, deadlock);
    return 1;
}

// ---------------------------------------------------------------------------
// Run new task
// ---------------------------------------------------------------------------
static bool shell_exec_w(const wchar_t *verb, const wchar_t *file, const wchar_t *params) {
    SHELLEXECUTEINFOW sei;
    memset(&sei, 0, sizeof(sei));
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = verb;
    sei.lpFile = file;
    sei.lpParameters = (params && params[0]) ? params : NULL;
    sei.nShow = SW_SHOWNORMAL;
    BOOL ok = ShellExecuteExW(&sei);
    DWORD err = ok ? 0 : GetLastError();
    if (sei.hProcess) CloseHandle(sei.hProcess);
    if (!ok) SetLastError(err);
    return ok != FALSE;
}

static int64_t run_new_task(const char *cmd_u8, bool admin) {
    if (!cmd_u8 || !cmd_u8[0]) {
        set_err_gle("Could not run new task", ERROR_INVALID_PARAMETER);
        return 0;
    }
    wchar_t cmd[2048];
    tm_utf8_to_wstr(cmd_u8, strlen(cmd_u8), cmd, 2048);
    trim_ws_w(cmd);
    if (!cmd[0]) {
        set_err_gle("Could not run new task", ERROR_INVALID_PARAMETER);
        return 0;
    }
    wchar_t exe[1024];
    wchar_t args[1536];
    split_command_w(cmd, exe, 1024, args, 1536);
    if (!exe[0]) {
        set_err_gle("Could not run new task", ERROR_INVALID_PARAMETER);
        return 0;
    }

    wchar_t file_w[1024];
    wcopy_n(file_w, 1024, exe);
    if (!file_exists_w(file_w) && !wcschr(file_w, L'\\') && !wcschr(file_w, L'/')) {
        wchar_t resolved[1024];
        DWORD rn = SearchPathW(NULL, file_w, L".exe", 1024, resolved, NULL);
        if (rn > 0 && rn < 1024) wcopy_n(file_w, 1024, resolved);
    }

    const wchar_t *verb = admin ? L"runas" : NULL;
    if (shell_exec_w(verb, file_w, args)) return 1;
    DWORD err = GetLastError();
    if (err == ERROR_CANCELLED) {
        // The user dismissed the UAC prompt: do not trigger a second prompt or error toast.
        return 0;
    }

    // Fallback through cmd.exe so shell built-ins and complex command lines still run.
    wchar_t params[2300];
    swprintf(params, 2300, L"/c %ls", cmd);
    params[2299] = 0;
    if (shell_exec_w(verb, L"cmd.exe", params)) return 1;
    DWORD err2 = GetLastError();
    set_err_gle("Could not run new task", err2 ? err2 : (err ? err : ERROR_GEN_FAILURE));
    return 0;
}

// ---------------------------------------------------------------------------
// Browse file dialog
// ---------------------------------------------------------------------------
static int64_t browse_file_dialog(void) {
    tm_win_set_browse_result("");
    wchar_t *file_buf = (wchar_t *)calloc(8192, sizeof(wchar_t));
    if (!file_buf) {
        set_err_gle("Could not open Browse dialog", ERROR_OUTOFMEMORY);
        return 0;
    }
    static const wchar_t filter[] =
        L"Programs\0*.exe;*.com;*.bat;*.cmd;*.msc\0"
        L"All Files\0*.*\0";
    OPENFILENAMEW ofn;
    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = tm_win_hwnd();
    ofn.lpstrFilter = filter;
    ofn.nFilterIndex = 1;
    ofn.lpstrFile = file_buf;
    ofn.nMaxFile = 8192;
    ofn.lpstrTitle = L"Browse";
    ofn.Flags = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR;
    BOOL ok = GetOpenFileNameW(&ofn);
    int64_t result = 0;
    if (ok && file_buf[0]) {
        char utf8[4096];
        tm_wstr_to_utf8(file_buf, utf8, sizeof(utf8));
        tm_win_set_browse_result(utf8);
        result = 1;
    } else if (!ok) {
        DWORD err = CommDlgExtendedError();
        if (err != 0) set_err_gle("Browse dialog failed", err);
    }
    free(file_buf);
    return result;
}

// ---------------------------------------------------------------------------
// Services
// ---------------------------------------------------------------------------
static int64_t service_action(const wchar_t *name, int op) {
    // op: 0 = start, 1 = stop, 2 = pause, 3 = resume
    const char *prefix = op == 0 ? "Could not start service"
                       : op == 1 ? "Could not stop service"
                       : op == 2 ? "Could not pause service"
                                 : "Could not resume service";
    if (!name || !name[0]) {
        set_err_gle(prefix, ERROR_INVALID_PARAMETER);
        return 0;
    }
    SC_HANDLE scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT);
    if (!scm) {
        set_err_gle(prefix, GetLastError());
        return 0;
    }
    DWORD access = SERVICE_QUERY_STATUS;
    if (op == 0) access |= SERVICE_START;
    if (op == 1) access |= SERVICE_STOP;
    if (op >= 2) access |= SERVICE_PAUSE_CONTINUE;
    SC_HANDLE svc = OpenServiceW(scm, name, access);
    if (!svc) {
        DWORD e = GetLastError();
        CloseServiceHandle(scm);
        set_err_gle(prefix, e);
        return 0;
    }
    int64_t result = 0;
    DWORD err = 0;
    if (op == 0) {
        BOOL ok = StartServiceW(svc, 0, NULL);
        if (!ok) {
            DWORD e = GetLastError();
            if (e == ERROR_SERVICE_ALREADY_RUNNING) ok = TRUE;
            else err = e;
        }
        result = ok ? 1 : 0;
    } else if (op == 1) {
        SERVICE_STATUS ss;
        memset(&ss, 0, sizeof(ss));
        BOOL ok = ControlService(svc, SERVICE_CONTROL_STOP, &ss);
        if (!ok) {
            DWORD e = GetLastError();
            if (e == ERROR_SERVICE_NOT_ACTIVE) ok = TRUE;
            else err = e;
        }
        result = ok ? 1 : 0;
    } else {
        SERVICE_STATUS ss;
        memset(&ss, 0, sizeof(ss));
        DWORD ctl = (op == 2) ? SERVICE_CONTROL_PAUSE : SERVICE_CONTROL_CONTINUE;
        BOOL ok = ControlService(svc, ctl, &ss);
        if (!ok) err = GetLastError();
        result = ok ? 1 : 0;
    }
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    if (result) {
        tm_sys_refresh_startup_and_services();
        tm_sys_force_refresh();
    } else {
        set_err_gle(prefix, err ? err : ERROR_GEN_FAILURE);
    }
    return result;
}

typedef struct TmRestartJob {
    wchar_t name[TM_SVC_NAME_CAP];
} TmRestartJob;

static DWORD WINAPI service_restart_worker(LPVOID arg) {
    TmRestartJob *job = (TmRestartJob *)arg;
    bool ok = false;
    DWORD err = 0;
    SC_HANDLE scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT);
    if (!scm) {
        err = GetLastError();
    } else {
        SC_HANDLE svc = OpenServiceW(scm, job->name, SERVICE_STOP | SERVICE_START | SERVICE_QUERY_STATUS);
        if (!svc) {
            err = GetLastError();
        } else {
            SERVICE_STATUS ss;
            memset(&ss, 0, sizeof(ss));
            BOOL stop_ok = ControlService(svc, SERVICE_CONTROL_STOP, &ss);
            if (!stop_ok) {
                DWORD e = GetLastError();
                if (e == ERROR_SERVICE_NOT_ACTIVE) stop_ok = TRUE;
                else err = e;
            }
            if (stop_ok) {
                DWORD wait_err = 0;
                for (int i = 0; i < 300; ++i) { // wait up to 30 s off the UI thread
                    SERVICE_STATUS_PROCESS ssp;
                    DWORD needed = 0;
                    memset(&ssp, 0, sizeof(ssp));
                    if (!QueryServiceStatusEx(svc, SC_STATUS_PROCESS_INFO, (LPBYTE)&ssp, sizeof(ssp), &needed)) {
                        wait_err = GetLastError();
                        break;
                    }
                    if (ssp.dwCurrentState == SERVICE_STOPPED) break;
                    Sleep(100);
                }
                if (wait_err) {
                    err = wait_err;
                } else {
                    BOOL started = StartServiceW(svc, 0, NULL);
                    if (started) {
                        ok = true;
                    } else {
                        DWORD e = GetLastError();
                        if (e == ERROR_SERVICE_ALREADY_RUNNING) ok = true;
                        else err = e;
                    }
                }
            }
            CloseServiceHandle(svc);
        }
        CloseServiceHandle(scm);
    }
    tm_sys_refresh_startup_and_services();
    tm_sys_force_refresh();
    if (ok) set_info_msg("Service restarted.");
    else set_err_gle("Could not restart service", err ? err : ERROR_GEN_FAILURE);
    free(job);
    return 0;
}

static int64_t service_restart_async(const wchar_t *name) {
    if (!name || !name[0]) {
        set_err_gle("Could not restart service", ERROR_INVALID_PARAMETER);
        return 0;
    }
    TmRestartJob *job = (TmRestartJob *)calloc(1, sizeof(TmRestartJob));
    if (!job) {
        set_err_gle("Could not restart service", ERROR_OUTOFMEMORY);
        return 0;
    }
    wcopy_n(job->name, TM_SVC_NAME_CAP, name);
    set_info_msg("Restarting service...");
    HANDLE th = CreateThread(NULL, 0, service_restart_worker, job, 0, NULL);
    if (!th) {
        DWORD e = GetLastError();
        free(job);
        set_err_gle("Could not restart service", e);
        return 0;
    }
    CloseHandle(th); // detached worker; job frees itself
    return 1;
}

// ---------------------------------------------------------------------------
// Startup entries
// ---------------------------------------------------------------------------
static void extract_exe_path_w(const wchar_t *cmd, wchar_t *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = 0;
    if (!cmd) return;
    const wchar_t *c = skip_ws_w(cmd);
    if (!*c) return;
    wchar_t expanded[TM_PATH_CAP];
    if (wcschr(c, L'%')) {
        DWORD n = ExpandEnvironmentStringsW(c, expanded, TM_PATH_CAP);
        if (n > 0 && n < TM_PATH_CAP) c = expanded;
    }
    if (*c == L'"') {
        c++;
        const wchar_t *end = wcschr(c, L'"');
        size_t len = end ? (size_t)(end - c) : wcslen(c);
        if (len >= cap) len = cap - 1;
        wmemcpy(out, c, len);
        out[len] = 0;
        return;
    }
    for (const wchar_t *p = c; *p; ++p) {
        if (_wcsnicmp(p, L".exe", 4) == 0) {
            const wchar_t *after = p + 4;
            if (*after == 0 || *after == L' ' || *after == L'\t' || *after == L'"' || *after == L',') {
                size_t len = (size_t)(after - c);
                if (len >= cap) len = cap - 1;
                wmemcpy(out, c, len);
                out[len] = 0;
                return;
            }
        }
    }
    const wchar_t *sp = c;
    while (*sp && *sp != L' ' && *sp != L'\t') sp++;
    size_t len = (size_t)(sp - c);
    if (len >= cap) len = cap - 1;
    wmemcpy(out, c, len);
    out[len] = 0;
    while (len > 0 && (out[len - 1] == L'"' || out[len - 1] == L' ')) out[--len] = 0;
}

static bool resolve_startup_target(uint32_t source, const wchar_t *reg_name, const wchar_t *reg_path,
                                   const wchar_t *cmd, wchar_t *path, size_t cap) {
    if (!path || cap == 0) return false;
    path[0] = 0;
    wchar_t cmd_clean[TM_PATH_CAP];
    wcopy_n(cmd_clean, TM_PATH_CAP, cmd ? cmd : L"");
    trim_ws_w(cmd_clean);
    size_t ccl = wcslen(cmd_clean);
    if (ccl > 0 && cmd_clean[0] == L'"') {
        if (cmd_clean[ccl - 1] == L'"') cmd_clean[ccl - 1] = 0;
        size_t nl = wcslen(cmd_clean);
        if (nl > 0) memmove(cmd_clean, cmd_clean + 1, nl * sizeof(wchar_t));
    }
    if (source == 1) {
        if (reg_path && reg_path[0] && file_exists_w(reg_path)) {
            wcopy_n(path, cap, reg_path);
        } else if (reg_path && reg_path[0] && reg_name && reg_name[0]) {
            size_t rl = wcslen(reg_path);
            if (rl > 0 && (reg_path[rl - 1] == L'\\' || reg_path[rl - 1] == L'/')) {
                swprintf(path, cap, L"%ls%ls", reg_path, reg_name);
            } else {
                swprintf(path, cap, L"%ls\\%ls", reg_path, reg_name);
            }
            path[cap - 1] = 0;
        }
        if ((!path[0] || !file_exists_w(path)) && file_exists_w(cmd_clean)) {
            wcopy_n(path, cap, cmd_clean);
        }
    }
    if (!path[0] && file_exists_w(cmd_clean)) wcopy_n(path, cap, cmd_clean);
    if (!path[0] && cmd_clean[0]) {
        wchar_t exe[1024];
        exe[0] = 0;
        extract_exe_path_w(cmd_clean, exe, 1024);
        if (exe[0]) {
            if (file_exists_w(exe)) {
                wcopy_n(path, cap, exe);
            } else {
                wchar_t resolved[1024];
                DWORD rn = SearchPathW(NULL, exe, L".exe", 1024, resolved, NULL);
                if (rn > 0 && rn < 1024) wcopy_n(path, cap, resolved);
                else wcopy_n(path, cap, exe);
            }
        }
    }
    return path[0] != 0;
}

static int64_t startup_toggle(uint32_t orig_idx) {
    bool enabled = true;
    uint32_t source = 0;
    bool is_hklm = false;
    wchar_t reg_name[512];
    wchar_t reg_path[1024];
    wchar_t cmd[2048];
    reg_name[0] = reg_path[0] = cmd[0] = 0;
    if (!tm_sys_get_startup_entry_ex(orig_idx, &enabled, &source, &is_hklm, reg_name, 512,
                                     reg_path, 1024, cmd, 2048)) {
        set_err_msg("Startup entry not found.");
        return 0;
    }
    reg_name[511] = reg_path[1023] = cmd[2047] = 0;

    if (source == 2) {
        // Packaged / UWP StartupTask: HKCU\...\AppModel\SystemAppData\<PFN>\<TaskId>\State
        if (!reg_path[0]) {
            set_err_msg("Startup entry not found.");
            return 0;
        }
        HKEY key = NULL;
        DWORD disp = 0;
        LONG rc = RegCreateKeyExW(HKEY_CURRENT_USER, reg_path, 0, NULL, REG_OPTION_NON_VOLATILE,
                                  KEY_QUERY_VALUE | KEY_SET_VALUE, NULL, &key, &disp);
        if (rc != ERROR_SUCCESS) {
            set_err_gle("Could not change startup state", (DWORD)rc);
            return 0;
        }
        DWORD state = 0, type = 0, sz = sizeof(state);
        if (RegQueryValueExW(key, L"State", NULL, &type, (LPBYTE)&state, &sz) == ERROR_SUCCESS &&
            type == REG_DWORD && (state == 1 || state == 3)) {
            RegCloseKey(key);
            set_err_msg("Disabled by group policy");
            return 0;
        }
        DWORD new_state = enabled ? 0u : 2u; // 0 = disabled by user, 2 = enabled
        rc = RegSetValueExW(key, L"State", 0, REG_DWORD, (const BYTE *)&new_state, (DWORD)sizeof(new_state));
        RegCloseKey(key);
        if (rc != ERROR_SUCCESS) {
            set_err_gle("Could not change startup state", (DWORD)rc);
            return 0;
        }
        tm_sys_refresh_startup_and_services();
        tm_sys_force_refresh();
        return 1;
    }

    HKEY root = is_hklm ? HKEY_LOCAL_MACHINE : HKEY_CURRENT_USER;
    const wchar_t *approved = NULL;
    wchar_t value_name[512];
    value_name[0] = 0;

    if (source == 1) {
        approved = L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\StartupFolder";
        if (reg_name[0]) {
            wcopy_n(value_name, 512, reg_name);
        } else {
            const wchar_t *src = cmd[0] ? cmd : reg_path;
            wchar_t clean[TM_PATH_CAP];
            wcopy_n(clean, TM_PATH_CAP, src);
            trim_ws_w(clean);
            size_t cl = wcslen(clean);
            if (cl > 1 && clean[0] == L'"' && clean[cl - 1] == L'"') {
                clean[cl - 1] = 0;
                memmove(clean, clean + 1, cl * sizeof(wchar_t));
            }
            basename_w(clean, value_name, 512);
        }
    } else {
        bool wow64 = wstr_icontains(reg_path, L"WOW6432Node") || wstr_icontains(reg_path, L"Run32");
        approved = wow64
            ? L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run32"
            : L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run";
        if (reg_name[0]) wcopy_n(value_name, 512, reg_name);
    }
    if (!approved || !value_name[0]) {
        set_err_msg("Startup entry not found.");
        return 0;
    }

    bool new_enabled = !enabled;
    BYTE data[12];
    memset(data, 0, sizeof(data));
    if (new_enabled) {
        data[0] = 0x02;
    } else {
        data[0] = 0x03;
        FILETIME ft;
        GetSystemTimeAsFileTime(&ft);
        memcpy(data + 4, &ft, sizeof(ft));
    }
    HKEY key = NULL;
    DWORD disp = 0;
    LONG rc = RegCreateKeyExW(root, approved, 0, NULL, REG_OPTION_NON_VOLATILE,
                              KEY_SET_VALUE, NULL, &key, &disp);
    if (rc != ERROR_SUCCESS) {
        set_err_gle("Could not change startup state", (DWORD)rc);
        return 0;
    }
    rc = RegSetValueExW(key, value_name, 0, REG_BINARY, data, (DWORD)sizeof(data));
    RegCloseKey(key);
    if (rc != ERROR_SUCCESS) {
        set_err_gle("Could not change startup state", (DWORD)rc);
        return 0;
    }
    tm_sys_refresh_startup_and_services();
    tm_sys_force_refresh();
    return 1;
}

static int64_t startup_open_location(uint32_t orig_idx) {
    bool enabled = true;
    uint32_t source = 0;
    bool is_hklm = false;
    wchar_t reg_name[512];
    wchar_t reg_path[1024];
    wchar_t cmd[2048];
    reg_name[0] = reg_path[0] = cmd[0] = 0;
    if (!tm_sys_get_startup_entry_ex(orig_idx, &enabled, &source, &is_hklm, reg_name, 512,
                                     reg_path, 1024, cmd, 2048)) {
        set_err_msg("Startup entry not found.");
        return 0;
    }
    reg_name[511] = reg_path[1023] = cmd[2047] = 0;

    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (!resolve_startup_target(source, reg_name, reg_path, cmd, path, TM_PATH_CAP)) {
        set_err_gle("Could not open startup location", ERROR_FILE_NOT_FOUND);
        return 0;
    }

    wchar_t params[TM_PATH_CAP + 64];
    if (file_exists_w(path)) {
        swprintf(params, TM_PATH_CAP + 64, L"/select,\"%ls\"", path);
        params[TM_PATH_CAP + 63] = 0;
    } else {
        wchar_t parent[TM_PATH_CAP];
        wcopy_n(parent, TM_PATH_CAP, path);
        wchar_t *slash = wcsrchr(parent, L'\\');
        if (!slash) slash = wcsrchr(parent, L'/');
        if (!slash) {
            set_err_gle("Could not open startup location", ERROR_FILE_NOT_FOUND);
            return 0;
        }
        *slash = 0;
        if (GetFileAttributesW(parent) == INVALID_FILE_ATTRIBUTES) {
            set_err_gle("Could not open startup location", ERROR_FILE_NOT_FOUND);
            return 0;
        }
        wcopy_n(params, TM_PATH_CAP + 64, parent);
    }
    HINSTANCE r = ShellExecuteW(NULL, L"open", L"explorer.exe", params, NULL, SW_SHOWNORMAL);
    if ((INT_PTR)r > 32) return 1;
    DWORD err = GetLastError();
    set_err_gle("Could not open startup location", err ? err : ERROR_GEN_FAILURE);
    return 0;
}

static int64_t startup_properties(uint32_t orig_idx) {
    bool enabled = true;
    uint32_t source = 0;
    bool is_hklm = false;
    wchar_t reg_name[512];
    wchar_t reg_path[1024];
    wchar_t cmd[2048];
    reg_name[0] = reg_path[0] = cmd[0] = 0;
    if (!tm_sys_get_startup_entry_ex(orig_idx, &enabled, &source, &is_hklm, reg_name, 512,
                                     reg_path, 1024, cmd, 2048)) {
        set_err_msg("Startup entry not found.");
        return 0;
    }
    reg_name[511] = reg_path[1023] = cmd[2047] = 0;

    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (!resolve_startup_target(source, reg_name, reg_path, cmd, path, TM_PATH_CAP)) {
        set_err_gle("Could not open properties", ERROR_FILE_NOT_FOUND);
        return 0;
    }
    SHELLEXECUTEINFOW sei;
    memset(&sei, 0, sizeof(sei));
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_INVOKEIDLIST;
    sei.hwnd = tm_win_hwnd();
    sei.lpVerb = L"properties";
    sei.lpFile = path;
    sei.nShow = SW_SHOW;
    if (!ShellExecuteExW(&sei)) {
        DWORD err = GetLastError();
        set_err_gle("Could not open properties", err ? err : ERROR_GEN_FAILURE);
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------------------
// Clipboard
// ---------------------------------------------------------------------------
static bool clipboard_set_utf16(const wchar_t *w, size_t wl, DWORD *err_out) {
    if (err_out) *err_out = 0;
    HWND owner = tm_win_hwnd();
    BOOL opened = FALSE;
    for (int i = 0; i < 10; ++i) {
        if (OpenClipboard(owner)) { opened = TRUE; break; }
        Sleep(10);
    }
    if (!opened) {
        if (err_out) *err_out = GetLastError();
        return false;
    }
    bool ok = false;
    DWORD err = 0;
    if (EmptyClipboard()) {
        SIZE_T bytes = (wl + 1) * sizeof(wchar_t);
        HGLOBAL h = GlobalAlloc(GMEM_MOVEABLE, bytes);
        if (!h) {
            err = GetLastError();
        } else {
            void *dst = GlobalLock(h);
            if (!dst) {
                err = GetLastError();
            } else {
                memcpy(dst, w, bytes);
                GlobalUnlock(h);
                if (SetClipboardData(CF_UNICODETEXT, h)) {
                    ok = true;
                    h = NULL; // clipboard now owns the memory
                } else {
                    err = GetLastError();
                }
            }
            if (h) GlobalFree(h);
        }
    } else {
        err = GetLastError();
    }
    CloseClipboard();
    if (!ok && err_out) *err_out = err ? err : ERROR_GEN_FAILURE;
    return ok;
}

static int64_t copy_text_clipboard(const uint8_t *text, uint64_t len) {
    size_t n = (size_t)len;
    if (n > (1u << 20)) {
        n = 1u << 20;
        if (text) n = utf8_trim_partial((const char *)text, n);
    }
    size_t wcap = n + 2;
    wchar_t *w = (wchar_t *)calloc(wcap, sizeof(wchar_t));
    if (!w) {
        set_err_gle("Could not copy to clipboard", ERROR_OUTOFMEMORY);
        return 0;
    }
    size_t wl = 0;
    if (text && n > 0) wl = tm_utf8_to_wstr((const char *)text, n, w, wcap);
    DWORD err = 0;
    bool ok = clipboard_set_utf16(w, wl, &err);
    free(w);
    if (!ok) {
        set_err_gle("Could not copy to clipboard", err);
        return 0;
    }
    set_info_msg("Copied to clipboard");
    return 1;
}

static int64_t copy_perf_summary(uint32_t sub) {
    const size_t cap = 16384;
    char *buf = (char *)calloc(cap, 1);
    if (!buf) {
        set_err_gle("Could not copy performance information", ERROR_OUTOFMEMORY);
        return 0;
    }
    tm_sys_get_perf_summary(sub, buf, cap);
    buf[cap - 1] = 0;
    size_t len = strlen(buf);

    size_t wcap = len + 2;
    wchar_t *w = (wchar_t *)calloc(wcap, sizeof(wchar_t));
    if (!w) {
        free(buf);
        set_err_gle("Could not copy performance information", ERROR_OUTOFMEMORY);
        return 0;
    }
    size_t wl = tm_utf8_to_wstr(buf, len, w, wcap);
    free(buf);

    DWORD err = 0;
    bool ok = clipboard_set_utf16(w, wl, &err);
    free(w);
    if (!ok) {
        set_err_gle("Could not copy performance information", err);
        return 0;
    }
    return 1;
}

// ---------------------------------------------------------------------------
// Forwarded sys actions helper
// ---------------------------------------------------------------------------
static int64_t forward_sys_action(uint32_t act, uint64_t a, uint64_t b,
                                  const uint8_t *text, uint64_t len) {
    char buf[2048];
    copy_text_utf8(text, len, buf, sizeof(buf));
    return tm_sys_action(act, a, b, buf);
}

// ---------------------------------------------------------------------------
// User session actions
// ---------------------------------------------------------------------------
typedef BOOL (WINAPI *tm_fn_wts_connect_session)(ULONG logon_id, ULONG target_logon_id,
                                                 PWSTR password, BOOL wait);
typedef BOOL (WINAPI *tm_fn_wts_send_message)(HANDLE server, DWORD session_id,
                                              LPWSTR title, DWORD title_len,
                                              LPWSTR message, DWORD message_len,
                                              DWORD style, DWORD timeout,
                                              LPDWORD response, BOOL wait);

static HMODULE load_wtsapi(void) {
    HMODULE wts = GetModuleHandleW(L"wtsapi32.dll");
    if (!wts) wts = LoadLibraryW(L"wtsapi32.dll");
    return wts;
}

static int64_t user_connect_session(uint64_t session) {
    HMODULE wts = load_wtsapi();
    tm_fn_wts_connect_session fn = NULL;
    if (!wts || !get_proc_ptr(wts, "WTSConnectSessionW", &fn, sizeof(fn)) || !fn) {
        set_err_gle("Could not connect to user session", ERROR_PROC_NOT_FOUND);
        return 0;
    }
    ULONG target = WTSGetActiveConsoleSessionId();
    if (!fn((ULONG)session, target, NULL, FALSE)) {
        set_err_gle("Could not connect to user session", GetLastError());
        return 0;
    }
    tm_sys_force_refresh();
    return 1;
}

static int64_t user_send_message(uint64_t session, const uint8_t *text, uint64_t len) {
    char raw[4096];
    copy_text_utf8(text, len, raw, sizeof(raw));
    trim_utf8(raw);

    const char *title_src = "Message from Task Manager";
    char title_buf[512];
    title_buf[0] = 0;
    const char *body_src = raw;
    char *bar = strchr(raw, '|');
    if (bar) {
        size_t tl = (size_t)(bar - raw);
        if (tl >= sizeof(title_buf)) {
            tl = sizeof(title_buf) - 1;
            tl = utf8_trim_partial(raw, tl);
        }
        memcpy(title_buf, raw, tl);
        title_buf[tl] = 0;
        trim_utf8(title_buf);
        if (title_buf[0]) title_src = title_buf;
        body_src = bar + 1;
        while (*body_src == ' ' || *body_src == '\t') body_src++;
    }

    wchar_t title_w[512];
    wchar_t body_w[4096];
    tm_utf8_to_wstr(title_src, strlen(title_src), title_w, 512);
    tm_utf8_to_wstr(body_src, strlen(body_src), body_w, 4096);

    HMODULE wts = load_wtsapi();
    tm_fn_wts_send_message fn = NULL;
    if (!wts || !get_proc_ptr(wts, "WTSSendMessageW", &fn, sizeof(fn)) || !fn) {
        set_err_gle("Could not send message", ERROR_PROC_NOT_FOUND);
        return 0;
    }
    DWORD response = 0;
    BOOL ok = fn(WTS_CURRENT_SERVER_HANDLE, (DWORD)session,
                 title_w, (DWORD)(wcslen(title_w) * sizeof(wchar_t)),
                 body_w, (DWORD)(wcslen(body_w) * sizeof(wchar_t)),
                 MB_OK | MB_ICONINFORMATION, 0, &response, FALSE);
    if (!ok) {
        set_err_gle("Could not send message", GetLastError());
        return 0;
    }
    set_info_msg("Message sent");
    return 1;
}

// ---------------------------------------------------------------------------
// tm_action_sys
// ---------------------------------------------------------------------------
int64_t tm_action_sys(uint32_t act, uint64_t a, uint64_t b, const uint8_t *text, uint64_t len) {
    switch (act) {
        case TM_ACT_TOGGLE_PROC_GRP:
        case TM_ACT_TOGGLE_USER:
        case TM_ACT_COLLAPSE_ALL_GRP:
        case TM_ACT_EXPAND_ALL_GRP:
        case TM_ACT_FORCE_REFRESH:
        case TM_ACT_HISTORY_DELETE:
            return forward_sys_action(act, a, b, text, len);

        case TM_ACT_END_GROUP: {
            int64_t r = forward_sys_action(act, a, b, text, len);
            if (r <= 0) set_err_gle("Could not end process group", ERROR_ACCESS_DENIED);
            else tm_sys_force_refresh();
            return r;
        }
        case TM_ACT_TOGGLE_EFF_GRP: {
            int64_t r = forward_sys_action(act, a, b, text, len);
            if (r <= 0) set_err_gle("Could not change efficiency mode", ERROR_ACCESS_DENIED);
            else {
                tm_sys_mark_eff_dirty();
                tm_sys_force_refresh();
            }
            return r;
        }
        case TM_ACT_ENSURE_SVCS_GOTO:
        case 99: // legacy alias for TM_ACT_ENSURE_SVCS_GOTO
            return tm_sys_action(TM_ACT_ENSURE_SVCS_GOTO, a, b, "");

        case TM_ACT_END_TASK: {
            DWORD err = 0;
            if (!terminate_pid_ex((uint32_t)a, &err)) {
                set_err_gle("Could not end task", err ? err : ERROR_ACCESS_DENIED);
                return 0;
            }
            tm_sys_force_refresh();
            return 1;
        }
        case TM_ACT_END_TREE:
            return end_process_tree((uint32_t)a);
        case TM_ACT_RESTART_PROC:
            return restart_process((uint32_t)a);
        case TM_ACT_EFFICIENCY:
            return set_efficiency_mode((uint32_t)a, b != 0);
        case TM_ACT_PRIORITY:
            return set_process_priority((uint32_t)a, b);
        case TM_ACT_AFFINITY:
            return set_process_affinity((uint32_t)a, b);
        case TM_ACT_SUSPEND:
            return suspend_or_resume((uint32_t)a, true);
        case TM_ACT_RESUME:
            return suspend_or_resume((uint32_t)a, false);
        case TM_ACT_OPEN_LOCATION:
            return open_pid_location((uint32_t)a);
        case TM_ACT_PROPERTIES:
            return open_pid_properties((uint32_t)a);
        case TM_ACT_SEARCH_ONLINE: {
            char name[512];
            copy_text_utf8(text, len, name, sizeof(name));
            trim_utf8(name);
            return search_online_name(name);
        }
        case TM_ACT_CREATE_DUMP:
            return create_dump_for_pid((uint32_t)a, text, len);
        case TM_ACT_LIVE_KERNEL_DUMP:
            return create_live_kernel_dump(b);
        case TM_ACT_WAIT_CHAIN:
            return analyze_wait_chain((uint32_t)a);

        case TM_ACT_RUN_NEW_TASK: {
            char cmd[2048];
            copy_text_utf8(text, len, cmd, sizeof(cmd));
            trim_utf8(cmd);
            return run_new_task(cmd, a != 0);
        }
        case TM_ACT_BROWSE_FILE:
            return browse_file_dialog();

        case TM_ACT_SVC_START:
        case TM_ACT_SVC_STOP:
        case TM_ACT_SVC_RESTART:
        case TM_ACT_SVC_PAUSE:
        case TM_ACT_SVC_RESUME: {
            char name_u8[512];
            copy_text_utf8(text, len, name_u8, sizeof(name_u8));
            trim_utf8(name_u8);
            if (!name_u8[0]) {
                set_err_gle("Service name is required", ERROR_INVALID_PARAMETER);
                return 0;
            }
            wchar_t name_w[512];
            tm_utf8_to_wstr(name_u8, strlen(name_u8), name_w, 512);
            if (act == TM_ACT_SVC_RESTART) return service_restart_async(name_w);
            int op = (act == TM_ACT_SVC_START) ? 0
                   : (act == TM_ACT_SVC_STOP) ? 1
                   : (act == TM_ACT_SVC_PAUSE) ? 2 : 3;
            return service_action(name_w, op);
        }
        case TM_ACT_OPEN_SERVICES_MSC:
            return shell_open_target(L"services.msc", "Could not open Services");
        case TM_ACT_OPEN_RESMON:
            return shell_open_target(L"resmon.exe", "Could not open Resource Monitor");
        case TM_ACT_OPEN_PERFMON:
            return shell_open_target(L"perfmon.exe", "Could not open Performance Monitor");
        case TM_ACT_OPEN_FEEDBACK:
            return shell_open_target(L"feedback-hub:", "Could not open Feedback Hub");
        case TM_ACT_OPEN_WIN_SETTINGS:
            return shell_open_target(L"ms-settings:", "Could not open Settings");
        case TM_ACT_OPEN_HELP:
            return shell_open_target(L"https://support.microsoft.com/windows", "Could not open Help");
        case TM_ACT_MANAGE_USERS: {
            HINSTANCE r = ShellExecuteW(NULL, L"open", L"ms-settings:otherusers", NULL, NULL, SW_SHOWNORMAL);
            if ((INT_PTR)r > 32) return 1;
            DWORD err1 = GetLastError();
            HINSTANCE r2 = ShellExecuteW(NULL, L"open", L"netplwiz.exe", NULL, NULL, SW_SHOWNORMAL);
            if ((INT_PTR)r2 > 32) return 1;
            DWORD err2 = GetLastError();
            set_err_gle("Could not open user accounts", err2 ? err2 : (err1 ? err1 : ERROR_FILE_NOT_FOUND));
            return 0;
        }

        case TM_ACT_STARTUP_TOGGLE:
            return startup_toggle((uint32_t)a);
        case TM_ACT_STARTUP_OPEN_LOC:
            return startup_open_location((uint32_t)a);
        case TM_ACT_STARTUP_PROPS:
            return startup_properties((uint32_t)a);

        case TM_ACT_USER_DISCONNECT: {
            if (!WTSDisconnectSession(WTS_CURRENT_SERVER_HANDLE, (DWORD)a, FALSE)) {
                set_err_gle("Could not disconnect user", GetLastError());
                return 0;
            }
            tm_sys_force_refresh();
            return 1;
        }
        case TM_ACT_USER_LOGOFF: {
            if (!WTSLogoffSession(WTS_CURRENT_SERVER_HANDLE, (DWORD)a, FALSE)) {
                set_err_gle("Could not log off user", GetLastError());
                return 0;
            }
            tm_sys_force_refresh();
            return 1;
        }
        case TM_ACT_USER_CONNECT:
            return user_connect_session(a);
        case TM_ACT_USER_SEND_MSG:
            return user_send_message(a, text, len);

        case TM_ACT_COPY_PERF:
            return copy_perf_summary((uint32_t)a);
        case TM_ACT_COPY_TEXT:
            return copy_text_clipboard(text, len);
        case TM_ACT_SWITCH_TO:
            return switch_to_pid((uint32_t)a);
        case TM_ACT_PROC_WIN_CMD:
            return proc_window_command((uint32_t)a, b);

        default:
            return 0;
    }
}

// ---------------------------------------------------------------------------
// tm_actions_get_i64 / tm_actions_get_str
// ---------------------------------------------------------------------------
int64_t tm_actions_get_i64(uint32_t cat, uint32_t a, uint32_t b) {
    (void)b;
    switch (cat) {
        case TM_I_AFFINITY_MASK: {
            if (a == 0) return 0;
            HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)a);
            if (!h) h = OpenProcess(PROCESS_QUERY_INFORMATION, FALSE, (DWORD)a);
            if (!h) return 0;
            DWORD_PTR pm = 0, sm = 0;
            BOOL ok = GetProcessAffinityMask(h, &pm, &sm);
            CloseHandle(h);
            return ok ? (int64_t)(uint64_t)pm : 0;
        }
        case TM_I_SYS_AFFINITY_MASK: {
            SYSTEM_INFO si;
            memset(&si, 0, sizeof(si));
            GetSystemInfo(&si);
            return (int64_t)(uint64_t)(DWORD_PTR)si.dwActiveProcessorMask;
        }
        case TM_I_PROC_PRIORITY: {
            if (a == 0) return 3;
            HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)a);
            if (!h) h = OpenProcess(PROCESS_QUERY_INFORMATION, FALSE, (DWORD)a);
            if (!h) return 3;
            DWORD pc = GetPriorityClass(h);
            CloseHandle(h);
            switch (pc) {
                case REALTIME_PRIORITY_CLASS: return 0;
                case HIGH_PRIORITY_CLASS: return 1;
                case ABOVE_NORMAL_PRIORITY_CLASS: return 2;
                case BELOW_NORMAL_PRIORITY_CLASS: return 4;
                case IDLE_PRIORITY_CLASS: return 5;
                default: return 3;
            }
        }
        case TM_I_WAIT_CHAIN_COUNT: {
            AcquireSRWLockShared(&g_wc_lock);
            int v = g_wc_count;
            ReleaseSRWLockShared(&g_wc_lock);
            return (int64_t)v;
        }
        case TM_I_WAIT_CHAIN_DEADLOCK: {
            AcquireSRWLockShared(&g_wc_lock);
            int v = g_wc_deadlock;
            ReleaseSRWLockShared(&g_wc_lock);
            return (int64_t)v;
        }
        default:
            return 0;
    }
}

uint64_t tm_actions_get_str(uint32_t cat, uint32_t a, uint32_t b, uint8_t *out, uint64_t cap) {
    (void)b;
    if (!out || cap == 0) return 0;
    switch (cat) {
        case TM_S_WAIT_CHAIN: {
            char tmp[TM_WC_LINE_LEN];
            tmp[0] = 0;
            AcquireSRWLockShared(&g_wc_lock);
            if (a < (uint32_t)g_wc_count && a < TM_WC_MAX_LINES) {
                size_t l = strnlen(g_wc_lines[a], TM_WC_LINE_LEN - 1);
                if (l >= sizeof(tmp)) l = sizeof(tmp) - 1;
                memcpy(tmp, g_wc_lines[a], l);
                tmp[l] = 0;
            }
            ReleaseSRWLockShared(&g_wc_lock);
            if (!tmp[0]) return 0;
            return tm_copy_str(tmp, out, cap);
        }
        case TM_S_LAST_MSG: {
            char tmp[1024];
            tm_win_get_last_msg(tmp, sizeof(tmp));
            if (!tmp[0]) return 0;
            return tm_copy_str(tmp, out, cap);
        }
        case TM_S_BROWSE_RESULT: {
            char tmp[2048];
            tm_win_get_browse_result(tmp, sizeof(tmp));
            if (!tmp[0]) return 0;
            return tm_copy_str(tmp, out, cap);
        }
        default:
            return 0;
    }
}