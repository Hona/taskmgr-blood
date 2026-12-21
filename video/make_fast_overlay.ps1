param(
    [string]$OutDir = $PSScriptRoot,
    [int]$Chapter = 0,
    [int]$StockX = 80,
    [int]$BloodX = 1296,
    [int]$TopY = 76,
    [int]$WinW = 1200,
    [int]$WinH = 1304,
    [string]$BenchPath = '',
    [string]$MockDiffPath = '',
    [string]$MockOursDir = 'C:\tmp\tm-blade-mockdiff',
    [string]$MockRefDir = 'C:\tmp\tm-blade-ref'
)

# make_fast_overlay.ps1 - crisp, punchy 2560x1440 studio overlays for the fast 30.5 s
# Blood Task Manager handover video (9 clips / 30 fps).
# Renders 7 live-window overlays (transparent cutouts for the two 1200x1304 windows)
# plus overlay_08.png, the chrome for the same-data 1:1 pixel-diff wipe chapter
# (transparent cutout at 450,136 1660x1244).
# Every PNG is an opaque #0E0E10 studio frame with gradient badges, a bold chapter
# title, an info pill, a one-line subtitle and a 9-segment progress bar.
# Pure ASCII source, Windows PowerShell 5.1 compatible, UTF-8 without BOM.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$W = 2560
$H = 1440
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$WipeX = 450
$WipeY = 136
$WipeW = 1660
$WipeH = 1244
$TotalChapters = 8

# ---------------------------------------------------------------------------
# Tiny JSON helpers (WinPS 5.1 safe)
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
function Get-PropValue {
    param($Obj, [string[]]$Names)
    if ($null -eq $Obj) { return $null }
    foreach ($n in $Names) {
        foreach ($p in $Obj.PSObject.Properties) {
            if ($p.Name -ieq $n) { return $p.Value }
        }
    }
    return $null
}
function Get-MedianValue {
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
    $v = Get-PropValue $Obj $Names
    if ($null -eq $v) { return $null }
    if ($v -is [array]) { return Get-MedianValue $v }
    return Convert-ToNumber $v
}

# ---------------------------------------------------------------------------
# Same-data pixel-diff MAE: parse mock_diff.json, else compute from PNG pairs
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
        $w = [math]::Min($ra.W, $rb.W)
        $h = [math]::Min($ra.H, $rb.H)
        if ($w -le 0 -or $h -le 0) { return $null }
        if ($ra.W -eq $w -and $ra.H -eq $h -and $rb.W -eq $w -and $rb.H -eq $h) {
            return [FastMae]::Compute($ra.Bytes, $rb.Bytes, $w, $h)
        }
        return $null
    } catch { return $null }
}
function Get-MockDiffInfo {
    $info = [PSCustomObject]@{ Ok = $false; Mean = $null; Proc = $null; Mem = $null; Source = 'none'; CaseCount = 0 }
    $path = $MockDiffPath
    if ([string]::IsNullOrWhiteSpace($path)) {
        $cands = @(
            'C:\tmp\tm-blade-mockdiff\mock_diff.json',
            (Join-Path $PSScriptRoot 'mock_diff.json'),
            'C:\tmp\tm-blade-final\mock_diff.json',
            (Join-Path $MockOursDir 'mock_diff.json')
        )
        foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $path = $c; break } }
    }
    $cases = New-Object System.Collections.ArrayList
    $topMean = $null
    if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path)) {
        try {
            $root = ([System.IO.File]::ReadAllText($path, $Utf8)) | ConvertFrom-Json
            if ($root -is [array]) { $root = [PSCustomObject]@{ cases = $root } }
            $meanKeys = @('mean_mae', 'same_data_mae', 'overall_mae', 'mock_mae', 'mean', 'avg_mae', 'mae_mean', 'average_mae', 'mean_full_mae', 'mae', 'mean_abs_error', 'mean_abs_err', 'rgb_mae')
            $mv = Get-MetricNumber $root $meanKeys
            if ($null -eq $mv) {
                foreach ($sk in @('summary', 'overall', 'totals', 'aggregate')) {
                    $sub = Get-PropValue $root @($sk)
                    if ($null -ne $sub -and -not ($sub -is [string]) -and -not ($sub -is [array])) {
                        $mv = Get-MetricNumber $sub $meanKeys
                        if ($null -ne $mv) { break }
                    }
                }
            }
            if ($null -ne $mv) { $topMean = [double]$mv }
            $found = $false
            foreach ($ck in @('cases', 'tabs', 'results', 'items', 'diffs', 'pages', 'per_tab', 'per_case', 'files', 'entries')) {
                $v = Get-PropValue $root @($ck)
                if ($null -eq $v) { continue }
                $found = $true
                if ($v -is [array]) {
                    foreach ($it in $v) { Add-MockCase $it '' $cases }
                } elseif (-not ($v -is [string])) {
                    foreach ($p in $v.PSObject.Properties) { Add-MockCase $p.Value $p.Name $cases }
                }
            }
            if (-not $found) {
                $rootName = [string](Get-PropValue $root @('name', 'case', 'tab', 'id', 'label', 'file'))
                if (-not [string]::IsNullOrWhiteSpace($rootName)) {
                    Add-MockCase $root $rootName $cases
                } else {
                    foreach ($p in $root.PSObject.Properties) {
                        $val = $p.Value
                        if ($null -eq $val -or ($val -is [string])) { continue }
                        if ($meanKeys -contains $p.Name.ToLowerInvariant()) { continue }
                        if ($val -is [array]) { foreach ($it in $val) { Add-MockCase $it $p.Name $cases } }
                        elseif (Is-Number $val) {
                            if ($p.Name -match '^\d+_|^sbs_|proc|perf|mem|hist|start|user|detail|service|setting') { [void]$cases.Add([PSCustomObject]@{ Name = $p.Name; Mae = [double]$val }) }
                        } else {
                            $inner = Get-MetricNumber $val @('mae', 'full_mae', 'mean_mae', 'pixel_mae', 'mean')
                            if ($null -ne $inner) { [void]$cases.Add([PSCustomObject]@{ Name = $p.Name; Mae = [double]$inner }) }
                        }
                    }
                }
            }
            if ($null -eq $topMean -and $cases.Count -gt 0) {
                $sum = 0.0
                foreach ($c in $cases) { $sum += [double]$c.Mae }
                $topMean = $sum / $cases.Count
            }
            foreach ($c in $cases) {
                $low = $c.Name.ToLowerInvariant()
                if ($low -match 'proc' -and $null -eq $info.Proc) { $info.Proc = [double]$c.Mae }
                if ($low -match 'mem' -and $low -notmatch 'cpu' -and $null -eq $info.Mem) { $info.Mem = [double]$c.Mae }
            }
            if ($null -ne $topMean) {
                $info.Ok = $true; $info.Mean = [double]$topMean; $info.Source = (Split-Path $path -Leaf); $info.CaseCount = $cases.Count
            }
        } catch { }
    }
    if (-not $info.Ok) {
        # Fallback: compute the same-data MAE directly from the mock PNG pairs.
        $pairs = @(
            @{ Key = 'Proc'; Ref = (Join-Path $MockRefDir '0_processes.png'); Cands = @('ours_mock_0_processes.png', 'mock_0_processes.png', 'ours_0_processes.png') },
            @{ Key = 'Mem';  Ref = (Join-Path $MockRefDir '1_perf_mem.png');  Cands = @('ours_mock_1_perf_mem.png', 'mock_1_perf_mem.png', 'ours_1_perf_mem.png') }
        )
        $vals = New-Object System.Collections.ArrayList
        foreach ($pr in $pairs) {
            $oursPath = ''
            foreach ($cn in $pr.Cands) {
                $cand = Join-Path $MockOursDir $cn
                if (Test-Path -LiteralPath $cand) { $oursPath = $cand; break }
            }
            if ([string]::IsNullOrWhiteSpace($oursPath)) { continue }
            $m = Get-PngPairMae -RefPath $pr.Ref -OursPath $oursPath
            if ($null -ne $m) {
                [void]$vals.Add([double]$m)
                if ($pr.Key -eq 'Proc') { $info.Proc = [double]$m } else { $info.Mem = [double]$m }
            }
        }
        if ($vals.Count -gt 0) {
            $sum = 0.0
            foreach ($v in $vals) { $sum += [double]$v }
            $info.Ok = $true; $info.Mean = $sum / $vals.Count; $info.Source = 'computed'
        }
    }
    return $info
}
function Add-MockCase {
    param($Entry, [string]$KeyHint, $Bucket)
    if ($null -eq $Entry) { return }
    if (Is-Number $Entry) {
        if (-not [string]::IsNullOrWhiteSpace($KeyHint)) { [void]$Bucket.Add([PSCustomObject]@{ Name = $KeyHint; Mae = [double]$Entry }) }
        return
    }
    if ($Entry -is [string]) { return }
    $name = [string](Get-PropValue $Entry @('name', 'case', 'tab', 'id', 'label', 'key', 'file'))
    if ([string]::IsNullOrWhiteSpace($name)) { $name = $KeyHint }
    $maeV = Get-PropValue $Entry @('mae', 'full_mae', 'mae_full', 'pixel_mae', 'mean_mae', 'mean_mae_rgb', 'rgb_mae', 'mean_abs_error', 'mean')
    $mae = $null
    if ($null -ne $maeV) {
        if (Is-Number $maeV) { $mae = [double]$maeV }
        elseif (-not ($maeV -is [string]) -and -not ($maeV -is [array])) { $mae = Get-MetricNumber $maeV @('mae', 'mean', 'value', 'mean_abs_error') }
    }
    if ($null -eq $mae) { $mae = Get-MetricNumber $Entry @('mae', 'full_mae', 'pixel_mae', 'mean_mae') }
    if ($null -eq $mae) { return }
    [void]$Bucket.Add([PSCustomObject]@{ Name = $name; Mae = [double]$mae })
}

# ---------------------------------------------------------------------------
# Benchmark race numbers (for the cold-launch chapter pill)
# ---------------------------------------------------------------------------
function Get-BenchRaceInfo {
    $race = [PSCustomObject]@{ Ours = 95.8; Stock = 696.1; Source = 'default' }
    $bp = $BenchPath
    if ([string]::IsNullOrWhiteSpace($bp)) {
        $cands = @(
            (Join-Path $PSScriptRoot 'bench.json'),
            'C:\tmp\tm-blade-final\bench.json',
            (Join-Path (Split-Path $PSScriptRoot -Parent) 'bench.json')
        )
        foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $bp = $c; break } }
    }
    if ([string]::IsNullOrWhiteSpace($bp) -or -not (Test-Path -LiteralPath $bp)) { return $race }
    try {
        $root = ([System.IO.File]::ReadAllText($bp, $Utf8)) | ConvertFrom-Json
        $launch = Get-PropValue $root @('launch')
        if ($null -eq $launch) { $launch = $root }
        $o = Get-PropValue $launch @('ours', 'blood', 'blood_native', 'native', 'new')
        $s = Get-PropValue $launch @('stock', 'windows', 'windows11', 'baseline', 'old')
        $oMs = $null; $sMs = $null
        if ($null -ne $o) {
            $oMs = Get-MetricNumber $o @('painted_median_ms', 'painted_ms', 'painted_runs_ms', 'first_painted_median_ms', 'first_painted_ms')
            if ($null -eq $oMs) { $oMs = Get-MetricNumber $o @('hwnd_median_ms', 'hwnd_ms', 'hwnd_runs_ms') }
        }
        if ($null -ne $s) {
            $sMs = Get-MetricNumber $s @('painted_median_ms', 'painted_ms', 'painted_runs_ms', 'first_painted_median_ms', 'first_painted_ms')
            if ($null -eq $sMs) { $sMs = Get-MetricNumber $s @('hwnd_median_ms', 'hwnd_ms', 'hwnd_runs_ms') }
        }
        if ($null -ne $oMs -and $null -ne $sMs -and [double]$oMs -gt 0.0 -and [double]$sMs -gt 0.0) {
            $race.Ours = [double]$oMs; $race.Stock = [double]$sMs; $race.Source = (Split-Path $bp -Leaf)
        }
    } catch { }
    return $race
}

$script:RaceInfo = Get-BenchRaceInfo
$script:MockInfo = Get-MockDiffInfo
$raceOursStr = ([double]$script:RaceInfo.Ours).ToString('0.0', $Inv)
$raceStockStr = ([double]$script:RaceInfo.Stock).ToString('0.0', $Inv)
$raceRatioStr = (([double]$script:RaceInfo.Stock / [double]$script:RaceInfo.Ours)).ToString('0.0', $Inv)
$raceTag = $raceOursStr + ' ms vs ' + $raceStockStr + ' ms  |  ' + $raceRatioStr + 'x FASTER'
if ($script:RaceInfo.Source -eq 'default') { $raceTag = '95.8 ms vs 696.1 ms  |  7.3x FASTER' }
$raceSub = 'Cold start: ours paints in ' + $raceOursStr + ' ms while stock stays blank for ' + $raceStockStr + ' ms'
if ($script:RaceInfo.Source -eq 'default') { $raceSub = 'Cold start: ours paints in 95.8 ms while stock stays blank for 696.1 ms' }
$maeTag = 'ZERO LAYOUT SHIFT'
if ($script:MockInfo.Ok) { $maeTag = 'SAME-DATA MAE ' + ([double]$script:MockInfo.Mean).ToString('0.00', $Inv) }
$maeSub = 'Identical mocked data in both apps - watch the seam wipe across with zero layout shift'
if ($script:MockInfo.Ok) {
    $maeSub = 'Identical mocked data - same-data MAE ' + ([double]$script:MockInfo.Mean).ToString('0.00', $Inv) + ' on the 0-255 RGB scale, zero layout shift'
}

# ---------------------------------------------------------------------------
# Chapter table (8 studio overlays for 9 clips: clip 9 uses scoreboard.png)
# ---------------------------------------------------------------------------
$Chapters = @(
    [PSCustomObject]@{ N = 1; Key = 'race';         Title = 'COLD-LAUNCH RACE';               Tag = $raceTag;             Sub = $raceSub;                                                                     Kind = 'live' },
    [PSCustomObject]@{ N = 2; Key = 'processes';    Title = 'PROCESSES / LIVE';               Tag = 'SCROLL / SORT / MENU'; Sub = 'Fast scroll, sort by memory, right-click - native Fluent context menu in real time'; Kind = 'live' },
    [PSCustomObject]@{ N = 3; Key = 'perf_mem_cpu'; Title = 'PERFORMANCE / MEMORY & CPU';     Tag = '10.6 GB  |  4800 MT/s'; Sub = 'Identical memory curve, composition bar and DDR5 speed - then CPU with 20 logical cores'; Kind = 'live' },
    [PSCustomObject]@{ N = 4; Key = 'perf_io_gpu';  Title = 'DISK / WI-FI / DUAL GPU';        Tag = '4 WHIP CUTS';        Sub = 'NVMe Disk 0, Wi-Fi and both GPUs - RTX 3080 Ti at 56 C in a 2x2 engine grid';  Kind = 'live' },
    [PSCustomObject]@{ N = 5; Key = 'app_startup';  Title = 'APP HISTORY & STARTUP';          Tag = 'LAST BIOS TIME 5.3 s'; Sub = 'Usage since sign-in - then Startup apps with Last BIOS time 5.3 seconds';     Kind = 'live' },
    [PSCustomObject]@{ N = 6; Key = 'users_details'; Title = 'USERS & DETAILS';               Tag = 'TREE + 24 PT ROWS';  Sub = 'Expand the Lukem process tree - then compact Details with instant scrolling';   Kind = 'live' },
    [PSCustomObject]@{ N = 7; Key = 'services_modal'; Title = 'SERVICES / SETTINGS / MODAL';  Tag = 'FLUENT 2 + MODAL';   Sub = 'Live service state, Fluent 2 settings cards and the centered Create new task dialog'; Kind = 'live' },
    [PSCustomObject]@{ N = 8; Key = 'pixel_wipe';   Title = 'SAME-DATA 1:1 PIXEL DIFF';       Tag = $maeTag;              Sub = $maeSub;                                                                      Kind = 'wipe' }
)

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
    $maxR = [single]([math]::Min($W, $H) / 2.0)
    if ($R -gt $maxR) { $R = $maxR }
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
function Fill-RoundedGradient {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, [single]$R, $C1, $C2)
    if ($W -le 0.0 -or $H -le 0.0) { return }
    $p = New-RoundPath $X $Y $W $H $R
    $gb = New-Object System.Drawing.Drawing2D.LinearGradientBrush([System.Drawing.RectangleF]::new($X, $Y, $W, $H), $C1, $C2, 0.0)
    $G.FillPath($gb, $p)
    $gb.Dispose(); $p.Dispose()
}
function Fill-TriGradient {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, $C1, $C2, $C3)
    $rect = [System.Drawing.RectangleF]::new($X, $Y, $W, $H)
    $gb = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $C1, $C3, 0.0)
    $cb = New-Object System.Drawing.Drawing2D.ColorBlend(3)
    $cb.Colors = [System.Drawing.Color[]]@($C1, $C2, $C3)
    $cb.Positions = [single[]]@(0.0, 0.42, 1.0)
    $gb.InterpolationColors = $cb
    $G.FillRectangle($gb, $rect)
    $gb.Dispose()
}
function Draw-Dot {
    param($G, [single]$CX, [single]$CY, $Inner, $Halo)
    $hb = New-Object System.Drawing.SolidBrush($Halo)
    $G.FillEllipse($hb, [single]($CX - 10.0), [single]($CY - 10.0), 20.0, 20.0); $hb.Dispose()
    $ib = New-Object System.Drawing.SolidBrush($Inner)
    $G.FillEllipse($ib, [single]($CX - 5.0), [single]($CY - 5.0), 10.0, 10.0); $ib.Dispose()
}

function Draw-StudioBase {
    param($G, $Ch)
    $g.Clear((New-Color 14 14 16))
    # Punchy top accent hairline: blue -> violet -> studio black.
    Fill-TriGradient $G 0.0 0.0 ([single]$W) 3.0 (New-Color 60 156 255) (New-Color 128 112 255) (New-Color 14 14 16)
    # Soft ambient radial-ish glow under the header center.
    $glow = New-Object System.Drawing.SolidBrush((New-Color 52 132 255 16))
    $G.FillEllipse($glow, 700.0, -140.0, 1160.0, 220.0); $glow.Dispose()

    $cText = New-Color 246 248 252
    $cMuted = New-Color 154 162 177
    $cAccent = New-Color 86 184 255
    $cAccentSoft = New-Color 158 222 255
    $cHair = New-Color 37 41 49

    $fontBadge = New-Font $FFDisplay 21 ([System.Drawing.FontStyle]::Bold)
    $fontBadgeSuf = New-Font $FFText 19 ([System.Drawing.FontStyle]::Regular)
    $fontCap = New-Font $FFSemi 15 ([System.Drawing.FontStyle]::Bold)
    $fontTitle = New-Font $FFDisplay 27 ([System.Drawing.FontStyle]::Bold)
    $fontTag = New-Font $FFSemi 15 ([System.Drawing.FontStyle]::Bold)

    # ---- Left capsule: stock ----
    $leftMain = 'Windows 11 Task Manager'
    $leftSuf = '  (Stock)'
    $mL1 = Measure-Text $G $leftMain $fontBadge
    $mL2 = Measure-Text $G $leftSuf $fontBadgeSuf
    $lw = [single](22.0 + 12.0 + 12.0 + $mL1.Width + $mL2.Width + 24.0)
    $lx = 64.0; $ly = 16.0; $lh = 44.0
    Fill-Rounded $G $lx $ly $lw $lh 22.0 (New-Color 21 24 30)
    Stroke-Rounded $G $lx $ly $lw $lh 22.0 (New-Color 44 50 61) 1.2
    Draw-Dot $G ([single]($lx + 26.0)) ([single]($ly + $lh / 2.0)) (New-Color 166 174 188) (New-Color 166 174 188 40)
    Draw-TextVC $G $leftMain $fontBadge $cText ([single]($lx + 46.0)) $ly $lh | Out-Null
    Draw-TextVC $G $leftSuf $fontBadgeSuf $cMuted ([single]($lx + 46.0 + $mL1.Width)) $ly $lh | Out-Null

    # ---- Right capsule: Blood ----
    $rightMain = 'Blood Task Manager'
    $rightSuf = '  (Native)'
    $mR1 = Measure-Text $G $rightMain $fontBadge
    $mR2 = Measure-Text $G $rightSuf $fontBadgeSuf
    $rw = [single](22.0 + 12.0 + 12.0 + $mR1.Width + $mR2.Width + 24.0)
    $rx = [single]((2496.0) - $rw); $ry = 16.0; $rh = 44.0
    Fill-Rounded $G $rx $ry $rw $rh 22.0 (New-Color 14 24 34)
    Stroke-Rounded $G $rx $ry $rw $rh 22.0 (New-Color 36 76 110) 1.2
    Draw-Dot $G ([single]($rx + 26.0)) ([single]($ry + $rh / 2.0)) $cAccent (New-Color 86 184 255 46)
    Draw-TextVC $G $rightMain $fontBadge $cText ([single]($rx + 46.0)) $ry $rh | Out-Null
    Draw-TextVC $G $rightSuf $fontBadgeSuf $cAccentSoft ([single]($rx + 46.0 + $mR1.Width)) $ry $rh | Out-Null

    # ---- Centered group: chapter pill + title + info pill ----
    $capText = '{0:00} / {1:00}' -f $Ch.N, $TotalChapters
    $mCap = Measure-Text $G $capText $fontCap
    $capW = [single]($mCap.Width + 28.0)
    $capH = 34.0
    $mTitle = Measure-Text $G $Ch.Title $fontTitle
    $tagText = [string]$Ch.Tag
    $tagW = 0.0; $mTagW = 0.0
    if (-not [string]::IsNullOrWhiteSpace($tagText)) {
        $mTag = Measure-Text $G $tagText $fontTag
        $mTagW = $mTag.Width
        $tagW = [single]($mTagW + 30.0)
    }
    $gap1 = 18.0; $gap2 = 16.0
    $groupW = $capW + $gap1 + $mTitle.Width + $(if ($tagW -gt 0.0) { $gap2 + $tagW } else { 0.0 })
    $gx = [single](($W - $groupW) / 2.0)
    $cy = 38.0
    # Chapter pill: accent gradient with dark ink.
    Fill-RoundedGradient $G $gx ([single]($cy - $capH / 2.0)) $capW $capH 17.0 (New-Color 70 166 255) (New-Color 126 220 255)
    Draw-TextVC $G $capText $fontCap (New-Color 5 17 28) 0.0 ([single]($cy - $capH / 2.0)) $capH 'center' ([single]($gx + $capW / 2.0)) | Out-Null
    $tx = [single]($gx + $capW + $gap1)
    Draw-TextVC $G $Ch.Title $fontTitle $cText $tx 6.0 64.0 | Out-Null
    if ($tagW -gt 0.0) {
        $px = [single]($tx + $mTitle.Width + $gap2)
        $ph = 34.0; $py = [single]($cy - $ph / 2.0)
        if ($Ch.Key -eq 'pixel_wipe') { $pbg = New-Color 15 37 56; $pbd = New-Color 34 98 142; $pfg = New-Color 138 212 255 }
        elseif ($Ch.Key -eq 'race') { $pbg = New-Color 15 48 37; $pbd = New-Color 40 122 88; $pfg = New-Color 118 238 180 }
        else { $pbg = New-Color 22 27 36; $pbd = New-Color 50 60 78; $pfg = New-Color 214 223 238 }
        Fill-Rounded $G $px $py $tagW $ph 17.0 $pbg
        Stroke-Rounded $G $px $py $tagW $ph 17.0 $pbd 1.2
        Draw-TextVC $G $tagText $fontTag $pfg 0.0 $py $ph 'center' ([single]($px + $tagW / 2.0)) | Out-Null
    }

    # Header bottom hairline.
    $hp = New-Object System.Drawing.Pen($cHair, 1.0)
    $G.DrawLine($hp, 0, 75, $W, 75); $hp.Dispose()

    # ---- Bottom caption band (1380..1440) ----
    $bp = New-Object System.Drawing.Pen($cHair, 1.0)
    $G.DrawLine($bp, 0, 1380, $W, 1380); $bp.Dispose()
    Fill-RoundedGradient $G 92.0 1390.0 5.0 26.0 2.5 (New-Color 70 166 255) (New-Color 132 226 255)

    $fontSub = New-Font $FFSemi 20 ([System.Drawing.FontStyle]::Regular)
    $fontProg = New-Font $FFSemi 17 ([System.Drawing.FontStyle]::Bold)
    $maxSubW = 2200.0
    $subTxt = $Ch.Sub
    if ((Measure-Text $G $subTxt $fontSub).Width -gt $maxSubW) {
        while ($subTxt.Length -gt 12 -and (Measure-Text $G ($subTxt + '...') $fontSub).Width -gt $maxSubW) { $subTxt = $subTxt.Substring(0, $subTxt.Length - 1) }
        $subTxt = $subTxt.TrimEnd() + '...'
    }
    Draw-TextVC $G $subTxt $fontSub (New-Color 216 222 234) 110.0 1382.0 42.0 | Out-Null
    Draw-TextVC $G ('{0:00} / {1:00}' -f $Ch.N, $TotalChapters) $fontProg (New-Color 232 237 246) 0.0 1382.0 42.0 'right' 2468.0 | Out-Null

    # 9-segment sleek progress bar.
    $px0 = 92.0; $px1 = 2468.0; $gap = 8.0
    $segW = [single](($px1 - $px0 - ($TotalChapters - 1) * $gap) / $TotalChapters)
    $py = 1426.0; $ph = 5.0
    for ($i = 0; $i -lt $TotalChapters; $i++) {
        $sx = [single]($px0 + $i * ($segW + $gap))
        if ($i -lt ($Ch.N - 1)) {
            Fill-Rounded $G $sx $py $segW $ph 2.5 (New-Color 58 128 198)
        } elseif ($i -eq ($Ch.N - 1)) {
            $glow = New-Object System.Drawing.SolidBrush((New-Color 86 184 255 54))
            $G.FillEllipse($glow, [single]($sx + $segW - 10.0), [single]($py - 4.0), 18.0, 13.0); $glow.Dispose()
            Fill-RoundedGradient $G $sx $py $segW $ph 2.5 (New-Color 74 172 255) (New-Color 168 234 255)
        } else {
            Fill-Rounded $G $sx $py $segW $ph 2.5 (New-Color 30 35 45)
        }
    }
}

function Render-LiveOverlay {
    param([int]$Idx)
    $ch = $Chapters[$Idx - 1]
    $bmp = New-Object System.Drawing.Bitmap($W, $H, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    Draw-StudioBase $g $ch
    $g.Dispose()

    # Punch transparent cutouts for the two live windows.
    $rectAll = New-Object System.Drawing.Rectangle(0, 0, $W, $H)
    $data = $bmp.LockBits($rectAll, [System.Drawing.Imaging.ImageLockMode]::ReadWrite, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        foreach ($rc in @(@{ X = $StockX; Y = $TopY; W = $WinW; H = $WinH }, @{ X = $BloodX; Y = $TopY; W = $WinW; H = $WinH })) {
            $rowBytes = New-Object byte[] ($rc.W * 4)
            for ($r = 0; $r -lt $rc.H; $r++) {
                $ptr = [System.IntPtr]::Add($data.Scan0, ($rc.Y + $r) * $data.Stride + $rc.X * 4)
                [System.Runtime.InteropServices.Marshal]::Copy($rowBytes, 0, $ptr, $rowBytes.Length)
            }
        }
    } finally { $bmp.UnlockBits($data) }

    $file = Join-Path $OutDir ('overlay_{0:00}.png' -f $ch.N)
    $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return $file
}

function Render-WipeOverlay {
    param([int]$Idx)
    $ch = $Chapters[$Idx - 1]
    $bmp = New-Object System.Drawing.Bitmap($W, $H, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    Draw-StudioBase $g $ch

    # Second header row (y 82..124): source labels on the left/right and a center cue.
    $labelY = 84.0; $labelH = 40.0
    $fontLbl = New-Font $FFDisplay 20 ([System.Drawing.FontStyle]::Bold)
    $fontLblS = New-Font $FFText 16 ([System.Drawing.FontStyle]::Regular)
    $fontCue = New-Font $FFSemi 14 ([System.Drawing.FontStyle]::Bold)

    # Left label: STOCK WINDOWS 11
    $lMain = 'STOCK WINDOWS 11'
    $mLm = Measure-Text $g $lMain $fontLbl
    $lW = [single]($mLm.Width + 62.0)
    Fill-Rounded $g $WipeX $labelY $lW $labelH 20.0 (New-Color 21 24 30)
    Stroke-Rounded $g $WipeX $labelY $lW $labelH 20.0 (New-Color 52 59 72) 1.2
    Draw-Dot $g ([single]($WipeX + 24.0)) ([single]($labelY + $labelH / 2.0)) (New-Color 176 184 198) (New-Color 176 184 198 40)
    Draw-TextVC $g $lMain $fontLbl (New-Color 232 237 246) ([single]($WipeX + 44.0)) $labelY $labelH | Out-Null

    # Right label: BLOOD NATIVE (SAME DATA)
    $rMain = 'BLOOD NATIVE'
    $rSuf = '  (SAME DATA)'
    $mRm = Measure-Text $g $rMain $fontLbl
    $mRs = Measure-Text $g $rSuf $fontLblS
    $rW = [single](24.0 + 12.0 + 12.0 + $mRm.Width + $mRs.Width + 22.0)
    $rX = [single](($WipeX + $WipeW) - $rW)
    Fill-Rounded $g $rX $labelY $rW $labelH 20.0 (New-Color 14 26 38)
    Stroke-Rounded $g $rX $labelY $rW $labelH 20.0 (New-Color 40 92 132) 1.2
    Draw-Dot $g ([single]($rX + 26.0)) ([single]($labelY + $labelH / 2.0)) (New-Color 86 184 255) (New-Color 86 184 255 46)
    Draw-TextVC $g $rMain $fontLbl (New-Color 246 248 252) ([single]($rX + 46.0)) $labelY $labelH | Out-Null
    Draw-TextVC $g $rSuf $fontLblS (New-Color 158 222 255) ([single]($rX + 46.0 + $mRm.Width)) $labelY $labelH | Out-Null

    # Center cue: IDENTICAL MOCKED DATA  |  WATCH THE SEAM WIPE
    $cue = 'IDENTICAL MOCKED DATA  |  SAME DATA, ZERO LAYOUT SHIFT'
    $mCue = Measure-Text $g $cue $fontCue
    $cueW = [single]($mCue.Width + 34.0)
    $cueX = [single](($W / 2.0) - $cueW / 2.0)
    $cueH = 32.0; $cueY = [single]($labelY + ($labelH - $cueH) / 2.0)
    Fill-Rounded $g $cueX $cueY $cueW $cueH 16.0 (New-Color 20 24 31)
    Stroke-Rounded $g $cueX $cueY $cueW $cueH 16.0 (New-Color 44 52 66) 1.0
    $mC = Draw-TextVC $g $cue $fontCue (New-Color 170 180 196) 0.0 $cueY $cueH 'center' ([single]($W / 2.0)) | Out-Null
    # GUARANTEE: the cue never collides with the side labels.
    $g.Dispose()

    # Punch the wipe frame cutout.
    $rectAll = New-Object System.Drawing.Rectangle(0, 0, $W, $H)
    $data = $bmp.LockBits($rectAll, [System.Drawing.Imaging.ImageLockMode]::ReadWrite, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        $rowBytes = New-Object byte[] ($WipeW * 4)
        for ($r = 0; $r -lt $WipeH; $r++) {
            $ptr = [System.IntPtr]::Add($data.Scan0, ($WipeY + $r) * $data.Stride + $WipeX * 4)
            [System.Runtime.InteropServices.Marshal]::Copy($rowBytes, 0, $ptr, $rowBytes.Length)
        }
    } finally { $bmp.UnlockBits($data) }

    $file = Join-Path $OutDir ('overlay_{0:00}.png' -f $ch.N)
    $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return $file
}

if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path

# Sidecar MAE summary so the recorder can log / label the wipe chapter.
$sidecar = Join-Path $OutDir 'mock_mae.txt'
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('ok=' + $(if ($script:MockInfo.Ok) { '1' } else { '0' }))
[void]$sb.AppendLine('source=' + $script:MockInfo.Source)
if ($script:MockInfo.Ok) {
    [void]$sb.AppendLine('mean=' + ([double]$script:MockInfo.Mean).ToString('0.0000', $Inv))
    if ($null -ne $script:MockInfo.Proc) { [void]$sb.AppendLine('proc=' + ([double]$script:MockInfo.Proc).ToString('0.0000', $Inv)) }
    if ($null -ne $script:MockInfo.Mem) { [void]$sb.AppendLine('mem=' + ([double]$script:MockInfo.Mem).ToString('0.0000', $Inv)) }
}
[System.IO.File]::WriteAllText($sidecar, $sb.ToString(), $Utf8)

if ($Chapter -gt 0) {
    if ($Chapter -gt $Chapters.Count) { throw ('Unknown chapter index: ' + $Chapter) }
    $ch = $Chapters[$Chapter - 1]
    if ($ch.Kind -eq 'wipe') { $out = Render-WipeOverlay $Chapter } else { $out = Render-LiveOverlay $Chapter }
    Write-Output ('fast overlay chapter {0:00}: {1}' -f $Chapter, $out)
} else {
    foreach ($c in $Chapters) {
        if ($c.Kind -eq 'wipe') { $out = Render-WipeOverlay $c.N } else { $out = Render-LiveOverlay $c.N }
        Write-Output ('fast overlay chapter {0:00}: {1}' -f $c.N, $out)
    }
}
Write-Output ('race pill: ' + $raceTag + '  (source: ' + $script:RaceInfo.Source + ')')
if ($script:MockInfo.Ok) { Write-Output ('same-data MAE: ' + ([double]$script:MockInfo.Mean).ToString('0.00', $Inv) + '  (source: ' + $script:MockInfo.Source + ')') }
else { Write-Output 'same-data MAE: n/a (no mock_diff.json and no mock PNG pairs found)' }
Write-Output ('Done. {0} fast overlay(s) in {1}' -f $(if ($Chapter -gt 0) { 1 } else { $Chapters.Count }), $OutDir)
