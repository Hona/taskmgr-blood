param([string]$Output = "$PSScriptRoot\build\bench_native.json")
$ErrorActionPreference = 'Stop'
$baseline = '14da18940d4dcf6d0d6d3461f73540b33b8df2a4'
$cc = if ($env:BLOOD_CC) { $env:BLOOD_CC } elseif (Get-Command clang.exe -ErrorAction SilentlyContinue) {
    'clang.exe'
} else { "$env:ProgramFiles\LLVM\bin\clang.exe" }
$Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)

function Build-Driver($Root, $Name) {
    $dir = "$Root/apps/taskmgr/c"
    $opts = @('-std=c23', '-O2', '-ffunction-sections', '-DWIN32_LEAN_AND_MEAN', '-DNOMINMAX',
              '-DUNICODE', '-D_UNICODE', '-DCOBJMACROS', '-Wno-deprecated-declarations', "-I$dir")
    if ($Name -eq 'baseline') { $opts += '-DBASELINE' }
    & $cc @opts -Dwmain=fuzz_main -c "$Root/tests/c_fuzz.c" -o "$tmp/$Name.obj"
    if ($LASTEXITCODE) { throw "Could not compile the $Name test host" }
    & $cc @opts tests/bench_native.c "$dir/tm_meta.c" "$dir/tm_mock.c" "$dir/tm_actions.c" `
        "$dir/tm_win.c" "$tmp/$Name.obj" '-Wl,/OPT:REF' -lntdll -luser32 -lgdi32 -ldwmapi `
        -lcomctl32 -lcomdlg32 -lshell32 -ladvapi32 -lole32 -liphlpapi -lws2_32 -lwtsapi32 `
        -lversion -lpowrprof -o "$tmp/$Name.exe"
    if ($LASTEXITCODE) { throw "Could not link the $Name benchmark" }
}

function Sample-Driver($Name) {
    $lines = & "$tmp/$Name.exe"
    if ($LASTEXITCODE) { throw "$Name failed an output check or could not run" }
    foreach ($line in $lines) {
        $key, $samples = $line -split ' '
        if ($key -in 'snapshot_bytes','affinity_mask') {
            $results[$Name][$key] = [long]$samples
        } else {
            $trials[$Name][$key] += [double[]]$samples
        }
    }
}

Push-Location -LiteralPath $PSScriptRoot
try {
    $tmp = Join-Path 'build' ('bench-' + [guid]::NewGuid())
    New-Item -Path $tmp -ItemType Directory -Force | Out-Null
    & git archive --format=tar -o "$tmp/source.tar" $baseline apps/taskmgr/c tests/c_fuzz.c
    if ($LASTEXITCODE) { throw "Baseline $baseline unavailable. Use a full Git clone." }
    & tar.exe -xf "$tmp/source.tar" -C $tmp
    if ($LASTEXITCODE) { throw 'Baseline extraction failed' }
    # Clang rejects an unrelated GetPackageFamilyName loader call in 14da189.
    # Repair only its parameter type in the exported metadata unit, never tm_sys.c.
    $metaFile = "$tmp/apps/taskmgr/c/tm_meta.c"
    $meta = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $metaFile).Path)
    $bad = 'load_proc_once(&g_fn_get_pfn, L"kernel32.dll",'
    if (!$meta.Contains($bad)) { throw 'Unexpected baseline metadata source' }
    $meta = $meta.Replace($bad, 'load_proc_once(&g_fn_get_pfn, GetModuleHandleW(L"kernel32.dll"),')
    [IO.File]::WriteAllText((Resolve-Path -LiteralPath $metaFile).Path, $meta, [Text.UTF8Encoding]::new($false))
    Build-Driver $tmp baseline
    Build-Driver '.' current
    $results = [ordered]@{
        baseline_commit = $baseline
        current_sampler_sha256 = (Get-FileHash apps/taskmgr/c/tm_sys.c -Algorithm SHA256).Hash.ToLowerInvariant()
        compiler = (& $cc --version | Select-Object -First 1)
        cpu = (Get-CimInstance Win32_Processor -Property Name | Select-Object -First 1).Name.Trim()
        method = 'Median of 30 batches of 16 calls per operation; six alternating runs per version, one logical processor, clang -O2, assertions enabled.'
        workload = [ordered]@{ processes = 384; services = 384; history = 256; gpu_engine_samples = 1152 }
        baseline = [ordered]@{}; current = [ordered]@{}
    }
    $trials = @{ baseline = @{}; current = @{} }
    for ($i = 0; $i -lt 3; $i++) {
        foreach ($name in 'baseline','current','current','baseline') { Sample-Driver $name }
    }
    if ($results.baseline.affinity_mask -ne $results.current.affinity_mask) { throw 'Mismatched processor affinity.' }
    foreach ($name in 'baseline','current') {
        $medians = [ordered]@{}
        foreach ($metric in 'processes','details','ordered_details','services','history','gpu') {
            $v = [double[]]$trials[$name][$metric]
            if ($v.Count -ne 30) { throw "Incomplete samples for $name/$metric" }
            [array]::Sort($v)
            $medians[$metric] = [math]::Round(($v[14] + $v[15]) / 2, 3)
        }
        $results[$name].median_us = $medians
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Output) | Out-Null
    [IO.File]::WriteAllText($Output, ($results | ConvertTo-Json -Depth 5) + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    Write-Output "Saved $Output"
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
    Pop-Location
}
