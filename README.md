# taskmgr-blood

A native Windows 11 Task Manager replica written in [Blood](https://blood-lang.org/). The app draws all eight pages on the CPU with a Win32 software renderer. Reading GPU utilization does not require a GPU rendering backend.

## Build on Windows

Use **Blood 0.0.23** on Windows x64, Git, PowerShell, Clang, LLD, the MSVC C++ build tools and the Windows SDK. See the [Blood release](https://github.com/anomalyco/blood/releases/tag/v0.0.23) and [Windows prerequisites](https://github.com/anomalyco/blood/blob/v0.0.23/docs/windows-bootstrap.md). Check that `blood --version` reports `blood 0.0.23`. Set `$env:BLOOD_CC` to the full path of `clang.exe` if needed.

```powershell
git clone https://github.com/nethangabrielb/taskmgr-blood.git
cd taskmgr-blood
git clone --depth 1 --branch v0.0.23 https://github.com/anomalyco/blood.git build/upstream
.\sync_and_build.ps1 -Verify -PatchGui
.\taskmgr-gui.exe
```

Already in the fork? Skip the first two commands. If you have a Blood clone containing [the pinned revision](https://github.com/anomalyco/blood/commit/f3fc22cb0beab5bef698feaf274a7d472deb61af), skip the third and add `-BloodSource C:\path\to\blood` to the build command.

- The build exports `pkg/abi` and `pkg/ui` into the ignored `pkg/` directory, then applies [the Windows backend](pkg_ui_sw/). Edit the backend there, not in the generated copy. If you have a hand-managed `pkg/`, move it aside first. Use `-PrepareOnly` to stage sources without compiling.
- `-Verify` runs the Blood typecheck, lint, [model tests](apps/taskmgr/model_tests.blood) and [native tests](tests/native.ps1) before building. The native tests use synthetic sampler data and an offscreen software window. Lint advice is non-blocking.
- The default release uses `--opt=2 --lto=thin`. `taskmgr.exe` retains console diagnostics; `-PatchGui` also creates `taskmgr-gui.exe` for desktop use.

## Verify a screenshot

From the repository root after building, use mock data so the image contains no live process list. The command writes `build/preview.png`. A missing or malformed mock file fails instead of falling back to live data.

```powershell
'{"proc_rows":[{"kind":1,"pid":1234,"name":"Preview","cpu":"2.0%","mem":"64 MB"}]}' | Set-Content -Encoding Ascii .\build\preview.json
$previous = $env:TASKMGR_MOCK_JSON
try {
    $env:TASKMGR_MOCK_JSON = (Resolve-Path .\build\preview.json).Path
    .\taskmgr.exe --headless-render .\build\preview.png --frames 4
    if ($LASTEXITCODE) { throw 'Headless render failed' }
} finally { $env:TASKMGR_MOCK_JSON = $previous }
```

## Benchmarks

Measured on Windows 11 build 26300, Core i5-13420H, 15.6 GiB usable RAM. Raw data: [native workloads](bench_native.json) and [desktop launches](bench.json).

### Sampler vs. the original fork

Median microseconds per operation (lower is better). Both revisions use the same [synthetic driver](tests/bench_native.c), Clang 23.1.7 at `-O2`, and one logical processor. These are **not** whole-app speedups.

| Operation | [14da189](https://github.com/nethangabrielb/taskmgr-blood/commit/14da18940d4dcf6d0d6d3461f73540b33b8df2a4) (µs) | This fork (µs) | Speedup |
|---|---:|---:|---:|
| Processes, fresh groups | 427.94 | 151.50 | 2.82× |
| Details, shuffled | 688.36 | 95.68 | 7.19× |
| Details, already sorted | 9.26 | 7.35 | 1.26× |
| Services | 898.77 | 104.93 | 8.57× |
| App history | 427.36 | 60.59 | 7.05× |
| GPU engine aggregation | 344.07 | 87.64 | 3.93× |

The native snapshot shrank from **1,466,536 to 1,167,016 bytes** (20.4% smaller). This is one snapshot structure, not process memory.

The workload uses 384 processes, 384 services, 256 history entries and 1,152 GPU engine samples. Six runs per revision in alternating order give 30 batches of 16 calls per operation. Row identities and per-PID GPU totals are checked outside the timed section. The runner fixes a module-handle argument in the temporary baseline metadata source for Clang compatibility; the baseline sampler is unchanged.

### Windows desktop

Across 5 live launches the median was **176.08 ms** to a visible window and **210.65 ms** to visible command-bar content. This is an on-screen contrast probe, not the time to load every process icon. The 2.22 MiB GUI executable used 24.46 MiB private working set and 10.41 ms of CPU time per second on the last run, measured after 3 seconds of settling over a 6-second interval.

These are Blood-only measurements. The [historical stock Windows comparison](https://github.com/nethangabrielb/taskmgr-blood/blob/14da18940d4dcf6d0d6d3461f73540b33b8df2a4/bench.json) used a different machine and build. Do not compare its numbers with this run.

### Reproduce

Use a full fork clone containing `14da189`. Close existing Blood Task Manager windows and keep the desktop unlocked and the benchmark window unobscured. The desktop runner closes only the Blood process it starts; it does not launch or stop Windows Task Manager.

```powershell
.\bench_native.ps1
.\bench_clean.ps1 -Runs 5
```

Results go to `build/bench_native.json` and `build/bench.json`. Review the workload, hardware and hashes before replacing the published files. The older `*_blade.ps1` and `bench_painted.ps1` scripts target a different machine and can terminate processes by name. They are not part of this workflow.

## Integrate with origin

Run the build with `-Verify -PatchGui` on the branch containing the changes. Review the commits against the fork's `origin/main`, not the Blood language repository:

```powershell
git fetch origin
git merge-base --is-ancestor origin/main HEAD
if ($LASTEXITCODE) { throw 'Reconcile with origin/main and verify again before publishing.' }
git log --oneline origin/main..HEAD
```

When ready to publish, push the reviewed tip to a new branch with `git push origin HEAD:refs/heads/blood-0.0.23` and open a pull request into `nethangabrielb/taskmgr-blood:main`. Keep `pkg/`, `build/` and executables out of the PR. No force push is needed.

## Source guide

- [Blood UI and state](apps/taskmgr/) and [Win32 telemetry and actions](apps/taskmgr/c/) meet at [`TmHost`](apps/taskmgr/ffi.blood).
- [Blood 0.0.23 API notes](BLOOD_API.md) cover the workspace, UI and FFI conventions.
- [Historical parity audit](DROPIN_GAPS.md) describes the older build, not a current list of open issues.
