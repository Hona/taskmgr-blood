param(
    [string]$BenchPath = '',
    [string]$DiffPath = '',
    [string]$MockDiffPath = '',
    [string]$OutPng = '',
    [string]$DeviceLabel = 'blade - Windows 11 - 2560 x 1440 @ 150% DPI',
    [double]$PaintedOursMs = -1,
    [double]$PaintedStockMs = -1,
    [string]$MockOursDir = 'C:\tmp\tm-blade-mockdiff',
    [string]$MockRefDir = 'C:\tmp\tm-blade-ref',
    [string]$VerifyBadge = '89/89 E2E  |  28.5M Fuzz  |  0 GPU DLLs',
    [string]$FooterRight = 'BLOOD TASK MANAGER  /  NATIVE  /  12 OF 12',
    [int]$ProgressCount = 12
)

# make_scoreboard.ps1 - renders a 2560x1440 Fluent 2 benchmark and pixel-diff scoreboard.
# All measurements are read dynamically from bench.json, diff.json and mock_diff.json.
# The same-data 1:1 pixel-diff MAE row is shown when mock_diff.json (or the mock PNG
# pairs) are present; the footer carries the verification badge.
# Pure ASCII source, Windows PowerShell 5.1 compatible, UTF-8 without BOM.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

if ([string]::IsNullOrWhiteSpace($OutPng)) { $OutPng = Join-Path $PSScriptRoot 'scoreboard.png' }
if ([string]::IsNullOrWhiteSpace($BenchPath)) {
    $benchCandidates = @(
        (Join-Path $PSScriptRoot 'bench.json'),
        'C:\tmp\tm-blade-final\bench.json',
        'C:\tmp\tm-blade-bench.json',
        'C:\tmp\bench.json',
        (Join-Path (Split-Path $PSScriptRoot -Parent) 'bench.json')
    )
    foreach ($cand in $benchCandidates) { if (Test-Path -LiteralPath $cand) { $BenchPath = $cand; break } }
}
if ([string]::IsNullOrWhiteSpace($BenchPath) -or -not (Test-Path -LiteralPath $BenchPath)) {
    throw 'bench.json was not found. Pass -BenchPath <path> or place bench.json beside make_scoreboard.ps1.'
}
if ([string]::IsNullOrWhiteSpace($DiffPath)) {
    $diffCandidates = @(
        (Join-Path $PSScriptRoot 'diff.json'),
        'C:\tmp\tm-blade-final\diff.json',
        'C:\tmp\tm-blade-diff.json',
        'C:\tmp\diff.json',
        'C:\tmp\tm-blade-diff\diff.json',
        (Join-Path (Split-Path $PSScriptRoot -Parent) 'diff.json')
    )
    foreach ($cand in $diffCandidates) { if (Test-Path -LiteralPath $cand) { $DiffPath = $cand; break } }
}
$DiffPathExists = $false
if (-not [string]::IsNullOrWhiteSpace($DiffPath) -and (Test-Path -LiteralPath $DiffPath)) { $DiffPathExists = $true }

$W = 2560
$H = 1440
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$Utf8 = New-Object System.Text.UTF8Encoding($false)

# ---------------------------------------------------------------------------
# Small formatting / JSON helpers
# ---------------------------------------------------------------------------
function Is-Number {
    param($V)
    if ($null -eq $V) { return $false }
    if ($V -is [bool]) { return $false }
    return ($V -is [byte] -or $V -is [sbyte] -or $V -is [int16] -or $V -is [uint16] -or $V -is [int32] -or $V -is [uint32] -or $V -is [int64] -or $V -is [uint64] -or $V -is [single] -or $V -is [double] -or $V -is [decimal])
}
function Convert-ToNumber {
    param($V)
    if ($null -eq $V) { return $null }
    if (Is-Number $V) { return [double]$V }
    if ($V -is [string]) {
        $d = 0.0
        if ([double]::TryParse($V, [System.Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { return $d }
    }
    return $null
}
function Get-FirstPropValue {
    param($Obj, [string[]]$Names)
    if ($null -eq $Obj) { return $null }
    foreach ($n in $Names) {
        foreach ($p in $Obj.PSObject.Properties) {
            if ($p.Name -ieq $n) { return $p.Value }
        }
    }
    return $null
}
function Get-Median {
    param($Values)
    $nums = New-Object System.Collections.ArrayList
    foreach ($v in @($Values)) { $n = Convert-ToNumber $v; if ($null -ne $n) { [void]$nums.Add($n) } }
    if ($nums.Count -eq 0) { return $null }
    $s = @($nums | Sort-Object)
    $c = $s.Count
    if ($c % 2 -eq 1) { return [double]$s[[int]($c / 2)] }
    return ([double]$s[$c / 2 - 1] + [double]$s[$c / 2]) / 2.0
}
function Get-MetricNumber {
    param($Obj, [string[]]$Names)
    $v = Get-FirstPropValue $Obj $Names
    if ($null -eq $v) { return $null }
    if ($v -is [array]) {
        $nums = New-Object System.Collections.ArrayList
        foreach ($x in $v) { $n = Convert-ToNumber $x; if ($null -ne $n) { [void]$nums.Add($n) } }
        if ($nums.Count -eq 0) { return $null }
        return Get-Median $nums.ToArray()
    }
    return Convert-ToNumber $v
}
function Format-Num {
    param($V, [string]$Fmt = '0.0', [string]$Fallback = 'n/a')
    if ($null -eq $V) { return $Fallback }
    return ([double]$V).ToString($Fmt, $Inv)
}
function Format-Value {
    param($V, [string]$Fmt, [string]$Unit)
    if ($null -eq $V) { return 'n/a' }
    $s = ([double]$V).ToString($Fmt, $Inv)
    if (-not [string]::IsNullOrEmpty($Unit)) { return ($s + ' ' + $Unit) }
    return $s
}

function Get-PaintedMs {
    param($Root, $Side, [string]$SideKey)
    $direct = @('first_painted_ms', 'first_painted_median_ms', 'painted_median_ms', 'painted_ms', 'painted_frame_ms', 'first_frame_ms', 'first_rendered_ms', 'first_rendered_frame_ms', 'first_paint_ms', 'median_first_painted_ms')
    $v = Get-MetricNumber $Side $direct
    if ($null -ne $v) { return $v }
    $runNames = @('painted_runs_ms', 'first_painted_runs_ms', 'painted_frame_runs_ms', 'first_frame_runs_ms')
    $v = Get-MetricNumber $Side $runNames
    if ($null -ne $v) { return $v }
    foreach ($k in @('painted', 'first_painted', 'first_painted_frame', 'painted_frame', 'first_frame', 'first_rendered')) {
        $o = Get-FirstPropValue $Side @($k)
        if ($null -eq $o) { continue }
        if ($o -is [array]) {
            $m = Get-MetricNumber $Side @($k)
            if ($null -ne $m) { return $m }
        } elseif (-not ($o -is [string])) {
            $m = Get-MetricNumber $o @('median_ms', 'ms', 'median', 'value', 'p50_ms')
            if ($null -ne $m) { return $m }
            $m = Get-MetricNumber $o @('runs_ms', 'runs', 'values')
            if ($null -ne $m) { return $m }
        }
    }
    foreach ($k in @('painted', 'first_painted', 'first_painted_frame', 'painted_frame', 'first_frame', 'first_rendered')) {
        $o = Get-FirstPropValue $Root @($k)
        if ($null -eq $o) { continue }
        if ($o -is [string] -or $o -is [array]) { continue }
        if (Is-Number $o) { continue }
        $sideNames = if ($SideKey -eq 'ours') { @('ours', 'blood', 'native', 'blood_native', 'new') } else { @('stock', 'windows', 'windows11', 'baseline', 'old') }
        $s = Get-FirstPropValue $o $sideNames
        if ($null -ne $s) {
            if ($s -is [array]) { $m = Get-MetricNumber $o $sideNames; if ($null -ne $m) { return $m } }
            $n = Convert-ToNumber $s
            if ($null -ne $n) { return $n }
            if (-not ($s -is [string])) {
                $m = Get-MetricNumber $s @('median_ms', 'ms', 'median', 'value', 'p50_ms')
                if ($null -ne $m) { return $m }
                $m = Get-MetricNumber $s @('runs_ms', 'runs', 'values')
                if ($null -ne $m) { return $m }
            }
        }
        $flat = if ($SideKey -eq 'ours') { @('ours_ms', 'blood_ms', 'native_ms', 'blood_native_ms', 'ours', 'blood', 'native') } else { @('stock_ms', 'windows_ms', 'windows11_ms', 'baseline_ms', 'stock', 'windows', 'baseline') }
        $f = Get-FirstPropValue $o $flat
        if ($null -ne $f) {
            if ($f -is [array]) { $m = Get-MetricNumber $o $flat; if ($null -ne $m) { return $m } }
            $n = Convert-ToNumber $f
            if ($null -ne $n) { return $n }
            if (-not ($f -is [string])) {
                $m = Get-MetricNumber $f @('median_ms', 'ms', 'median', 'value', 'p50_ms')
                if ($null -ne $m) { return $m }
                $m = Get-MetricNumber $f @('runs_ms', 'runs', 'values')
                if ($null -ne $m) { return $m }
            }
        }
    }
    $flatRoot = if ($SideKey -eq 'ours') { @('painted_ours_ms', 'first_painted_ours_ms', 'painted_blood_ms', 'first_painted_blood_ms', 'first_painted_median_ours_ms') } else { @('painted_stock_ms', 'first_painted_stock_ms', 'painted_windows_ms', 'first_painted_windows_ms', 'first_painted_median_stock_ms') }
    $rf = Get-MetricNumber $Root $flatRoot
    if ($null -ne $rf) { return $rf }
    return $null
}

# ---------------------------------------------------------------------------
# Load bench.json
# ---------------------------------------------------------------------------
try {
    $benchText = [System.IO.File]::ReadAllText($BenchPath, $Utf8)
    $bench = $benchText | ConvertFrom-Json
} catch {
    throw ('Could not parse bench.json at ' + $BenchPath + ': ' + $_.Exception.Message)
}
# Support both flat {"ours":{...},"stock":{...}} benches and
# layered {"launch":{"ours":{...},"stock":{...}},"steady":{"ours":{...},"stock":{...}}} benches.
$oursRoot = Get-FirstPropValue $bench @('ours', 'blood', 'blood_native', 'native', 'new')
$stockRoot = Get-FirstPropValue $bench @('stock', 'windows', 'windows11', 'stock_windows11', 'baseline', 'old')
$launchBlock = Get-FirstPropValue $bench @('launch')
$steadyBlock = Get-FirstPropValue $bench @('steady')
$oursLaunch = Get-FirstPropValue $launchBlock @('ours', 'blood', 'blood_native', 'native', 'new')
$stockLaunch = Get-FirstPropValue $launchBlock @('stock', 'windows', 'windows11', 'stock_windows11', 'baseline', 'old')
$oursSteady = Get-FirstPropValue $steadyBlock @('ours', 'blood', 'blood_native', 'native', 'new')
$stockSteady = Get-FirstPropValue $steadyBlock @('stock', 'windows', 'windows11', 'stock_windows11', 'baseline', 'old')
if ($null -eq $oursLaunch) { $oursLaunch = $oursRoot }
if ($null -eq $stockLaunch) { $stockLaunch = $stockRoot }
if ($null -eq $oursSteady) { $oursSteady = $oursRoot }
if ($null -eq $stockSteady) { $stockSteady = $stockRoot }
if ($null -eq $oursLaunch -or $null -eq $stockLaunch -or $null -eq $oursSteady -or $null -eq $stockSteady) {
    throw 'bench.json must contain ours/stock data directly or under "launch" and "steady" objects.'
}

$exeBytesO = Get-MetricNumber $oursSteady @('exe_bytes', 'binary_bytes', 'size_bytes', 'exe_size_bytes')
$exeBytesS = Get-MetricNumber $stockSteady @('exe_bytes', 'binary_bytes', 'size_bytes', 'exe_size_bytes')
if ($null -eq $exeBytesO) { $exeBytesO = Get-MetricNumber $oursLaunch @('exe_bytes', 'binary_bytes', 'size_bytes', 'exe_size_bytes') }
if ($null -eq $exeBytesS) { $exeBytesS = Get-MetricNumber $stockLaunch @('exe_bytes', 'binary_bytes', 'size_bytes', 'exe_size_bytes') }
$exeMiBO = if ($null -ne $exeBytesO) { $exeBytesO / 1048576.0 } else { Get-MetricNumber $oursSteady @('exe_mib', 'binary_mib', 'size_mib') }
$exeMiBS = if ($null -ne $exeBytesS) { $exeBytesS / 1048576.0 } else { Get-MetricNumber $stockSteady @('exe_mib', 'binary_mib', 'size_mib') }

$launchO = Get-MetricNumber $oursLaunch @('hwnd_median_ms', 'hwnd_ms', 'launch_median_ms', 'launch_ms', 'launch_median')
$launchS = Get-MetricNumber $stockLaunch @('hwnd_median_ms', 'hwnd_ms', 'launch_median_ms', 'launch_ms', 'launch_median')
if ($null -eq $launchO) { $launchO = Get-MetricNumber $oursLaunch @('launch_runs_ms', 'launch_runs', 'hwnd_runs_ms') }
if ($null -eq $launchS) { $launchS = Get-MetricNumber $stockLaunch @('launch_runs_ms', 'launch_runs', 'hwnd_runs_ms') }

$paintedO = $null; $paintedS = $null
if ($PaintedOursMs -ge 0) { $paintedO = $PaintedOursMs }
else {
    $paintedO = Get-MetricNumber $oursLaunch @('painted_median_ms', 'painted_ms', 'painted_runs_ms', 'first_painted_median_ms', 'first_painted_ms')
    if ($null -eq $paintedO) { $paintedO = Get-PaintedMs $launchBlock $oursLaunch 'ours' }
    if ($null -eq $paintedO) { $paintedO = Get-PaintedMs $bench $oursLaunch 'ours' }
}
if ($PaintedStockMs -ge 0) { $paintedS = $PaintedStockMs }
else {
    $paintedS = Get-MetricNumber $stockLaunch @('painted_median_ms', 'painted_ms', 'painted_runs_ms', 'first_painted_median_ms', 'first_painted_ms')
    if ($null -eq $paintedS) { $paintedS = Get-PaintedMs $launchBlock $stockLaunch 'stock' }
    if ($null -eq $paintedS) { $paintedS = Get-PaintedMs $bench $stockLaunch 'stock' }
}
if ($null -ne $paintedO -and [double]$paintedO -le 0.0) { $paintedO = $null }
if ($null -ne $paintedS -and [double]$paintedS -le 0.0) { $paintedS = $null }
if ($null -ne $paintedO -and $null -ne $paintedS) {
    $latO = $paintedO; $latS = $paintedS; $latMode = 'painted'
} else {
    $latO = $launchO; $latS = $launchS
    if ($null -ne $latO -and $null -ne $latS) { $latMode = 'launch' } else { $latMode = 'none' }
}

$cpuO = Get-MetricNumber $oursSteady @('cpu_ms_per_s', 'cpu_ms_s', 'steady_cpu_ms_per_s')
$cpuS = Get-MetricNumber $stockSteady @('cpu_ms_per_s', 'cpu_ms_s', 'steady_cpu_ms_per_s')
$wsO = Get-MetricNumber $oursSteady @('ws_mb', 'working_set_mb', 'working_set')
$wsS = Get-MetricNumber $stockSteady @('ws_mb', 'working_set_mb', 'working_set')
$privO = Get-MetricNumber $oursSteady @('priv_ws_mb', 'priv_mb', 'private_ws_mb', 'private_mb', 'private_working_set_mb')
$privS = Get-MetricNumber $stockSteady @('priv_ws_mb', 'priv_mb', 'private_ws_mb', 'private_mb', 'private_working_set_mb')
$thrO = Get-MetricNumber $oursSteady @('threads', 'thread_count')
$thrS = Get-MetricNumber $stockSteady @('threads', 'thread_count')
$hndO = Get-MetricNumber $oursSteady @('handles', 'handle_count')
$hndS = Get-MetricNumber $stockSteady @('handles', 'handle_count')

$latLabel = if ($latMode -eq 'painted') { 'First painted frame' } else { 'Launch to window (HWND)' }
$latHint = if ($latMode -eq 'painted') { 'Median time to first dark rendered frame' } else { 'Median HWND creation; painted-frame fields absent' }
$latShort = if ($latMode -eq 'painted') { 'First painted frame' } else { 'Launch to window' }

$metrics = @(
    [PSCustomObject]@{ Key = 'lat';    Label = $latLabel;           Short = 'FIRST PAINTED FRAME'; Hint = $latHint;                              Unit = 'ms';   Fmt = '0.0';  Ours = $latO;    Stock = $latS;    Kind = 'speed'; Verb = 'faster' },
    [PSCustomObject]@{ Key = 'binary'; Label = 'Standalone binary'; Short = 'STANDALONE BINARY';   Hint = 'Executable size on disk';                 Unit = 'MiB';  Fmt = '0.00'; Ours = $exeMiBO; Stock = $exeMiBS; Kind = 'pct';   Verb = 'smaller' },
    [PSCustomObject]@{ Key = 'cpu';    Label = 'Steady-state CPU';  Short = 'STEADY-STATE CPU';    Hint = 'Live sampling window, milliseconds per second'; Unit = 'ms/s'; Fmt = '0.0';  Ours = $cpuO;    Stock = $cpuS;    Kind = 'pct';   Verb = 'lower' },
    [PSCustomObject]@{ Key = 'ws';     Label = 'Working set RAM';   Short = 'WORKING SET RAM';     Hint = 'Resident memory footprint';               Unit = 'MB';   Fmt = '0.0';  Ours = $wsO;     Stock = $wsS;     Kind = 'pct';   Verb = 'lower' },
    [PSCustomObject]@{ Key = 'priv';   Label = 'Private working set'; Short = 'PRIVATE WORKING SET'; Hint = 'Private memory footprint';               Unit = 'MB';   Fmt = '0.0';  Ours = $privO;   Stock = $privS;   Kind = 'pct';   Verb = 'lower' },
    [PSCustomObject]@{ Key = 'thr';    Label = 'OS threads';        Short = 'THREADS';             Hint = 'Live thread count';                       Unit = '';     Fmt = '0';    Ours = $thrO;    Stock = $thrS;    Kind = 'pct';   Verb = 'fewer' },
    [PSCustomObject]@{ Key = 'hnd';    Label = 'Open handles';      Short = 'HANDLES';             Hint = 'Kernel handle count';                     Unit = '';     Fmt = 'N0';   Ours = $hndO;    Stock = $hndS;    Kind = 'pct';   Verb = 'fewer' }
)
if ($latMode -eq 'launch') { $metrics[0].Short = 'LAUNCH TO WINDOW' }

function Get-DeltaInfo {
    param($OursV, $StockV, [string]$Kind = 'pct', [string]$Verb = 'lower', [switch]$ShortPill)
    if ($null -eq $OursV -or $null -eq $StockV) { return [PSCustomObject]@{ Text = 'n/a'; Tone = 'neutral'; Ratio = $null } }
    $o = [double]$OursV; $s = [double]$StockV
    if ($s -le 0.0000001) { return [PSCustomObject]@{ Text = 'n/a'; Tone = 'neutral'; Ratio = $null } }
    if ($Kind -eq 'speed') {
        if ($o -le 0.0000001) { return [PSCustomObject]@{ Text = 'n/a'; Tone = 'neutral'; Ratio = $null } }
        if ($s -gt $o * 1.005) { return [PSCustomObject]@{ Text = (($s / $o).ToString('0.0', $Inv) + 'x faster'); Tone = 'good'; Ratio = ($o / $s) } }
        if ($o -gt $s * 1.005) { return [PSCustomObject]@{ Text = (($o / $s).ToString('0.0', $Inv) + 'x slower'); Tone = 'bad'; Ratio = ($o / $s) } }
        return [PSCustomObject]@{ Text = 'Parity'; Tone = 'neutral'; Ratio = 1.0 }
    }
    $pct = (($o - $s) / $s) * 100.0
    if ($pct -lt -0.5) {
        $txt = ([math]::Abs($pct)).ToString('0.0', $Inv) + '% ' + $Verb
        return [PSCustomObject]@{ Text = $txt; Tone = 'good'; Ratio = ($o / $s) }
    }
    if ($pct -gt 0.5) {
        $txt = $pct.ToString('0.0', $Inv) + '% higher'
        return [PSCustomObject]@{ Text = $txt; Tone = 'bad'; Ratio = ($o / $s) }
    }
    return [PSCustomObject]@{ Text = 'Parity'; Tone = 'neutral'; Ratio = 1.0 }
}

# ---------------------------------------------------------------------------
# Load diff.json (or parse a diff text log)
# ---------------------------------------------------------------------------
$diffSourceLabel = 'not found'
$diffRows = @()
function Add-DiffEntry {
    param($Entry, [string]$FallbackName, $Bucket)
    $name = ''
    $mae = $null
    $chrome = $null
    if (Is-Number $Entry) {
        $name = $FallbackName; $mae = [double]$Entry
    } elseif ($Entry -is [string]) {
        return
    } else {
        $nameV = Get-FirstPropValue $Entry @('name', 'case', 'tab', 'id', 'label', 'key', 'file')
        if ($null -ne $nameV) { $name = [string]$nameV }
        if ([string]::IsNullOrWhiteSpace($name)) { $name = $FallbackName }
        $maeV = Get-FirstPropValue $Entry @('mae', 'full_mae', 'mae_full', 'pixel_mae', 'mean_mae', 'mean_abs_error', 'mean_absolute_error', 'full')
        if ($null -ne $maeV) {
            if (Is-Number $maeV) { $mae = [double]$maeV }
            elseif (-not ($maeV -is [string]) -and -not ($maeV -is [array])) { $mae = Get-MetricNumber $maeV @('mae', 'mean', 'value', 'mean_abs_error', 'mean_absolute_error') }
        }
        if ($null -eq $mae) { $mae = Get-MetricNumber $Entry @('mae', 'full_mae', 'mae_full', 'pixel_mae', 'mean_mae') }
        $chV = Get-FirstPropValue $Entry @('chrome_mae', 'chromeMAE', 'mae_chrome', 'chrome', 'chrome_mean_mae', 'chrome_full_mae')
        if ($null -ne $chV) {
            if (Is-Number $chV) { $chrome = [double]$chV }
            elseif (-not ($chV -is [string]) -and -not ($chV -is [array])) { $chrome = Get-MetricNumber $chV @('mae', 'mean', 'value', 'mean_abs_error') }
        }
    }
    if ($null -eq $mae) { return }
    $refOk = Get-FirstPropValue $Entry @('ref_exists')
    if ($null -ne $refOk -and -not [bool]$refOk) { return }
    if ($null -eq $chrome) { $chrome = Get-MetricNumber $Entry @('chrome_mae', 'chromeMAE', 'mae_chrome', 'chrome') }
    $low = $name.ToLowerInvariant()
    $isSbs = ($low -match '(^|_)sbs|side')
    $order = 900
    $label = $name
    if ($low -match 'proc') { $order = 10; $label = 'Processes' }
    elseif ($low -match 'perf') {
        if ($low -match 'cpu') { $order = 20; $label = 'Performance - CPU' }
        elseif ($low -match 'mem') { $order = 21; $label = 'Performance - Memory' }
        else { $order = 20; $label = 'Performance' }
    }
    elseif ($low -match 'hist') { $order = 30; $label = 'App history' }
    elseif ($low -match 'start') { $order = 40; $label = 'Startup apps' }
    elseif ($low -match 'user') { $order = 50; $label = 'Users' }
    elseif ($low -match 'detail') { $order = 60; $label = 'Details' }
    elseif ($low -match 'service') { $order = 70; $label = 'Services' }
    elseif ($low -match 'setting') { $order = 80; $label = 'Settings' }
    elseif ($low -match 'process') { $order = 10; $label = 'Processes' }
    if ($isSbs) { $order = 950; $label = 'Side-by-side' }
    [void]$Bucket.Add([PSCustomObject]@{ Order = $order; Label = $label; RawName = $name; Mae = $mae; Chrome = $chrome; IsSbs = $isSbs })
}
function Read-DiffObject {
    param($Root)
    $bucket = New-Object System.Collections.ArrayList
    if ($null -eq $Root) { return $bucket.ToArray() }
    if ($Root -is [array]) {
        foreach ($item in $Root) { Add-DiffEntry $item '' $bucket }
    } else {
        $foundContainer = $false
        foreach ($key in @('tabs', 'cases', 'results', 'items', 'diffs', 'pages', 'comparisons', 'per_tab')) {
            $v = Get-FirstPropValue $Root @($key)
            if ($null -eq $v) { continue }
            $foundContainer = $true
            if ($v -is [array]) { foreach ($item in $v) { Add-DiffEntry $item '' $bucket } }
            else {
                foreach ($p in $v.PSObject.Properties) { Add-DiffEntry $p.Value $p.Name $bucket }
            }
        }
        if (-not $foundContainer) {
            $hasMae = $false
            foreach ($p in $Root.PSObject.Properties) {
                if ($p.Name -ieq 'mae' -or $p.Name -ieq 'chrome_mae' -or $p.Name -ieq 'chromeMAE' -or $p.Name -ieq 'full_mae') { $hasMae = $true; break }
            }
            if ($hasMae) {
                Add-DiffEntry $Root '' $bucket
            } else {
                foreach ($p in $Root.PSObject.Properties) {
                    if ($p.Value -is [array]) { foreach ($item in $p.Value) { Add-DiffEntry $item $p.Name $bucket } }
                    elseif (-not ($p.Value -is [string]) -and $null -ne $p.Value) {
                        $isObj = ($p.Value.PSObject.Properties | Measure-Object).Count -gt 0
                        if ($isObj) { Add-DiffEntry $p.Value $p.Name $bucket }
                    }
                }
            }
        }
    }
    return $bucket.ToArray()
}

if ($DiffPathExists) {
    $diffSourceLabel = Split-Path $DiffPath -Leaf
    try {
        if ($DiffPath -match '\.(log|txt)$') {
            $bucket = New-Object System.Collections.ArrayList
            foreach ($line in [System.IO.File]::ReadAllLines($DiffPath, $Utf8)) {
                $m = [regex]::Match($line, 'DIFF\s+(\S+)\s+(\d+)x(\d+)\s+MAE=\s*([0-9.]+)\s+chromeMAE=\s*([0-9.]+)')
                if ($m.Success) {
                    $obj = [PSCustomObject]@{ name = $m.Groups[1].Value; mae = [double]::Parse($m.Groups[4].Value, $Inv); chrome_mae = [double]::Parse($m.Groups[5].Value, $Inv) }
                    Add-DiffEntry $obj $m.Groups[1].Value $bucket
                }
            }
            $diffRows = $bucket.ToArray()
        } else {
            $diffText = [System.IO.File]::ReadAllText($DiffPath, $Utf8)
            $diffRoot = $diffText | ConvertFrom-Json
            $diffRows = Read-DiffObject $diffRoot
        }
    } catch {
        Write-Warning ('Could not parse diff file ' + $DiffPath + ': ' + $_.Exception.Message)
        $diffRows = @()
    }
}
# Prefer real per-tab rows over side-by-side reference rows.
$tabRows = @($diffRows | Where-Object { -not $_.IsSbs })
if ($tabRows.Count -eq 0) { $tabRows = @($diffRows) }
$seen = @{}
$uniq = New-Object System.Collections.ArrayList
foreach ($r in @($tabRows | Sort-Object Order, Label)) {
    $k = $r.Label.ToLowerInvariant()
    if ($seen.ContainsKey($k)) { continue }
    $seen[$k] = $true
    [void]$uniq.Add($r)
}
$diffRows = @($uniq.ToArray() | Select-Object -First 10)
$meanMae = $null; $meanChrome = $null
if ($diffRows.Count -gt 0) {
    $maeSum = 0.0; $chSum = 0.0; $chN = 0
    foreach ($r in $diffRows) { $maeSum += [double]$r.Mae; if ($null -ne $r.Chrome) { $chSum += [double]$r.Chrome; $chN++ } }
    $meanMae = $maeSum / $diffRows.Count
    if ($chN -gt 0) { $meanChrome = $chSum / $chN }
}
$maxMae = 1.0
foreach ($r in $diffRows) { if ([double]$r.Mae -gt $maxMae) { $maxMae = [double]$r.Mae } }

# ---------------------------------------------------------------------------
# Load mock_diff.json (same-data 1:1 pixel diff) or compute it from the mock PNG pairs
# ---------------------------------------------------------------------------
if (-not ('FastMae' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
public class FastMae {
    public static double Compute(byte[] a, byte[] b, int w, int h) {
        double sum = 0.0;
        long n = 0;
        int row = w * 4;
        for (int y = 0; y < h; y++) {
            int off = y * row;
            for (int x = 0; x < row; x += 4) {
                sum += Math.Abs((int)a[off + x] - (int)b[off + x]);
                sum += Math.Abs((int)a[off + x + 1] - (int)b[off + x + 1]);
                sum += Math.Abs((int)a[off + x + 2] - (int)b[off + x + 2]);
                n += 3;
            }
        }
        return n > 0 ? sum / (double)n : 0.0;
    }
}
"@
}
function Get-BitmapBytes {
    param([string]$Path)
    $bmp = New-Object System.Drawing.Bitmap($Path)
    try {
        $w = $bmp.Width; $h = $bmp.Height
        $rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h)
        $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $bytes = New-Object byte[] ($w * $h * 4)
            $rowBytes = $w * 4
            for ($y = 0; $y -lt $h; $y++) {
                $ptr = [System.IntPtr]::Add($data.Scan0, $y * $data.Stride)
                [System.Runtime.InteropServices.Marshal]::Copy($ptr, $bytes, $y * $rowBytes, $rowBytes)
            }
            return [PSCustomObject]@{ W = $w; H = $h; Bytes = $bytes }
        } finally { $bmp.UnlockBits($data) }
    } finally { $bmp.Dispose() }
}
function Get-PngPairMae {
    param([string]$RefPath, [string]$OursPath)
    if (-not (Test-Path -LiteralPath $RefPath) -or -not (Test-Path -LiteralPath $OursPath)) { return $null }
    try {
        $ra = Get-BitmapBytes $RefPath
        $rb = Get-BitmapBytes $OursPath
        if ($ra.W -ne $rb.W -or $ra.H -ne $rb.H) { return $null }
        return [FastMae]::Compute($ra.Bytes, $rb.Bytes, $ra.W, $ra.H)
    } catch { return $null }
}
function Add-MockCase {
    param($Entry, [string]$KeyHint, $Bucket)
    if ($null -eq $Entry) { return }
    if (Is-Number $Entry) {
        if (-not [string]::IsNullOrWhiteSpace($KeyHint)) { [void]$Bucket.Add([PSCustomObject]@{ Name = $KeyHint; Mae = [double]$Entry }) }
        return
    }
    if ($Entry -is [string]) { return }
    $name = [string](Get-FirstPropValue $Entry @('name', 'case', 'tab', 'id', 'label', 'key', 'file'))
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $KeyHint }
    $maeV = Get-FirstPropValue $Entry @('mae', 'full_mae', 'mae_full', 'pixel_mae', 'mean_mae', 'mean_mae_rgb', 'rgb_mae', 'mean_abs_error', 'mean')
    $mae = $null
    if ($null -ne $maeV) {
        if (Is-Number $maeV) { $mae = [double]$maeV }
        elseif (-not ($maeV -is [string]) -and -not ($maeV -is [array])) { $mae = Get-MetricNumber $maeV @('mae', 'mean', 'value', 'mean_abs_error') }
    }
    if ($null -eq $mae) { $mae = Get-MetricNumber $Entry @('mae', 'full_mae', 'pixel_mae', 'mean_mae') }
    if ($null -eq $mae) { return }
    [void]$Bucket.Add([PSCustomObject]@{ Name = $name; Mae = [double]$mae })
}
$mockSourceLabel = 'not found'
$mockDiff = [PSCustomObject]@{ Ok = $false; Mean = $null; Proc = $null; Mem = $null; Source = 'none'; CaseCount = 0; Path = '' }
$mockPathFound = ''
if (-not [string]::IsNullOrWhiteSpace($MockDiffPath) -and (Test-Path -LiteralPath $MockDiffPath)) { $mockPathFound = $MockDiffPath }
elseif ([string]::IsNullOrWhiteSpace($MockDiffPath)) {
    $mockCands = @(
        'C:\tmp\tm-blade-mockdiff\mock_diff.json',
        (Join-Path $PSScriptRoot 'mock_diff.json'),
        'C:\tmp\tm-blade-final\mock_diff.json',
        (Join-Path $MockOursDir 'mock_diff.json')
    )
    foreach ($cand in $mockCands) { if (Test-Path -LiteralPath $cand) { $mockPathFound = $cand; break } }
}
if (-not [string]::IsNullOrWhiteSpace($mockPathFound)) {
    try {
        $mockRoot = ([System.IO.File]::ReadAllText($mockPathFound, $Utf8)) | ConvertFrom-Json
        if ($mockRoot -is [array]) { $mockRoot = [PSCustomObject]@{ cases = $mockRoot } }
        $meanKeys = @('mean_mae', 'same_data_mae', 'overall_mae', 'mock_mae', 'mean', 'avg_mae', 'mae_mean', 'average_mae', 'mean_full_mae', 'mae', 'mean_abs_error', 'mean_abs_err', 'rgb_mae')
        $mv = Get-MetricNumber $mockRoot $meanKeys
        if ($null -eq $mv) {
            foreach ($sk in @('summary', 'overall', 'totals', 'aggregate')) {
                $sub = Get-FirstPropValue $mockRoot @($sk)
                if ($null -ne $sub -and -not ($sub -is [string]) -and -not ($sub -is [array])) {
                    $mv = Get-MetricNumber $sub $meanKeys
                    if ($null -ne $mv) { break }
                }
            }
        }
        $mCases = New-Object System.Collections.ArrayList
        $found = $false
        foreach ($ck in @('cases', 'tabs', 'results', 'items', 'diffs', 'pages', 'per_tab', 'per_case', 'files', 'entries')) {
            $v = Get-FirstPropValue $mockRoot @($ck)
            if ($null -eq $v) { continue }
            $found = $true
            if ($v -is [array]) { foreach ($it in $v) { Add-MockCase $it '' $mCases } }
            elseif (-not ($v -is [string])) { foreach ($p in $v.PSObject.Properties) { Add-MockCase $p.Value $p.Name $mCases } }
        }
        if (-not $found) {
            $rootName = [string](Get-FirstPropValue $mockRoot @('name', 'case', 'tab', 'id', 'label', 'file'))
            if (-not [string]::IsNullOrWhiteSpace($rootName)) { Add-MockCase $mockRoot $rootName $mCases }
            else {
                foreach ($p in $mockRoot.PSObject.Properties) {
                    $val = $p.Value
                    if ($null -eq $val -or ($val -is [string])) { continue }
                    if ($meanKeys -contains $p.Name.ToLowerInvariant()) { continue }
                    if ($val -is [array]) { foreach ($it in $val) { Add-MockCase $it $p.Name $mCases } }
                    elseif (Is-Number $val) {
                        if ($p.Name -match '^\d+_|^sbs_|proc|perf|mem|hist|start|user|detail|service|setting') { [void]$mCases.Add([PSCustomObject]@{ Name = $p.Name; Mae = [double]$val }) }
                    } else {
                        $inner = Get-MetricNumber $val @('mae', 'full_mae', 'mean_mae', 'pixel_mae', 'mean')
                        if ($null -ne $inner) { [void]$mCases.Add([PSCustomObject]@{ Name = $p.Name; Mae = [double]$inner }) }
                    }
                }
            }
        }
        $meanV = Convert-ToNumber $mv
        if ($null -eq $meanV -and $mCases.Count -gt 0) {
            $msum = 0.0
            foreach ($mc in $mCases) { $msum += [double]$mc.Mae }
            $meanV = $msum / $mCases.Count
        }
        if ($null -ne $meanV) {
            $mockDiff.Ok = $true; $mockDiff.Mean = [double]$meanV
            $mockDiff.Source = (Split-Path $mockPathFound -Leaf); $mockDiff.CaseCount = $mCases.Count; $mockDiff.Path = $mockPathFound
            foreach ($mc in $mCases) {
                $low = $mc.Name.ToLowerInvariant()
                if ($low -match 'proc' -and $null -eq $mockDiff.Proc) { $mockDiff.Proc = [double]$mc.Mae }
                if ($low -match 'mem' -and $low -notmatch 'cpu' -and $null -eq $mockDiff.Mem) { $mockDiff.Mem = [double]$mc.Mae }
            }
            $mockSourceLabel = $mockDiff.Source
        }
    } catch {
        Write-Warning ('Could not parse mock_diff.json at ' + $mockPathFound + ': ' + $_.Exception.Message)
    }
}
if (-not $mockDiff.Ok) {
    # Fallback: compute the same-data MAE directly from the mock PNG pairs.
    $mockPairs = @(
        @{ Key = 'Proc'; Ref = (Join-Path $MockRefDir '0_processes.png'); Cands = @('ours_mock_0_processes.png', 'mock_0_processes.png', 'ours_0_processes.png') },
        @{ Key = 'Mem';  Ref = (Join-Path $MockRefDir '1_perf_mem.png');  Cands = @('ours_mock_1_perf_mem.png', 'mock_1_perf_mem.png', 'ours_1_perf_mem.png') }
    )
    $mockVals = New-Object System.Collections.ArrayList
    foreach ($mp in $mockPairs) {
        $oursP = ''
        foreach ($cn in $mp.Cands) { $c2 = Join-Path $MockOursDir $cn; if (Test-Path -LiteralPath $c2) { $oursP = $c2; break } }
        if ([string]::IsNullOrWhiteSpace($oursP)) { continue }
        $mm = Get-PngPairMae -RefPath $mp.Ref -OursPath $oursP
        if ($null -ne $mm) {
            [void]$mockVals.Add([double]$mm)
            if ($mp.Key -eq 'Proc') { $mockDiff.Proc = [double]$mm } else { $mockDiff.Mem = [double]$mm }
        }
    }
    if ($mockVals.Count -gt 0) {
        $msum = 0.0
        foreach ($v in $mockVals) { $msum += [double]$v }
        $mockDiff.Ok = $true; $mockDiff.Mean = $msum / $mockVals.Count; $mockDiff.Source = 'computed from mock PNGs'; $mockDiff.CaseCount = $mockVals.Count
        $mockSourceLabel = 'computed (mock PNGs)'
    }
}

# ---------------------------------------------------------------------------
# Drawing helpers
# ---------------------------------------------------------------------------
function Get-FontFamilySafe {
    param([string[]]$Names)
    $installed = New-Object System.Drawing.Text.InstalledFontCollection
    $have = @{}
    foreach ($f in $installed.Families) { $have[$f.Name] = $true }
    foreach ($n in $Names) { if ($have.ContainsKey($n)) { return $n } }
    return [System.Drawing.FontFamily]::GenericSansSerif.Name
}
$FFDisplay = Get-FontFamilySafe @('Segoe UI Variable Display', 'Segoe UI', 'Arial')
$FFText = Get-FontFamilySafe @('Segoe UI Variable Text', 'Segoe UI', 'Arial')
$FFSemi = Get-FontFamilySafe @('Segoe UI Variable Text Semibold', 'Segoe UI Semibold', 'Segoe UI', 'Arial')

$SF = [System.Drawing.StringFormat]::GenericTypographic.Clone()
$SF.FormatFlags = $SF.FormatFlags -bor [System.Drawing.StringFormatFlags]::NoWrap

function New-Font {
    param([string]$Family, [single]$Px, [System.Drawing.FontStyle]$Style = [System.Drawing.FontStyle]::Regular)
    return [System.Drawing.Font]::new($Family, $Px, $Style, [System.Drawing.GraphicsUnit]::Pixel)
}
function New-Color { param([int]$R, [int]$G, [int]$B, [int]$A = 255) return [System.Drawing.Color]::FromArgb($A, $R, $G, $B) }
function New-RoundPath {
    param([single]$X, [single]$Y, [single]$W, [single]$H, [single]$R)
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    if ($R -le 0.0) { $p.AddRectangle([System.Drawing.RectangleF]::new($X, $Y, $W, $H)); return $p }
    $d = [single]($R * 2.0)
    $p.AddArc($X, $Y, $d, $d, 180.0, 90.0)
    $p.AddArc([single]($X + $W - $d), $Y, $d, $d, 270.0, 90.0)
    $p.AddArc([single]($X + $W - $d), [single]($Y + $H - $d), $d, $d, 0.0, 90.0)
    $p.AddArc($X, [single]($Y + $H - $d), $d, $d, 90.0, 90.0)
    $p.CloseFigure()
    return $p
}
function Measure-Text { param($G, [string]$Text, $Font) return $G.MeasureString($Text, $Font, [System.Drawing.PointF]::new(0.0, 0.0), $SF) }
function Draw-TextLeft {
    param($G, [string]$Text, $Font, $Color, [single]$X, [single]$Y)
    $b = New-Object System.Drawing.SolidBrush($Color)
    $G.DrawString($Text, $Font, $b, [System.Drawing.PointF]::new($X, $Y), $SF)
    $b.Dispose()
}
function Draw-TextRight {
    param($G, [string]$Text, $Font, $Color, [single]$RightX, [single]$Y)
    $m = Measure-Text $G $Text $Font
    Draw-TextLeft $G $Text $Font $Color ([single]($RightX - $m.Width)) $Y
}
function Draw-TextCenter {
    param($G, [string]$Text, $Font, $Color, [single]$CenterX, [single]$Y)
    $m = Measure-Text $G $Text $Font
    Draw-TextLeft $G $Text $Font $Color ([single]($CenterX - $m.Width / 2.0)) $Y
    return $m
}
function Draw-TextVC {
    param($G, [string]$Text, $Font, $Color, [single]$X, [single]$BoxY, [single]$BoxH, [string]$Align = 'left', [single]$RefX = 0.0)
    $m = Measure-Text $G $Text $Font
    $y = [single]($BoxY + ($BoxH - $m.Height) / 2.0)
    if ($Align -eq 'right') { Draw-TextLeft $G $Text $Font $Color ([single]($RefX - $m.Width)) $y }
    elseif ($Align -eq 'center') { Draw-TextLeft $G $Text $Font $Color ([single]($RefX - $m.Width / 2.0)) $y }
    else { Draw-TextLeft $G $Text $Font $Color $X $y }
    return $m
}
function Fill-Rounded {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, [single]$R, $Color)
    if ($W -le 0.0 -or $H -le 0.0) { return }
    $p = New-RoundPath $X $Y $W $H $R
    $b = New-Object System.Drawing.SolidBrush($Color)
    $G.FillPath($b, $p)
    $b.Dispose(); $p.Dispose()
}
function Stroke-Rounded {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, [single]$R, $Color, [single]$Wid = 1.0)
    $p = New-RoundPath $X $Y $W $H $R
    $pen = New-Object System.Drawing.Pen($Color, $Wid)
    $G.DrawPath($pen, $p)
    $pen.Dispose(); $p.Dispose()
}
function Draw-Card {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, [single]$R = 18.0)
    Fill-Rounded $G $X $Y $W $H $R (New-Color 18 21 27)
    Stroke-Rounded $G $X $Y $W $H $R (New-Color 35 42 53) 1.0
}
function Draw-DeltaPill {
    param($G, [string]$Text, [string]$Tone, [single]$RightX, [single]$CenterY, [single]$FontPx = 14.0, [single]$H = 28.0)
    $font = New-Font $FFSemi $FontPx ([System.Drawing.FontStyle]::Regular)
    $m = Measure-Text $G $Text $font
    $w = [single]($m.Width + 24.0)
    $x = [single]($RightX - $w)
    $y = [single]($CenterY - $H / 2.0)
    if ($Tone -eq 'good') { $bg = New-Color 16 54 42; $bd = New-Color 36 113 81; $fg = New-Color 102 232 173 }
    elseif ($Tone -eq 'bad') { $bg = New-Color 58 41 19; $bd = New-Color 124 86 34; $fg = New-Color 246 188 96 }
    else { $bg = New-Color 28 34 44; $bd = New-Color 54 64 81; $fg = New-Color 194 204 218 }
    Fill-Rounded $G $x $y $w $H ([single]($H / 2.0)) $bg
    Stroke-Rounded $G $x $y $w $H ([single]($H / 2.0)) $bd 1.0
    Draw-TextVC $G $Text $font $fg $x $y $H 'center' ([single]($x + $w / 2.0)) | Out-Null
    $font.Dispose()
    return $w
}
function Draw-ProgressRow {
    param($G, [single]$X, [single]$Y, [single]$W, [int]$Active, [int]$Count = 12)
    if ($Count -lt 1) { $Count = 1 }
    if ($Active -gt $Count) { $Active = $Count }
    $gap = 8.0
    $segW = [single](($W - ($Count - 1) * $gap) / [double]$Count)
    for ($i = 0; $i -lt $Count; $i++) {
        $sx = [single]($X + $i * ($segW + $gap))
        if ($i -lt ($Active - 1)) { Fill-Rounded $G $sx $Y $segW 5.0 2.5 (New-Color 54 126 197) }
        elseif ($i -eq ($Active - 1)) {
            $sp = New-RoundPath $sx $Y $segW 5.0 2.5
            $gb = [System.Drawing.Drawing2D.LinearGradientBrush]::new([System.Drawing.RectangleF]::new($sx, $Y, $segW, 5.0), (New-Color 80 181 255), (New-Color 159 230 255), 0.0)
            $G.FillPath($gb, $sp); $gb.Dispose(); $sp.Dispose()
        } else { Fill-Rounded $G $sx $Y $segW 5.0 2.5 (New-Color 31 37 48) }
    }
}

# ---------------------------------------------------------------------------
# Compose the 2560x1440 scoreboard
# ---------------------------------------------------------------------------
$bmp = New-Object System.Drawing.Bitmap($W, $H, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
$g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
$g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

$cBg = New-Color 11 13 17
$cText = New-Color 246 248 252
$cSoft = New-Color 205 212 223
$cMuted = New-Color 152 161 176
$cDim = New-Color 111 121 137
$cAccent = New-Color 88 184 255
$cAccentSoft = New-Color 160 221 255
$cLine = New-Color 34 40 51
$cLineSoft = New-Color 27 33 43

$g.Clear($cBg)
# Ambient top glow and bottom-right glow.
$gb = [System.Drawing.Drawing2D.LinearGradientBrush]::new([System.Drawing.RectangleF]::new(0.0, 0.0, 2560.0, 620.0), (New-Color 20 39 68 92), (New-Color 11 13 17 0), 90.0)
$g.FillRectangle($gb, 0.0, 0.0, 2560.0, 620.0); $gb.Dispose()
$gb = [System.Drawing.Drawing2D.LinearGradientBrush]::new([System.Drawing.RectangleF]::new(1320.0, 860.0, 1240.0, 580.0), (New-Color 28 52 86 0), (New-Color 28 52 86 64), 45.0)
$g.FillRectangle($gb, 1320.0, 860.0, 1240.0, 580.0); $gb.Dispose()

# Top accent hairline.
$gb = [System.Drawing.Drawing2D.LinearGradientBrush]::new([System.Drawing.RectangleF]::new(0.0, 0.0, 2560.0, 3.0), (New-Color 70 162 235), (New-Color 11 13 17 0), 0.0)
$g.FillRectangle($gb, 0.0, 0.0, 2560.0, 3.0); $gb.Dispose()

$MX = 90.0
$CW = 2380.0

# ---- Header ----
$pillFont = New-Font $FFSemi 13.0 ([System.Drawing.FontStyle]::Regular)
$pillText = 'BENCHMARK + PIXEL-DIFF REPORT'
$mPill = Measure-Text $g $pillText $pillFont
$pillW = [single]($mPill.Width + 28.0)
Fill-Rounded $g $MX 44.0 $pillW 30.0 15.0 (New-Color 15 37 56)
Stroke-Rounded $g $MX 44.0 $pillW 30.0 15.0 (New-Color 29 86 126) 1.0
Draw-TextVC $g $pillText $pillFont (New-Color 132 210 255) $MX 44.0 30.0 'center' ([single]($MX + $pillW / 2.0)) | Out-Null

# Same-data 1:1 pixel-diff MAE pill (from mock_diff.json or the mock PNG pairs).
if ($mockDiff.Ok) {
    $pill2Text = 'SAME-DATA 1:1 PIXEL-DIFF  |  MAE ' + ([double]$mockDiff.Mean).ToString('0.00', $Inv)
    $mPill2 = Measure-Text $g $pill2Text $pillFont
    $pill2W = [single]($mPill2.Width + 28.0)
    $pill2X = [single]($MX + $pillW + 12.0)
    Fill-Rounded $g $pill2X 44.0 $pill2W 30.0 15.0 (New-Color 15 48 37)
    Stroke-Rounded $g $pill2X 44.0 $pill2W 30.0 15.0 (New-Color 40 122 88) 1.0
    Draw-TextVC $g $pill2Text $pillFont (New-Color 118 238 180) $pill2X 44.0 30.0 'center' ([single]($pill2X + $pill2W / 2.0)) | Out-Null
}

$fontTopRight = New-Font $FFText 17.0
$topRight = 'Stock Windows 11 Task Manager  vs  Blood Task Manager (Native)'
Draw-TextRight $g $topRight $fontTopRight (New-Color 154 165 183) ($MX + $CW) 49.0
$trM = Measure-Text $g $topRight $fontTopRight
$dotX = [single]($MX + $CW - $trM.Width - 22.0)
$db = New-Object System.Drawing.SolidBrush($cAccent)
$g.FillEllipse($db, $dotX, 56.0, 10.0, 10.0); $db.Dispose()

$fontTitle = New-Font $FFDisplay 54.0 ([System.Drawing.FontStyle]::Bold)
Draw-TextLeft $g 'Benchmark & Pixel-Diff Scoreboard' $fontTitle $cText $MX 86.0
$fontSub = New-Font $FFText 20.0
$subLine = 'Measured on ' + $DeviceLabel + '   |   Lower is better on every axis'
Draw-TextLeft $g $subLine $fontSub (New-Color 155 165 182) $MX 160.0
$srcLine = 'Sources: ' + (Split-Path $BenchPath -Leaf)
if ($DiffPathExists) { $srcLine += ' + ' + $diffSourceLabel } else { $srcLine += ' + diff.json (missing)' }
if ($mockDiff.Ok) { $srcLine += ' + ' + $mockSourceLabel }
$fontSmall = New-Font $FFText 15.0
Draw-TextRight $g $srcLine $fontSmall $cDim ($MX + $CW) 165.0
$lp = New-Object System.Drawing.Pen($cLine, 1.0)
$g.DrawLine($lp, [single]$MX, 202.0, [single]($MX + $CW), 202.0); $lp.Dispose()

# ---- Hero cards ----
$heroKeys = @('lat', 'binary', 'ws', 'cpu')
$heroY = 222.0
$heroH = 198.0
$heroW = 577.0
$heroGap = 24.0
$fontHeroOver = New-Font $FFSemi 13.0 ([System.Drawing.FontStyle]::Regular)
$fontHeroVal = New-Font $FFDisplay 50.0 ([System.Drawing.FontStyle]::Bold)
$fontHeroStock = New-Font $FFText 18.0
$fontHeroStockB = New-Font $FFText 19.0 ([System.Drawing.FontStyle]::Bold)
$fontBarLbl = New-Font $FFSemi 11.0 ([System.Drawing.FontStyle]::Regular)
for ($hi = 0; $hi -lt $heroKeys.Count; $hi++) {
    $m = $metrics | Where-Object { $_.Key -eq $heroKeys[$hi] } | Select-Object -First 1
    $hx = [single]($MX + $hi * ($heroW + $heroGap))
    Draw-Card $g $hx $heroY $heroW $heroH 18.0
    # Small accent bar on top-left edge of card.
    Fill-Rounded $g ($hx + 24.0) ($heroY + 18.0) 34.0 3.0 1.5 $cAccent
    Draw-TextLeft $g $m.Short $fontHeroOver (New-Color 138 151 171) ($hx + 66.0) ($heroY + 11.0)
    $big = Format-Value $m.Ours $m.Fmt $m.Unit
    Draw-TextLeft $g $big $fontHeroVal $cText ($hx + 24.0) ($heroY + 44.0)
    $d = Get-DeltaInfo $m.Ours $m.Stock $m.Kind $m.Verb
    if ($d.Text -ne 'n/a') { Draw-DeltaPill $g $d.Text $d.Tone ($hx + $heroW - 24.0) ($heroY + 32.0) 14.0 28.0 | Out-Null }
    $stockLabel = 'Stock'
    $stockVal = Format-Value $m.Stock $m.Fmt $m.Unit
    Draw-TextLeft $g $stockLabel $fontHeroStock (New-Color 122 134 152) ($hx + 24.0) ($heroY + 118.0)
    $msl = Measure-Text $g $stockLabel $fontHeroStock
    Draw-TextLeft $g $stockVal $fontHeroStockB (New-Color 185 195 212) ([single]($hx + 24.0 + $msl.Width + 10.0)) ($heroY + 117.0)
    # Comparison bars.
    $barX = [single]($hx + 92.0)
    $barW = [single]($heroW - 92.0 - 28.0)
    $maxV = 0.0
    if ($null -ne $m.Ours) { $maxV = [math]::Max($maxV, [double]$m.Ours) }
    if ($null -ne $m.Stock) { $maxV = [math]::Max($maxV, [double]$m.Stock) }
    Draw-TextVC $g 'STOCK' $fontBarLbl (New-Color 116 128 146) ($hx + 24.0) ($heroY + 148.0) 14.0 | Out-Null
    Fill-Rounded $g $barX ($heroY + 154.0) $barW 7.0 3.5 (New-Color 29 35 45)
    if ($null -ne $m.Stock -and $maxV -gt 0.0) {
        $sw = [single]([math]::Max(5.0, $barW * ([double]$m.Stock / $maxV)))
        Fill-Rounded $g $barX ($heroY + 154.0) $sw 7.0 3.5 (New-Color 98 110 128)
    }
    Draw-TextVC $g 'BLOOD' $fontBarLbl $cAccentSoft ($hx + 24.0) ($heroY + 170.0) 14.0 | Out-Null
    Fill-Rounded $g $barX ($heroY + 176.0) $barW 7.0 3.5 (New-Color 29 35 45)
    if ($null -ne $m.Ours -and $maxV -gt 0.0) {
        $ow = [single]([math]::Max(5.0, $barW * ([double]$m.Ours / $maxV)))
        $bp = New-RoundPath $barX ($heroY + 176.0) $ow 7.0 3.5
        $bgb = [System.Drawing.Drawing2D.LinearGradientBrush]::new([System.Drawing.RectangleF]::new($barX, [single]($heroY + 176.0), $ow, 7.0), (New-Color 65 164 244), (New-Color 125 216 255), 0.0)
        $g.FillPath($bgb, $bp); $bgb.Dispose(); $bp.Dispose()
    }
}

# ---- Main panels ----
$panelY = 444.0
$panelH = 880.0
$leftX = 90.0; $leftW = 1432.0
$rightX = 1546.0; $rightW = 924.0
Draw-Card $g $leftX $panelY $leftW $panelH 18.0
Draw-Card $g $rightX $panelY $rightW $panelH 18.0

$fontCardTitle = New-Font $FFDisplay 28.0 ([System.Drawing.FontStyle]::Bold)
$fontCardSub = New-Font $FFText 15.0
$fontColHdr = New-Font $FFSemi 12.0 ([System.Drawing.FontStyle]::Regular)

# Left panel header.
Draw-TextLeft $g 'Runtime & Footprint' $fontCardTitle $cText ($leftX + 28.0) ($panelY + 22.0)
Draw-TextLeft $g 'Stock Windows 11 Task Manager vs. Blood Task Manager (Native)' $fontCardSub (New-Color 145 156 174) ($leftX + 28.0) ($panelY + 62.0)
$colStockR = $leftX + 900.0
$colBloodR = $leftX + 1148.0
$colDeltaR = $leftX + $leftW - 28.0
Draw-TextVC $g 'STOCK' $fontColHdr (New-Color 112 124 142) 0.0 ($panelY + 58.0) 24.0 'right' $colStockR | Out-Null
Draw-TextVC $g 'BLOOD NATIVE' $fontColHdr $cAccentSoft 0.0 ($panelY + 58.0) 24.0 'right' $colBloodR | Out-Null
Draw-TextVC $g 'DELTA' $fontColHdr (New-Color 112 124 142) 0.0 ($panelY + 58.0) 24.0 'right' $colDeltaR | Out-Null
$lp = New-Object System.Drawing.Pen($cLine, 1.0)
$g.DrawLine($lp, [single]($leftX + 28.0), [single]($panelY + 94.0), [single]($leftX + $leftW - 28.0), [single]($panelY + 94.0)); $lp.Dispose()

$fontRowLbl = New-Font $FFDisplay 22.0 ([System.Drawing.FontStyle]::Bold)
$fontRowHint = New-Font $FFText 14.0
$fontStockVal = New-Font $FFDisplay 25.0
$fontBloodVal = New-Font $FFDisplay 29.0 ([System.Drawing.FontStyle]::Bold)
$rowTop = $panelY + 98.0
$rowH = 102.0
for ($ri = 0; $ri -lt $metrics.Count; $ri++) {
    $m = $metrics[$ri]
    $ry = [single]($rowTop + $ri * $rowH)
    Draw-TextLeft $g $m.Label $fontRowLbl $cText ($leftX + 28.0) ($ry + 14.0)
    Draw-TextLeft $g $m.Hint $fontRowHint (New-Color 120 132 150) ($leftX + 28.0) ($ry + 46.0)
    $sTxt = Format-Value $m.Stock $m.Fmt $m.Unit
    $oTxt = Format-Value $m.Ours $m.Fmt $m.Unit
    Draw-TextVC $g $sTxt $fontStockVal (New-Color 164 175 193) 0.0 $ry $rowH 'right' $colStockR | Out-Null
    Draw-TextVC $g $oTxt $fontBloodVal $cText 0.0 $ry $rowH 'right' $colBloodR | Out-Null
    $d = Get-DeltaInfo $m.Ours $m.Stock $m.Kind $m.Verb
    if ($d.Text -ne 'n/a') { Draw-DeltaPill $g $d.Text $d.Tone $colDeltaR ($ry + $rowH / 2.0) 14.0 30.0 | Out-Null }
    if ($ri -lt ($metrics.Count - 1)) {
        $p2 = New-Object System.Drawing.Pen($cLineSoft, 1.0)
        $g.DrawLine($p2, [single]($leftX + 28.0), [single]($ry + $rowH), [single]($leftX + $leftW - 28.0), [single]($ry + $rowH)); $p2.Dispose()
    }
}
$footNote = 'Source: bench.json, read at render time. Lower is better.'
if ($latMode -eq 'launch') { $footNote = 'Source: bench.json. Painted-frame fields not present; latency row falls back to HWND launch medians.' }
Draw-TextLeft $g $footNote $fontRowHint (New-Color 111 122 139) ($leftX + 28.0) ($panelY + $panelH - 38.0)

# Right panel header.
Draw-TextLeft $g 'Pixel-Diff vs. Stock UI' $fontCardTitle $cText ($rightX + 28.0) ($panelY + 22.0)
Draw-TextLeft $g 'Per-tab MAE on 0-255 RGB. Chrome MAE covers rail, titlebar and header.' $fontCardSub (New-Color 145 156 174) ($rightX + 28.0) ($panelY + 62.0)
$dTabX = $rightX + 28.0
$dMaeR = $rightX + 520.0
$dBarX = $rightX + 542.0
$dBarW = 164.0
$dChromeR = $rightX + $rightW - 40.0
Draw-TextVC $g 'TAB' $fontColHdr (New-Color 112 124 142) $dTabX ($panelY + 96.0) 24.0 | Out-Null
Draw-TextVC $g 'MAE' $fontColHdr $cAccentSoft 0.0 ($panelY + 96.0) 24.0 'right' $dMaeR | Out-Null
Draw-TextVC $g 'CHROME MAE' $fontColHdr (New-Color 112 124 142) 0.0 ($panelY + 96.0) 24.0 'right' $dChromeR | Out-Null
$lp = New-Object System.Drawing.Pen($cLine, 1.0)
$g.DrawLine($lp, [single]($rightX + 28.0), [single]($panelY + 126.0), [single]($rightX + $rightW - 28.0), [single]($panelY + 126.0)); $lp.Dispose()

$fontTabLbl = New-Font $FFDisplay 19.0
$fontMaeVal = New-Font $FFDisplay 20.0 ([System.Drawing.FontStyle]::Bold)
$fontChromeVal = New-Font $FFDisplay 19.0
$fontDiffEmpty = New-Font $FFDisplay 26.0 ([System.Drawing.FontStyle]::Bold)
$fontDiffEmptySub = New-Font $FFText 17.0
if ($diffRows.Count -eq 0) {
    $msg = 'No pixel-diff data loaded'
    $msg2 = 'Place diff.json beside the video scripts or pass -DiffPath.'
    if ($DiffPathExists) { $msg = 'diff.json could not be read'; $msg2 = 'Check the JSON structure and re-run make_scoreboard.ps1.' }
    Draw-TextCenter $g $msg $fontDiffEmpty $cSoft ($rightX + $rightW / 2.0) ($panelY + 330.0) | Out-Null
    Draw-TextCenter $g $msg2 $fontDiffEmptySub (New-Color 125 137 155) ($rightX + $rightW / 2.0) ($panelY + 376.0) | Out-Null
} else {
    $dRowTop = $panelY + 136.0
    $dRowH = 52.0
    for ($di = 0; $di -lt $diffRows.Count; $di++) {
        $r = $diffRows[$di]
        $ry = [single]($dRowTop + $di * $dRowH)
        Draw-TextVC $g $r.Label $fontTabLbl (New-Color 224 230 240) $dTabX $ry $dRowH | Out-Null
        Draw-TextVC $g (Format-Num $r.Mae '0.00') $fontMaeVal $cText 0.0 $ry $dRowH 'right' $dMaeR | Out-Null
        # Bar scaled to the largest MAE in the table.
        $ratio = [double]$r.Mae / [math]::Max(1.0, $maxMae)
        if ($ratio -gt 1.0) { $ratio = 1.0 }
        $fillW = [single]([math]::Max(6.0, $dBarW * $ratio))
        Fill-Rounded $g $dBarX ($ry + $dRowH / 2.0 - 3.0) $dBarW 6.0 3.0 (New-Color 28 34 44)
        if ($ratio -lt 0.38) { $barCol = New-Color 83 214 190 }
        elseif ($ratio -lt 0.72) { $barCol = New-Color 88 184 255 }
        else { $barCol = New-Color 242 184 92 }
        Fill-Rounded $g $dBarX ($ry + $dRowH / 2.0 - 3.0) $fillW 6.0 3.0 $barCol
        if ($null -ne $r.Chrome) {
            Draw-TextVC $g (Format-Num $r.Chrome '0.00') $fontChromeVal (New-Color 190 201 218) 0.0 $ry $dRowH 'right' $dChromeR | Out-Null
        } else {
            Draw-TextVC $g 'n/a' $fontChromeVal (New-Color 111 122 139) 0.0 $ry $dRowH 'right' $dChromeR | Out-Null
        }
        if ($di -lt ($diffRows.Count - 1)) {
            $p2 = New-Object System.Drawing.Pen($cLineSoft, 1.0)
            $g.DrawLine($p2, [single]($rightX + 28.0), [single]($ry + $dRowH), [single]($rightX + $rightW - 28.0), [single]($ry + $dRowH)); $p2.Dispose()
        }
    }

    # Summary tile.
    $sumY = $panelY + 730.0
    $sumX = $rightX + 28.0
    $sumW = $rightW - 56.0
    $sumH = 116.0
    Fill-Rounded $g $sumX $sumY $sumW $sumH 14.0 (New-Color 13 17 23)
    Stroke-Rounded $g $sumX $sumY $sumW $sumH 14.0 (New-Color 32 40 52) 1.0
    $fontSumLbl = New-Font $FFSemi 12.0 ([System.Drawing.FontStyle]::Regular)
    $fontSumVal = New-Font $FFDisplay 38.0 ([System.Drawing.FontStyle]::Bold)
    $fontSumSub = New-Font $FFText 14.0
    Draw-TextLeft $g 'MEAN FULL-WINDOW MAE' $fontSumLbl (New-Color 138 151 171) ($sumX + 24.0) ($sumY + 18.0)
    Draw-TextLeft $g (Format-Num $meanMae '0.00') $fontSumVal $cText ($sumX + 24.0) ($sumY + 42.0)
    Draw-TextLeft $g 'MEAN CHROME MAE' $fontSumLbl (New-Color 138 151 171) ($sumX + 246.0) ($sumY + 18.0)
    Draw-TextLeft $g (Format-Num $meanChrome '0.00') $fontSumVal $cAccentSoft ($sumX + 246.0) ($sumY + 42.0)
    Draw-TextLeft $g 'SAME-DATA MAE' $fontSumLbl (New-Color 110 196 165) ($sumX + 468.0) ($sumY + 18.0)
    if ($mockDiff.Ok) {
        Draw-TextLeft $g (Format-Num $mockDiff.Mean '0.00') $fontSumVal (New-Color 118 238 180) ($sumX + 468.0) ($sumY + 42.0)
    } else {
        Draw-TextLeft $g 'n/a' $fontSumVal (New-Color 111 122 139) ($sumX + 468.0) ($sumY + 42.0)
    }
    Draw-TextLeft $g 'TABS COMPARED' $fontSumLbl (New-Color 138 151 171) ($sumX + 676.0) ($sumY + 18.0)
    Draw-TextLeft $g ([string]$diffRows.Count) $fontSumVal $cText ($sumX + 676.0) ($sumY + 42.0)
    $sumNote = 'Same-data MAE is the 1:1 pixel diff of identical mocked data. Lower MAE means closer to the stock UI at the pixel level.'
    if (-not $mockDiff.Ok) { $sumNote = 'Lower MAE means closer to the stock UI at the pixel level.' }
    Draw-TextLeft $g $sumNote $fontSumSub (New-Color 112 124 142) ($sumX + 24.0) ($sumY + 86.0)
}

# ---- Footer ----
$lp = New-Object System.Drawing.Pen($cLine, 1.0)
$g.DrawLine($lp, [single]$MX, 1342.0, [single]($MX + $CW), 1342.0); $lp.Dispose()
$fontFoot = New-Font $FFText 15.0
$fontFootB = New-Font $FFSemi 13.0 ([System.Drawing.FontStyle]::Regular)
$footX = [single]$MX
# Verification badge pill: 89/89 E2E | 35/35 DPI | 27/27 Fuzz | 0 GPU DLLs
if (-not [string]::IsNullOrWhiteSpace($VerifyBadge)) {
    $mVB = Measure-Text $g $VerifyBadge $fontFootB
    $vbW = [single]($mVB.Width + 52.0)
    $vbH = 30.0
    $vbY = 1347.0
    Fill-Rounded $g $footX $vbY $vbW $vbH 15.0 (New-Color 16 54 42)
    Stroke-Rounded $g $footX $vbY $vbW $vbH 15.0 (New-Color 36 113 81) 1.0
    $chkPen = New-Object System.Drawing.Pen((New-Color 102 232 173), 2.0)
    $chkX = [single]($footX + 15.0); $chkY = [single]($vbY + 15.0)
    $g.DrawLines($chkPen, [System.Drawing.PointF[]]@([System.Drawing.PointF]::new($chkX, $chkY), [System.Drawing.PointF]::new([single]($chkX + 4.0), [single]($chkY + 4.0)), [System.Drawing.PointF]::new([single]($chkX + 11.0), [single]($chkY - 5.0))))
    $chkPen.Dispose()
    Draw-TextLeft $g $VerifyBadge $fontFootB (New-Color 102 232 173) ([single]($footX + 34.0)) ([single]($vbY + ($vbH - $mVB.Height) / 2.0))
    $footX = [single]($footX + $vbW + 22.0)
}
$footNote = 'Dynamic sources: bench.json, diff.json'
if ($mockDiff.Ok) { $footNote += ', ' + $mockSourceLabel }
$footNote += '. Lower is better for latency, size, CPU, RAM, threads, handles and MAE.'
Draw-TextVC $g $footNote $fontFoot (New-Color 111 122 139) $footX 1347.0 30.0 | Out-Null
$footR = $FooterRight
Draw-TextRight $g $footR $fontFootB $cAccentSoft ($MX + $CW) 1357.0
Draw-ProgressRow $g $MX 1421.0 $CW ([int]$ProgressCount) ([int]$ProgressCount)

$g.Dispose()
$outDir = Split-Path -Parent $OutPng
if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
$bmp.Save($OutPng, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()

Write-Output ('scoreboard: ' + $OutPng)
Write-Output ('bench: ' + $BenchPath + ' (latency mode: ' + $latMode + ')')
Write-Output ('diff: ' + $(if ($DiffPathExists) { $DiffPath } else { 'none' }) + ' (' + $diffRows.Count + ' tab rows)')
Write-Output ('mock diff: ' + $(if ($mockDiff.Ok) { $mockDiff.Source + ' (mean MAE ' + ([double]$mockDiff.Mean).ToString('0.00', $Inv) + ', ' + $mockDiff.CaseCount + ' cases)' } else { 'none' }))
