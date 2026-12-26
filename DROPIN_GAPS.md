# Windows Task Manager parity audit (historical)

> This audit describes the Blood 0.0.12 build on 2026-12-20. Its line numbers, status labels and machine-specific commands are historical. Use the [current build and verification steps](README.md#build-on-windows) instead.

The Blood 0.0.23 port uses pinned snapshots, samples GPU engine counters on demand, and supports expanded groups up to the process limit. It also handles empty search results and keyboard paging. The remaining findings below have not all been retested.

---

## 0. Fuzz harness status — `tests/c_fuzz.c`

**What it does:** standalone multi-threaded hostile C23 harness (links `tm_sys.c`, `tm_meta.c`,
`tm_actions.c`, `tm_win.c` with two pkg/ui stubs, zero GUI windows, `host=0`,
`TASKMGR_ALLOW_MULTI=1`, `TASKMGR_KEEP_CONSOLE=1`). 4 worker roles: deep row/string validator,
concurrent option/search/action mutator, hostile OOB/buffer/float/icon prober, mixed table/perf validator.
Deterministic seed `0xC0FFEE123456789`, `-iters N` (total, default 20000), `-seconds S`, `-threads N`, `-seed N`.

**Build (VS Build Tools + bundled LLVM clang-cl 19, C23):**

```bat
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
set PATH=C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Tools\Llvm\bin;%PATH%
clang-cl /nologo --target=x86_64-pc-windows-msvc /clang:-std=c23 /O2 /W3 tests\c_fuzz.c ^
  apps\taskmgr\c\tm_sys.c apps\taskmgr\c\tm_meta.c apps\taskmgr\c\tm_actions.c apps\taskmgr\c\tm_win.c ^
  /Fe:tests\c_fuzz.exe advapi32.lib user32.lib gdi32.lib shell32.lib shlwapi.lib ole32.lib oleaut32.lib ^
  comctl32.lib comdlg32.lib dwmapi.lib wtsapi32.lib version.lib pdh.lib powrprof.lib dxgi.lib ws2_32.lib ^
  iphlpapi.lib wlanapi.lib ntdll.lib
```

**Current result:**

| Command | Result |
|---|---|
| `c_fuzz.exe -iters 2000 -threads 1` | **PASS** (503,538 checks, clean shutdown) |
| `c_fuzz.exe -iters 20000` (4 threads) | **FAIL** in <1 s (exit 1) — P0-1 race below |
| `c_fuzz.exe -seconds 5` on a tree with only the in-place rebuild calls in `tm_sys.c` removed (temp copy) | **PASS**: 20000 iters / 3.5M checks / 1.8 s; 5 s run = 3.58M iters / 152M checks; shutdown 3–13 ms |

Sample failures on the unmodified tree (all torn-read symptoms of P0-1):
`FAIL [tid=0 iter=10]: TM_S_PROC_ROW(a=175,b=5) metric string is empty for kind=1 row`,
`FAIL [tid=0 iter=70]: invariant: TM_I_PROC_ROW(a=101,b=4) kind=1 icon_slot=0 not in 1..199`.

Invariants enforced: row kind 0..2; section-header rows (`kind=0`) have `icon_slot=0`, data rows
`kind=1/2` have `icon_slot in 1..199`; heats b=8..12 in 0..4; `proc_row_count >= 0`; strict RFC-3629 UTF-8
+ no embedded NUL on every `tm_get_str` (full 4096-byte buffer and small/odd caps incl. 0/1/3/5/7); guard
bytes on every buffer; finite floats on every `tm_get_f64`/`tm_get_f32s`; `TM_H_MEM_COMP` 4 fractions in
[0,1] summed to [0.95,1.05]; CPU cell zero must be `"0%"` (never `"0.0%"`/`"-0.0%"`); Status cell only
`""`, `"Suspended"`, `"Efficiency mode"`, `"Not responding"` (never `"Running"`); clean `tm_shutdown()`
with a 20 s deadlock watchdog.

---

## P0 — Correctness / crash / data race

### P0-1. Torn reads: `rebuild_view` mutates the published UI snapshot in place while getters read lock-free
- **Where:** `c/tm_sys.c:2366` (`tm_set_opt_sys`), `:2393` (`tm_set_str`), `:2407` (`act_toggle_proc_grp`),
  `:2427` (`act_expand_all`), `:2438` (`act_toggle_user`) call `rebuild_view(g_ui_ptr_snapshot, &g_opt)`
  on the **live** published snapshot. `tm_get_i64_sys` (`:1422`), `tm_get_f64`, `tm_get_str`,
  `tm_get_f32s` read that snapshot with no lock (and `tm_snap_begin` `:2310` pins a raw `__declspec(thread)`
  `tls_snap` `:631` that becomes `g_back` and is rewritten by the sampler after the next swap).
- **Why it breaks:** `rebuild_proc_view` does `s->proc_row_count = 0` then `&s->proc_rows[s->proc_row_count++]`
  followed by `memset`/field writes. A concurrent reader sees a count/row pair mid-write (kind=1 with
  icon_slot 0, or b=3..6 empty, or counts temporarily 0), so processes vanish/flicker or show garbage during
  sort/search/expand/toggle while another thread (sampler or a second ABI caller) reads.
- **Evidence:** `tests/c_fuzz.c` fails on every 4-thread seed in 10–2000 iterations; single-thread passes;
  patching only those 5 rebuild calls to run off the published snapshot makes 20,000 iters + 5 s stress pass.
- **Fix direction:** make published snapshots immutable. Either (a) getters take `AcquireSRWLockShared(&g_lock)`
  per call and load `g_ui_ptr` inside the lock (drop `tls_snap` pinning from `cur_snap`), while setters rebuild
  into a third scratch `TmSnap` (copy published → scratch, `rebuild_view`, swap) under `g_lock` exclusive;
  or (b) setters only update `g_opt` + set a rebuild-dirty flag that the sampler owner drains before the next
  swap (reduces search keystroke latency to one tick — not acceptable unless the sampler is woken synchronously).
  Keep `sample_tick` writing only `g_back` and publishing under `g_lock`.

---

## P1 — Drop-in parity gaps

### P1-1. No settings persistence at all (every restart resets to factory defaults)
- **Current state:** `model.blood:325+` `App` defaults are recreated per launch; `run()` (`main.blood:1454+`)
  never loads a file; `settings.blood` only mutates in-memory fields. C side: `opt_defaults()`
  (`tm_sys.c`, ~`:650`) resets every option in `tm_sys_start`; `tm_win.c` reads `TASKMGR_POS/SIZE` env only
  (`parse_launch_cfg` `:894`) and never saves window rect/maximized state.
- **Not persisted:** `default_tab`, `update_speed_ms`, `always_on_top`, `group_by_type`, `show_values`,
  `show_full_user`, `show_logical_cpu`, `show_kernel_times`, `show_all_hist`, `min_on_use`, `hide_min`,
  `detail_col_mask` (`model.blood:350`, never crosses ABI), `nav_open`, window pos/size/maximized,
  last tab / `perf_sub`, sort columns.
- **Dead setting #1 — Default start page:** `Msg.SetDefaultTab` (`main.blood:421`) only sets `s.default_tab`;
  `run()` sets `app.tab` from `TM_INIT_TAB` flags (`main.blood:1475`), and `sync_opts` never sends
  `default_tab` (no ABI key). So choosing a start page has **zero effect**, even in-session and after restart.
- **Dead setting #2 — Minimize on use:** `min_on_use` is only toggled (`main.blood:440`), sent as opt 24
  (`main.blood:1423`), stored in `g_opt.minimize_on_use` (`tm_sys.c:2357`) and **never read anywhere**.
- **Target:** `%LOCALAPPDATA%\BloodTaskMgr\settings.json` (atomic write: tmp + `MoveFileExW(MOVEFILE_REPLACE_EXISTING)`).
  Load in `tm_init` before `parse_launch_cfg` applies window rect (respect explicit `TASKMGR_POS/SIZE`/`--tab`),
  save on every setting change (debounced) and in `tm_shutdown` / `WM_CLOSE`. Expose `default_tab`,
  `detail_col_mask`, `nav_open` via new `tm_set_opt` keys (e.g. 29/30/31) + getters, or return them in
  `TM_I_*` / a JSON string; apply `default_tab` in `run()` when `TM_INIT_TAB` was not explicitly set.
  Implement `min_on_use`: minimize the main window when launching a task / opening Properties/location.

### P1-2. Keyboard shortcuts are completely missing
- **Current state:** `Msg` (`model.blood`) has no key messages; `fn on()` (`main.blood:16`) has no key arms;
  `poll_inputs` is only used for pointer/text; `tm_subclass_proc` (`tm_win.c:583`, switch `:603`) handles only
  mouse/NCCALCSIZE/TM_WM_EXT_TAB/TM_WM_TRAY — no `WM_KEYDOWN`/`WM_SYSKEYDOWN`/`WM_KEYUP`. `ui.Effect.Focus`
  is never used, so nothing can focus the search box. Menus advertise `"Del"` and `"F5"`
  (`overlays.blood:249`, `:271`, `:284`) but no code dispatches them.
- **Missing (all of them):** `Ctrl+F` focus search; `F5` force refresh; `Delete` end task (selected row);
  `Escape` close menu → close modal → clear search; `Ctrl+Tab` / `Ctrl+Shift+Tab` next/prev tab;
  `Alt+N` Run new task; `Alt+F` search focus / File; `Ctrl` held to pause/freeze live updates and refresh on
  release (classic Task Manager muscle memory — currently only persistent Settings → Real-time update speed →
  Paused via opt 4 = 0); `Up`/`Down`/`PageUp`/`PageDown`/`Home`/`End` row selection + scrolling (selection is
  currently mouse-only pid fields in `model.blood:343+`; no focused-row index).
- **Fix direction:** hook `WM_KEYDOWN`/`WM_KEYUP` in `tm_subclass_proc` (set an atomic "freeze" flag consumed
  by the sampler; post `TM_WM_EXT_*`/`WM_APP` for UI intents like Ctrl+F/F5/Delete/Escape/Ctrl+Tab/Alt+N, or
  expose them through `TM_I_*` sequence counters mirroring RCLICK/DBLCLICK), and add key messages + focused-row
  state in `App`. If pkg/ui exposes keyboard events later, move handling into Blood.

### P1-3. "End task" / "Efficiency mode" semantics are inconsistent and only touch the group's primary PID
- **Inconsistency:** command bar `End task` (`processes.blood:104` → `Msg.EndTask`, `main.blood:230`) kills any
  `pid > 4` immediately (no confirmation); context-menu `End task` (`overlays.blood:249` ProcRow, `:323`
  DetailRow) **always** opens `EndTaskConfirm` then sends the same `TM_ACT_END_TASK`; Details command bar
  `End task` (`tables.blood:509`) goes through `Msg.EndTask` (immediate). Same modal title/button text
  differs from Win11 ("End task" vs "End process").
- **Grouped apps:** on a group row, `s.proc_sel_pid`/`s.menu_pid` is the primary PID only, so both command
  bar and menu end just one process; child/helper processes keep running (Win11 ends the app group/tree).
- **Group efficiency mode:** `TM_ACT_TOGGLE_EFF_GRP` (action 71, `tm_sys.c:2603`, `tm_actions.c:1224`) exists
  in the ABI and C but is **never sent from Blood** (no `71u32` in `.blood`); `Msg.ToggleEfficiency` sends act
  23 for the primary PID only. `sel_eff` also reflects only the primary row.
- **Fix:** unify on one confirm policy (Win11: confirm for system/protected processes, immediate for user
  apps; or confirm all via one message); on group rows send `TM_ACT_TOGGLE_EFF_GRP { group_id }` and end the
  group (either expose group member PIDs in the ABI or end-tree the group primary + known members).

### P1-4. Tray icon has no right-click context menu
- **Where:** `tm_win.c:784-795` (`TM_WM_TRAY`) handles only `WM_LBUTTONUP`/`WM_LBUTTONDBLCLK` (Show/Restore).
  `WM_RBUTTONUP`/`WM_CONTEXTMENU` falls through and is ignored. `tm_win_update_tray` uses legacy v0
  `NOTIFYICONDATAW` (no `NIM_SETVERSION`).
- **Missing:** right-click menu with **Restore**, **Always on top** (check state synced with `g_always_on_top`
  and Blood's `s.always_on_top`), **Hide when minimized** toggle, **Close**. Also left double-click restores but
  `WM_LBUTTONDOWN` doesn't; add `NIM_SETVERSION` (NOTIFYICON_VERSION_4) and `WM_CONTEXTMENU` handling, or route
  tray right-clicks into a Blood menu via a new `TM_I_TRAY_SEQ`/`TRAY_X/Y` pair so it matches app styling.

### P1-5. Restart process: ignores kill failure, duplicates processes, explorer.exe double-launch risk
- **Where:** `tm_actions.c:207-250` (`restart_process`): `terminate_pid(pid); Sleep(150);` return value is
  discarded — if termination fails (elevated/protected/access denied), it still launches a second copy
  (returns success if launch works). For `explorer.exe` (`:225`) it calls `ShellExecuteW(..., L"explorer.exe")`
  without checking the kill result; with `AutoRestartShell=1` Windows may already have respawned explorer, so
  this can spawn two shells/windows. `Msg.RestartProc` (`main.blood:259`, `overlays.blood:251`) has no
  confirmation and no failure surface; Restart is absent from the Details context menu (`overlays.blood:317+`).
- **Fix:** if `!terminate_pid(pid)` return 0 immediately (do not launch); for explorer wait for process exit
  (poll `WaitForSingleObject`/`OpenProcess` up to ~2 s) and only `ShellExecuteW` if no new explorer PID with
  the same image appeared (or simply rely on the shell auto-restart); show a failure toast/banner using
  `TM_S_LAST_MSG`/`Template`.

### P1-6. Empty search result state is a blank list (no "No matching processes")
- **Where:** `tm_sys.c:1044` `bool show = (n > 0) || (qs[0] == 0)` hides every section header when a query
  matches nothing, so `TM_I_PROC_ROW_COUNT == 0`. `processes.blood:76+` only renders the row loop + scrollbar;
  no zero-row message. Same blank state on Details/Services/Startup/Users/App history (`tables.blood:224, 302,
  399, 524, 623`).
- **Fix:** render a centered muted empty-state text inside the body when `total_rows == 0 && search has text`
  (e.g. "No matching processes", "No matching services", "No matching details", etc.), keeping headers visible.

### P1-7. IFEO / CLI drop-in handoff and switches
- **IFEO original path:** IFEO starts `<ours> "C:\Windows\System32\taskmgr.exe"`; `parse_launch_cfg`
  (`tm_win.c:894-958`) iterates all args after argv[0] and silently ignores unknown ones, so the original
  taskmgr path is harmless today — add an explicit test/comment (and reject/handle `/7`, `/d`, `/n`).
- **Missing switches:** no handling for classic Task Manager switches `/7` (Processes), `/d` (Details/disk?),
  `/n` — and no `Ctrl+Shift+Esc` shortcut registration (`RegisterHotKey`/`WM_HOTKEY` absent from `tm_win.c`).
- **Single-instance forwarding bug:** `tm_win.c:1076-1078` forwards `PostMessageW(existing, TM_WM_EXT_TAB,
  cfg.tab, cfg.sub)` whenever `tab_set || sub_set`; launching a second instance with only `--sub 18`
  (or only `TASKMGR_SUB`) sends `tab=0` because `cfg.tab` defaults to 0, forcibly switching the existing window
  to Processes. Pack a "tab valid" bit or preserve the existing tab when `!tab_set`.
- **Also:** `cfg.sub` accepts 0..65535 but `run()` unpacks only 8 bits (`(flags >> 16) & 0xFF`, `main.blood:1476`).

### P1-8. Details ↔ Services cross-navigation missing
- **Missing:** Details context menu has no **Go to service(s)** (`overlays.blood:317-348`; `tables.blood:506`
  Details cmd bar also lacks it). Services context menu has no **Go to details** (`overlays.blood:353-376`);
  `Msg.GoToDetails { pid }` exists (`model.blood:120`, `main.blood:313`) and works from Processes.
- **Fix:** Services → Details is cheap: the service row already has `pid` (`TM_I_SERVICE_ROW b=0`,
  `TM_S_SERVICE_ROW b=1`); add "Go to details" enabled when `pid != 0`, reuse `Msg.GoToDetails { pid }` and
  clear/seed search so the row is visible. Details → Services needs an ABI helper (new `TM_I_PID_SERVICES`
  bitmask/count or `TM_S_PID_SERVICE` list) mapping PID → hosted service names, then switch to Services with a
  filter; `tm_sys.c` already has the SCM enumeration state to build this. Also make `Msg.GoToDetails` clear an
  active search filter (or scroll to + select the PID) so the target row isn't hidden.

### P1-9. UTF-8 truncation bugs in the C string helpers
- `out_copy` (`tm_sys.c:67-73`) and `tm_copy_str` (`tm_win.c:127-132`) copy `min(strlen, cap)` raw bytes with
  no NUL and **no UTF-8 code-point boundary check** — a small/odd `cap` splits a multi-byte character (e.g.
  `"42 °C"` at cap 5, or WAIT_CHAIN lines with `—` U+2014), producing invalid UTF-8 in the returned byte range.
- `tm_wstr_to_utf8` (`tm_win.c:100-111`) and `utf16_to_utf8` (`tm_sys.c:127-135`) pass `cap-1` to
  `WideCharToMultiByte` and treat failure as 0: when the UTF-8 output doesn't fit, Windows returns 0
  (ERROR_INSUFFICIENT_BUFFER) and the function yields an **empty string** instead of a truncated prefix.
  `utf16_to_utf8` is used for service names/descriptions (96/160-byte buffers) and process image names
  (47 UTF-16 chars can need up to 141 UTF-8 bytes in a 96-byte buffer → empty name/desc for CJK exe names).
- **Fix:** truncate at the last complete UTF-8 sequence (`cap`, walk back over `0x80..0xBF`), or retry
  `WideCharToMultiByte` with decrementing source length (as `tm_meta.c`'s `w2u` already does), ensuring
  output is always valid UTF-8; keep no-NUL-terminator contract of `tm_get_str` but never split a sequence.
  Harness `tests/c_fuzz.c` enforces this on every call at full and small caps.

### P1-10. Run new task modal: no Enter-to-submit, stale Browse path, admin flag leaks
- **Enter:** `ov_modal_run` (`overlays.blood:553-615`) uses `v.field_in("run_in", ...)` (`:601`) but there is no
  Enter/submit event; only clicking OK sends `Msg.RunTaskSubmit`. Escape doesn't close modals either.
- **Stale Browse result:** `browse_file_dialog` (`tm_actions.c:839-862`) only calls `tm_win_set_browse_result`
  on success; cancel leaves the previous path in `g_browse_result`. `drain_pending` (`main.blood:~1432`)
  unconditionally reads `TM_S_BROWSE_RESULT` after act 41 and overwrites `run_field` if non-empty → cancelling
  Browse after one earlier browse replaces the user's typed command with the old path. Clear the browse result
  at the start of the dialog (or return "cancelled" via the action result) and only set `run_field` when
  the action returned 1.
- **Admin leak:** `Msg.OpenModal RunNewTask` (`main.blood:~482`) resets `run_field` but not `run_admin`;
  reopen after an elevated task leaves the checkbox checked. Reset `run_admin = false`.

### P1-11. Search box + caption hit-test geometry diverges from drawing
- `tm_win.c:603-645` (`WM_NCHITTEST`) marks `[g_search_x, g_search_x+g_search_w)` as `HTCLIENT` for the titlebar
  drag region. Those values come from `sync_opts` using `search_box_w = clamp(win_w*0.337, 240, 405)`,
  `search_box_x = clamp((win_w-w)*0.482, 140, 600)` (`main.blood:1261-1267, 1419-1420`).
  `shell.blood:78-82` draws the real box with `search_w = clamp(ww*0.33667, 230, 440)` at
  `sx_left = clamp((ww-search_w)*0.5 - 18, 40, 620)`. At 1920pt the drawn box is 440pt but only 405pt is
  `HTCLIENT` → the right 35pt of the search box drags the window instead of focusing the field; at 700pt the
  x offset is off by ~7.5pt. Clear-button hover uses `sx_left` in `shell.blood:82` but `hover_key`
  (`main.blood:~1285`) and the drawn glyph are based on different geometry.
- Caption buttons: `shell.blood:19,83-85,130` inset by `SH_CAP_RPAD = 2.5pt`; `tm_win.c` `hover_button` and
  `WM_NCHITTEST` assume a flush 138pt strip `lx >= ww-138` → rightmost 2.5pt of the close button drags the
  window, and `TM_I_HOVER_MIN/MAX/CLOSE` highlights are 2.5pt off. `main.blood` `hover_key` (:1279-1281) also
  ignores `SH_CAP_RPAD`.
- **Fix:** define shared constants (single source in `theme.blood`/C) and compute `search_box_x/w` from the
  same formula as `shell.blood`, including `SH_CAP_RPAD` in `hover_button`/NCHITTEST.

---

## P2 — Polish / edge cases

- **P2-1. ⋯ menu reused across tabs:** App history (`tables.blood:203`), Startup apps (`:285`), Users
  (`:386`) and Services (`:611`) open `MenuKind.ProcMore` — a Processes menu containing "Group by type",
  "Collapse/Expand all groups", "Show values" that do nothing/are wrong there. Give each tab its own menu
  (e.g. Services: Go to details / Open Services; Startup: Open location; History: Delete usage history).
- **P2-2. Details CPU clamped to 99:** `tm_sys.c:1822` `if (v > 99.0) v = 99.0; snprintf("%02u", ...)` —
  a 100% process renders as `99` in Details. Use `(unsigned)llround` clamped to 100 and format 1–3 digits.
- **P2-3. Groups > 32 members truncated:** `tm_sys.c:1008` caps `members[]` at `TM_MAX_GROUP_MEMBERS` (32)
  while `g->count` keeps growing and is reported as `child_count` → header shows "(N)" but expanding reveals
  only 32 children. Either clamp reported count or raise the member cap (uint16_t proc indices already).
- **P2-4. Memory tooltip not shown:** ABI has `TM_S_PERF_MEM a=10` ("Compressed memory is the amount of
  physical memory used by the memory compression store.") and `tm_sys.c` returns it, but `draw_perf_mem`
  (`performance.blood:334-380`) reads only `pv(s, 0..9)`; no hover/tooltip infrastructure exists. Win11 shows
  hover labels/tooltips on the Memory composition bar segments and "In use (Compressed)" KPI.
- **P2-5. Perf right-click menu is CPU-only on every sub-view:** `Msg.OpenMenu PerfGraph` / `ov_menu_perf`
  (`overlays.blood:275-287`) always shows Overall utilization / Logical processors / Show kernel times even on
  Memory/Disk/Net/GPU. **Copy is correctly wired** for all sub-views: `handle_rclick` (`main.blood:627-652`)
  sets `perf_sub` → `Msg.CopyPerf` queues act 70 with `s.perf_sub` → `copy_perf_summary` (`tm_actions.c:1159`)
  → `tm_sys_get_perf_summary` handles 0,1,2..17,18..33,34..41 and sets CF_UNICODETEXT. Only the menu content
  needs to become sub-view sensitive (e.g. Memory: Copy; GPU: Copy / engine graph).
- **P2-6. Services Start/Stop/Restart enablement differs between command bar and context menu:** command bar
  (`tables.blood:600-609`) enables Stop/Restart only for `running == 1` (Running); context menu
  (`overlays.blood:365-371`) enables Stop/Restart for `running == 1 || running == 2` (Paused); Pending (3)
  disables both. Align the rules.
- **P2-7. `tm_meta_stop` / `tm_sys_stop` can leave threads running on timeout:** `tm_meta.c:1854-1873` only
  closes handles and clears `g_started` if the worker exits within 1000 ms; otherwise `g_started` stays 1 and
  a later `tm_init`/restart in-process reuses dead handles. `tm_sys.c:6120-6152` ignores
  `WaitForSingleObject(g_thread_handle, 5000)` result and frees `g_snap_a/b` anyway (use-after-free if the
  sampler is stuck in a long tick, e.g. hung PDH/WMI). Log/report timeout, and don't free while the thread is
  alive.
- **P2-8. `end_process_tree` returns success unconditionally:** `tm_actions.c:175-204` sets `result = 1` as
  soon as the Toolhelp snapshot + array alloc succeed; `terminate_descendants` (`:164-173`) ignores
  `TerminateProcess` failures, so "End process tree" reports 1 even when every kill was denied.
- **P2-9. Search field ergonomics:** placeholder text is good (`shell.blood:116`), clear button appears when
  text exists, `Msg.ClearSearch` resets all scrolls; but there is no Escape-to-clear, no Ctrl+F focus, no
  Ctrl+A/C/V verification (depends on `ui.field_in`), and the single `s.search` text is shared across all tabs
  (switching tabs keeps filtering the new tab with the old query). Decide per-tab vs cleared-on-tab-switch and
  clear scroll for Users/History too (already done in ClearSearch, but not on `SelectTab`).
- **P2-10. Process context menu misses "Switch to"** for windowed apps (Win11 shows it for App type rows), and
  `Create memory dump` runs synchronously on the UI thread via `drain_pending` → `tm_action` →
  `MiniDumpWriteDump` (`tm_actions.c:422-520`); a full-memory dump of a large process can freeze the UI for
  seconds. Move dumps to a worker thread and report via `TM_S_LAST_MSG`.
- **P2-11. "Paused" update speed still leaves some UI live:** opt 4 = 0 pauses the sampler, but mouse hover,
  menus, sorting, and tab switches still force `g_force_flag` ticks (e.g. `tm_set_opt_sys` sets
  `g_force_flag` on tab change), so "Paused" is not a true freeze. For Ctrl-hold freeze (P1-2) add a distinct
  freeze gate that suppresses all sampling and forced ticks until released, then samples once.

---

## Suggested 4-agent fix wave

1. **Agent A — C concurrency + ABI hardening:** fix P0-1 (immutable published snapshot / shared-lock getters,
   drop raw `tls_snap` hazard); UTF-8 boundary truncation in `out_copy`/`tm_copy_str`/`tm_wstr_to_utf8`/
   `utf16_to_utf8` (P1-9); Details CPU 100 (P2-2); group member cap (P2-3); end-tree return (P2-8);
   restart terminate check (P1-5, C side); stop timeouts (P2-7). Gate: `tests/c_fuzz.c -iters 20000` and
   `-seconds 5` must PASS (they fail today only because of P0-1).
2. **Agent B — Keyboard & modal input:** implement P1-2 shortcuts (C subclass key hook + Blood state/messages),
   P1-10 Enter/Escape + browse-cancel/admin-reset, P2-9 search focus/clear ergonomics.
3. **Agent C — Persistence, tray, launch/IFEO, geometry:** P1-1 settings.json (all keys + window rect/maximized
   + dead default_tab + min_on_use), P1-4 tray right-click menu, P1-7 IFEO/switch/sub-forwarding, P1-11 shared
   geometry constants for search box + caption RPAD.
4. **Agent D — UI parity pass:** P1-3 End task/Efficiency consistency + group handling (uses ABI 71 + group
   end), P1-6 empty search states, P1-8 Details↔Services navigation, P2-1 per-tab ⋯ menus, P2-4 memory
   tooltip, P2-5 per-sub perf menu, P2-6 Services enablement, P2-10 Switch to / async dump.

**Verify:** rebuild on the blade build host (`sync_and_build.ps1`), run `tests/c_fuzz.exe -iters 20000` and
`tests/c_fuzz.exe -seconds 5` from the repo root (must print PASS, exit 0), then re-check the listed keys and
shortcuts in the real app.
