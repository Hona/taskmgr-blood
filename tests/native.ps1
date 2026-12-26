# Run only synthetic inputs. The UI host uses an offscreen window, never live processes.
$ErrorActionPreference = 'Stop'
$cc = if ($env:BLOOD_CC) { $env:BLOOD_CC } else { 'clang.exe' }
Push-Location -LiteralPath "$PSScriptRoot\.."
try {
    $out = Join-Path 'build' ('test-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    $common = @('-std=c23', '-O2', '-DWIN32_LEAN_AND_MEAN', '-DNOMINMAX', '-DUNICODE',
                '-D_UNICODE', '-DCOBJMACROS', '-Wno-deprecated-declarations',
                '-Werror=implicit-function-declaration', '-Werror=incompatible-pointer-types')
    $dir = 'apps/taskmgr/c'
    # Reuse the no-window entry points from the existing FFI harness, not its live sampler.
    & $cc @common "-I$dir" -Dwmain=fuzz_main -c tests/c_fuzz.c -o "$out/fuzz_host.obj"
    if ($LASTEXITCODE -ne 0) { throw 'Native test host compilation failed' }
    & $cc @common "-I$dir" tests/proc_view.c "$dir/tm_meta.c" "$dir/tm_mock.c" "$dir/tm_actions.c" `
        "$dir/tm_win.c" "$out/fuzz_host.obj" -lntdll -luser32 -lgdi32 -ldwmapi -lcomctl32 -lcomdlg32 `
        -lshell32 -ladvapi32 -lole32 -liphlpapi -lws2_32 -lwtsapi32 -lversion -lpowrprof -o "$out/proc_view.exe"
    if ($LASTEXITCODE -ne 0) { throw 'Synthetic sampler test build failed' }
    & ".\$out\proc_view.exe"
    if ($LASTEXITCODE -ne 0) { throw 'Synthetic sampler tests failed' }

    $win = 'pkg/ui/win'
    & $cc @common -Werror=missing-prototypes -DBLOOD_UI_SW -Ipkg/ui "-I$win" -Ipkg/ui/mac `
        tests/win_sw_host.c "$win/sw_win.c" "$win/text_win.c" "$win/shell_win.c" "$win/uia_win.c" `
        -ldwrite -ldwmapi -limm32 -lole32 -loleaut32 -ladvapi32 -luser32 -lgdi32 -o "$out/win_sw_host.exe"
    if ($LASTEXITCODE -ne 0) { throw 'Software renderer test build failed' }
    & ".\$out\win_sw_host.exe"
    if ($LASTEXITCODE -ne 0) { throw 'Software renderer tests failed' }
    Write-Host 'PASS: Win32 software host'
} finally {
    if ($out -and (Test-Path -LiteralPath $out)) { Remove-Item -LiteralPath $out -Recurse -Force }
    Pop-Location
}
