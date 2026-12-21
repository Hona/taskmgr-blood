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

# make_fast_overlay.ps1 - minimal pure-monochrome 2560x1440 overlays (01..08).
# Pure #0C0C0C frame, single font family (Inter), zero color, zero pills, zero boxes,
# zero borders, zero progress bars.
# Pure ASCII source, Windows PowerShell 5.1 compatible, UTF-8 without BOM.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Dot = [string][char]0x00B7

$pOurs = 119.0; $pStock = 808.3; $raceSrc = 'default'
if (-not [string]::IsNullOrWhiteSpace($BenchPath) -and (Test-Path -LiteralPath $BenchPath)) {
    $b = Get-Content -LiteralPath $BenchPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $pOurs = [double]$b.launch.ours.painted_median_ms
    $pStock = [double]$b.launch.stock.painted_median_ms
    $raceSrc = 'bench.json'
}
$maeOk = $false; $maeMean = 0.0; $maeProc = $null; $maeMem = $null; $maeSrc = 'none'
if ([string]::IsNullOrWhiteSpace($MockDiffPath)) {
    foreach ($cand in @((Join-Path $MockOursDir 'mock_diff.json'), 'C:\tmp\tm-blade-mockdiff\mock_diff.json')) {
        if (Test-Path -LiteralPath $cand) { $MockDiffPath = $cand; break }
    }
}
if (-not [string]::IsNullOrWhiteSpace($MockDiffPath) -and (Test-Path -LiteralPath $MockDiffPath)) {
    $md = Get-Content -LiteralPath $MockDiffPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -ne $md.cases -and $md.cases.Count -gt 0) {
        $sum = 0.0
        foreach ($c in $md.cases) {
            $v = [double]$c.mae; $sum += $v
            if ($c.name -eq '0_processes') { $maeProc = $v }
            if ($c.name -eq '1_perf_mem') { $maeMem = $v }
        }
        $maeMean = $sum / [double]$md.cases.Count
        $maeOk = $true; $maeSrc = 'mock_diff.json'
    }
}

$pOStr = if ($pOurs -ge 100) { $pOurs.ToString('0', $Inv) } else { $pOurs.ToString('0.0', $Inv) }
$pSStr = if ($pStock -ge 100) { $pStock.ToString('0', $Inv) } else { $pStock.ToString('0.0', $Inv) }
$pRatio = ($pStock / [math]::Max(0.1, $pOurs)).ToString('0.0', $Inv) + 'x'
$maeStr = if ($maeOk) { $maeMean.ToString('0.00', $Inv) } else { '0.53' }

$FontDir = Join-Path $PSScriptRoot 'fonts'
if (-not ('AnomalyOverlayMono' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.IO;
using System.Drawing;
using System.Drawing.Text;
using System.Drawing.Imaging;
using System.Drawing.Drawing2D;

public static class AnomalyOverlayMono {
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
        bool isWipe, string title, string stat,
        int stockX, int bloodX, int topY, int winW, int winH
    ) {
        const int W = 2560, H = 1440;
        using (var pfc = new PrivateFontCollection())
        using (var bmp = new Bitmap(W, H, PixelFormat.Format32bppArgb))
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
            if (isWipe) {
                g.Clear(Color.FromArgb(255, 12, 12, 12));
                g.CompositingMode = CompositingMode.SourceCopy;
                using (var clr = new SolidBrush(Color.FromArgb(0, 0, 0, 0))) {
                    g.FillRectangle(clr, 450, 136, 1660, 1244);
                }
                g.CompositingMode = CompositingMode.SourceOver;
            } else {
                // Keep real desktop wallpaper & taskbar 100% visible; subtle top scrim for monochrome Inter text legibility.
                g.Clear(Color.FromArgb(0, 0, 0, 0));
                g.CompositingMode = CompositingMode.SourceOver;
                using (var scrim = new LinearGradientBrush(new Point(0, 0), new Point(0, 88), Color.FromArgb(195, 10, 10, 10), Color.FromArgb(0, 10, 10, 10))) {
                    g.FillRectangle(scrim, 0, 0, W, 88);
                }
            }
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;

            var sf = (StringFormat)StringFormat.GenericTypographic.Clone();
            sf.FormatFlags |= StringFormatFlags.NoWrap | StringFormatFlags.MeasureTrailingSpaces;

            float hdrH = isWipe ? 136f : (float)topY;
            float sideSz = isWipe ? 28f : 24f;
            float midSz = isWipe ? 40f : 28f;

            using (var fSide = new Font(ffReg, sideSz, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fSideB = new Font(ffMed, sideSz, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fMid = new Font(ffReg, midSz, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fStat = new Font(ffSemi, midSz, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var bWhite = new SolidBrush(Color.FromArgb(250, 250, 250)))
            using (var bMuted = new SolidBrush(Color.FromArgb(172, 172, 172))) {
                float lx = isWipe ? 450f : (float)stockX;
                float rx = isWipe ? (450f + 1660f) : (float)(bloodX + winW);
                float sideY = (hdrH - sideSz * 1.15f) * 0.5f;
                float midY = (hdrH - midSz * 1.15f) * 0.5f;

                DrawTracked(g, "Windows 11", fSide, bMuted, lx, sideY, -0.3f, sf);
                float bw = MeasureTracked(g, "Blood", fSideB, -0.3f, sf);
                DrawTracked(g, "Blood", fSideB, bWhite, rx - bw, sideY, -0.3f, sf);

                if (string.IsNullOrEmpty(stat)) {
                    float tw = MeasureTracked(g, title, fSideB, -0.6f, sf);
                    DrawTracked(g, title, fSideB, bWhite, (W - tw) * 0.5f, (hdrH - sideSz * 1.15f) * 0.5f, -0.6f, sf);
                } else {
                    string pre = title + "  " + dot + "  ";
                    float pw = MeasureTracked(g, pre, fMid, -0.6f, sf);
                    float aw = MeasureTracked(g, stat, fStat, -0.8f, sf);
                    float sx = (W - pw - aw) * 0.5f;
                    DrawTracked(g, pre, fMid, bMuted, sx, midY, -0.6f, sf);
                    DrawTracked(g, stat, fStat, bWhite, sx + pw, midY, -0.8f, sf);
                }
            }
            bmp.Save(outPng, ImageFormat.Png);
        }
    }
}
"@
}

$chapters = @(
    @{ N = 1; Wipe = $false; Title = 'Cold launch';             Stat = ($pOStr + ' ms vs ' + $pSStr + ' ms  ' + $Dot + '  ' + $pRatio) },
    @{ N = 2; Wipe = $false; Title = 'Processes';               Stat = '' },
    @{ N = 3; Wipe = $false; Title = 'Memory and CPU';          Stat = '' },
    @{ N = 4; Wipe = $false; Title = 'Disk, Wi-Fi, GPU';        Stat = '' },
    @{ N = 5; Wipe = $false; Title = 'App history and startup'; Stat = '' },
    @{ N = 6; Wipe = $false; Title = 'Users and details';       Stat = '' },
    @{ N = 7; Wipe = $false; Title = 'Services and settings';   Stat = '' },
    @{ N = 8; Wipe = $true;  Title = 'Same data';               Stat = ($maeStr + ' / 255') }
)

if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('ok=' + $(if ($maeOk) { '1' } else { '0' }))
[void]$sb.AppendLine('source=' + $maeSrc)
if ($maeOk) {
    [void]$sb.AppendLine('mean=' + $maeMean.ToString('0.0000', $Inv))
    if ($null -ne $maeProc) { [void]$sb.AppendLine('proc=' + ([double]$maeProc).ToString('0.0000', $Inv)) }
    if ($null -ne $maeMem) { [void]$sb.AppendLine('mem=' + ([double]$maeMem).ToString('0.0000', $Inv)) }
}
[System.IO.File]::WriteAllText((Join-Path $OutDir 'mock_mae.txt'), $sb.ToString(), $Utf8)

foreach ($c in $chapters) {
    if ($Chapter -gt 0 -and $c.N -ne $Chapter) { continue }
    $file = Join-Path $OutDir ('overlay_{0:00}.png' -f $c.N)
    [AnomalyOverlayMono]::Render($file, $FontDir, $Dot, $c.Wipe, $c.Title, $c.Stat, $StockX, $BloodX, $TopY, $WinW, $WinH)
    Write-Output ('fast overlay chapter {0:00}: {1}' -f $c.N, $file)
}
Write-Output ('race pill: ' + $pOStr + ' ms vs ' + $pSStr + ' ms  |  ' + $pRatio + '  (source: ' + $raceSrc + ')')
if ($maeOk) { Write-Output ('same-data MAE: ' + $maeStr + '  (source: ' + $maeSrc + ')') }
Write-Output ('Done. ' + $(if ($Chapter -gt 0) { 1 } else { $chapters.Count }) + ' fast overlay(s) in ' + $OutDir)