param(
    [string]$BenchPath = '',
    [string]$DiffPath = '',
    [string]$MockDiffPath = '',
    [string]$OutPng = '',
    [string]$DeviceLabel = '',
    [double]$PaintedOursMs = -1,
    [double]$PaintedStockMs = -1,
    [string]$MockOursDir = 'C:\tmp\tm-blade-mockdiff',
    [string]$MockRefDir = 'C:\tmp\tm-blade-ref',
    [string]$VerifyBadge = '',
    [string]$FooterRight = '',
    [int]$ProgressCount = 9
)

# make_scoreboard.ps1 - 2560x1440 pure monochrome Anomaly-style scoreboard.
# Pure #0C0C0C canvas, single font family (Inter), zero color, zero cards,
# zero borders, zero pills, zero lines. Weight and scale carry all hierarchy.
# Pure ASCII source, Windows PowerShell 5.1 compatible, UTF-8 without BOM.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

if ([string]::IsNullOrWhiteSpace($OutPng)) { $OutPng = Join-Path $PSScriptRoot 'scoreboard.png' }
if ([string]::IsNullOrWhiteSpace($BenchPath)) { $BenchPath = Join-Path $PSScriptRoot '..\bench.json' }
if ([string]::IsNullOrWhiteSpace($BenchPath) -or -not (Test-Path -LiteralPath $BenchPath)) {
    throw 'bench.json was not found.'
}
if ([string]::IsNullOrWhiteSpace($MockDiffPath)) {
    foreach ($cand in @(
        (Join-Path $MockOursDir 'mock_diff.json'),
        'C:\tmp\tm-blade-mockdiff\mock_diff.json',
        (Join-Path $PSScriptRoot 'mock_diff.json')
    )) { if (Test-Path -LiteralPath $cand) { $MockDiffPath = $cand; break } }
}

$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$bench = Get-Content -LiteralPath $BenchPath -Raw -Encoding UTF8 | ConvertFrom-Json

$hasStock = $null -ne $bench.launch.stock -and $null -ne $bench.steady.stock
$pOurs = if ($PaintedOursMs -gt 0) { $PaintedOursMs } else { [double]$bench.launch.ours.painted_median_ms }
$pStock = if ($PaintedStockMs -gt 0) { $PaintedStockMs } else { [double]$bench.launch.stock.painted_median_ms }
$hOurs = [double]$bench.launch.ours.hwnd_median_ms
$hStock = [double]$bench.launch.stock.hwnd_median_ms
$exeOursB = [double]$bench.steady.ours.exe_bytes
$exeStockB = [double]$bench.steady.stock.exe_bytes
$exeOursM = $exeOursB / 1048576.0
$exeStockM = $exeStockB / 1048576.0
$cpuOurs = [double]$bench.steady.ours.cpu_ms_per_s
$cpuStock = [double]$bench.steady.stock.cpu_ms_per_s
$memOurs = [double]$bench.steady.ours.priv_ws_mb
$memStock = [double]$bench.steady.stock.priv_ws_mb
$thrOurs = [int]$bench.steady.ours.threads
$thrStock = [int]$bench.steady.stock.threads
$hndOurs = [int]$bench.steady.ours.handles
$hndStock = [int]$bench.steady.stock.handles

$maeMean = $null
if (-not [string]::IsNullOrWhiteSpace($MockDiffPath) -and (Test-Path -LiteralPath $MockDiffPath)) {
    $md = Get-Content -LiteralPath $MockDiffPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -ne $md.cases -and $md.cases.Count -gt 0) {
        $sum = 0.0
        foreach ($c in $md.cases) { $sum += [double]$c.mae }
        $maeMean = $sum / [double]$md.cases.Count
    }
}

$fmtP = if ($pOurs -ge 100) { '0' } else { '0.0' }
$fmtPS = if ($pStock -ge 100) { '0' } else { '0.0' }
$fmtH = if ($hOurs -ge 100) { '0' } else { '0.0' }
$fmtHS = if ($hStock -ge 100) { '0' } else { '0.0' }

function Compare-Stock([double]$value, [double]$stock) {
    if ($stock -le 0) { return 'n/a' }
    $percent = 100 * ($value / $stock - 1)
    if ([math]::Abs($percent) -lt 0.05) { return 'same' }
    $percent.ToString('+0.0;-0.0', $Inv) + '%'
}
$paintRatio = Compare-Stock $pOurs $pStock
$binRatio = Compare-Stock $exeOursB $exeStockB
$memRatio = Compare-Stock $memOurs $memStock
$cpuRatio = Compare-Stock $cpuOurs $cpuStock
$maeStr = if ($null -ne $maeMean) { $maeMean.ToString('0.00', $Inv) } else { 'n/a' }
$maePct = if ($null -ne $maeMean) { ($maeMean / 2.55).ToString('0.00', $Inv) + '%' } else { '' }

$FontDir = Join-Path $PSScriptRoot 'fonts'
$Dot = [string][char]0x00B7

if (-not ('AnomalyScoreboardMono' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.IO;
using System.Drawing;
using System.Drawing.Text;
using System.Drawing.Imaging;
using System.Drawing.Drawing2D;

public static class AnomalyScoreboardMono {
    static FontFamily PickFamily(PrivateFontCollection pfc, string needle, string exact, string fallback) {
        if (exact != null) {
            foreach (var ff in pfc.Families) {
                if (ff.Name.Equals(exact, StringComparison.OrdinalIgnoreCase)) return ff;
            }
        }
        if (needle != null) {
            foreach (var ff in pfc.Families) {
                if (ff.Name.IndexOf(needle, StringComparison.OrdinalIgnoreCase) >= 0) return ff;
            }
        }
        return new FontFamily(fallback);
    }

    static float DrawTracked(Graphics g, string text, Font font, Brush brush, float x, float y, float trackPx, StringFormat sf) {
        float cx = x;
        for (int i = 0; i < text.Length; i++) {
            string ch = text.Substring(i, 1);
            g.DrawString(ch, font, brush, cx, y, sf);
            SizeF sz = g.MeasureString(ch, font, 10000, sf);
            cx += sz.Width + (i < text.Length - 1 ? trackPx : 0f);
        }
        return cx - x;
    }

    static float MeasureTracked(Graphics g, string text, Font font, float trackPx, StringFormat sf) {
        float w = 0f;
        for (int i = 0; i < text.Length; i++) {
            SizeF sz = g.MeasureString(text.Substring(i, 1), font, 10000, sf);
            w += sz.Width + (i < text.Length - 1 ? trackPx : 0f);
        }
        return w;
    }

    public static void Render(
        string outPng, string fontDir, string dot,
        string[] labels, string[] vals, string[] units, string[] deltas, string[] baselines,
        string footerText
    ) {
        const int W = 2560, H = 1440;
        using (var pfc = new PrivateFontCollection())
        using (var bmp = new Bitmap(W, H, PixelFormat.Format24bppRgb))
        using (var g = Graphics.FromImage(bmp)) {
            if (!string.IsNullOrEmpty(fontDir)) {
                string[] files = new string[] { "Inter-Regular.ttf", "Inter-Medium.ttf", "Inter-SemiBold.ttf" };
                for (int i = 0; i < files.Length; i++) {
                    string p = Path.Combine(fontDir, files[i]);
                    if (File.Exists(p)) pfc.AddFontFile(p);
                }
            }
            FontFamily ffReg = PickFamily(pfc, null, "Inter", "Segoe UI");
            FontFamily ffMed = PickFamily(pfc, "Medium", null, "Segoe UI");
            FontFamily ffSemi = PickFamily(pfc, "SemiBold", null, "Segoe UI");

            bmp.SetResolution(96, 96);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.Clear(Color.FromArgb(12, 12, 12)); // #0C0C0C

            var sf = (StringFormat)StringFormat.GenericTypographic.Clone();
            sf.FormatFlags |= StringFormatFlags.NoWrap | StringFormatFlags.MeasureTrailingSpaces;

            using (var fHdr = new Font(ffMed, 34f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fHdrSub = new Font(ffReg, 30f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fLbl = new Font(ffReg, 42f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fNum = new Font(ffSemi, 236f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fUnit = new Font(ffReg, 80f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fDelta = new Font(ffMed, 38f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fBase = new Font(ffReg, 38f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fFoot = new Font(ffReg, 26f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var bWhite = new SolidBrush(Color.FromArgb(250, 250, 250)))  // #FAFAFA
            using (var bLight = new SolidBrush(Color.FromArgb(204, 204, 204)))  // #CCCCCC
            using (var bMuted = new SolidBrush(Color.FromArgb(124, 124, 124)))  // #7C7C7C
            using (var bFaint = new SolidBrush(Color.FromArgb(88, 88, 88))) {   // #585858
                float padX = 112f;

                DrawTracked(g, "Blood Task Manager", fHdr, bWhite, padX, 72f, -0.8f, sf);
                string rhs = baselines[0].Length > 0 ? "vs Windows 11" : "Windows 11";
                float rw = MeasureTracked(g, rhs, fHdrSub, -0.4f, sf);
                DrawTracked(g, rhs, fHdrSub, bMuted, W - padX - rw, 76f, -0.4f, sf);

                float gapX = 56f;
                float colW = (W - 2f * padX - 2f * gapX) / 3f;
                float[] rowY = new float[] { 232f, 774f };

                float numAsc = fNum.Size * ffSemi.GetCellAscent(FontStyle.Regular) / ffSemi.GetEmHeight(FontStyle.Regular);
                float unitAsc = fUnit.Size * ffReg.GetCellAscent(FontStyle.Regular) / ffReg.GetEmHeight(FontStyle.Regular);
                float unitDy = numAsc - unitAsc;

                for (int i = 0; i < 6; i++) {
                    int col = i % 3;
                    int row = i / 3;
                    float x = padX + col * (colW + gapX);
                    float y = rowY[row];

                    DrawTracked(g, labels[i], fLbl, bMuted, x, y, -0.6f, sf);

                    float ny = y + 48f;
                    float nw = DrawTracked(g, vals[i], fNum, bWhite, x - 12f, ny, -10.0f, sf);
                    if (!string.IsNullOrEmpty(units[i])) {
                        DrawTracked(g, units[i], fUnit, bMuted, x - 12f + nw + 16f, ny + unitDy, -1.6f, sf);
                    }

                    float sy = ny + 278f;
                    float dw = DrawTracked(g, deltas[i], fDelta, bLight, x, sy, -0.4f, sf);
                    if (!string.IsNullOrEmpty(baselines[i])) DrawTracked(g, "  " + dot + "  " + baselines[i], fBase, bMuted, x + dw, sy, -0.4f, sf);
                }

                DrawTracked(g, footerText, fFoot, bFaint, padX, 1334f, -0.2f, sf);
            }
            bmp.Save(outPng, ImageFormat.Png);
        }
    }
}
"@
}

$labels = @('First paint', 'Binary', 'Private WS', 'CPU', 'Pixel diff', 'GPU')
$vals = @(
    $pOurs.ToString($fmtP, $Inv),
    $exeOursM.ToString('0.00', $Inv),
    $memOurs.ToString('0.0', $Inv),
    $cpuOurs.ToString('0.0', $Inv),
    $maeStr,
    '0'
)
$units = @('ms', 'MiB', 'MiB', 'ms/s', '/ 255', 'DLLs')
$deltas = @($paintRatio, $binRatio, $memRatio, $cpuRatio, $maePct, 'pure CPU')
$baselines = @(
    ($pStock.ToString($fmtPS, $Inv) + ' ms stock'),
    ($exeStockM.ToString('0.00', $Inv) + ' MiB stock'),
    ($memStock.ToString('0.0', $Inv) + ' MiB stock'),
    ($cpuStock.ToString('0.0', $Inv) + ' ms/s stock'),
    $(if ($null -ne $maeMean) { 'same data' } else { '' }),
    'native Mica'
)
$footer = $hOurs.ToString($fmtH, $Inv) + ' ms window (' + $hStock.ToString($fmtHS, $Inv) + ' ms)  ' + $Dot + '  ' +
          $thrOurs + ' threads (' + $thrStock + ')  ' + $Dot + '  ' +
          $hndOurs.ToString('N0', $Inv) + ' handles (' + $hndStock.ToString('N0', $Inv) + ')'

if (!$hasStock) {
    $deltas[0] = 'Median of ' + $bench.launch.ours.painted_runs_ms.Count + ' launches'
    $deltas[1] = 'GUI executable'
    $deltas[2] = 'Private working set'
    $deltas[3] = 'Process CPU time'
    foreach ($i in 0..3) { $baselines[$i] = '' }
    $footer = $hOurs.ToString($fmtH, $Inv) + ' ms window  ' + $Dot + '  ' + $thrOurs + ' threads  ' + $Dot + '  ' + $hndOurs + ' handles'
}
if ($null -eq $maeMean) { $units[4] = ''; $deltas[4] = 'Not measured' }
$outDir = Split-Path -Parent $OutPng
if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) {
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
}
[AnomalyScoreboardMono]::Render($OutPng, $FontDir, $Dot, $labels, $vals, $units, $deltas, $baselines, $footer)
Write-Output ('scoreboard: ' + $OutPng)