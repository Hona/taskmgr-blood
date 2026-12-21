# extract_exact_mocks.ps1 - same-data mock extraction for the Task Manager replica.
#
# Reads the 8 frozen REF screenshots (real Windows 11 Taskmgr.exe at 1.5x DPI),
# samples the exact graph curves, composition bar, sidebar mini-graphs, heat-map
# cell levels, scrollbar thumb geometry and 24x24 RGBA icons straight from the
# reference pixels, merges them with the ground-truth row text, and writes
# deterministic mock_<name>.json + icons_<name>\slot_N.rgba files that
# tm_mock.c (TASKMGR_MOCK_JSON / TASKMGR_MOCK_ICONS) can load.
#
# Pure bitmap math: never launches a GUI, never touches settings.json.
# Windows PowerShell 5.1 compatible, pure ASCII (JSON non-ASCII is \uXXXX escaped).
#
# Usage:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File extract_exact_mocks.ps1 `
#       -RefDir "C:\tmp\tm-blade-ref" -OutDir "C:\tmp\tm-blade-mocks"

param(
    [string]$RefDir = "C:\tmp\tm-blade-ref",
    [string]$OutDir = "C:\tmp\tm-blade-mocks"
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Drawing

$cs = @"
using System;
using System.Collections;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public class MxImg {
    public int W, H;
    public int[] A;
    static Dictionary<string, MxImg> cache = new Dictionary<string, MxImg>();
    public static MxImg Load(string path) {
        MxImg m;
        if (cache.TryGetValue(path, out m)) return m;
        m = new MxImg(path);
        cache[path] = m;
        return m;
    }
    MxImg(string path) {
        using (Bitmap b = new Bitmap(path)) {
            W = b.Width; H = b.Height; A = new int[W * H];
            BitmapData bd = b.LockBits(new Rectangle(0, 0, W, H), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            int stride = bd.Stride;
            byte[] row = new byte[W * 4];
            for (int y = 0; y < H; y++) {
                Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)y * stride), row, 0, W * 4);
                for (int x = 0; x < W; x++) A[y * W + x] = (row[x * 4 + 3] << 24) | (row[x * 4 + 2] << 16) | (row[x * 4 + 1] << 8) | row[x * 4];
            }
            b.UnlockBits(bd);
        }
    }
    public int R(int x, int y) { if (x < 0 || y < 0 || x >= W || y >= H) return 0; return (A[y * W + x] >> 16) & 255; }
    public int G(int x, int y) { if (x < 0 || y < 0 || x >= W || y >= H) return 0; return (A[y * W + x] >> 8) & 255; }
    public int B(int x, int y) { if (x < 0 || y < 0 || x >= W || y >= H) return 0; return A[y * W + x] & 255; }
    public int RGB(int x, int y) { if (x < 0 || y < 0 || x >= W || y >= H) return 0; return A[y * W + x] & 0xFFFFFF; }
    public int PatchMedian(int x0, int y0, int w, int h) {
        int n = 0;
        int[] rs = new int[w * h]; int[] gs = new int[w * h]; int[] bs = new int[w * h];
        for (int y = y0; y < y0 + h; y++) for (int x = x0; x < x0 + w; x++) { rs[n] = R(x, y); gs[n] = G(x, y); bs[n] = B(x, y); n++; }
        Array.Sort(rs, 0, n); Array.Sort(gs, 0, n); Array.Sort(bs, 0, n);
        return (rs[n / 2] << 16) | (gs[n / 2] << 8) | bs[n / 2];
    }
    public static double Dist(int c1, int c2) {
        double dr = ((c1 >> 16) & 255) - ((c2 >> 16) & 255);
        double dg = ((c1 >> 8) & 255) - ((c2 >> 8) & 255);
        double db = (c1 & 255) - (c2 & 255);
        return Math.Sqrt(dr * dr + dg * dg + db * db);
    }
    public static int IconInk(string path, int x0, int y0) {
        MxImg img = Load(path);
        int cnt = 0;
        // Skip the outer 2px window border so a clipped row at the bottom edge is not
        // mistaken for icon ink.
        for (int y = y0; y < y0 + 24 && y < img.H - 2; y++) for (int x = x0; x < x0 + 24 && x < img.W - 2; x++) {
            int c = img.RGB(x, y);
            int d = Math.Abs(((c >> 16) & 255) - 0x19) + Math.Abs(((c >> 8) & 255) - 0x19) + Math.Abs((c & 255) - 0x19);
            if (d > 8) cnt++;
        }
        return cnt;
    }
    static int MedianColor(int[] vals) { Array.Sort(vals); return vals[vals.Length / 2]; }
    public static byte[] CropIcon(string path, int x0, int y0, int[] keyColors, int hardTol, int softTol) {
        MxImg img = Load(path);
        List<int> keys = new List<int>();
        if (keyColors != null) keys.AddRange(keyColors);
        int[] ring = new int[96]; int rn = 0;
        for (int i = 0; i < 24; i++) {
            if (y0 - 2 >= 0) ring[rn++] = img.RGB(x0 + i, y0 - 2);
            if (y0 + 26 < img.H) ring[rn++] = img.RGB(x0 + i, y0 + 26);
            if (x0 - 2 >= 0) ring[rn++] = img.RGB(x0 - 2, y0 + i);
            if (x0 + 26 < img.W) ring[rn++] = img.RGB(x0 + 26, y0 + i);
        }
        if (rn > 0) {
            int[] rv = new int[rn]; int[] gv = new int[rn]; int[] bv = new int[rn];
            for (int i = 0; i < rn; i++) { rv[i] = (ring[i] >> 16) & 255; gv[i] = (ring[i] >> 8) & 255; bv[i] = ring[i] & 255; }
            keys.Add((MedianColor(rv) << 16) | (MedianColor(gv) << 8) | MedianColor(bv));
        }
        byte[] o = new byte[24 * 24 * 4];
        for (int y = 0; y < 24; y++) for (int x = 0; x < 24; x++) {
            int sx = x0 + x, sy = y0 + y; int q = (y * 24 + x) * 4;
            if (sx < 0 || sy < 0 || sx >= img.W || sy >= img.H) continue;
            int c = img.RGB(sx, sy);
            int r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255;
            double best = 1e9; int kb = 0;
            for (int i = 0; i < keys.Count; i++) { double d = Dist(c, keys[i]); if (d < best) { best = d; kb = keys[i]; } }
            if (best <= hardTol) { o[q] = 0; o[q + 1] = 0; o[q + 2] = 0; o[q + 3] = 0; }
            else if (best < softTol) {
                double a = (best - hardTol) / (double)(softTol - hardTol);
                if (a < 0) a = 0; if (a > 1) a = 1;
                double af = a; if (af < 0.08) af = 0.08;
                int kr = (kb >> 16) & 255, kg = (kb >> 8) & 255, kbb = kb & 255;
                int rr = (int)Math.Round((r - kr * (1.0 - af)) / af);
                int gg = (int)Math.Round((g - kg * (1.0 - af)) / af);
                int bb = (int)Math.Round((b - kbb * (1.0 - af)) / af);
                if (rr < 0) rr = 0; if (rr > 255) rr = 255;
                if (gg < 0) gg = 0; if (gg > 255) gg = 255;
                if (bb < 0) bb = 0; if (bb > 255) bb = 255;
                o[q] = (byte)rr; o[q + 1] = (byte)gg; o[q + 2] = (byte)bb;
                o[q + 3] = (byte)Math.Round(a * 255.0);
            } else { o[q] = (byte)r; o[q + 1] = (byte)g; o[q + 2] = (byte)b; o[q + 3] = 255; }
        }
        return o;
    }
    public static byte[] CropIcon16(string path, int x0, int y0, int[] keyColors, int hardTol, int softTol) {
        MxImg img = Load(path);
        List<int> keys = new List<int>();
        if (keyColors != null) keys.AddRange(keyColors);
        int[] ring = new int[64]; int rn = 0;
        for (int i = 0; i < 16; i++) {
            if (y0 - 2 >= 0) ring[rn++] = img.RGB(x0 + i, y0 - 2);
            if (y0 + 18 < img.H) ring[rn++] = img.RGB(x0 + i, y0 + 18);
            if (x0 - 2 >= 0) ring[rn++] = img.RGB(x0 - 2, y0 + i);
            if (x0 + 18 < img.W) ring[rn++] = img.RGB(x0 + 18, y0 + i);
        }
        if (rn > 0) {
            int[] rv = new int[rn]; int[] gv = new int[rn]; int[] bv = new int[rn];
            for (int i = 0; i < rn; i++) { rv[i] = (ring[i] >> 16) & 255; gv[i] = (ring[i] >> 8) & 255; bv[i] = ring[i] & 255; }
            keys.Add((MedianColor(rv) << 16) | (MedianColor(gv) << 8) | MedianColor(bv));
        }
        byte[] o = new byte[16 * 16 * 4];
        for (int y = 0; y < 16; y++) for (int x = 0; x < 16; x++) {
            int sx = x0 + x, sy = y0 + y; int q = (y * 16 + x) * 4;
            if (sx < 0 || sy < 0 || sx >= img.W || sy >= img.H) continue;
            int c = img.RGB(sx, sy);
            int r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255;
            double best = 1e9; int kb = 0;
            for (int i = 0; i < keys.Count; i++) { double d = Dist(c, keys[i]); if (d < best) { best = d; kb = keys[i]; } }
            if (best <= hardTol) { o[q] = 0; o[q + 1] = 0; o[q + 2] = 0; o[q + 3] = 0; }
            else if (best < softTol) {
                double a = (best - hardTol) / (double)(softTol - hardTol);
                if (a < 0) a = 0; if (a > 1) a = 1;
                double af = a; if (af < 0.08) af = 0.08;
                int kr = (kb >> 16) & 255, kg = (kb >> 8) & 255, kbb = kb & 255;
                int rr = (int)Math.Round((r - kr * (1.0 - af)) / af);
                int gg = (int)Math.Round((g - kg * (1.0 - af)) / af);
                int bb = (int)Math.Round((b - kbb * (1.0 - af)) / af);
                if (rr < 0) rr = 0; if (rr > 255) rr = 255;
                if (gg < 0) gg = 0; if (gg > 255) gg = 255;
                if (bb < 0) bb = 0; if (bb > 255) bb = 255;
                o[q] = (byte)rr; o[q + 1] = (byte)gg; o[q + 2] = (byte)bb;
                o[q + 3] = (byte)Math.Round(a * 255.0);
            } else { o[q] = (byte)r; o[q + 1] = (byte)g; o[q + 2] = (byte)b; o[q + 3] = 255; }
        }
        return o;
    }
    public static double[] SampleCurve(string path, int x0, int x1, int yTop, int yBot, int n) {
        return SampleCurveEx(path, x0, x1, x1, yTop, yBot, n, 0, 0, -1, -1);
    }
    // Same as SampleCurve, but ignores blue-ish pixels inside an exclusion rectangle
    // (used by the main memory graph to skip the ClearType fringes of the floating
    // "In use" hover tooltip baked into the REF capture).
    public static double[] SampleCurveEx(string path, int x0, int x1, int xMax, int yTop, int yBot, int n, int exL, int exT, int exR, int exB) {
        MxImg img = Load(path);
        double[] v = new double[n];
        double denom = (double)(yBot - yTop); if (denom < 1.0) denom = 1.0;
        for (int i = 0; i < n; i++) {
            int x = x0 + (int)Math.Round((double)i * (x1 - x0) / (double)(n - 1));
            if (x > xMax) x = xMax;
            int found = -1;
            for (int y = yTop; y <= yBot; y++) {
                if (exR >= exL && x >= exL && x <= exR && y >= exT && y <= exB) continue;
                if (img.B(x, y) - img.R(x, y) > 45 && img.B(x, y) > 120) { found = y; break; }
            }
            if (found >= 0) {
                double val = (yBot - found) * 100.0 / denom;
                if (val < 0.0) val = 0.0; if (val > 100.0) val = 100.0;
                v[i] = Math.Round(val, 2);
            } else v[i] = 0.0;
        }
        return v;
    }
    // Sidebar mini-graph sampler: REF draws CPU cyan, Memory blue, Network pink, GPU violet,
    // so detect any saturated (non-gray) curve/fill pixel scanning top -> bottom.
    public static double[] SampleMiniCurve(string path, int x0, int x1, int yTop, int yBot, int n) {
        MxImg img = Load(path);
        double[] v = new double[n];
        int yZero = yBot - 1;
        double denom = (double)(yZero - yTop); if (denom < 1.0) denom = 1.0;
        for (int i = 0; i < n; i++) {
            int x = x0 + (int)Math.Round((double)i * (x1 - x0) / (double)(n - 1));
            int found = -1;
            for (int y = yTop; y <= yBot; y++) {
                int r = img.R(x, y), g = img.G(x, y), b = img.B(x, y);
                int mx = Math.Max(r, Math.Max(g, b)), mn = Math.Min(r, Math.Min(g, b));
                if (mx - mn >= 28) { found = y; break; }
            }
            if (found >= 0) {
                double val = (yZero - found) * 100.0 / denom;
                if (val < 0.0) val = 0.0; if (val > 100.0) val = 100.0;
                v[i] = Math.Round(val, 2);
            } else v[i] = 0.0;
        }
        return v;
    }
    public static double[] SampleComp(string path, int y, int xInnerL, int xInnerR, double canvasLeftPx, double canvasWpx) {
        MxImg img = Load(path);
        List<double> centers = new List<double>();
        int runS = -1;
        for (int x = xInnerL; x <= xInnerR + 1; x++) {
            bool div = false;
            if (x <= xInnerR) div = (img.B(x, y) - img.R(x, y) > 50 && img.B(x, y) > 120);
            if (div && runS < 0) runS = x;
            if (!div && runS >= 0) { centers.Add((runS + (x - 1)) / 2.0); runS = -1; }
        }
        double[] res = new double[4];
        if (centers.Count >= 2) {
            double d1 = centers[0], d2 = centers[1];
            double f0 = (d1 - canvasLeftPx) / canvasWpx;
            double f1 = (d2 - d1) / canvasWpx;
            if (f0 < 0) f0 = 0.0; if (f1 < 0) f1 = 0.0;
            res[0] = Math.Round(f0, 6); res[1] = Math.Round(f1, 6); res[2] = 0.0;
            res[3] = Math.Round(1.0 - res[0] - res[1], 6);
        } else if (centers.Count == 1) {
            double d1 = centers[0];
            double f0 = (d1 - canvasLeftPx) / canvasWpx;
            if (f0 < 0) f0 = 0.0;
            res[0] = Math.Round(f0, 6); res[1] = 0.0; res[2] = 0.0;
            res[3] = Math.Round(1.0 - res[0], 6);
        }
        return res;
    }
    public static int[] FindThumb(string path, int x0, int x1, int y0, int y1) {
        MxImg img = Load(path);
        int bestLen = 0, bestTop = -1, bestBot = -1, bestCol = -1;
        for (int x = x0; x <= x1; x++) {
            int runS = -1;
            for (int y = y0; y <= y1 + 1; y++) {
                bool ok = false;
                if (y <= y1) {
                    int r = img.R(x, y), g = img.G(x, y), b = img.B(x, y);
                    int mx = Math.Max(r, Math.Max(g, b)), mn = Math.Min(r, Math.Min(g, b));
                    ok = (mx - mn <= 10 && r >= 100 && r <= 205);
                }
                if (ok && runS < 0) runS = y;
                if (!ok && runS >= 0) {
                    int len = y - runS;
                    if (len > bestLen) { bestLen = len; bestTop = runS; bestBot = y - 1; bestCol = x; }
                    runS = -1;
                }
            }
        }
        return new int[] { bestTop, bestBot, bestLen, bestCol };
    }
}

public static class MxJson {
    public static string Serialize(object o) { StringBuilder sb = new StringBuilder(); Write(sb, o); return sb.ToString(); }
    static void Write(StringBuilder sb, object o) {
        while (o != null && o.GetType().FullName == "System.Management.Automation.PSObject") {
            System.Reflection.PropertyInfo pi = o.GetType().GetProperty("BaseObject");
            o = pi.GetValue(o, null);
        }
        if (o == null) { sb.Append("null"); return; }
        string s = o as string;
        if (s != null) { WriteStr(sb, s); return; }
        if (o is bool) { sb.Append(((bool)o) ? "true" : "false"); return; }
        if (o is int || o is long || o is short || o is byte) { sb.Append(Convert.ToInt64(o).ToString(CultureInfo.InvariantCulture)); return; }
        if (o is double) { sb.Append(((double)o).ToString("R", CultureInfo.InvariantCulture)); return; }
        if (o is float) { sb.Append(((float)o).ToString("R", CultureInfo.InvariantCulture)); return; }
        IDictionary d = o as IDictionary;
        if (d != null) {
            sb.Append('{'); bool first = true;
            foreach (DictionaryEntry e in d) {
                if (!first) sb.Append(','); first = false;
                WriteStr(sb, Convert.ToString(e.Key, CultureInfo.InvariantCulture));
                sb.Append(':'); Write(sb, e.Value);
            }
            sb.Append('}'); return;
        }
        IEnumerable en = o as IEnumerable;
        if (en != null) {
            sb.Append('['); bool first = true;
            foreach (object it in en) { if (!first) sb.Append(','); first = false; Write(sb, it); }
            sb.Append(']'); return;
        }
        throw new Exception("MxJson: unsupported type " + o.GetType().FullName);
    }
    static void WriteStr(StringBuilder sb, string s) {
        sb.Append('"');
        for (int i = 0; i < s.Length; i++) {
            char c = s[i];
            if (c == '"') sb.Append("\\\"");
            else if (c == '\\') sb.Append("\\\\");
            else if (c < (char)0x20) sb.AppendFormat("\\u{0:X4}", (int)c);
            else if (c < (char)0x7F) sb.Append(c);
            else sb.AppendFormat("\\u{0:X4}", (int)c);
        }
        sb.Append('"');
    }
}
"@

Add-Type -TypeDefinition $cs -ReferencedAssemblies System.Drawing

# ---------------------------------------------------------------------------
# Paths and shared helpers
# ---------------------------------------------------------------------------
$Ref = $RefDir
if (-not (Test-Path (Join-Path $Ref "0_processes.png"))) {
    $alt = Join-Path $RefDir "tm-blade-ref"
    if (Test-Path (Join-Path $alt "0_processes.png")) { $Ref = $alt }
}
if (-not (Test-Path (Join-Path $Ref "0_processes.png"))) {
    throw ("REF PNGs not found under " + $RefDir + " (looked in RefDir and RefDir\tm-blade-ref)")
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# Heat-map cell palette sampled from REF (level 0..4)
$HeatPalette = @(0x1D1F21, 0x21262A, 0x262D34, 0x2C3640, 0x34414E)
# Background colors that may surround an icon and must be keyed to alpha=0
$script:keys = [int[]]@(0x191919, 0x272727, 0x162430)
$script:slot = 3
$script:iconDir = ""
$script:nextPid = 1000

$U_REG = [string][char]0x00AE
$U_TM = [string][char]0x2122
$U_DEG = [string][char]0x00B0

function New-List { return ,(New-Object System.Collections.ArrayList) }

function Get-Heat([MxImg]$img, [int]$x, [int]$y) {
    $c = $img.PatchMedian($x, $y, 6, 4)
    # Hovered / selected rows repaint every heat cell (hover #27292B / #2B2F35, select #2B2F34);
    # the underlying heat level is not observable there, so report 0.
    if ([MxImg]::Dist($c, 0x27292B) -le 3.5) { return 0 }
    if ([MxImg]::Dist($c, 0x2B2F35) -le 3.5) { return 0 }
    if ([MxImg]::Dist($c, 0x2B2F34) -le 3.5) { return 0 }
    if ([MxImg]::Dist($c, 0x272727) -le 3.5) { return 0 }
    if ([MxImg]::Dist($c, 0x162430) -le 3.5) { return 0 }
    $best = 0
    $bd = 1e9
    for ($i = 0; $i -lt $HeatPalette.Count; $i++) {
        $d = [MxImg]::Dist($c, [int]$HeatPalette[$i])
        if ($d -lt $bd) { $bd = $d; $best = $i }
    }
    if ($bd -le 24.0) { return $best }
    return 0
}

function Get-Swatch([MxImg]$img, [int]$x, [int]$y) {
    return $img.PatchMedian($x, $y, 6, 5)
}

function Reset-IconDir([string]$dir) {
    if (Test-Path $dir) {
        Get-ChildItem -Path $dir -Filter "slot_*.rgba" | ForEach-Object { Remove-Item $_.FullName -Force }
    } else {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
}

function Add-IconAt([int]$slot, [byte[]]$raw) {
    $p = Join-Path $script:iconDir ("slot_" + $slot + ".rgba")
    [System.IO.File]::WriteAllBytes($p, $raw)
}

function Add-RowIcon([string]$imgPath, [int]$x, [int]$y) {
    if ($x -lt 0 -or $y -lt 0) { return 0 }
    if ([MxImg]::IconInk($imgPath, $x, $y) -le 2) { return 0 }
    $raw = [MxImg]::CropIcon($imgPath, $x, $y, $script:keys, 4, 18)
    $slot = $script:slot
    Add-IconAt $slot $raw
    $script:slot = $slot + 1
    return $slot
}

function Add-RowIcon16([string]$imgPath, [int]$x, [int]$y) {
    if ($x -lt 0 -or $y -lt 0) { return 0 }
    if ([MxImg]::IconInk($imgPath, $x - 4, $y - 4) -le 2) { return 0 }
    $raw = [MxImg]::CropIcon16($imgPath, $x, $y, $script:keys, 2, 8)
    $slot = $script:slot
    Add-IconAt $slot $raw
    $script:slot = $slot + 1
    return $slot
}

function Write-LogoSlot([string]$imgPath) {
    $raw = [MxImg]::CropIcon($imgPath, 27, 24, $script:keys, 4, 18)
    Add-IconAt 1 $raw
    $script:slot = 3
}

function Save-Mock([string]$name, $mock) {
    $json = [MxJson]::Serialize($mock)
    $path = Join-Path $OutDir ("mock_" + $name + ".json")
    [System.IO.File]::WriteAllBytes($path, [System.Text.Encoding]::ASCII.GetBytes($json))
    $nIcons = 0
    if ($script:iconDir -ne "" -and (Test-Path $script:iconDir)) {
        $nIcons = @(Get-ChildItem -Path $script:iconDir -Filter "slot_*.rgba").Count
    }
    Write-Output ("WROTE {0}  json={1} bytes  icons={2} (next slot {3})" -f $path, $json.Length, $nIcons, $script:slot)
}

# Replica scrollbar formulas (see processes.blood / tables.blood) -> virtual total
# that makes our scrollbar thumb exactly as tall as the REF thumb.
function Get-TotalOverride([string]$kind, [double]$winH, [double]$thumbPx) {
    $thumbPt = $thumbPx / 1.5
    if ($thumbPt -le 0) { return 0 }
    $total = 0.0
    if ($kind -eq "procs") {
        $listTop = 52.0 + 49.0 + 53.0 + 2.0
        $listH = $winH - $listTop
        $vis = [Math]::Floor(($listH + 2.0) / 28.0) + 2.0
        $track = $listH - 34.0
        $total = $track * $vis / $thumbPt
    } elseif ($kind -eq "hist") {
        $bodyH = $winH - 52.0 - 2.667 - (49.0 + 1.333 + 59.333 + 36.0 + 1.333)
        $vis = $bodyH / 28.0
        $usable = $bodyH - 2.0 * 17.333
        $total = $usable * $vis / $thumbPt
    } elseif ($kind -eq "startup") {
        $bodyH = $winH - 52.0 - 2.667 - (49.0 + 1.333 + 48.667 + 36.0 + 1.333)
        $vis = $bodyH / 28.0
        $usable = $bodyH - 2.0 * 17.333
        $total = $usable * $vis / $thumbPt
    } elseif ($kind -eq "details") {
        $trackH = ($winH - 52.0 - 2.667) - (49.0 + 1.333)
        $bodyH = $trackH - 21.333
        $vis = $bodyH / 19.333
        $usable = $trackH - 2.0 * 18.0
        $total = $usable * $vis / $thumbPt
    } elseif ($kind -eq "services") {
        $trackH = ($winH - 52.0 - 2.667) - (49.0 + 1.333)
        $bodyH = $trackH - 23.333
        $vis = $bodyH / 21.333
        $usable = $trackH - 2.0 * 18.0
        $total = $usable * $vis / $thumbPt
    }
    return [int][Math]::Round($total)
}

function New-BaseMock([int]$tab, [int]$sub) {
    $m = [ordered]@{}
    $m.sort_col = 0
    $m.sort_asc = 1
    $m.group_by_type = 1
    $m.sel_row = -1
    $m.hover_x = -100
    $m.hover_y = -100
    $m.show_logical_cpu = 0
    $m.show_kernel_times = 0
    $m.show_values = 1
    $m.show_full_user = 0
    $m.scroll_pos = 0
    $m.accent_rgb = 10398638
    $m.grid_offset = 1
    $m.detail_sel_pid = 0
    $m.active_tab = $tab
    $m.tab = $tab
    $m.sub = $sub
    $m.hdr_cpu = "0%"
    $m.hdr_mem = "33%"
    $m.hdr_disk = "0%"
    $m.hdr_net = "0%"
    $m.hdr_gpu = "0%"
    $m.os_ver = "Windows 11 Pro (Build 26200)"
    $m.bios_time = "5.3 seconds"
    $m.hist_since = "Resource usage since 20/11/2026 for current user and system accounts."
    $m.cpu_brand = "12th Gen Intel(R) Core(TM) i7-12800H"
    $m.mem_hdr_right = "32.0 GB DDR5"
    $m.mem_top_scale = "31.7 GB"
    $m.cpu_logical = 20
    $m.cpu_cores = 14
    $m.cpu_sockets = 1
    $m.total_threads = 3842
    $m.total_handles = 142310
    $m.dpi_scale = 1.5
    $m.mem_slots_used = 2
    $m.mem_slots_total = 2
    $m.cpu_virt = 1
    $m.mem_pct = 33.4
    $m.mem_used_gb = 10.6
    $m.mem_total_gb = 31.7
    $m.mem_avail_gb = 21.1
    $m.cpu_ghz = 2.25
    $m.cpu_base_ghz = 2.4
    $m.uptime_sec = 100000
    return $m
}

function New-SecRow([int]$secId, [string]$title) {
    return [ordered]@{
        kind = 0; pid = 0; child_count = 0; expanded = 0; icon = 0; status_flags = 0; group_id = 0; sec_id = $secId;
        heat = @(0, 0, 0, 0, 0); name = $title; status = ""; cpu = ""; mem = ""; disk = ""; net = ""; gpu = ""; gpu_eng = "";
        exe_name = ""; cmdline = ""; publisher = ""; pid_str = ""; sec_title = $title
    }
}

function New-ProcRow {
    param([int]$icon, [string]$name, [int]$children, [string]$status, [int]$flags, [string]$cpu, [string]$mem, [string]$disk, [string]$net, [int[]]$heat, [int]$secId, [string]$exe)
    $pidV = $script:nextPid
    $script:nextPid = $script:nextPid + 1
    return [ordered]@{
        kind = 1; pid = $pidV; child_count = $children; expanded = 0; icon = $icon; status_flags = $flags; group_id = $pidV; sec_id = $secId;
        heat = $heat; name = $name; status = $status; cpu = $cpu; mem = $mem; disk = $disk; net = $net; gpu = ""; gpu_eng = "";
        exe_name = $exe; cmdline = ""; publisher = ""; pid_str = [string]$pidV; sec_title = ""
    }
}

function New-Zeros60 {
    $a = New-List
    for ($i = 0; $i -lt 60; $i++) { [void]$a.Add(0.0) }
    return ,$a
}

function New-Curve60([double[]]$vals) {
    $a = New-List
    for ($i = 0; $i -lt 60; $i++) { [void]$a.Add([double]$vals[$i]) }
    return ,$a
}

# ---------------------------------------------------------------------------
# Tab 0: Processes (0_processes.png, 1804x1352) and compact rail (sbs_0_processes.png, 1224x1322)
# ---------------------------------------------------------------------------
$script:ProcRowsMain = @(
    "1|Task Manager|5.5%|60.8 MB|0 MB/s|0 Mbps",
    "1|Terminal|0%|111.3 MB|0 MB/s|0 Mbps",
    "0|AggregatorHost.exe|0%|3.1 MB|0 MB/s|0 Mbps",
    "0|browse.exe|0%|0.3 MB|0 MB/s|0 Mbps",
    "1|ChatGPT|0%|372.5 MB|0 MB/s|0 Mbps",
    "1|Claude|0%|1.2 MB|0 MB/s|0 Mbps",
    "1|Command Palette|0%|115.1 MB|0 MB/s|0 Mbps",
    "0|Comp AI Device Agent.exe|0%|80.1 MB|0 MB/s|0 Mbps",
    "0|Crashpad|0%|1.4 MB|0 MB/s|0 Mbps",
    "0|CrossDeviceResume.exe|0%|4.4 MB|0 MB/s|0 Mbps",
    "0|dasHost.exe|0%|5.5 MB|0 MB/s|0 Mbps",
    "0|GameInputRawInputProxy.exe|0%|0.4 MB|0 MB/s|0 Mbps",
    "0|GameInputRedistService.exe|0%|1.8 MB|0 MB/s|0 Mbps",
    "1|Gaming Services|0%|6.2 MB|0 MB/s|0 Mbps",
    "0|Host Process for Windows Tas...|0%|3.2 MB|0 MB/s|0 Mbps",
    "1|Hyper-V Host Compute Service|0%|1.6 MB|0 MB/s|0 Mbps",
    "1|Intel HD Graphics Drivers for ...|0%|0.4 MB|0 MB/s|0 Mbps",
    "0|Intel_PIE_Service.exe|0%|0.6 MB|0 MB/s|0 Mbps",
    "0|Microsoft Defender Session H...|0%|0.4 MB|0 MB/s|0 Mbps",
    "0|Microsoft Edge WebView2|0%|4.0 MB|0 MB/s|0 Mbps",
    "1|Microsoft Windows Search In...|0%|9.1 MB|0 MB/s|0 Mbps",
    "0|nvcontainer.exe|0%|5.8 MB|0 MB/s|0 Mbps",
    "0|NVIDIA Container|0%|52.1 MB|0 MB/s|0 Mbps",
    "0|PhoneExperienceHost.exe|0%|39.3 MB|0 MB/s|0 Mbps"
)

$script:ProcRowsSbs = @(
    "1|Task Manager||0|0%|65.2 MB|0 MB/s|0 Mbps",
    "1|WindowsTerminal.exe||0|0%|111.3 MB|0 MB/s|0 Mbps",
    "0|browse.exe||0|0%|0.3 MB|0 MB/s|0 Mbps",
    "0|ChatGPT.exe||0|0%|1.7 MB|0 MB/s|0 Mbps",
    "0|Codex|Efficiency ...|1|0%|10.4 MB|0 MB/s|0 Mbps",
    "0|Codex||0|0%|7.1 MB|0 MB/s|0 Mbps",
    "0|Crashpad||0|0%|1.4 MB|0 MB/s|0 Mbps",
    "0|fontdrvhost.exe||0|0%|0.3 MB|0 MB/s|0 Mbps",
    "0|GameInputRawInputProxy.exe||0|0%|0.4 MB|0 MB/s|0 Mbps",
    "1|GamingServices||0|0%|6.1 MB|0 MB/s|0 Mbps",
    "1|Intel HD Graphics Drivers for ...||0|0%|0.4 MB|0 MB/s|0 Mbps",
    "0|Microsoft Defender Session H...||0|0%|0.4 MB|0 MB/s|0 Mbps",
    "0|NVDisplay.Container.exe||0|0%|52.1 MB|0 MB/s|0 Mbps",
    "0|PowerToys.ColorPickerUI.exe||0|0%|18.8 MB|0 MB/s|0 Mbps",
    "0|PowerToys.KeyboardManager...||0|0%|0.6 MB|0 MB/s|0 Mbps",
    "0|RazerAppEngine||0|0%|19.7 MB|0 MB/s|0 Mbps",
    "0|RazerAppEngine.exe||0|0%|23.5 MB|0 MB/s|0 Mbps",
    "0|Renderer||0|0%|27.5 MB|0 MB/s|0 Mbps",
    "0|RtkAudUService64.exe||0|0%|3.9 MB|0 MB/s|0 Mbps",
    "0|Runtime Broker||0|0%|4.5 MB|0 MB/s|0 Mbps",
    "0|RzDLLService_v1.0.29.0.exe||0|0%|51.9 MB|0 MB/s|0 Mbps",
    "0|SearchIndexer.exe||0|0%|9.1 MB|0 MB/s|0 Mbps",
    "0|SecurityHealthService.exe||0|0%|4.6 MB|0 MB/s|0 Mbps"
)

function Build-ProcessesCase {
    param([string]$name, [string]$pngName, [int]$iconX, [int]$nmX, [int]$cpuX, [int]$memX, [int]$diskX, [int]$netX, [int]$nav, [bool]$sbs)
    $p = Join-Path $Ref $pngName
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name + " (missing " + $p + ")"); return }
    $img = [MxImg]::Load($p)
    $W = $img.W; $H = $img.H
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 0 0
    $m.proc_total_override = 0
    $rows = New-List
    if ($sbs) { $nFirst = 2; $nBg = 21 } else { $nFirst = 2; $nBg = 22 }
    $data = $script:ProcRowsMain
    if ($sbs) { $data = $script:ProcRowsSbs }
    $tops = New-List
    [void]$tops.Add(292); [void]$tops.Add(334)
    for ($k = 0; $k -lt $nBg; $k++) { [void]$tops.Add(434 + 42 * $k) }
    # Section 1
    [void]$rows.Add((New-SecRow 0 "Apps (2)"))
    $secId = 0
    $hoverX = -100; $hoverY = -100
    for ($i = 0; $i -lt $data.Count; $i++) {
        if ($i -eq $nFirst) {
            $secTitle = "Background processes (66)"
            if ($sbs) { $secTitle = "Background processes (39)" }
            [void]$rows.Add((New-SecRow 1 $secTitle))
            $secId = 1
        }
        $f = $data[$i] -split '\|'
        $top = [int]$tops[$i]
        $iconSlot = Add-RowIcon $p $iconX ($top + 9)
        $hc = Get-Heat $img $cpuX ($top + 5)
        $hm = Get-Heat $img $memX ($top + 5)
        $hd = Get-Heat $img $diskX ($top + 5)
        $hn = Get-Heat $img $netX ($top + 5)
        $nmSw = Get-Swatch $img $nmX ($top + 5)
        if ([MxImg]::Dist($nmSw, 0x272727) -le 6.0) {
            $hoverX = 333
            $hoverY = [int][Math]::Round(($top + 21) / 1.5)
        }
        if ($sbs) {
            $grp = [int]$f[0]; $nm = $f[1]; $st = $f[2]; $fl = [int]$f[3]
            $cc = 0; if ($grp -eq 1) { $cc = 1 }
            $exe = $nm.Replace("...", "")
            [void]$rows.Add((New-ProcRow -icon $iconSlot -name $nm -children $cc -status $st -flags $fl -cpu $f[4] -mem $f[5] -disk $f[6] -net $f[7] -heat @($hc, $hm, $hd, $hn, 0) -secId $secId -exe $exe))
        } else {
            $grp = [int]$f[0]; $nm = $f[1]
            $cc = 0; if ($grp -eq 1) { $cc = 1 }
            $exe = $nm.Replace("...", "")
            [void]$rows.Add((New-ProcRow -icon $iconSlot -name $nm -children $cc -status "" -flags 0 -cpu $f[2] -mem $f[3] -disk $f[4] -net $f[5] -heat @($hc, $hm, $hd, $hn, 0) -secId $secId -exe $exe))
        }
    }
    # Trailing blank data rows so out-of-range virtual rows render as empty #191919 rows, not section headers.
    $blankHeat = @(0, 0, 0, 0, 0)
    for ($k = 0; $k -lt 4; $k++) {
        [void]$rows.Add((New-ProcRow -icon 0 -name "" -children 0 -status "" -flags 0 -cpu "" -mem "" -disk "" -net "" -heat $blankHeat -secId 1 -exe ""))
    }
    $totalOv = 0
    $tb = [MxImg]::FindThumb($p, $W - 30, $W - 8, 234, $H - 6)
    if ($tb[2] -gt 0) { $totalOv = Get-TotalOverride "procs" ($H / 1.5) ([double]$tb[2]) }
    $m.proc_total_override = $totalOv
    $m.proc_rows = $rows
    if ($sbs) {
        $m.proc_total = 41; $m.proc_apps = 2; $m.proc_bg = 39; $m.proc_win = 0
        $m.hdr_cpu = "0%"; $m.hdr_mem = "33%"; $m.hdr_disk = "0%"; $m.hdr_net = "0%"
    } else {
        $m.proc_total = 68; $m.proc_apps = 2; $m.proc_bg = 66; $m.proc_win = 0
        $m.hdr_cpu = "11%"; $m.hdr_mem = "33%"; $m.hdr_disk = "0%"; $m.hdr_net = "0%"
    }
    $m.hover_x = $hoverX
    $m.hover_y = $hoverY
    Write-Output ("  {0}: rows={1} thumb={2}..{3} ({4}px) total_override={5} hover=({6},{7})" -f $name, $rows.Count, $tb[0], $tb[1], $tb[2], $totalOv, $hoverX, $hoverY)
    Save-Mock $name $m
}

# ---------------------------------------------------------------------------
# Tab 2: App history (2_app_history.png)
# ---------------------------------------------------------------------------
$script:HistNames = @(
    "Calculator", "Camera", "ChatGPT", "Claude", "Click to Do", "Clock", "Command Palette",
    "Debian", "DevToys", "Disney+", "EarTrumpet", "Family", "Feedback Hub", "Films & TV",
    "Firefox", "Game Bar", "Get Help", "Hill Climb Racing",
    ("Intel" + $U_REG + " Killer" + $U_TM + " Performa..."),
    "Mail and Calendar", "Maps", "Media Player", "Messenger", "Microsoft 365 compani...", "Microsoft Loop"
)

function Build-AppHistoryCase {
    $name = "2_app_history"
    $p = Join-Path $Ref "2_app_history.png"
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name); return }
    $img = [MxImg]::Load($p)
    $W = $img.W; $H = $img.H
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 2 0
    $m.hist_total_override = 0
    $rows = New-List
    $hoverX = -100; $hoverY = -100
    for ($i = 0; $i -lt 25; $i++) {
        $top = 300 + 42 * $i
        $iconSlot = Add-RowIcon $p 418 ($top + 9)
        $hc = Get-Heat $img 662 ($top + 5)
        $hn = Get-Heat $img 822 ($top + 5)
        $nmSw = Get-Swatch $img 372 ($top + 5)
        if ([MxImg]::Dist($nmSw, 0x272727) -le 6.0) {
            $hoverX = 333
            $hoverY = [int][Math]::Round(($top + 21) / 1.5)
        }
        [void]$rows.Add([ordered]@{
            icon = $iconSlot; cpu_heat = $hc; net_heat = $hn; name = $script:HistNames[$i];
            cpu_time = "0:00:00"; net = "0 MB"; notifications = "0 MB"; metered = "0 MB"; tile = ""; downloads = ""
        })
    }
    $tb = [MxImg]::FindThumb($p, $W - 30, $W - 8, 290, $H - 6)
    $totalOv = 0
    if ($tb[2] -gt 0) { $totalOv = Get-TotalOverride "hist" ($H / 1.5) ([double]$tb[2]) }
    $m.hist_total_override = $totalOv
    $m.history = $rows
    $m.hover_x = $hoverX
    $m.hover_y = $hoverY
    $m.hist_since = "Resource usage since 20/11/2026 for current user and system accounts."
    Write-Output ("  {0}: rows={1} thumb={2}..{3} ({4}px) total_override={5} hover=({6},{7})" -f $name, $rows.Count, $tb[0], $tb[1], $tb[2], $totalOv, $hoverX, $hoverY)
    Save-Mock $name $m
}
# ---------------------------------------------------------------------------
# Tab 3: Startup apps (3_startup.png)
# ---------------------------------------------------------------------------
$script:StartupRows = @(
    "XBOX|Microsoft Corporation|0",
    "Update.exe||0",
    "Terminal Preview|Microsoft Corporation|0",
    "Terminal Canary|Microsoft Corporation|0",
    "Terminal|Microsoft Corporation|0",
    "tailscale-ipn.exe||1",
    "strobew.exe||1",
    "StreamDeck.exe||0",
    "Slack|Slack Technologies Inc.|0",
    "SecurityHealthSystray.exe||1",
    "RtkAudUService64.exe||1",
    "RazerAppEngine.exe||1",
    "Program||0",
    "Phone Link|Microsoft Corporation|0",
    "People|Microsoft Corporation|0",
    "Mobile devices|Microsoft Windows|0",
    "Microsoft To Do|Microsoft Corporation|0",
    "jusched.exe||0",
    "Jetbrains-toolbox||0",
    "IntelGraphicsSoftware.exe||1",
    "handy.exe||1",
    "Firefox|Mozilla|0",
    "Files|Microsoft Corporation|0",
    "FiddlerEverywhere.CleanU...||0",
    "ElgatoAudioControlServer...||0",
    "Fiddler Tray|Fiddler Software Group|0"
)

function Build-StartupCase {
    $name = "3_startup"
    $p = Join-Path $Ref "3_startup.png"
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name); return }
    $img = [MxImg]::Load($p)
    $W = $img.W; $H = $img.H
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 3 0
    $m.startup_total_override = 0
    $rows = New-List
    $hoverX = -100; $hoverY = -100
    for ($i = 0; $i -lt $script:StartupRows.Count; $i++) {
        $f = $script:StartupRows[$i] -split '\|'
        $top = 284 + 42 * $i
        $iconSlot = Add-RowIcon $p 418 ($top + 9)
        $nmSw = Get-Swatch $img 372 ($top + 5)
        if ([MxImg]::Dist($nmSw, 0x272727) -le 6.0) {
            $hoverX = 333
            $hoverY = [int][Math]::Round(($top + 21) / 1.5)
        }
        $en = [int]$f[2]
        $status = "Disabled"
        $impactS = "None"
        if ($en -eq 1) { $status = "Enabled"; $impactS = "Not measured" }
        [void]$rows.Add([ordered]@{
            enabled = $en; impact = 0; icon = $iconSlot; orig_idx = $i;
            name = $f[0]; publisher = $f[1]; status = $status; impact_s = $impactS; type = ""; cmdline = ""
        })
    }
    $tb = [MxImg]::FindThumb($p, $W - 30, $W - 8, 280, $H - 6)
    $totalOv = 0
    if ($tb[2] -gt 0) { $totalOv = Get-TotalOverride "startup" ($H / 1.5) ([double]$tb[2]) }
    $m.startup_total_override = $totalOv
    $m.startup = $rows
    $m.hover_x = $hoverX
    $m.hover_y = $hoverY
    $m.bios_time = "5.3 seconds"
    Write-Output ("  {0}: rows={1} thumb={2}..{3} ({4}px) total_override={5} hover=({6},{7})" -f $name, $rows.Count, $tb[0], $tb[1], $tb[2], $totalOv, $hoverX, $hoverY)
    Save-Mock $name $m
}

# ---------------------------------------------------------------------------
# Tab 4: Users (4_users.png)
# ---------------------------------------------------------------------------
function Build-UsersCase {
    $name = "4_users"
    $p = Join-Path $Ref "4_users.png"
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name); return }
    $img = [MxImg]::Load($p)
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 4 0
    $m.user_total_override = 0
    $iconSlot = Add-RowIcon $p 418 (234 + 9)
    $rows = New-List
    [void]$rows.Add([ordered]@{
        kind = 0; id = 1; expanded = 0; proc_count = 1; icon = $iconSlot;
        name = "user@example.com"; status = ""; cpu = "0%"; mem = "1,449.8 MB"; disk = "0 MB/s"; net = "0 Mbps"; gpu = ""; session_str = "1"; client = ""
    })
    $m.users = $rows
    $m.hdr_cpu = "0%"; $m.hdr_mem = "33%"; $m.hdr_disk = "0%"; $m.hdr_net = "0%"
    Write-Output ("  {0}: rows=1" -f $name)
    Save-Mock $name $m
}

# ---------------------------------------------------------------------------
# Tab 5: Details (5_details.png) - compact 29 px rows, blue selected row #162430
# ---------------------------------------------------------------------------
$script:DetailRows = @(
    "10996|AggregatorHost.exe|Running|SYSTEM|00|3,132 K|x64|AggregatorHost.exe",
    "8724|ApplicationFrameHos...|Running|Lukem|00|35,924 K|x64|ApplicationFrameHost.exe",
    "14684|browse.exe|Running|Lukem|00|308 K|x64|browse.exe",
    "20316|bun.exe|Running|Lukem|00|1,804 K|x64|bun.exe",
    "7784|ChatGPT.exe|Running|Lukem|00|197,736 K|x64|Codex",
    "9480|ChatGPT.exe|Running|Lukem|00|1,772 K|x64|Codex",
    "16552|ChatGPT.exe|Running|Lukem|00|1,428 K|x64|Codex",
    "11468|ChatGPT.exe|Running|Lukem|00|84,328 K|x64|Codex",
    "6364|ChatGPT.exe|Running|Lukem|00|9,148 K|x64|Codex",
    "18104|ChatGPT.exe|Running|Lukem|00|7,308 K|x64|Codex",
    "22144|ChatGPT.exe|Running|Lukem|00|42,072 K|x64|Codex",
    "22312|ChatGPT.exe|Running|Lukem|00|251,328 K|x64|Codex",
    "23300|ChatGPT.exe|Running|Lukem|00|23,812 K|x64|Codex",
    "10708|ChatGPT.exe|Running|Lukem|00|10,672 K|x64|Codex",
    "12048|ChatGPT.exe|Running|Lukem|00|7,820 K|x64|Codex",
    "23932|codex-computer-use...|Running|Lukem|00|33,260 K|x64|codex-computer-use-swift.exe",
    "19496|codex-windows-sand...|Running|SYSTEM|00|2,248 K|x64|codex-windows-sandbox-service.exe",
    "22448|codex.exe|Running|Lukem|00|36,916 K|x64|codex.exe",
    "22532|codex.exe|Running|Lukem|00|5,848 K|x64|codex.exe",
    "8944|Comp AI Device Age...|Running|Lukem|00|82,024 K|x64|Comp AI Device Agent - Endpoint Compliance",
    "15052|Comp AI Device Age...|Running|Lukem|00|24,308 K|x64|Comp AI Device Agent - Endpoint Compliance",
    "22632|Comp AI Device Age...|Running|Lukem|00|6,992 K|x64|Comp AI Device Agent - Endpoint Compliance",
    "6276|conhost.exe|Running|SYSTEM|00|580 K|x64|Console Window Host",
    "2848|conhost.exe|Running|Lukem|00|368 K|x64|Console Window Host",
    "3728|conhost.exe|Running|Lukem|00|424 K|x64|Console Window Host",
    "19752|conhost.exe|Running|Lukem|00|500 K|x64|Console Window Host",
    "22464|conhost.exe|Running|Lukem|00|892 K|x64|Console Window Host",
    "7272|conhost.exe|Running|Lukem|00|876 K|x64|Console Window Host",
    "23840|conhost.exe|Running|Lukem|00|788 K|x64|Console Window Host",
    "23940|conhost.exe|Running|Lukem|00|844 K|x64|Console Window Host",
    "11888|conhost.exe|Running|Lukem|00|408 K|x64|Console Window Host",
    "21056|conhost.exe|Running|Lukem|00|1,232 K|x64|Console Window Host",
    "11244|conhost.exe|Running|Lukem|00|1,140 K|x64|Console Window Host",
    "6776|cowork-svc.exe|Running|SYSTEM|00|1,272 K|x64|cowork-svc.exe",
    "19592|crashpad_handler.exe|Running|Lukem|00|1,024 K|x64|crashpad_handler.exe",
    "3836|CrossDeviceResume.e...|Running|Lukem|00|4,476 K|x64|CrossDeviceResume.exe",
    "1708|csrss.exe|Running|SYSTEM|00|1,268 K||csrss.exe",
    "1824|csrss.exe|Running|SYSTEM|00|1,852 K||Client Server Runtime Process",
    "6228|ctfmon.exe|Running|Lukem|00|3,872 K|x64|ctfmon.exe",
    "19744|cua-driver.exe|Running|Lukem|00|596 K|x64|cua-driver.exe"
)

function Build-DetailsCase {
    $name = "5_details"
    $p = Join-Path $Ref "5_details.png"
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name); return }
    $img = [MxImg]::Load($p)
    $W = $img.W; $H = $img.H
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 5 0
    $m.detail_total_override = 0
    $rows = New-List
    $selPid = 0
    for ($i = 0; $i -lt $script:DetailRows.Count; $i++) {
        $f = $script:DetailRows[$i] -split '\|'
        $top = 187 + 29 * $i
        $iconSlot = Add-RowIcon16 $p 372 ($top + 6)
        $sw = Get-Swatch $img 560 ($top + 2)
        $pidV = [int]$f[0]
        if ([MxImg]::Dist($sw, 0x162430) -le 6.0) { $selPid = $pidV }
        $pidS = [string]$pidV
        [void]$rows.Add([ordered]@{
            pid = $pidV; icon = $iconSlot; status_code = 0; threads = 1; handles = 10; session = 1; priority_code = 3;
            name = $f[1]; pid_s = $pidS; status = $f[2]; user = $f[3]; cpu = $f[4]; mem = $f[5]; desc = $f[7];
            cmdline = ""; arch = $f[6]; priority = "Normal"; io_reads = "0"; io_writes = "0"; cpu_time = "0:00:00";
            commit = ""; paged_pool = ""; np_pool = ""; path = ""
        })
    }
    $tb = [MxImg]::FindThumb($p, $W - 30, $W - 8, 150, $H - 6)
    $totalOv = 0
    if ($tb[2] -gt 0) { $totalOv = Get-TotalOverride "details" ($H / 1.5) ([double]$tb[2]) }
    $m.detail_total_override = $totalOv
    $m.details = $rows
    $m.detail_sel_pid = $selPid
    Write-Output ("  {0}: rows={1} thumb={2}..{3} ({4}px) total_override={5} sel_pid={6}" -f $name, $rows.Count, $tb[0], $tb[1], $tb[2], $totalOv, $selPid)
    Save-Mock $name $m
}

# ---------------------------------------------------------------------------
# Tab 6: Services (6_services.png) - compact 32 px rows, blue selected row #162430
# ---------------------------------------------------------------------------
$script:ServiceRows = @(
    "AarSvc_1b2710|0|Agent Activation Runtime_1b2710|0|AarSvcGroup",
    "ADPSvc|0|Aggregated Data Platform Service|0|LocalServiceA...",
    "ALG|0|Application Layer Gateway Service|0|",
    "AppIDSvc|0|Application Identity|0|LocalServiceN...",
    "Appinfo|4680|Application Information|1|netsvcs",
    "AppMgmt|0|Application Management|0|netsvcs",
    "AppReadiness|0|App Readiness|0|AppReadiness",
    "AppVClient|0|Microsoft App-V Client|0|",
    "AppXSvc|6428|AppX Deployment Service (AppXSVC)|1|wsappx",
    "ApxSvc|0|Windows Virtual Audio Device Proxy Service|0|LocalService",
    "AssignedAccessManager...|0|AssignedAccessManager Service|0|AssignedAcce...",
    "AudioEndpointBuilder|4944|Windows Audio Endpoint Builder|1|LocalSystemN...",
    "Audiosrv|4284|Windows Audio|1|LocalServiceN...",
    "autotimesvc|0|Cellular Time|0|autoTimeSvc",
    "AxInstSV|0|ActiveX Installer (AxInstSV)|0|AxInstSVGroup",
    "battlenet_helpersvc|0|Battle.net Update Helper Svc|0|",
    "BcastDVRUserService_1b...|0|GameDVR and Broadcast User Service_1b2710|0|BcastDVRUser...",
    "BDESVC|2748|BitLocker Drive Encryption Service|1|netsvcs",
    "BFE|4268|Base Filtering Engine|1|LocalServiceN...",
    "BITS|0|Background Intelligent Transfer Service|0|netsvcs",
    "BluetoothUserService_1b...|0|Bluetooth User Support Service_1b2710|0|BthAppGroup",
    "BrokerInfrastructure|1264|Background Tasks Infrastructure Service|1|DcomLaunch",
    "Browser|6576|Computer Browser|1|netsvcs",
    "BTAGService|0|Bluetooth Audio Gateway Service|0|LocalServiceN...",
    "BthAvctpSvc|0|AVCTP service|0|LocalServiceR...",
    "bthserv|24284|Bluetooth Support Service|1|LocalService",
    "camsvc|5800|Capability Access Manager Service|1|osprivacy",
    "CaptureService_1b2710|0|CaptureService_1b2710|0|LocalService",
    "cbdhsvc_1b2710|6336|Clipboard User Service_1b2710|1|ClipboardSvc...",
    "CDPSvc|14192|Connected Devices Platform Service|1|LocalService",
    "CDPUserSvc_1b2710|9576|Connected Devices Platform User Service_1b2710|1|UnistackSvcG...",
    "CertPropSvc|4072|Certificate Propagation|1|netsvcs",
    "ClipSVC|0|Client License Service (ClipSVC)|0|wsappx",
    "CloudBackupRestoreSvc_...|0|Cloud Backup and Restore Service_1b2710|0|UnistackSvcG...",
    "cloudidsvc|0|Microsoft Cloud Identity Service|0|CloudIdSvc...",
    "CodexSandboxService.O...|19496|ChatGPT|1|"
)

function Build-ServicesCase {
    $name = "6_services"
    $p = Join-Path $Ref "6_services.png"
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name); return }
    $img = [MxImg]::Load($p)
    $W = $img.W; $H = $img.H
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 6 0
    $m.svc_total_override = 0
    $rows = New-List
    $selName = ""
    for ($i = 0; $i -lt $script:ServiceRows.Count; $i++) {
        $f = $script:ServiceRows[$i] -split '\|'
        $top = 190 + 32 * $i
        if ($i -eq 0) { Add-IconAt 199 ([MxImg]::CropIcon16($p, 372, ($top + 8), $script:keys, 3, 14)) }
        $iconSlot = 199
        $sw = Get-Swatch $img 600 ($top + 2)
        if ([MxImg]::Dist($sw, 0x162430) -le 6.0) { $selName = $f[0] }
        $pidV = [int]$f[1]
        $pidS = ""
        if ($pidV -gt 0) { $pidS = [string]$pidV }
        $run = [int]$f[3]
        $status = "Stopped"
        if ($run -eq 1) { $status = "Running" }
        [void]$rows.Add([ordered]@{
            pid = $pidV; running = $run; name = $f[0]; pid_s = $pidS; desc = $f[2]; status = $status; group = $f[4]
        })
    }
    $tb = [MxImg]::FindThumb($p, $W - 30, $W - 8, 150, $H - 6)
    $totalOv = 0
    if ($tb[2] -gt 0) { $totalOv = Get-TotalOverride "services" ($H / 1.5) ([double]$tb[2]) }
    $m.svc_total_override = $totalOv
    $m.services = $rows
    $m.svc_sel_name = $selName
    Write-Output ("  {0}: rows={1} thumb={2}..{3} ({4}px) total_override={5} svc_sel={6}" -f $name, $rows.Count, $tb[0], $tb[1], $tb[2], $totalOv, $selName)
    Save-Mock $name $m
}
# ---------------------------------------------------------------------------
# Tab 1: Performance / Memory (1_perf_mem.png, 1804x1352)
# ---------------------------------------------------------------------------
function Build-PerfMemCase {
    $name = "1_perf_mem"
    $p = Join-Path $Ref "1_perf_mem.png"
    if (-not (Test-Path $p)) { Write-Output ("SKIP " + $name); return }
    $script:iconDir = Join-Path $OutDir ("icons_" + $name)
    Reset-IconDir $script:iconDir
    Write-LogoSlot $p
    $m = New-BaseMock 1 1
    $m.hdr_cpu = "11%"; $m.hdr_mem = "33%"; $m.hdr_disk = "0%"; $m.hdr_net = "0%"
    $m.mem_hdr_right = "32.0 GB DDR5"
    $m.mem_top_scale = "31.7 GB"
    $sides = New-List
    [void]$sides.Add([ordered]@{ id = 0; title = "CPU"; line1 = "10%  2.25 GHz"; line2 = "" })
    [void]$sides.Add([ordered]@{ id = 1; title = "Memory"; line1 = "10.6/31.7 GB (33%)"; line2 = "" })
    [void]$sides.Add([ordered]@{ id = 2; title = "Disk 0 (C:)"; line1 = "SSD (NVMe)"; line2 = "1%" })
    [void]$sides.Add([ordered]@{ id = 18; title = "Wi-Fi"; line1 = "Wi-Fi"; line2 = "S: 0  R: 0 Kbps" })
    [void]$sides.Add([ordered]@{ id = 34; title = "GPU 0"; line1 = "Intel(R) Iris(R) Xe Graphi"; line2 = "0% N/A" })
    [void]$sides.Add([ordered]@{ id = 35; title = "GPU 1"; line1 = "NVIDIA GeForce RTX 30"; line2 = ("0% (55 " + $U_DEG + "C)") })
    $m.perf_sides = $sides
    $m.perf_cpu = @("10%", "2.25 GHz", "214", "3,842", "142,310", "1:04:22:18", "2.40 GHz", "1", "14", "20", "Enabled", "1.2 MB", "11.5 MB", "24.0 MB", "1", "")
    $m.perf_mem = @("10.6 GB (215 MB)", "21.1 GB", "12.2/47.7 GB", "21.1 GB", "1.3 GB", "1.1 GB", "4800 MT/s", "2 of 2", "SODIMM", "317 MB", "In use", "", "", "", "", "")
    $disks = New-List
    [void]$disks.Add(@("Disk 0 (C:)", "SAMSUNG MZVL21T0HCLR-00BL2", "1%", "0.4 ms", "0 KB/s", "0 KB/s", "954 GB", "954 GB", "Yes", "Yes", "SSD (NVMe)", "100 KB/s", "", "", "", "", ""))
    $m.perf_disks = $disks
    $nets = New-List
    [void]$nets.Add(@("Wi-Fi", "Intel(R) Wi-Fi 6E AX211 160MHz", "0 Kbps", "0 Kbps", "100 Kbps", "", "802.11ax", "", "", "", "", "", ""))
    $m.perf_nets = $nets
    $gpus = New-List
    [void]$gpus.Add(@("GPU 0", "Intel(R) Iris(R) Xe Graphics", "0%", "", "", "", "N/A", "", "", "", "", "", "", "", "", "", ""))
    [void]$gpus.Add(@("GPU 1", "NVIDIA GeForce RTX 3070 Ti Laptop GPU", "0%", "", "", "", ("55 " + $U_DEG + "C"), "", "", "", "", "", "", "", "", "", ""))
    $m.perf_gpus = $gpus

    $z = New-List
    for ($i = 0; $i -lt 60; $i++) { [void]$z.Add(0.0) }

    # 60-point curves sampled straight from REF pixels:
    #   main memory graph interior box x=721..1764, y=266..908
    #   sidebar mini graphs interior x=385..472, each item's own interior y range
    $curveCpu  = [MxImg]::SampleMiniCurve($p, 385, 472, 184, 241, 60)
    # The REF capture has the floating "In use" tooltip (x 1114..1173, y 487..516) over the
    # graph; exclude its box so ClearType blue fringes are never mistaken for the curve.
    # Prompt formula: x = 721 + round(i * 1044 / 59) clamped to the last interior column (1764),
    # val = (908 - y) / 642.0 * 100.0.
    $curveMem  = [MxImg]::SampleCurveEx($p, 721, 1765, 1764, 266, 908, 60, 1106, 480, 1182, 524)
    $curveDisk = [MxImg]::SampleMiniCurve($p, 385, 472, 366, 437, 60)
    $curveNet  = [MxImg]::SampleMiniCurve($p, 385, 472, 471, 542, 60)
    $curveG0   = [MxImg]::SampleMiniCurve($p, 385, 472, 576, 647, 60)
    $curveG1   = [MxImg]::SampleMiniCurve($p, 385, 472, 681, 752, 60)

    $m.hist_cpu = New-Curve60 $curveCpu
    $m.hist_cpu_kern = $z
    $m.hist_mem = New-Curve60 $curveMem
    $hd = New-List
    [void]$hd.Add([ordered]@{ active = (New-Curve60 $curveDisk); read = $z; write = $z })
    $m.hist_disks = $hd
    $hnl = New-List
    [void]$hnl.Add([ordered]@{ recv = (New-Curve60 $curveNet); send = $z })
    $m.hist_nets = $hnl
    $eng = New-List
    [void]$eng.Add($z); [void]$eng.Add($z); [void]$eng.Add($z); [void]$eng.Add($z)
    $hg = New-List
    [void]$hg.Add([ordered]@{ util = (New-Curve60 $curveG0); eng = $eng; ded = $z; shr = $z })
    [void]$hg.Add([ordered]@{ util = (New-Curve60 $curveG1); eng = $eng; ded = $z; shr = $z })
    $m.hist_gpus = $hg

    # Memory composition bar: row y=1010 inside interior; dividers are #5C9EFA columns.
    # Canvas spans physical x=720..1766 (1046 px). Standby is drawn as #191919 with no
    # third divider in REF, so its fraction is 0 and free takes the remainder.
    $comp = [MxImg]::SampleComp($p, 1010, 725, 1760, 720.0, 1046.0)
    $m.mem_comp = @([double]$comp[0], [double]$comp[1], [double]$comp[2], [double]$comp[3])
    $m.mem_pct = 33.44
    $m.mem_used_gb = 10.6
    $m.mem_total_gb = 31.7
    $m.mem_avail_gb = 21.1
    $m.cpu_ghz = 2.25
    $m.cpu_base_ghz = 2.4

    $memMax = ($curveMem | Measure-Object -Maximum).Maximum
    $cpuMax = ($curveCpu | Measure-Object -Maximum).Maximum
    $dskMax = ($curveDisk | Measure-Object -Maximum).Maximum
    $netMax = ($curveNet | Measure-Object -Maximum).Maximum
    $g0Max = ($curveG0 | Measure-Object -Maximum).Maximum
    $g1Max = ($curveG1 | Measure-Object -Maximum).Maximum
    Write-Output ("  {0}: hist_mem max={1} last={2}  comp=[{3},{4},{5},{6}]" -f $name, $memMax, $curveMem[59], $comp[0], $comp[1], $comp[2], $comp[3])
    Write-Output ("  {0}: mini max cpu={1} disk={2} net={3} gpu0={4} gpu1={5}" -f $name, $cpuMax, $dskMax, $netMax, $g0Max, $g1Max)
    Save-Mock $name $m
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
Write-Output ("REF dir : " + $Ref)
Write-Output ("OUT dir : " + $OutDir)

Build-ProcessesCase -name "0_processes" -pngName "0_processes.png" -iconX 418 -nmX 372 -cpuX 896 -memX 1005 -diskX 1114 -netX 1223 -nav 1 -sbs $false
Build-ProcessesCase -name "sbs_0_processes" -pngName "sbs_0_processes.png" -iconX 130 -nmX 84 -cpuX 608 -memX 717 -diskX 826 -netX 935 -nav 0 -sbs $true
Build-PerfMemCase
Build-AppHistoryCase
Build-StartupCase
Build-UsersCase
Build-DetailsCase
Build-ServicesCase

# ---------------------------------------------------------------------------
# Verification: every JSON must parse, carry no BOM, and every icon must be 2304 bytes
# ---------------------------------------------------------------------------
$names = @("0_processes", "1_perf_mem", "2_app_history", "3_startup", "4_users", "5_details", "6_services", "sbs_0_processes")
$bad = 0
foreach ($n in $names) {
    $jp = Join-Path $OutDir ("mock_" + $n + ".json")
    if (-not (Test-Path $jp)) { Write-Output ("VERIFY FAIL missing " + $jp); $bad = $bad + 1; continue }
    $txt = [System.IO.File]::ReadAllText($jp, [System.Text.Encoding]::ASCII)
    try { $null = $txt | ConvertFrom-Json } catch { Write-Output ("VERIFY FAIL json " + $n + ": " + $_.Exception.Message); $bad = $bad + 1; continue }
    $bytes = [System.IO.File]::ReadAllBytes($jp)
    $bom = $false
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $bom = $true }
    $idir = Join-Path $OutDir ("icons_" + $n)
    $files = @(Get-ChildItem -Path $idir -Filter "slot_*.rgba")
    $sizesOk = $true
    foreach ($f in $files) { if ($f.Length -ne 2304 -and $f.Length -ne 1024) { $sizesOk = $false } }
    if (-not (Test-Path (Join-Path $idir "slot_1.rgba"))) { Write-Output ("VERIFY FAIL no slot_1.rgba in " + $n); $bad = $bad + 1; continue }
    if ($bom -or -not $sizesOk) { $bad = $bad + 1 }
    Write-Output ("VERIFY {0,-16} json={1,7} B  bom={2}  icons={3,3}  all24x24={4}  ok={5}" -f $n, $bytes.Length, $bom, $files.Count, $sizesOk, ((-not $bom) -and $sizesOk))
}
# Regression guard: the Task Manager row's CPU cell is level-1 heat (#21262A = 5.5%).
# The key-color tolerance in Get-Heat must be too tight to mask it back to level 0.
$pm = [System.IO.File]::ReadAllText((Join-Path $OutDir "mock_0_processes.json"), [System.Text.Encoding]::ASCII) | ConvertFrom-Json
$tmRow = @($pm.proc_rows | Where-Object { $_.name -eq "Task Manager" })
$tmHeat = -1
if ($tmRow.Count -ge 1) { $tmHeat = [int]$tmRow[0].heat[0] }
if ($tmHeat -ne 1) {
    Write-Output ("VERIFY FAIL Task Manager CPU heat[0] expected 1, got " + $tmHeat)
    $bad = $bad + 1
} else {
    Write-Output "VERIFY Task Manager CPU heat[0] == 1 (level-1 #21262A not masked)"
}
if ($bad -gt 0) { throw ("extract verification failed: " + $bad) }
Write-Output "ALL 8 EXACT MOCKS EXTRACTED OK"