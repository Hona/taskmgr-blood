# taskmgr-blood

A native Windows 11 Task Manager replica built in [Blood](https://github.com/anomalyco/blood) (`pkg/ui`) with a zero-GPU-DLL software CPU renderer (`pkg_ui_sw`).

> **Build:** Blood `v0.0.23` on Windows, with `git` on the path: `./build.ps1` writes `taskmgr-blood.exe`. `pkg/` is not vendored here: `fetch-pkg.ps1` takes `abi` and `ui` from Blood `v0.0.19` and lays `pkg_ui_sw/` over them.

![Processes tab](docs/processes.png)

![Performance: CPU](docs/performance-cpu.png)

## Install

Download `taskmgr-blood-windows-x64.exe` from Releases and run it. It is a single file for 64-bit Windows 11; there is nothing to install. To build it yourself, `./build.ps1`.

## Use it instead of Windows Task Manager

Open **Settings** in the app and tick **Open instead of Windows Task Manager**, then allow the administrator prompt. Ctrl+Shift+Esc, Ctrl+Alt+Del and the taskbar menu then open this app. Untick it to go back.

The app is copied to `C:\Program Files\taskmgr-blood` and Windows is pointed at that copy, so only an administrator can change what runs. Tick the box again after downloading a newer version. If it ever fails to open, this puts Windows' own back (in an administrator terminal):

```powershell
reg delete "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\taskmgr.exe" /v Debugger /f
```

## Release

Set `TM_VERSION` in `apps/taskmgr/c/tm_win.c`, add `docs/releases/v<version>.md`, merge, then push the tag `v<version>`. `release.yml` builds, checks and publishes; on a pull request it builds and checks only.

## Command line

| Option | Effect |
|---|---|
| `--tab <name>` | Open on `processes`, `performance`, `app-history`, `startup`, `users`, `details`, `services` or `settings` |
| `--sub <n>` | Performance page: `0` CPU, `1` Memory, `2`+ disks, `18`+ networks, `34`+ GPUs |
| `--screenshot <file>` | Save a PNG of the chosen view without showing a window, then exit |
| `--delay <samples>` | One-second readings to collect before `--screenshot` (default 4) |
| `--admin` | Restart as administrator |
| `--replace-task-manager` | Open this instead of Windows Task Manager |
| `--restore-task-manager` | Go back to Windows Task Manager |
| `--version` | Print the version |
| `--help` | Print the options |

```powershell
.\taskmgr-blood.exe --tab performance --sub 34 --screenshot gpu.png --delay 20
```

A screenshot shows your own process names and, on network pages, your IP addresses. Look before sharing one.

## Live readings

CPU, memory, disk, network and GPU are read from Windows each second; the GPU engine graphs, per-process GPU and temperature come from the display driver's own counters.

Per-process **network** is the one reading Windows only gives administrators. Start the app as administrator (`--admin`, or right-click, Run as administrator) to fill that column; otherwise it shows a dash.

## Benchmarks

Paired measurements from [`bench.json`](./bench.json) on Windows 11 Pro 25H2 (build 26200), Intel Core i7-12800H, 32 GB RAM (5-run median for launch):

| Metric | `taskmgr-blood` | Stock Task Manager |
|---|---:|---:|
| Window created (median) | 63.5 ms | 630.3 ms |
| First paint (median) | 119.0 ms | 808.3 ms |
| Private working set | 36.4 MB | 89.5 MB |
| Steady-state CPU | 18.7 ms/s | 68.8 ms/s |
| Threads / handles | 15 / 523 | 34 / 1,112 |
| Executable size | 1.65 MiB | 5.85 MiB (+ 30.3 MiB UI stack) |

## Layout

- `apps/taskmgr/*.blood` — Blood UI, state model, and all 8 tabs (Processes, Performance, App history, Startup apps, Users, Details, Services, Settings).
- `apps/taskmgr/c/` — C23 Win32/NT telemetry and action host (`tm_*`), exposed via `extern service TmHost` in `ffi.blood`.
- `pkg_ui_sw/` — Software GDI DIB + DirectWrite + Win32/DWM backend for `pkg/ui` (`-DBLOOD_UI_SW`, zero GPU DLLs).
- `tests/` & `*_blade.ps1` — Verification, fuzzing, and benchmark scripts (some scripts contain local machine paths from the original test setup).
- `DROPIN_GAPS.md` — Known gaps relative to stock Windows 11 Task Manager.
- `BLOOD_API.md` — Blood `v0.0.12` + `pkg/ui` notes used during development.
