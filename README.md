# taskmgr-blood

A native Windows 11 Task Manager replica built in [Blood](https://github.com/anomalyco/blood) (`pkg/ui`) with a zero-GPU-DLL software CPU renderer (`pkg_ui_sw`).

> **Note:** Built and verified against Blood `v0.0.12` (split `pkg/ui_*` workspace layout). The upstream `pkg/` directory is not vendored here; place `pkg/abi` and `pkg/ui*` from Blood `v0.0.12` alongside `apps/` (with `pkg_ui_sw/` overlaid into `pkg/ui/win/` and `pkg/ui/package.blood`) to build.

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
