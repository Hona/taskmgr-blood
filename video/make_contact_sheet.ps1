param(
    [string]$VideoPath = '',
    [string]$OutPng = '',
    [int]$Cols = 4,
    [int]$Rows = 4,
    [int]$ThumbW = 640,
    [int]$ThumbH = 360,
    [switch]$NoLabels
)

# make_contact_sheet.ps1 - extracts a timestamped 4x4 contact sheet PNG from the final MP4.
# Pure ASCII source, Windows PowerShell 5.1 compatible, UTF-8 without BOM.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($OutPng)) { $OutPng = Join-Path $ScriptDir 'contact_video.png' }

if ([string]::IsNullOrWhiteSpace($VideoPath)) {
    $cands = @(
        (Join-Path $ScriptDir 'out\taskmgr-blood-handover-2560x1440.mp4'),
        (Join-Path $ScriptDir 'out\final.mp4'),
        (Join-Path $ScriptDir 'taskmgr-blood-handover-2560x1440.mp4')
    )
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $VideoPath = $c; break } }
    if ([string]::IsNullOrWhiteSpace($VideoPath)) {
        $outDir = Join-Path $ScriptDir 'out'
        if (Test-Path -LiteralPath $outDir) {
            $mp4 = Get-ChildItem -LiteralPath $outDir -Filter '*.mp4' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($null -ne $mp4) { $VideoPath = $mp4.FullName }
        }
    }
}
if ([string]::IsNullOrWhiteSpace($VideoPath) -or -not (Test-Path -LiteralPath $VideoPath)) {
    throw 'Final MP4 was not found. Pass -VideoPath <file.mp4> or run record_blade.ps1 first.'
}
$VideoPath = (Resolve-Path -LiteralPath $VideoPath).Path
if ($Cols -lt 1 -or $Rows -lt 1) { throw 'Cols and Rows must be >= 1.' }
$N = $Cols * $Rows

$ffmpeg = $null
$ffprobe = $null
$cmd = Get-Command 'ffmpeg.exe' -ErrorAction SilentlyContinue; if ($null -ne $cmd) { $ffmpeg = $cmd.Source }
if ($null -eq $ffmpeg) { $cmd = Get-Command 'ffmpeg' -ErrorAction SilentlyContinue; if ($null -ne $cmd) { $ffmpeg = $cmd.Source } }
$cmd = Get-Command 'ffprobe.exe' -ErrorAction SilentlyContinue; if ($null -ne $cmd) { $ffprobe = $cmd.Source }
if ($null -eq $ffprobe) { $cmd = Get-Command 'ffprobe' -ErrorAction SilentlyContinue; if ($null -ne $cmd) { $ffprobe = $cmd.Source } }
if ($null -eq $ffmpeg -or $null -eq $ffprobe) { throw 'ffmpeg.exe and ffprobe.exe must be available on PATH.' }

# Read duration from ffprobe.
$durText = & $ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 $VideoPath 2>$null
$dur = 0.0
$durLine = @($durText) | Select-Object -First 1
if ($null -eq $durLine -or -not [double]::TryParse(([string]$durLine).Trim(), [System.Globalization.NumberStyles]::Float, $Inv, [ref]$dur) -or $dur -le 0.0) {
    throw ('Could not read video duration: ' + $VideoPath)
}
Write-Output ('video: ' + $VideoPath + '  duration=' + $dur.ToString('0.000', $Inv) + 's')

# Storyboard timing (kept in sync with make_overlay.ps1) for readable chapter labels.
$Durations = @(6.0, 8.0, 6.0, 6.0, 7.0, 5.0, 5.0, 5.0, 6.0, 5.0, 5.0, 7.0)
$Titles = @(
    'Cold-Launch Race',
    'Processes - Live Parity',
    'Performance - Memory',
    'Performance - CPU (Live) & Logical Cores',
    'Performance - Disk, Wi-Fi & GPU',
    'App History',
    'Startup Apps',
    'Users',
    'Details',
    'Services',
    'Settings & Create New Task',
    'Benchmark & Pixel-Diff Scoreboard'
)
$StoryTotal = 0.0
foreach ($d in $Durations) { $StoryTotal += $d }

function Get-ChapterInfo {
    param([double]$ActualSeconds, [double]$TotalSeconds)
    $storyT = $ActualSeconds * ($StoryTotal / $TotalSeconds)
    $acc = 0.0
    for ($i = 0; $i -lt $Durations.Count; $i++) {
        $acc += $Durations[$i]
        if ($storyT -le $acc + 0.0001) { return [PSCustomObject]@{ N = ($i + 1); Title = $Titles[$i] } }
    }
    return [PSCustomObject]@{ N = $Durations.Count; Title = $Titles[$Titles.Count - 1] }
}

# For the default 4x4 grid, sample every chapter midpoint plus key interactive beats
# (cold-launch race, GPU 1, Settings, Create new task modal). Times scale with actual duration.
$Planned4x4 = @(1.2, 3.0, 10.0, 17.0, 23.0, 29.5, 31.2, 35.5, 40.2, 45.5, 51.2, 56.5, 60.2, 62.8, 67.5, 69.5)
$sampleTimes = @()
if ($Cols -eq 4 -and $Rows -eq 4) {
    foreach ($pt in $Planned4x4) {
        $tt = $pt * ($dur / $StoryTotal)
        if ($tt -gt ($dur - 0.05)) { $tt = [math]::Max(0.0, $dur - 0.05) }
        $sampleTimes += [double]$tt
    }
} else {
    for ($si = 0; $si -lt $N; $si++) { $sampleTimes += [double](($si + 0.5) * $dur / [double]$N) }
}

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('tm-contact-' + $PID)
if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

$frames = New-Object System.Collections.ArrayList
try {
    for ($i = 0; $i -lt $N; $i++) {
        $t = [double]$sampleTimes[$i]
        if ($t -gt ($dur - 0.05)) { $t = [math]::Max(0.0, $dur - 0.05) }
        $framePath = Join-Path $tmpDir ('frame_{0:00}.png' -f $i)
        $tStr = $t.ToString('0.000', $Inv)
        $vf = 'scale=' + $ThumbW + ':' + $ThumbH + ':flags=lanczos'
        $ffArgs = @('-y', '-nostats', '-loglevel', 'error', '-ss', $tStr, '-i', $VideoPath, '-frames:v', '1', '-an', '-vf', $vf, $framePath)
        & $ffmpeg @ffArgs 2>$null | Out-Null
        if (-not (Test-Path -LiteralPath $framePath)) { throw ('ffmpeg did not extract frame at ' + $tStr + 's (exit ' + $LASTEXITCODE + ')') }
        $chap = Get-ChapterInfo $t $dur
        $mins = [int][math]::Floor($t / 60.0)
        $secs = [int][math]::Floor($t - $mins * 60.0)
        $ts = ('{0:00}:{1:00}' -f $mins, $secs)
        [void]$frames.Add([PSCustomObject]@{ Index = $i; Path = $framePath; Time = $t; TimeStr = $ts; Chapter = $chap.N; Title = $chap.Title })
    }

    $sheetW = $Cols * $ThumbW
    $sheetH = $Rows * $ThumbH
    $bmp = New-Object System.Drawing.Bitmap($sheetW, $sheetH, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::None
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.Clear([System.Drawing.Color]::FromArgb(14, 14, 16))

    $sf = [System.Drawing.StringFormat]::GenericTypographic.Clone()
    $sf.FormatFlags = $sf.FormatFlags -bor [System.Drawing.StringFormatFlags]::NoWrap
    function Get-Family([string[]]$Names) {
        $fc = New-Object System.Drawing.Text.InstalledFontCollection
        $have = @{}
        foreach ($f in $fc.Families) { $have[$f.Name] = $true }
        foreach ($n in $Names) { if ($have.ContainsKey($n)) { return $n } }
        return [System.Drawing.FontFamily]::GenericSansSerif.Name
    }
    $FFSemi = Get-Family @('Segoe UI Variable Text Semibold', 'Segoe UI Semibold', 'Segoe UI', 'Arial')
    $Scale = [double]$ThumbW / 640.0
    $fontNum = [System.Drawing.Font]::new($FFSemi, [single](13.5 * $Scale), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $fontLbl = [System.Drawing.Font]::new($FFSemi, [single](14.5 * $Scale), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)

    foreach ($f in $frames) {
        $col = $f.Index % $Cols
        $row = [int][math]::Floor($f.Index / $Cols)
        $tx = $col * $ThumbW
        $ty = $row * $ThumbH
        $img = [System.Drawing.Image]::FromFile($f.Path)
        try {
            $dst = New-Object System.Drawing.Rectangle($tx, $ty, $ThumbW, $ThumbH)
            $g.DrawImage($img, $dst, 0, 0, $img.Width, $img.Height, [System.Drawing.GraphicsUnit]::Pixel)
        } finally {
            $img.Dispose()
        }
        # Thin tile border.
        $bp = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(34, 39, 49), 1.0)
        $g.DrawRectangle($bp, $tx, $ty, $ThumbW - 1, $ThumbH - 1)
        $bp.Dispose()

        if (-not $NoLabels) {
            $numText = '{0:00}' -f $f.Chapter
            $restText = $f.TimeStr + '  ' + $f.Title
            $mNum = $g.MeasureString($numText, $fontNum, [System.Drawing.PointF]::new(0.0, 0.0), $sf)
            $mRest = $g.MeasureString($restText, $fontLbl, [System.Drawing.PointF]::new(0.0, 0.0), $sf)
            $padL = 10.0 * $Scale
            $padR = 13.0 * $Scale
            $gap = 8.0 * $Scale
            $pillH = [single](30.0 * $Scale)
            $pillW = [single]($padL + $mNum.Width + $gap + $mRest.Width + $padR)
            $px = [single]($tx + 12.0 * $Scale)
            $py = [single]($ty + 12.0 * $Scale)
            $pr = [single]($pillH / 2.0)
            $path = New-Object System.Drawing.Drawing2D.GraphicsPath
            $d = [single]($pr * 2.0)
            $path.AddArc($px, $py, $d, $d, 180.0, 90.0)
            $path.AddArc([single]($px + $pillW - $d), $py, $d, $d, 270.0, 90.0)
            $path.AddArc([single]($px + $pillW - $d), [single]($py + $pillH - $d), $d, $d, 0.0, 90.0)
            $path.AddArc($px, [single]($py + $pillH - $d), $d, $d, 90.0, 90.0)
            $path.CloseFigure()
            $pb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(232, 12, 14, 18))
            $g.FillPath($pb, $path); $pb.Dispose()
            $pp = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(205, 54, 64, 81), [single](1.0 * $Scale))
            $g.DrawPath($pp, $path); $pp.Dispose(); $path.Dispose()

            $nb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 124, 208, 255))
            $yNum = [single]($py + ($pillH - $mNum.Height) / 2.0)
            $xNum = [single]($px + $padL)
            $g.DrawString($numText, $fontNum, $nb, [System.Drawing.PointF]::new($xNum, $yNum), $sf); $nb.Dispose()

            $divX = [single]($xNum + $mNum.Width + $gap / 2.0)
            $db = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(180, 86, 98, 118))
            $g.FillEllipse($db, [single]($divX - 1.5 * $Scale), [single]($py + $pillH / 2.0 - 1.5 * $Scale), [single](3.0 * $Scale), [single](3.0 * $Scale)); $db.Dispose()

            $tb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 244, 246, 250))
            $yRest = [single]($py + ($pillH - $mRest.Height) / 2.0)
            $xRest = [single]($xNum + $mNum.Width + $gap)
            $g.DrawString($restText, $fontLbl, $tb, [System.Drawing.PointF]::new($xRest, $yRest), $sf); $tb.Dispose()
        }
        Write-Output ('tile {0:00}: t={1}s  chapter {2:00}  {3}' -f ($f.Index + 1), $f.Time.ToString('0.00', $Inv), $f.Chapter, $f.Title)
    }

    $fontNum.Dispose(); $fontLbl.Dispose()
    $g.Dispose()
    $outDir = Split-Path -Parent $OutPng
    if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    $bmp.Save($OutPng, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Output ('contact sheet: ' + $OutPng + '  (' + $sheetW + 'x' + $sheetH + ', ' + $Cols + 'x' + $Rows + ')')
} finally {
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
}
