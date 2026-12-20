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

static size_t copy_text_utf8(const uint8_t *text, uint64_t len, char *out, size_t cap) {
    if (!out || cap == 0) return 0;
    out[0] = 0;
    if (!text || len == 0) return 0;
    size_t n = (size_t)len;
    if (n >= cap) n = cap - 1;
    memcpy(out, text, n);
    out[n] = 0;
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

static bool terminate_pid(uint32_t pid) {
    if (pid == 0) return false;
    HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
    if (!h) return false;
    BOOL ok = TerminateProcess(h, 1);
    CloseHandle(h);
    return ok != FALSE;
}

typedef struct TmProcEnt {
    uint32_t pid;
    uint32_t ppid;
} TmProcEnt;

static void terminate_descendants(uint32_t pid, const TmProcEnt *procs, int n, int depth,
                                  bool *any_killed, bool *all_killed) {
    if (depth > 32) return;
    for (int i = 0; i < n; ++i) {
        if (procs[i].pid == 0 || procs[i].pid == pid) continue;
        if (procs[i].ppid == pid) {
            terminate_descendants(procs[i].pid, procs, n, depth + 1, any_killed, all_killed);
        }
    }
    if (pid != 0) {
        if (terminate_pid(pid)) *any_killed = true;
        else *all_killed = false;
    }
}

static int64_t end_process_tree(uint32_t pid) {
    if (pid == 0) return 0;
    bool any_killed = false;
    bool all_killed = true;
    bool snapshot_ok = false;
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
            terminate_descendants(pid, procs, n, 0, &any_killed, &all_killed);
            snapshot_ok = true;
            free(procs);
        }
        CloseHandle(snap);
    }
    if (!snapshot_ok) {
        if (terminate_pid(pid)) any_killed = true;
        else all_killed = false;
    }
    tm_sys_force_refresh();
    return (all_killed && any_killed) ? 1 : 0;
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

static int64_t restart_process(uint32_t pid) {
    if (pid == 0) return 0;
    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    get_pid_path(pid, path, TM_PATH_CAP);
    bool is_explorer = false;
    if (path[0]) {
        const wchar_t *base = path;
        for (const wchar_t *p = path; *p; ++p) {
            if (*p == L'\\' || *p == L'/') base = p + 1;
        }
        if (_wcsicmp(base, L"explorer.exe") == 0) is_explorer = true;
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
    if (!terminate_pid(pid)) {
        if (wait_h) CloseHandle(wait_h);
        tm_win_set_last_msg("Access denied: could not stop process.");
        return 0;
    }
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
    } else {
        Sleep(150);
    }

    bool ok = false;
    HINSTANCE r;
    if (is_explorer) r = ShellExecuteW(NULL, L"open", L"explorer.exe", NULL, NULL, SW_SHOWNORMAL);
    else if (path[0]) r = ShellExecuteW(NULL, L"open", path, NULL, NULL, SW_SHOWNORMAL);
    else r = NULL;
    if ((INT_PTR)r > 32) {
        ok = true;
    } else if (path[0]) {
        STARTUPINFOW si;
        PROCESS_INFORMATION pi;
        memset(&si, 0, sizeof(si));
        memset(&pi, 0, sizeof(pi));
        si.cb = sizeof(si);
        wchar_t cwd[TM_PATH_CAP];
        wcopy_n(cwd, TM_PATH_CAP, path);
        wchar_t *slash = wcsrchr(cwd, L'\\');
        if (!slash) slash = wcsrchr(cwd, L'/');
        if (slash) *slash = 0;
        if (CreateProcessW(path, NULL, NULL, NULL, FALSE, 0, NULL,
                           slash ? cwd : NULL, &si, &pi)) {
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            ok = true;
        }
    }
    tm_sys_force_refresh();
    return ok ? 1 : 0;
}

typedef struct TmPowerThrottlingState {
    ULONG Version;
    ULONG ControlMask;
    ULONG StateMask;
} TmPowerThrottlingState;

static int64_t set_efficiency_mode(uint32_t pid, bool on) {
    if (pid == 0) return 0;
    HANDLE h = OpenProcess(PROCESS_SET_INFORMATION, FALSE, pid);
    if (!h) return 0;
    TmPowerThrottlingState st;
    st.Version = 1;
    ULONG mask = on ? 0x1UL : 0UL;
    st.ControlMask = mask;
    st.StateMask = mask;
    BOOL ok1 = SetProcessInformation(h, (PROCESS_INFORMATION_CLASS)4, &st, (DWORD)sizeof(st));
    BOOL ok2 = SetPriorityClass(h, on ? IDLE_PRIORITY_CLASS : NORMAL_PRIORITY_CLASS);
    CloseHandle(h);
    return (ok1 && ok2) ? 1 : 0;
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
    if (pid == 0) return 0;
    HANDLE h = OpenProcess(PROCESS_SET_INFORMATION, FALSE, pid);
    if (!h) return 0;
    BOOL ok = SetPriorityClass(h, priority_index_to_class(idx));
    CloseHandle(h);
    return ok ? 1 : 0;
}

static int64_t set_process_affinity(uint32_t pid, uint64_t mask) {
    if (pid == 0 || mask == 0) return 0;
    HANDLE h = OpenProcess(PROCESS_SET_INFORMATION, FALSE, pid);
    if (!h) return 0;
    BOOL ok = SetProcessAffinityMask(h, (DWORD_PTR)mask);
    CloseHandle(h);
    return ok ? 1 : 0;
}

typedef LONG (NTAPI *tm_fn_nt_process)(HANDLE);
typedef BOOL (NTAPI *tm_fn_nt_resume_process)(HANDLE);
typedef BOOL (NTAPI *tm_fn_nt_suspend_process)(HANDLE);

static int64_t suspend_or_resume(uint32_t pid, bool suspend) {
    if (pid == 0) return 0;
    HMODULE nt = GetModuleHandleW(L"ntdll.dll");
    if (!nt) nt = LoadLibraryW(L"ntdll.dll");
    if (!nt) return 0;
    void *fn_ptr = NULL;
    if (suspend) {
        tm_fn_nt_suspend_process fn = NULL;
        if (!get_proc_ptr(nt, "NtSuspendProcess", &fn, sizeof(fn))) return 0;
        memcpy(&fn_ptr, &fn, sizeof(fn_ptr));
    } else {
        tm_fn_nt_resume_process fn = NULL;
        if (!get_proc_ptr(nt, "NtResumeProcess", &fn, sizeof(fn))) return 0;
        memcpy(&fn_ptr, &fn, sizeof(fn_ptr));
    }
    HANDLE h = OpenProcess(PROCESS_SUSPEND_RESUME, FALSE, pid);
    if (!h) return 0;
    LONG status;
    if (suspend) {
        tm_fn_nt_suspend_process fn = NULL;
        memcpy(&fn, &fn_ptr, sizeof(fn));
        status = fn ? fn(h) : -1;
    } else {
        tm_fn_nt_resume_process fn = NULL;
        memcpy(&fn, &fn_ptr, sizeof(fn));
        status = fn ? fn(h) : -1;
    }
    CloseHandle(h);
    return status == 0 ? 1 : 0;
}

// ---------------------------------------------------------------------------
// Shell actions
// ---------------------------------------------------------------------------
static int64_t open_pid_location(uint32_t pid) {
    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (!get_pid_path(pid, path, TM_PATH_CAP)) return 0;
    wchar_t params[TM_PATH_CAP + 64];
    swprintf(params, TM_PATH_CAP + 64, L"/select,\"%ls\"", path);
    params[TM_PATH_CAP + 63] = 0;
    HINSTANCE r = ShellExecuteW(NULL, L"open", L"explorer.exe", params, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)r > 32) ? 1 : 0;
}

static int64_t open_pid_properties(uint32_t pid) {
    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (!get_pid_path(pid, path, TM_PATH_CAP)) return 0;
    SHELLEXECUTEINFOW sei;
    memset(&sei, 0, sizeof(sei));
    sei.cbSize = sizeof(sei);
    sei.fMask = SEE_MASK_INVOKEIDLIST;
    sei.hwnd = tm_win_hwnd();
    sei.lpVerb = L"properties";
    sei.lpFile = path;
    sei.nShow = SW_SHOW;
    return ShellExecuteExW(&sei) ? 1 : 0;
}

typedef struct TmSwitchCtx {
    uint32_t pid;
    HWND hwnd;
} TmSwitchCtx;

static BOOL CALLBACK enum_switch_window_cb(HWND hwnd, LPARAM lp) {
    TmSwitchCtx *ctx = (TmSwitchCtx *)lp;
    if (!IsWindowVisible(hwnd)) return TRUE;
    DWORD wpid = 0;
    GetWindowThreadProcessId(hwnd, &wpid);
    if (wpid != ctx->pid) return TRUE;
    ctx->hwnd = hwnd;
    return FALSE;
}

static int64_t switch_to_pid(uint32_t pid) {
    if (pid == 0) return 0;
    TmSwitchCtx ctx;
    ctx.pid = pid;
    ctx.hwnd = NULL;
    EnumWindows(enum_switch_window_cb, (LPARAM)&ctx);
    if (!ctx.hwnd) return 0;
    ShowWindow(ctx.hwnd, SW_RESTORE);
    SetForegroundWindow(ctx.hwnd);
    return 1;
}

static int64_t search_online_name(const char *name) {
    if (!name || !name[0]) return 0;
    static const char hex[] = "0123456789ABCDEF";
    char enc[1024];
    size_t o = 0;
    for (const unsigned char *p = (const unsigned char *)name; *p && o + 4 < sizeof(enc); ++p) {
        unsigned char c = *p;
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~') {
            enc[o++] = (char)c;
        } else {
            enc[o++] = '%';
            enc[o++] = hex[c >> 4];
            enc[o++] = hex[c & 15];
        }
    }
    enc[o] = 0;
    char url_u8[1200];
    snprintf(url_u8, sizeof(url_u8), "https://www.bing.com/search?q=%s", enc);
    wchar_t url_w[1200];
    tm_utf8_to_wstr(url_u8, strlen(url_u8), url_w, 1200);
    HINSTANCE r = ShellExecuteW(NULL, L"open", url_w, NULL, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)r > 32) ? 1 : 0;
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
    tm_win_set_last_msg(msg);
    tm_win_wake();
    free(job);
    return 0;
}

static int64_t create_dump_for_pid(uint32_t pid, const uint8_t *text, uint64_t len) {
    if (pid == 0) {
        tm_win_set_last_msg("Failed to create dump: invalid process");
        return 0;
    }
    if (pid == GetCurrentProcessId()) {
        tm_win_set_last_msg("Failed to create dump: cannot dump this process");
        return 0;
    }
    tm_fn_minidump_write_dump dump_fn = get_minidump_fn();
    if (!dump_fn) {
        tm_win_set_last_msg("Failed to create dump: dbghelp.dll is unavailable");
        return 0;
    }
    TmDumpJob *job = (TmDumpJob *)calloc(1, sizeof(TmDumpJob));
    if (!job) {
        tm_win_set_last_msg("Failed to create dump: out of memory");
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

    tm_win_set_last_msg("Creating memory dump file...");
    HANDLE th = CreateThread(NULL, 0, dump_worker_proc, job, 0, NULL);
    if (!th) {
        free(job);
        tm_win_set_last_msg("Failed to create dump: could not start worker thread");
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
        return 0;
    }

    DWORD tids[64];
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
                    if (!dup && ntids < 64) tids[ntids++] = te.th32ThreadID;
                }
            } while (Thread32Next(snap, &te) && ntids < 64);
        }
        CloseHandle(snap);
    }

    void *session = open_fn(0, NULL);
    if (!session) {
        wc_publish_message("Wait chain analysis is unavailable.");
        return 0;
    }

    char lines[TM_WC_MAX_LINES][TM_WC_LINE_LEN];
    memset(lines, 0, sizeof(lines));
    int n = 0;
    int deadlock = 0;

    for (int i = 0; i < ntids; ++i) {
        TmWaitChainNodeInfo nodes[TM_WCT_MAX_NODES];
        memset(nodes, 0, sizeof(nodes));
        DWORD node_count = TM_WCT_MAX_NODES;
        BOOL is_cycle = FALSE;
        if (!get_fn(session, 0, 0, tids[i], &node_count, nodes, &is_cycle)) continue;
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
        const char *normal = "Process is running normally.";
        size_t l = strlen(normal);
        memcpy(lines[0], normal, l);
        lines[0][l] = 0;
        n = 1;
    }
    wc_publish(lines, n, deadlock);
    return 1;
}

// ---------------------------------------------------------------------------
// Run new task
// ---------------------------------------------------------------------------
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
    if (!cmd_u8 || !cmd_u8[0]) return 0;
    wchar_t cmd[2048];
    tm_utf8_to_wstr(cmd_u8, strlen(cmd_u8), cmd, 2048);
    trim_ws_w(cmd);
    if (!cmd[0]) return 0;
    wchar_t exe[1024];
    wchar_t args[1536];
    split_command_w(cmd, exe, 1024, args, 1536);
    if (!exe[0]) return 0;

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
    if (err == ERROR_CANCELLED) return 0;

    // Fallback through cmd.exe so shell built-ins and complex command lines still run.
    wchar_t params[2300];
    swprintf(params, 2300, L"/c %ls", cmd);
    params[2299] = 0;
    if (shell_exec_w(verb, L"cmd.exe", params)) return 1;
    return 0;
}

// ---------------------------------------------------------------------------
// Browse file dialog
// ---------------------------------------------------------------------------
static int64_t browse_file_dialog(void) {
    tm_win_set_browse_result("");
    wchar_t *file_buf = (wchar_t *)calloc(8192, sizeof(wchar_t));
    if (!file_buf) return 0;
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
    }
    free(file_buf);
    return result;
}

// ---------------------------------------------------------------------------
// Services
// ---------------------------------------------------------------------------
static int64_t service_action(const wchar_t *name, int op) {
    // op: 0 = start, 1 = stop, 2 = restart
    if (!name || !name[0]) return 0;
    SC_HANDLE scm = OpenSCManagerW(NULL, NULL, SC_MANAGER_CONNECT);
    if (!scm) return 0;
    DWORD access = SERVICE_QUERY_STATUS;
    if (op == 0 || op == 2) access |= SERVICE_START;
    if (op == 1 || op == 2) access |= SERVICE_STOP;
    SC_HANDLE svc = OpenServiceW(scm, name, access);
    if (!svc) {
        CloseServiceHandle(scm);
        return 0;
    }
    int64_t result = 0;
    if (op == 0) {
        BOOL ok = StartServiceW(svc, 0, NULL);
        if (!ok) {
            DWORD e = GetLastError();
            if (e == ERROR_SERVICE_ALREADY_RUNNING) ok = TRUE;
        }
        result = ok ? 1 : 0;
    } else if (op == 1) {
        SERVICE_STATUS ss;
        memset(&ss, 0, sizeof(ss));
        BOOL ok = ControlService(svc, SERVICE_CONTROL_STOP, &ss);
        if (!ok) {
            DWORD e = GetLastError();
            if (e == ERROR_SERVICE_NOT_ACTIVE) ok = TRUE;
        }
        result = ok ? 1 : 0;
    } else {
        SERVICE_STATUS ss;
        memset(&ss, 0, sizeof(ss));
        BOOL stop_ok = ControlService(svc, SERVICE_CONTROL_STOP, &ss);
        if (!stop_ok) {
            DWORD e = GetLastError();
            if (e == ERROR_SERVICE_NOT_ACTIVE) stop_ok = TRUE;
        }
        if (stop_ok) {
            for (int i = 0; i < 80; ++i) {
                SERVICE_STATUS qs;
                memset(&qs, 0, sizeof(qs));
                if (!QueryServiceStatus(svc, &qs)) break;
                if (qs.dwCurrentState == SERVICE_STOPPED) break;
                Sleep(50);
            }
            BOOL started = StartServiceW(svc, 0, NULL);
            DWORD e = started ? 0 : GetLastError();
            result = (started || e == ERROR_SERVICE_ALREADY_RUNNING) ? 1 : 0;
        } else {
            result = 0;
        }
    }
    CloseServiceHandle(svc);
    CloseServiceHandle(scm);
    tm_sys_refresh_startup_and_services();
    return result;
}

// ---------------------------------------------------------------------------
// Startup entries
// ---------------------------------------------------------------------------
static bool reg_value_exists(HKEY root, const wchar_t *subkey, const wchar_t *value_name) {
    if (!value_name || !value_name[0]) return false;
    HKEY k = NULL;
    if (RegOpenKeyExW(root, subkey, 0, KEY_READ, &k) != ERROR_SUCCESS) return false;
    DWORD type = 0, sz = 0;
    LONG rc = RegQueryValueExW(k, value_name, NULL, &type, NULL, &sz);
    RegCloseKey(k);
    return rc == ERROR_SUCCESS;
}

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

static int64_t startup_toggle(uint32_t orig_idx) {
    bool enabled = true;
    uint32_t source = 0;
    wchar_t reg_name[512];
    wchar_t reg_path[1024];
    wchar_t cmd[2048];
    reg_name[0] = reg_path[0] = cmd[0] = 0;
    if (!tm_sys_get_startup_entry(orig_idx, &enabled, &source, reg_name, 512,
                                  reg_path, 1024, cmd, 2048)) {
        return 0;
    }
    reg_name[511] = reg_path[1023] = cmd[2047] = 0;
    if (source == 2) return 0; // packaged / UWP entries are not toggled through StartupApproved

    HKEY root = HKEY_CURRENT_USER;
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
            if (cl > 0 && clean[0] == L'"' && clean[cl - 1] == L'"') {
                clean[cl - 1] = 0;
                memmove(clean, clean + 1, cl * sizeof(wchar_t));
            }
            basename_w(clean, value_name, 512);
        }
        bool common = wstr_icontains(cmd, L"ProgramData") || wstr_icontains(reg_path, L"ProgramData");
        if (!common && value_name[0]) {
            wchar_t pd[1024];
            pd[0] = 0;
            DWORD pdn = GetEnvironmentVariableW(L"ProgramData", pd, 1024);
            if (pdn > 0 && pdn < 1024) {
                wchar_t common_file[TM_PATH_CAP];
                swprintf(common_file, TM_PATH_CAP,
                         L"%ls\\Microsoft\\Windows\\Start Menu\\Programs\\Startup\\%ls",
                         pd, value_name);
                common_file[TM_PATH_CAP - 1] = 0;
                if (file_exists_w(common_file)) common = true;
            }
        }
        if (common) root = HKEY_LOCAL_MACHINE;
    } else {
        bool hkcu = false;
        bool wow64 = false;
        const wchar_t *run_cu = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
        const wchar_t *run_lm = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
        const wchar_t *run32_lm = L"Software\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Run";
        if (wstr_icontains(reg_path, L"HKCU") || wstr_icontains(reg_path, L"HKEY_CURRENT_USER")) {
            hkcu = true;
        } else if (wstr_icontains(reg_path, L"HKLM") || wstr_icontains(reg_path, L"HKEY_LOCAL_MACHINE")) {
            hkcu = false;
            if (wstr_icontains(reg_path, L"WOW6432Node")) wow64 = true;
        } else if (wstr_icontains(reg_path, L"WOW6432Node")) {
            hkcu = false;
            wow64 = true;
        } else if (reg_name[0] && reg_value_exists(HKEY_CURRENT_USER, run_cu, reg_name)) {
            hkcu = true;
        } else if (reg_name[0] && reg_value_exists(HKEY_LOCAL_MACHINE, run_lm, reg_name)) {
            hkcu = false;
            wow64 = false;
        } else if (reg_name[0] && reg_value_exists(HKEY_LOCAL_MACHINE, run32_lm, reg_name)) {
            hkcu = false;
            wow64 = true;
        } else {
            hkcu = true;
        }
        root = hkcu ? HKEY_CURRENT_USER : HKEY_LOCAL_MACHINE;
        approved = wow64
            ? L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run32"
            : L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run";
        if (reg_name[0]) wcopy_n(value_name, 512, reg_name);
    }
    if (!approved || !value_name[0]) return 0;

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
    if (rc != ERROR_SUCCESS) return 0;
    rc = RegSetValueExW(key, value_name, 0, REG_BINARY, data, (DWORD)sizeof(data));
    RegCloseKey(key);
    if (rc != ERROR_SUCCESS) return 0;
    tm_sys_refresh_startup_and_services();
    return 1;
}

static int64_t startup_open_location(uint32_t orig_idx) {
    bool enabled = true;
    uint32_t source = 0;
    wchar_t reg_name[512];
    wchar_t reg_path[1024];
    wchar_t cmd[2048];
    reg_name[0] = reg_path[0] = cmd[0] = 0;
    if (!tm_sys_get_startup_entry(orig_idx, &enabled, &source, reg_name, 512,
                                  reg_path, 1024, cmd, 2048)) {
        return 0;
    }
    reg_name[511] = reg_path[1023] = cmd[2047] = 0;

    wchar_t cmd_clean[TM_PATH_CAP];
    wcopy_n(cmd_clean, TM_PATH_CAP, cmd);
    trim_ws_w(cmd_clean);
    size_t ccl = wcslen(cmd_clean);
    if (ccl > 0 && cmd_clean[0] == L'"') {
        if (cmd_clean[ccl - 1] == L'"') cmd_clean[ccl - 1] = 0;
        memmove(cmd_clean, cmd_clean + 1, ccl * sizeof(wchar_t));
    }

    wchar_t path[TM_PATH_CAP];
    path[0] = 0;
    if (source == 1) {
        if (reg_path[0] && file_exists_w(reg_path)) {
            wcopy_n(path, TM_PATH_CAP, reg_path);
        } else if (reg_path[0] && reg_name[0]) {
            size_t rl = wcslen(reg_path);
            if (rl > 0 && (reg_path[rl - 1] == L'\\' || reg_path[rl - 1] == L'/')) {
                swprintf(path, TM_PATH_CAP, L"%ls%ls", reg_path, reg_name);
            } else {
                swprintf(path, TM_PATH_CAP, L"%ls\\%ls", reg_path, reg_name);
            }
            path[TM_PATH_CAP - 1] = 0;
        }
        if ((!path[0] || !file_exists_w(path)) && file_exists_w(cmd_clean)) {
            wcopy_n(path, TM_PATH_CAP, cmd_clean);
        }
    }
    if (!path[0] && file_exists_w(cmd_clean)) wcopy_n(path, TM_PATH_CAP, cmd_clean);
    if (!path[0]) {
        wchar_t exe[1024];
        exe[0] = 0;
        extract_exe_path_w(cmd_clean, exe, 1024);
        if (exe[0]) wcopy_n(path, TM_PATH_CAP, exe);
    }
    if (!path[0]) return 0;

    wchar_t params[TM_PATH_CAP + 64];
    if (file_exists_w(path)) {
        swprintf(params, TM_PATH_CAP + 64, L"/select,\"%ls\"", path);
        params[TM_PATH_CAP + 63] = 0;
    } else {
        wchar_t parent[TM_PATH_CAP];
        wcopy_n(parent, TM_PATH_CAP, path);
        wchar_t *slash = wcsrchr(parent, L'\\');
        if (!slash) slash = wcsrchr(parent, L'/');
        if (!slash) return 0;
        *slash = 0;
        if (GetFileAttributesW(parent) == INVALID_FILE_ATTRIBUTES) return 0;
        wcopy_n(params, TM_PATH_CAP + 64, parent);
    }
    HINSTANCE r = ShellExecuteW(NULL, L"open", L"explorer.exe", params, NULL, SW_SHOWNORMAL);
    return ((INT_PTR)r > 32) ? 1 : 0;
}

// ---------------------------------------------------------------------------
// Clipboard: copy performance summary
// ---------------------------------------------------------------------------
static int64_t copy_perf_summary(uint32_t sub) {
    const size_t cap = 16384;
    char *buf = (char *)calloc(cap, 1);
    if (!buf) return 0;
    tm_sys_get_perf_summary(sub, buf, cap);
    buf[cap - 1] = 0;
    size_t len = strlen(buf);

    size_t wcap = len + 2;
    wchar_t *w = (wchar_t *)calloc(wcap, sizeof(wchar_t));
    if (!w) { free(buf); return 0; }
    size_t wl = tm_utf8_to_wstr(buf, len, w, wcap);
    free(buf);

    HWND owner = tm_win_hwnd();
    BOOL opened = FALSE;
    for (int i = 0; i < 10; ++i) {
        if (OpenClipboard(owner)) { opened = TRUE; break; }
        Sleep(10);
    }
    if (!opened) { free(w); return 0; }

    int64_t result = 0;
    if (EmptyClipboard()) {
        SIZE_T bytes = (wl + 1) * sizeof(wchar_t);
        HGLOBAL h = GlobalAlloc(GMEM_MOVEABLE, bytes);
        if (h) {
            void *dst = GlobalLock(h);
            if (dst) {
                memcpy(dst, w, bytes);
                GlobalUnlock(h);
                if (SetClipboardData(CF_UNICODETEXT, h)) {
                    result = 1;
                    h = NULL; // clipboard now owns the memory
                }
            }
            if (h) GlobalFree(h);
        }
    }
    CloseClipboard();
    free(w);
    return result;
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
        case TM_ACT_TOGGLE_EFF_GRP:
        case TM_ACT_END_GROUP:
            return forward_sys_action(act, a, b, text, len);

        case TM_ACT_END_TASK: {
            int64_t ok = terminate_pid((uint32_t)a) ? 1 : 0;
            tm_sys_force_refresh();
            return ok;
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
        case TM_ACT_SVC_RESTART: {
            char name_u8[512];
            copy_text_utf8(text, len, name_u8, sizeof(name_u8));
            trim_utf8(name_u8);
            if (!name_u8[0]) return 0;
            wchar_t name_w[512];
            tm_utf8_to_wstr(name_u8, strlen(name_u8), name_w, 512);
            int op = (act == TM_ACT_SVC_START) ? 0 : (act == TM_ACT_SVC_STOP ? 1 : 2);
            return service_action(name_w, op);
        }
        case TM_ACT_OPEN_SERVICES_MSC: {
            HINSTANCE r = ShellExecuteW(NULL, L"open", L"services.msc", NULL, NULL, SW_SHOWNORMAL);
            return ((INT_PTR)r > 32) ? 1 : 0;
        }
        case TM_ACT_OPEN_RESMON: {
            HINSTANCE r = ShellExecuteW(NULL, L"open", L"resmon.exe", NULL, NULL, SW_SHOWNORMAL);
            return ((INT_PTR)r > 32) ? 1 : 0;
        }

        case TM_ACT_STARTUP_TOGGLE:
            return startup_toggle((uint32_t)a);
        case TM_ACT_STARTUP_OPEN_LOC:
            return startup_open_location((uint32_t)a);

        case TM_ACT_USER_DISCONNECT: {
            BOOL ok = WTSDisconnectSession(WTS_CURRENT_SERVER_HANDLE, (DWORD)a, FALSE);
            return ok ? 1 : 0;
        }
        case TM_ACT_USER_LOGOFF: {
            BOOL ok = WTSLogoffSession(WTS_CURRENT_SERVER_HANDLE, (DWORD)a, FALSE);
            return ok ? 1 : 0;
        }
        case TM_ACT_COPY_PERF:
            return copy_perf_summary((uint32_t)a);
        case TM_ACT_SWITCH_TO:
            return switch_to_pid((uint32_t)a);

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
