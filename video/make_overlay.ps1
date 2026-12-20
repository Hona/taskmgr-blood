param(
    [string]$OutDir = $PSScriptRoot,
    [int]$Chapter = 0,
    [int]$StockX = 80,
    [int]$BloodX = 1296,
    [int]$TopY = 76,
    [int]$WinW = 1200,
    [int]$WinH = 1304
)

# make_overlay.ps1 - crisp 2560x1440 studio overlays for the Blood Task Manager handover video.
# Every PNG is an opaque #0E0E10 studio frame with transparent cutouts for the two live windows,
# a symmetrical top header, a bottom caption bar and a 12-segment chapter progress bar.
# Pure ASCII source, Windows PowerShell 5.1 compatible, UTF-8 without BOM.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$W = 2560
$H = 1440
$Chapters = @(
    [PSCustomObject]@{ N = 1;  Key = 'race';         Title = 'Cold-Launch Race';                    Subtitle = 'Simultaneous launch - live processes vs. a blank WinUI frame';                     Dur = 6 },
    [PSCustomObject]@{ N = 2;  Key = 'processes';    Title = 'Processes - Live Parity';             Subtitle = 'Grouped apps, background processes, heat-map columns, live sorting and context menu'; Dur = 8 },
    [PSCustomObject]@{ N = 3;  Key = 'perf_mem';     Title = 'Performance - Memory';                Subtitle = 'Both on Memory - 32.0 GB DDR5, live composition, 4800 MT/s, matched layout';       Dur = 6 },
    [PSCustomObject]@{ N = 4;  Key = 'perf_cpu';     Title = 'Performance - CPU (Live) & Logical Cores'; Subtitle = 'Blood CPU view with logical cores, speed and cache beside stock Performance reference'; Dur = 6 },
    [PSCustomObject]@{ N = 5;  Key = 'perf_io_gpu';  Title = 'Performance - Disk, Wi-Fi & GPU';     Subtitle = 'Cycling Blood through Disk 0, Wi-Fi, GPU 0 and GPU 1 in real time';                Dur = 7 },
    [PSCustomObject]@{ N = 6;  Key = 'app_history'; Title = 'App History';                         Subtitle = 'Usage since sign-in - CPU time, network and notifications with exact heat tint';    Dur = 5 },
    [PSCustomObject]@{ N = 7;  Key = 'startup';     Title = 'Startup Apps';                        Subtitle = 'Last BIOS time, full-color icons, Enabled/Disabled state and startup impact';       Dur = 5 },
    [PSCustomObject]@{ N = 8;  Key = 'users';       Title = 'Users';                               Subtitle = 'Two-line header, live session totals and an expandable user process tree';         Dur = 5 },
    [PSCustomObject]@{ N = 9;  Key = 'details';     Title = 'Details';                             Subtitle = 'Compact 24 pt rows, PID/status/user/architecture and a Fluent context menu';        Dur = 6 },
    [PSCustomObject]@{ N = 10; Key = 'services';    Title = 'Services';                            Subtitle = 'Live Running/Stopped state, netsvcs groups, compact rows and smooth scrolling';     Dur = 5 },
    [PSCustomObject]@{ N = 11; Key = 'settings';    Title = 'Settings & Create New Task';          Subtitle = 'Fluent 2 settings cards followed by the native Create new task dialog';             Dur = 5 },
    [PSCustomObject]@{ N = 12; Key = 'scoreboard';  Title = 'Benchmark & Pixel-Diff Scoreboard';   Subtitle = 'Measured on blade at 2560 x 1440 - latency, footprint, CPU, RAM and pixel MAE';     Dur = 7 }
)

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
    if ($R -le 0.0) {
        $p.AddRectangle([System.Drawing.RectangleF]::new($X, $Y, $W, $H))
        return $p
    }
    $d = [single]($R * 2.0)
    $p.AddArc($X, $Y, $d, $d, 180.0, 90.0)
    $p.AddArc([single]($X + $W - $d), $Y, $d, $d, 270.0, 90.0)
    $p.AddArc([single]($X + $W - $d), [single]($Y + $H - $d), $d, $d, 0.0, 90.0)
    $p.AddArc($X, [single]($Y + $H - $d), $d, $d, 90.0, 90.0)
    $p.CloseFigure()
    return $p
}
function Measure-Text {
    param($G, [string]$Text, $Font)
    return $G.MeasureString($Text, $Font, [System.Drawing.PointF]::new(0.0, 0.0), $SF)
}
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
function Draw-TextCentered {
    param($G, [string]$Text, $Font, $Color, [single]$CenterX, [single]$Y)
    $m = Measure-Text $G $Text $Font
    Draw-TextLeft $G $Text $Font $Color ([single]($CenterX - ($m.Width / 2.0))) $Y
    return $m
}
function Draw-TextRightVC {
    param($G, [string]$Text, $Font, $Color, [single]$RightX, [single]$BoxY, [single]$BoxH)
    $m = Measure-Text $G $Text $Font
    $y = [single]($BoxY + (($BoxH - $m.Height) / 2.0))
    Draw-TextLeft $G $Text $Font $Color ([single]($RightX - $m.Width)) $y
    return $m
}
function Fill-Rounded {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, [single]$R, $Color)
    $p = New-RoundPath $X $Y $W $H $R
    $b = New-Object System.Drawing.SolidBrush($Color)
    $G.FillPath($b, $p)
    $b.Dispose()
    $p.Dispose()
}
function Stroke-Rounded {
    param($G, [single]$X, [single]$Y, [single]$W, [single]$H, [single]$R, $Color, [single]$Wid = 1.0)
    $p = New-RoundPath $X $Y $W $H $R
    $pen = New-Object System.Drawing.Pen($Color, $Wid)
    $G.DrawPath($pen, $p)
    $pen.Dispose()
    $p.Dispose()
}

function Render-Overlay {
    param([int]$Idx)
    $ch = $Chapters[$Idx - 1]
    $bmp = New-Object System.Drawing.Bitmap($W, $H, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $g.Clear((New-Color 14 14 16))

    $cText = New-Color 244 246 250
    $cSoft = New-Color 208 213 223
    $cMuted = New-Color 150 157 170
    $cDim = New-Color 111 119 134
    $cAccent = New-Color 82 184 255
    $cAccentSoft = New-Color 154 216 255
    $cHair = New-Color 35 38 45
    $cHair2 = New-Color 28 31 37

    # Top ambient accent hairline (very subtle).
    $pTop = New-RoundPath 0 0 $W 2 0
    $gb = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        [System.Drawing.RectangleF]::new(0.0, 0.0, [single]$W, 2.0),
        (New-Color 34 86 132), (New-Color 14 14 16), 0.0)
    $g.FillPath($gb, $pTop)
    $gb.Dispose(); $pTop.Dispose()

    $fontBadge = New-Font $FFDisplay 22 ([System.Drawing.FontStyle]::Bold)
    $fontBadgeSuffix = New-Font $FFText 20 ([System.Drawing.FontStyle]::Regular)
    $fontPill = New-Font $FFSemi 13 ([System.Drawing.FontStyle]::Regular)
    $fontTitleHdr = New-Font $FFDisplay 22 ([System.Drawing.FontStyle]::Bold)

    # ---- Left badge: Windows 11 Task Manager (Stock) ----
    $leftMain = 'Windows 11 Task Manager'
    $leftSuffix = '  (Stock)'
    $mMain = Measure-Text $g $leftMain $fontBadge
    $mSuf = Measure-Text $g $leftSuffix $fontBadgeSuffix
    $badgeY = 38.0
    $dotLx = 100.0
    $lb = New-Object System.Drawing.SolidBrush((New-Color 141 149 163 45))
    $g.FillEllipse($lb, [single]($dotLx - 5.0), [single]($badgeY - 10.0), 20.0, 20.0); $lb.Dispose()
    $lb = New-Object System.Drawing.SolidBrush((New-Color 156 165 180))
    $g.FillEllipse($lb, [single]($dotLx), [single]($badgeY - 5.0), 10.0, 10.0); $lb.Dispose()
    Draw-TextLeft $g $leftMain $fontBadge $cText 120.0 ([single]($badgeY - $mMain.Height / 2.0))
    Draw-TextLeft $g $leftSuffix $fontBadgeSuffix $cMuted ([single](120.0 + $mMain.Width)) ([single]($badgeY - $mSuf.Height / 2.0 - 1.0))

    # ---- Right badge: Blood Task Manager (Native) ----
    $rightMain = 'Blood Task Manager'
    $rightSuffix = '  (Native)'
    $mRMain = Measure-Text $g $rightMain $fontBadge
    $mRSuf = Measure-Text $g $rightSuffix $fontBadgeSuffix
    $rightEdge = 2476.0
    $rStart = $rightEdge - ($mRMain.Width + $mRSuf.Width)
    $dotRx = [single]($rStart - 24.0)
    $sb = New-Object System.Drawing.SolidBrush((New-Color 82 184 255 50))
    $g.FillEllipse($sb, [single]($dotRx - 5.0), [single]($badgeY - 10.0), 20.0, 20.0); $sb.Dispose()
    $sb = New-Object System.Drawing.SolidBrush($cAccent)
    $g.FillEllipse($sb, [single]($dotRx), [single]($badgeY - 5.0), 10.0, 10.0); $sb.Dispose()
    Draw-TextLeft $g $rightMain $fontBadge $cText ([single]$rStart) ([single]($badgeY - $mRMain.Height / 2.0))
    Draw-TextLeft $g $rightSuffix $fontBadgeSuffix $cAccentSoft ([single]($rStart + $mRMain.Width)) ([single]($badgeY - $mRSuf.Height / 2.0 - 1.0))

    # ---- Center chapter pill + title ----
    $capText = 'CHAPTER {0:00} / 12' -f $ch.N
    $mCap = Measure-Text $g $capText $fontPill
    $pillW = [single]($mCap.Width + 28.0)
    $pillH = 28.0
    $mTitle = Measure-Text $g $ch.Title $fontTitleHdr
    $groupW = $pillW + 16.0 + $mTitle.Width
    $gx = [single](($W - $groupW) / 2.0)
    Fill-Rounded $g $gx 24.0 $pillW $pillH 14.0 (New-Color 15 38 56)
    Stroke-Rounded $g $gx 24.0 $pillW $pillH 14.0 (New-Color 29 86 126) 1.0
    Draw-TextLeft $g $capText $fontPill (New-Color 132 210 255) ([single]($gx + 14.0)) ([single]($badgeY - $mCap.Height / 2.0))
    Draw-TextLeft $g $ch.Title $fontTitleHdr $cText ([single]($gx + $pillW + 16.0)) ([single]($badgeY - $mTitle.Height / 2.0))

    # Header bottom hairline.
    $hp = New-Object System.Drawing.Pen($cHair, 1.0)
    $g.DrawLine($hp, 0, 75, $W, 75)
    $hp.Dispose()

    # ---- Bottom caption bar ----
    $bp = New-Object System.Drawing.Pen($cHair, 1.0)
    $g.DrawLine($bp, 0, 1380, $W, 1380)
    $bp.Dispose()

    # Small accent tick.
    Fill-Rounded $g 92.0 1391.0 4.0 26.0 2.0 $cAccent

    $fontCaption = New-Font $FFDisplay 21 ([System.Drawing.FontStyle]::Bold)
    $fontSub = New-Font $FFText 18 ([System.Drawing.FontStyle]::Regular)
    $fontProg = New-Font $FFSemi 17 ([System.Drawing.FontStyle]::Regular)
    $mCapT = Measure-Text $g $ch.Title $fontCaption
    $capBoxY = 1380.0
    $capBoxH = 42.0
    Draw-TextLeft $g $ch.Title $fontCaption $cText 108.0 ([single]($capBoxY + ($capBoxH - $mCapT.Height) / 2.0))
    $sepX = [single](108.0 + $mCapT.Width + 12.0)
    $sb = New-Object System.Drawing.SolidBrush((New-Color 92 101 116))
    $g.FillEllipse($sb, $sepX, [single]($capBoxY + $capBoxH / 2.0 - 2.5), 5.0, 5.0); $sb.Dispose()
    $subX = [single]($sepX + 17.0)
    $mSub = Measure-Text $g $ch.Subtitle $fontSub
    $maxSubX = 2230.0
    if (($subX + $mSub.Width) -gt $maxSubX) {
        # Trim with ellipsis if a custom chapter list is longer than expected.
        $subTxt = $ch.Subtitle
        while ($subTxt.Length -gt 8 -and ($subX + (Measure-Text $g ($subTxt + '...') $fontSub).Width) -gt $maxSubX) {
            $subTxt = $subTxt.Substring(0, $subTxt.Length - 1)
        }
        $chSub = $subTxt.TrimEnd() + '...'
    } else {
        $chSub = $ch.Subtitle
    }
    Draw-TextLeft $g $chSub $fontSub $cMuted $subX ([single]($capBoxY + ($capBoxH - $mSub.Height) / 2.0 - 1.0))
    Draw-TextRightVC $g ('{0:00} / 12' -f $ch.N) $fontProg (New-Color 223 230 240) 2468.0 $capBoxY $capBoxH | Out-Null

    # 12-segment progress bar.
    $px0 = 92.0
    $px1 = 2468.0
    $gap = 6.0
    $segW = [single](($px1 - $px0 - 11.0 * $gap) / 12.0)
    $py = 1431.0
    $ph = 4.0
    for ($i = 0; $i -lt 12; $i++) {
        $sx = [single]($px0 + $i * ($segW + $gap))
        if ($i -lt ($ch.N - 1)) {
            Fill-Rounded $g $sx $py $segW $ph 2.0 (New-Color 54 126 197)
        } elseif ($i -eq ($ch.N - 1)) {
            $sp = New-RoundPath $sx $py $segW $ph 2.0
            $sgb = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
                [System.Drawing.RectangleF]::new($sx, [single]$py, $segW, [single]$ph),
                (New-Color 80 181 255), (New-Color 159 230 255), 0.0)
            $g.FillPath($sgb, $sp)
            $sgb.Dispose(); $sp.Dispose()
            # Soft leading glow.
            $glow = New-Object System.Drawing.SolidBrush((New-Color 80 181 255 46))
            $g.FillEllipse($glow, [single]($sx + $segW - 8.0), [single]($py - 3.0), 14.0, 10.0)
            $glow.Dispose()
        } else {
            Fill-Rounded $g $sx $py $segW $ph 2.0 (New-Color 31 37 48)
        }
    }

    # ---- Punch transparent cutouts for the two live windows ----
    $cutRects = @(
        @{ X = $StockX; Y = $TopY; W = $WinW; H = $WinH },
        @{ X = $BloodX; Y = $TopY; W = $WinW; H = $WinH }
    )
    $g.Dispose()
    $rectAll = New-Object System.Drawing.Rectangle(0, 0, $W, $H)
    $data = $bmp.LockBits($rectAll, [System.Drawing.Imaging.ImageLockMode]::ReadWrite, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        foreach ($rc in $cutRects) {
            $rowBytes = [byte[]]::new($rc.W * 4)
            for ($r = 0; $r -lt $rc.H; $r++) {
                $ptr = [System.IntPtr]::Add($data.Scan0, ($rc.Y + $r) * $data.Stride + $rc.X * 4)
                [System.Runtime.InteropServices.Marshal]::Copy($rowBytes, 0, $ptr, $rowBytes.Length)
            }
        }
    } finally {
        $bmp.UnlockBits($data)
    }

    $file = Join-Path $OutDir ('overlay_{0:00}.png' -f $ch.N)
    $bmp.Save($file, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    return $file
}

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$OutDir = (Resolve-Path $OutDir).Path

if ($Chapter -gt 0) {
    if ($Chapter -gt $Chapters.Count) { throw ('Unknown chapter index: ' + $Chapter) }
    $out = Render-Overlay $Chapter
    Write-Output ('overlay chapter {0:00}: {1}' -f $Chapter, $out)
} else {
    foreach ($c in $Chapters) {
        $out = Render-Overlay $c.N
        Write-Output ('overlay chapter {0:00}: {1}' -f $c.N, $out)
    }
}
Write-Output ('Done. {0} chapter overlay(s) in {1}' -f $(if ($Chapter -gt 0) { 1 } else { $Chapters.Count }), $OutDir)
