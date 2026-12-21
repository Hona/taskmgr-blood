#requires -Version 5.1
<#
.SYNOPSIS
  Hostile and randomized mock-data fuzzing plus deterministic pixel-reproducibility suite
  for the Blood Task Manager (taskmgr-gui.exe), executed strictly on blade.

.DESCRIPTION
  Generates 25 diverse and hostile TASKMGR_MOCK_JSON snapshots, launches the real GUI for each
  snapshot on blade with TASKMGR_ALLOW_MULTI=1, TASKMGR_NO_PERSIST=1 and TASKMGR_MOCK_JSON set,
  checks liveness, responsiveness (WM_NULL / SMTO_ABORTIFHUNG 1500 ms), non-blank rendering, and
  asserts pixel-exact reproducibility (MAE 0.00, differing_pixels 0) for cases 06 and 16 by
  launching each of them twice at the identical position and size.

  Emits <OutDir>\mock_fuzz_sheet.png (5x5 contact sheet, 2500x1875), <OutDir>\mock_fuzz_report.json
  and prints a MOCK_FUZZ PASSED / FAILED / TOTAL scorecard.
  Windows PowerShell 5.1 safe, pure ASCII source.
#>
param(
    [string]$Exe = 'C:\blood-work\taskmgr-blood\taskmgr-gui.exe',
    [string]$OutDir = 'C:\tmp\tm-blade-mock-fuzz',
    [string]$BgScript = 'C:\tmp\tm-blade-golden\bg.ps1',
    [switch]$GenerateOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off
try { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null } catch { }

# ============================================================================
# Native helper (C# 5 compatible for Windows PowerShell 5.1)
# ============================================================================
if (-not ('TmMockFuzz' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Text;
using System.Diagnostics;
using System.Threading;

public sealed class TmMFrame {
    public int W;
    public int H;
    public int OffX;
    public int OffY;
    public byte[] Px;
    public ulong Hash;
}

public sealed class TmMCompare {
    public int WA;
    public int HA;
    public int WB;
    public int HB;
    public long Total;
    public long Differing;
    public double Mae;
    public int MaxDiff;
    public bool SameSize;
    public bool Identical;
}

public sealed class TmMStat {
    public int W;
    public int H;
    public int DistinctColors;
    public double MeanLuma;
    public double NonBlackFrac;
    public int MaxChannel;
    public bool Blank;
}

public static class TmMockFuzz {
    public delegate bool EnumProc(IntPtr hwnd, IntPtr lparam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rc);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hwnd, out RECT rc);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extraInfo);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lparam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hwnd, StringBuilder sb, int cap);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hwnd, StringBuilder sb, int cap);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int idx);

    public static bool InitDpi() {
        try {
            if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return true;
            if (SetProcessDpiAwarenessContext(new IntPtr(-3))) return true;
        } catch { }
        try { return SetProcessDPIAware(); } catch { return false; }
    }

    public static IntPtr FindWindowForPid(uint pid) {
        IntPtr classHit = IntPtr.Zero;
        IntPtr anyHit = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p = 0;
            GetWindowThreadProcessId(h, out p);
            if (p != pid) return true;
            if (!IsWindowVisible(h)) return true;
            StringBuilder sb = new StringBuilder(128);
            GetClassNameW(h, sb, 128);
            if (sb.ToString() == "BloodUiWindowClass") { classHit = h; return false; }
            RECT r;
            if (GetWindowRect(h, out r)) {
                int w = r.Right - r.Left;
                int hh = r.Bottom - r.Top;
                if (anyHit == IntPtr.Zero && w >= 200 && hh >= 150) anyHit = h;
            }
            return true;
        }, IntPtr.Zero);
        if (classHit != IntPtr.Zero) return classHit;
        return anyHit;
    }

    public static void FocusClick(int x, int y) {
        try {
            SetCursorPos(x, y);
            Thread.Sleep(50);
            mouse_event(2u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(30);
            mouse_event(4u, 0u, 0u, 0u, UIntPtr.Zero);
        } catch { }
    }

    public static void PlaceWindow(IntPtr h, int x, int y, int w, int hgt) {
        try {
            SetWindowPos(h, new IntPtr(-1), x, y, w, hgt, 0x0040u);
            SetWindowPos(h, new IntPtr(-1), x, y, w, hgt, 0x0040u);
        } catch { }
    }

    public static long Ping(IntPtr h, uint timeoutMs) {
        try {
            Stopwatch sw = Stopwatch.StartNew();
            IntPtr res;
            IntPtr ok = SendMessageTimeoutW(h, 0u, IntPtr.Zero, IntPtr.Zero, 2u, timeoutMs, out res);
            sw.Stop();
            if (ok == IntPtr.Zero) return -1;
            return sw.ElapsedMilliseconds;
        } catch { return -1; }
    }

    private static ulong HashBytes(byte[] b) {
        ulong h = 14695981039346656037UL;
        for (int i = 0; i < b.Length; i++) { h ^= b[i]; h *= 1099511628211UL; }
        return h;
    }

    public static TmMFrame CaptureWindow(IntPtr h) {
        RECT r;
        GetWindowRect(h, out r);
        int x0 = r.Left, y0 = r.Top, w = r.Right - r.Left, hgt = r.Bottom - r.Top;
        if (w < 1) w = 1;
        if (hgt < 1) hgt = 1;
        int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
        if (vw <= 0 || vh <= 0) { vx = 0; vy = 0; vw = GetSystemMetrics(0); vh = GetSystemMetrics(1); }
        int cx0 = Math.Max(x0, vx), cy0 = Math.Max(y0, vy);
        int cx1 = Math.Min(x0 + w, vx + vw), cy1 = Math.Min(y0 + hgt, vy + vh);
        TmMFrame f = new TmMFrame();
        f.OffX = cx0 - x0;
        f.OffY = cy0 - y0;
        int cw = Math.Max(1, cx1 - cx0), chh = Math.Max(1, cy1 - cy0);
        f.W = cw;
        f.H = chh;
        f.Px = new byte[cw * chh * 3];
        try {
            using (Bitmap bmp = new Bitmap(cw, chh, PixelFormat.Format24bppRgb)) {
                using (Graphics g = Graphics.FromImage(bmp)) {
                    g.CopyFromScreen(cx0, cy0, 0, 0, new Size(cw, chh), CopyPixelOperation.SourceCopy);
                }
                BitmapData bd = bmp.LockBits(new Rectangle(0, 0, cw, chh), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                try {
                    int stride = bd.Stride;
                    byte[] row = new byte[stride];
                    for (int y = 0; y < chh; y++) {
                        Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)y * stride), row, 0, stride);
                        Buffer.BlockCopy(row, 0, f.Px, y * cw * 3, cw * 3);
                    }
                } finally { bmp.UnlockBits(bd); }
            }
        } catch { }
        f.Hash = HashBytes(f.Px);
        return f;
    }

    public static void SavePng(TmMFrame f, string path) {
        using (Bitmap bmp = new Bitmap(f.W, f.H, PixelFormat.Format24bppRgb)) {
            BitmapData bd = bmp.LockBits(new Rectangle(0, 0, f.W, f.H), ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
            try {
                int stride = bd.Stride;
                for (int y = 0; y < f.H; y++) {
                    Marshal.Copy(f.Px, y * f.W * 3, new IntPtr(bd.Scan0.ToInt64() + (long)y * stride), f.W * 3);
                }
            } finally { bmp.UnlockBits(bd); }
            bmp.Save(path, ImageFormat.Png);
        }
    }

    private static bool FrameBytesEqual(TmMFrame a, TmMFrame b) {
        if (a.W != b.W || a.H != b.H) return false;
        byte[] pa = a.Px, pb = b.Px;
        if (pa.Length != pb.Length) return false;
        for (int i = 0; i < pa.Length; i++) { if (pa[i] != pb[i]) return false; }
        return true;
    }

    public static TmMFrame WaitStable(IntPtr h, int maxWaitMs, int gapMs) {
        Stopwatch sw = Stopwatch.StartNew();
        TmMFrame prev = null;
        TmMFrame last = null;
        int same = 0;
        while (sw.ElapsedMilliseconds <= (long)maxWaitMs) {
            if (!IsWindow(h)) break;
            TmMFrame f = CaptureWindow(h);
            last = f;
            if (prev != null && FrameBytesEqual(prev, f)) {
                same++;
                if (same >= 2) return f;
            } else {
                same = 0;
            }
            prev = f;
            Thread.Sleep(gapMs);
        }
        return last;
    }

    public static TmMCompare CompareFrames(TmMFrame a, TmMFrame b) {
        TmMCompare c = new TmMCompare();
        if (a == null || b == null) {
            c.SameSize = false; c.Identical = false; c.Mae = 255.0; c.Differing = 1; c.MaxDiff = 255;
            return c;
        }
        c.WA = a.W; c.HA = a.H; c.WB = b.W; c.HB = b.H;
        if (a.W != b.W || a.H != b.H) {
            c.SameSize = false; c.Identical = false;
            c.Total = Math.Max((long)a.W * a.H, (long)b.W * b.H);
            c.Differing = c.Total; c.Mae = 255.0; c.MaxDiff = 255;
            return c;
        }
        c.SameSize = true;
        long total = (long)a.W * a.H;
        long sum = 0, diff = 0;
        int maxD = 0;
        byte[] pa = a.Px, pb = b.Px;
        for (long i = 0; i < total; i++) {
            int idx = (int)(i * 3);
            int d0 = Math.Abs((int)pa[idx] - (int)pb[idx]);
            int d1 = Math.Abs((int)pa[idx + 1] - (int)pb[idx + 1]);
            int d2 = Math.Abs((int)pa[idx + 2] - (int)pb[idx + 2]);
            int s = d0 + d1 + d2;
            sum += (long)s;
            if (s != 0) diff++;
            int m = Math.Max(d0, Math.Max(d1, d2));
            if (m > maxD) maxD = m;
        }
        c.Total = total;
        c.Differing = diff;
        c.MaxDiff = maxD;
        c.Mae = (total > 0) ? ((double)sum / ((double)total * 3.0)) : 0.0;
        c.Identical = (diff == 0 && maxD == 0);
        return c;
    }

    private static Bitmap Load24(string path) {
        Bitmap src = new Bitmap(path);
        if (src.PixelFormat == PixelFormat.Format24bppRgb) return src;
        Bitmap dst = new Bitmap(src.Width, src.Height, PixelFormat.Format24bppRgb);
        using (Graphics g = Graphics.FromImage(dst)) {
            g.DrawImage(src, 0, 0, src.Width, src.Height);
        }
        src.Dispose();
        return dst;
    }

    public static TmMCompare ComparePngs(string pathA, string pathB) {
        TmMCompare c = new TmMCompare();
        try {
            using (Bitmap a = Load24(pathA))
            using (Bitmap b = Load24(pathB)) {
                c.WA = a.Width; c.HA = a.Height; c.WB = b.Width; c.HB = b.Height;
                if (a.Width != b.Width || a.Height != b.Height) {
                    c.SameSize = false; c.Identical = false;
                    c.Total = Math.Max((long)a.Width * a.Height, (long)b.Width * b.Height);
                    c.Differing = c.Total; c.Mae = 255.0; c.MaxDiff = 255;
                    return c;
                }
                c.SameSize = true;
                BitmapData da = a.LockBits(new Rectangle(0, 0, a.Width, a.Height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                BitmapData db = b.LockBits(new Rectangle(0, 0, b.Width, b.Height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                try {
                    int stride = da.Stride;
                    int w = a.Width, h = a.Height;
                    byte[] ra = new byte[stride];
                    byte[] rb = new byte[stride];
                    long sum = 0, diff = 0, total = 0;
                    int maxD = 0;
                    for (int y = 0; y < h; y++) {
                        Marshal.Copy(new IntPtr(da.Scan0.ToInt64() + (long)y * stride), ra, 0, stride);
                        Marshal.Copy(new IntPtr(db.Scan0.ToInt64() + (long)y * stride), rb, 0, stride);
                        for (int x = 0; x < w; x++) {
                            int i = x * 3;
                            int d0 = Math.Abs((int)ra[i] - (int)rb[i]);
                            int d1 = Math.Abs((int)ra[i + 1] - (int)rb[i + 1]);
                            int d2 = Math.Abs((int)ra[i + 2] - (int)rb[i + 2]);
                            int s = d0 + d1 + d2;
                            sum += (long)s;
                            if (s != 0) diff++;
                            int m = Math.Max(d0, Math.Max(d1, d2));
                            if (m > maxD) maxD = m;
                            total++;
                        }
                    }
                    c.Total = total;
                    c.Differing = diff;
                    c.MaxDiff = maxD;
                    c.Mae = (total > 0) ? ((double)sum / ((double)total * 3.0)) : 0.0;
                    c.Identical = (diff == 0 && maxD == 0);
                } finally { a.UnlockBits(da); b.UnlockBits(db); }
            }
        } catch {
            c.SameSize = false; c.Identical = false; c.Mae = 255.0; c.Differing = 1; c.MaxDiff = 255;
        }
        return c;
    }

    public static TmMStat InspectFrame(TmMFrame f) {
        TmMStat st = new TmMStat();
        if (f == null) { st.Blank = true; return st; }
        st.W = f.W; st.H = f.H;
        HashSet<int> seen = new HashSet<int>();
        long n = (long)f.W * (long)f.H;
        double lumaSum = 0.0;
        long nonBlack = 0;
        int maxCh = 0;
        byte[] p = f.Px;
        for (long i = 0; i < n; i++) {
            int idx = (int)(i * 3);
            int b = p[idx], gg = p[idx + 1], r = p[idx + 2];
            if (seen.Count < 65536) seen.Add((r << 16) | (gg << 8) | b);
            lumaSum += 0.2126 * (double)r + 0.7152 * (double)gg + 0.0722 * (double)b;
            int mx = r;
            if (gg > mx) mx = gg;
            if (b > mx) mx = b;
            if (mx > 24) nonBlack++;
            if (mx > maxCh) maxCh = mx;
        }
        st.DistinctColors = seen.Count;
        st.MeanLuma = (n > 0) ? (lumaSum / (double)n) : 0.0;
        st.NonBlackFrac = (n > 0) ? ((double)nonBlack / (double)n) : 0.0;
        st.MaxChannel = maxCh;
        st.Blank = (f.W < 8) || (f.H < 8) || (seen.Count < 4) || (maxCh < 8);
        return st;
    }

    public static TmMStat InspectPng(string path) {
        TmMStat st = new TmMStat();
        try {
            using (Bitmap bmp = Load24(path)) {
                st.W = bmp.Width; st.H = bmp.Height;
                BitmapData bd = bmp.LockBits(new Rectangle(0, 0, bmp.Width, bmp.Height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                try {
                    int stride = bd.Stride;
                    byte[] row = new byte[stride];
                    HashSet<int> seen = new HashSet<int>();
                    long n = (long)bmp.Width * (long)bmp.Height;
                    double lumaSum = 0.0;
                    long nonBlack = 0;
                    int maxCh = 0;
                    for (int y = 0; y < bmp.Height; y++) {
                        Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)y * stride), row, 0, stride);
                        for (int x = 0; x < bmp.Width; x++) {
                            int b = row[x * 3], gg = row[x * 3 + 1], r = row[x * 3 + 2];
                            if (seen.Count < 65536) seen.Add((r << 16) | (gg << 8) | b);
                            lumaSum += 0.2126 * (double)r + 0.7152 * (double)gg + 0.0722 * (double)b;
                            int mx = r;
                            if (gg > mx) mx = gg;
                            if (b > mx) mx = b;
                            if (mx > 24) nonBlack++;
                            if (mx > maxCh) maxCh = mx;
                        }
                    }
                    st.DistinctColors = seen.Count;
                    st.MeanLuma = (n > 0) ? (lumaSum / (double)n) : 0.0;
                    st.NonBlackFrac = (n > 0) ? ((double)nonBlack / (double)n) : 0.0;
                    st.MaxChannel = maxCh;
                    st.Blank = (st.W < 8) || (st.H < 8) || (seen.Count < 4) || (maxCh < 8);
                } finally { bmp.UnlockBits(bd); }
            }
        } catch { st.Blank = true; }
        return st;
    }

    public static void BuildSheet(string[] paths, string[] labels, bool[] pass, int cols, int rows, int cellW, int cellH, string outPath) {
        int W = cols * cellW, H = rows * cellH;
        using (Bitmap sheet = new Bitmap(W, H, PixelFormat.Format24bppRgb))
        using (Graphics g = Graphics.FromImage(sheet)) {
            g.Clear(Color.FromArgb(11, 11, 13));
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
            using (Font f = new Font("Segoe UI", 12.0f, FontStyle.Bold, GraphicsUnit.Pixel))
            using (SolidBrush tb = new SolidBrush(Color.FromArgb(232, 234, 238)))
            using (SolidBrush gb = new SolidBrush(Color.FromArgb(63, 185, 80)))
            using (SolidBrush rb = new SolidBrush(Color.FromArgb(248, 81, 73)))
            using (Pen border = new Pen(Color.FromArgb(52, 54, 62), 1.0f))
            using (SolidBrush strip = new SolidBrush(Color.FromArgb(19, 20, 24)))
            using (StringFormat sf = new StringFormat(StringFormatFlags.NoWrap)) {
                sf.Trimming = StringTrimming.EllipsisCharacter;
                int n = cols * rows;
                int labelH = 24;
                for (int i = 0; i < n; i++) {
                    int cx = (i % cols) * cellW;
                    int cy = (i / cols) * cellH;
                    g.FillRectangle(strip, cx, cy, cellW, cellH);
                    g.DrawRectangle(border, cx, cy, cellW - 1, cellH - 1);
                    int tx = cx + 4, ty = cy + 4, tw = cellW - 8, th = cellH - 8 - labelH;
                    string label = (i < labels.Length && labels[i] != null) ? labels[i] : "";
                    bool ok = (i < pass.Length) ? pass[i] : false;
                    string path = (i < paths.Length) ? paths[i] : null;
                    bool drawn = false;
                    if (path != null && path.Length > 0 && System.IO.File.Exists(path)) {
                        try {
                            using (Bitmap img = new Bitmap(path)) {
                                double sx = (double)tw / (double)img.Width;
                                double sy = (double)th / (double)img.Height;
                                double s = Math.Min(sx, sy);
                                int dw = Math.Max(1, (int)Math.Round((double)img.Width * s));
                                int dh = Math.Max(1, (int)Math.Round((double)img.Height * s));
                                int dx = tx + (tw - dw) / 2;
                                int dy = ty + (th - dh) / 2;
                                g.DrawImage(img, dx, dy, dw, dh);
                                drawn = true;
                            }
                        } catch { }
                    }
                    if (!drawn) { g.FillRectangle(strip, tx, ty, tw, th); }
                    int sy2 = cy + cellH - labelH;
                    g.FillRectangle(strip, cx + 1, sy2, cellW - 2, labelH - 1);
                    Brush dot = ok ? gb : rb;
                    g.FillEllipse(dot, cx + 9, sy2 + 8, 8, 8);
                    g.DrawString(label, f, tb, new RectangleF(cx + 23, sy2 + 5, cellW - 30, labelH - 6), sf);
                }
            }
            sheet.Save(outPath, ImageFormat.Png);
        }
    }
}
'@
}


# ============================================================================
# Global state
# ============================================================================
$script:Exe = $Exe
$script:OutDir = $OutDir
$script:BgScript = $BgScript
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:Results = New-Object System.Collections.ArrayList
$script:SpawnedPids = New-Object System.Collections.ArrayList
$script:BgProc = $null
$script:StartTime = Get-Date

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    Write-Host $Message -ForegroundColor $Color
}

function Add-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    $st = 'FAIL'
    if ($Ok) { $st = 'PASS' }
    [void]$script:Results.Add([ordered]@{ name = $Name; status = $st; detail = $Detail })
    $col = 'Red'
    if ($Ok) { $col = 'Green' }
    Write-Host ('[{0}] {1}  {2}' -f $st, $Name, $Detail) -ForegroundColor $col
}

# ============================================================================
# Small helpers (pure ASCII source; Unicode built from UTF-16 code units)
# ============================================================================
function U {
    param([int[]]$Codes)
    $sb = New-Object System.Text.StringBuilder
    foreach ($c in $Codes) { [void]$sb.Append([char]$c) }
    return $sb.ToString()
}

function Fmt0 {
    param([double]$V)
    return $V.ToString('N0', $script:Inv)
}

function Fmt1 {
    param([double]$V)
    return $V.ToString('N1', $script:Inv)
}

function Pad-Dup {
    param([string]$Prefix, [string]$Unit, [int]$Total)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($Prefix)
    while ($sb.Length -lt $Total) { [void]$sb.Append($Unit) }
    $s = $sb.ToString()
    if ($s.Length -gt $Total) { $s = $s.Substring(0, $Total) }
    return $s
}

function Clamp01 {
    param([double]$V)
    if ($V -lt 0.0) { return 0.0 }
    if ($V -gt 100.0) { return 100.0 }
    return $V
}

# Histories are returned as object[] (ArrayList unrolled by the pipeline) and
# serialized as JSON arrays by ConvertTo-Json in Windows PowerShell 5.1.
function New-Hist-Flat {
    param([double]$V = 0.0)
    $l = New-Object System.Collections.ArrayList
    $rv = [Math]::Round($V, 2)
    for ($i = 0; $i -lt 60; $i++) { [void]$l.Add($rv) }
    return $l
}

function New-Hist-Wave {
    param([double]$Base = 10.0, [double]$Amp = 5.0, [double]$Phase = 0.0, [double]$Period = 20.0)
    $l = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 60; $i++) {
        $v = $Base + $Amp * [Math]::Sin(2.0 * [Math]::PI * (($i / $Period) + $Phase))
        [void]$l.Add([Math]::Round((Clamp01 $v), 2))
    }
    return $l
}

function New-Hist-Spiky {
    param([double]$Lo = 0.0, [double]$Hi = 100.0, [double]$Bias = 0.45, [double]$Floor = 12.0)
    $l = New-Object System.Collections.ArrayList
    $s = 2463534242
    for ($i = 0; $i -lt 60; $i++) {
        $s = [int]((([long]$s * 1103515245 + 12345) -band 0x7FFFFFFF))
        $r = $s / 2147483647.0
        if ($r -lt $Bias) {
            $v = $Lo + ($Hi - $Lo) * ($r / $Bias)
        } else {
            $v = $Floor + ($Hi - $Floor) * (($r - $Bias) / (1.0 - $Bias))
        }
        if (($i % 9) -eq 4) { $v = $Hi }
        if (($i % 13) -eq 7) { $v = $Lo }
        [void]$l.Add([Math]::Round((Clamp01 $v), 2))
    }
    return $l
}

function New-Hist-Sawtooth {
    param([double]$Period = 10.0, [double]$Max = 90.0, [double]$Min = 2.0, [double]$Phase = 0.0)
    $l = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 60; $i++) {
        $ph = (($i + $Phase) % $Period) / $Period
        $v = $Min + ($Max - $Min) * $ph
        [void]$l.Add([Math]::Round((Clamp01 $v), 2))
    }
    return $l
}

function New-CoresHists {
    param([int]$Count, [double]$Base = 8.0, [double]$Amp = 6.0)
    $l = New-Object System.Collections.ArrayList
    for ($ci = 0; $ci -lt $Count; $ci++) {
        $b = $Base + (($ci * 7) % 23)
        $a = $Amp + (($ci * 3) % 9)
        $ph = (($ci * 11) % 10) / 10.0
        $per = 12.0 + (($ci * 5) % 13)
        [void]$l.Add((New-Hist-Wave $b $a $ph $per))
    }
    return $l
}

# ============================================================================
# Row / table builders
# ============================================================================
function New-PerfSide {
    param([int]$Id, [string]$Title, [string]$Line1, [string]$Line2)
    return [ordered]@{ id = $Id; title = $Title; line1 = $Line1; line2 = $Line2 }
}

function New-DiskRow {
    param(
        [string]$Title, [string]$Model, [string]$Active, [string]$Resp, [string]$Read, [string]$Write,
        [string]$Cap, [string]$Fmt, [string]$Sys, [string]$Page, [string]$Type, [string]$Scale
    )
    return @($Title, $Model, $Active, $Resp, $Read, $Write, $Cap, $Fmt, $Sys, $Page, $Type, $Scale, '', '', '', '')
}

function New-NetRow {
    param(
        [string]$Title, [string]$Adapter, [string]$Send, [string]$Recv, [string]$Scale, [string]$Ssid,
        [string]$ConnType, [string]$Ipv4, [string]$Ipv6, [string]$Suffix, [string]$Link
    )
    return @($Title, $Adapter, $Send, $Recv, $Scale, $Ssid, $ConnType, $Ipv4, $Ipv6, $Suffix, $Link, '', '', '', '', '')
}

function New-GpuRow {
    param(
        [string]$Title, [string]$Name, [string]$Util, [string]$DedMem, [string]$ShrMem, [string]$GpuMem,
        [string]$Temp, [string]$Drv, [string]$DrvDate, [string]$Dx, [string]$Loc, [string]$DedScale,
        [string]$ShrScale, [string]$E0, [string]$E1, [string]$E2, [string]$E3
    )
    return @($Title, $Name, $Util, $DedMem, $ShrMem, $GpuMem, $Temp, $Drv, $DrvDate, $Dx, $Loc, $DedScale, $ShrScale, $E0, $E1, $E2, $E3, '', '', '')
}

function New-ProcRow {
    param(
        [int]$Kind = 1,
        [int]$ProcId = 0,
        [string]$Name = '',
        [string]$Status = '',
        [string]$Cpu = '0%',
        [string]$Mem = '0 MB',
        [string]$Disk = '0 MB/s',
        [string]$Net = '0 Mbps',
        [string]$Gpu = '0%',
        [string]$GpuEng = '',
        [string]$ExeName = '',
        [string]$Cmdline = '',
        [string]$Publisher = '',
        [string]$SecTitle = '',
        [int]$SecId = 0,
        [int]$ChildCount = 0,
        [int]$Expanded = 0,
        [int]$GroupId = -1,
        [int]$StatusFlags = 0,
        [int[]]$Heat = @(0, 0, 0, 0, 0),
        [int]$Icon = 2
    )
    $gid = $GroupId
    if ($Kind -eq 1) {
        if ($gid -lt 0) { $gid = $ProcId }
    } else {
        if ($gid -lt 0) { $gid = 0 }
    }
    $pidStr = ''
    if ($ProcId -gt 0) { $pidStr = [string]$ProcId }
    $h = [ordered]@{
        kind = $Kind
        pid = $ProcId
        child_count = $ChildCount
        expanded = $Expanded
        icon = $Icon
        status_flags = $StatusFlags
        group_id = $gid
        sec_id = $SecId
        heat = @([int]$Heat[0], [int]$Heat[1], [int]$Heat[2], [int]$Heat[3], [int]$Heat[4])
        name = $Name
        status = $Status
        cpu = $Cpu
        mem = $Mem
        disk = $Disk
        net = $Net
        gpu = $Gpu
        gpu_eng = $GpuEng
        exe_name = $ExeName
        cmdline = $Cmdline
        publisher = $Publisher
        pid_str = $pidStr
        sec_title = $SecTitle
    }
    return $h
}

function New-SecRow {
    param([int]$SecId, [string]$Title)
    return (New-ProcRow -Kind 0 -ProcId 0 -Name $Title -SecTitle $Title -SecId $SecId -Icon 0 -Cpu '' -Mem '' -Disk '' -Net '' -Gpu '')
}

function New-DetailRow {
    param(
        [int]$ProcId = 0,
        [int]$Icon = 2,
        [int]$StatusCode = 0,
        [int]$Threads = 1,
        [int]$Handles = 10,
        [int]$Session = 1,
        [int]$PriorityCode = 3,
        [string]$Name = '',
        [string]$Status = 'Running',
        [string]$User = 'LUKEM-PC\Lukem',
        [string]$Cpu = '0.0',
        [string]$Mem = '1,024 K',
        [string]$Desc = '',
        [string]$Cmd = '',
        [string]$Arch = 'x64',
        [string]$Priority = 'Normal',
        [string]$IoR = '1,024',
        [string]$IoW = '2,048',
        [string]$CpuTime = '0:00:12',
        [string]$Commit = '2,048 K',
        [string]$Paged = '512 K',
        [string]$Np = '256 K',
        [string]$Path = 'C:\Windows\System32\svchost.exe',
        [string]$PidS = ''
    )
    $ps2 = $PidS
    if ($ps2 -eq '') { $ps2 = [string]$ProcId }
    return [ordered]@{
        pid = $ProcId
        icon = $Icon
        status_code = $StatusCode
        threads = $Threads
        handles = $Handles
        session = $Session
        priority_code = $PriorityCode
        name = $Name
        pid_s = $ps2
        status = $Status
        user = $User
        cpu = $Cpu
        mem = $Mem
        desc = $Desc
        cmdline = $Cmd
        arch = $Arch
        priority = $Priority
        io_reads = $IoR
        io_writes = $IoW
        cpu_time = $CpuTime
        commit = $Commit
        paged_pool = $Paged
        np_pool = $Np
        path = $Path
    }
}

function New-SvcRow {
    param(
        [int]$ProcId = 0,
        [int]$Running = 1,
        [string]$Name = '',
        [string]$Desc = '',
        [string]$Status = '',
        [string]$Group = '',
        $PidS = $null
    )
    $h = [ordered]@{ pid = $ProcId; running = $Running; name = $Name; desc = $Desc }
    if ($PidS -ne $null) { $h.pid_s = $PidS }
    if ($Status -ne '') { $h.status = $Status }
    $h.group = $Group
    return $h
}

# ============================================================================
# Base mock snapshot
# ============================================================================
function New-BaseMock {
    param([int]$Logical = 20, [int]$Cores = 14)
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
    $m.accent_rgb = 0
    $m.grid_offset = 0
    $m.detail_sel_pid = 0

    $m.hdr_cpu = '7%'
    $m.hdr_mem = '33%'
    $m.hdr_disk = '2%'
    $m.hdr_net = '1%'
    $m.hdr_gpu = '3%'
    $m.os_ver = 'Windows 11 Pro (Build 26200)'
    $m.bios_time = '5.3 seconds'
    $m.hist_since = 'Resource usage since 21/12/2026 for current user and system accounts.'
    $m.cpu_brand = '12th Gen Intel(R) Core(TM) i7-12800H'
    $m.mem_hdr_right = '32.0 GB DDR5'
    $m.mem_top_scale = '31.7 GB'
    $m.cpu_logical = $Logical
    $m.cpu_cores = $Cores
    $m.cpu_sockets = 1
    $m.total_threads = 3842
    $m.total_handles = 142310
    $m.cpu_ghz = 4.3
    $m.cpu_base_ghz = 2.4
    $m.mem_pct = 32.5
    $m.mem_used_gb = 10.4
    $m.mem_total_gb = 32.0
    $m.mem_avail_gb = 21.3
    $m.uptime_sec = 92000
    $m.dpi_scale = 1.5
    $m.mem_slots_used = 2
    $m.mem_slots_total = 2
    $m.cpu_virt = 1
    $m.mem_comp = @(0.33, 0.02, 0.30, 0.35)

    $m.perf_cpu = @('7%', '4.30 GHz', '214', '3,842', '142,310', '1:04:22:18', '2.40 GHz', '1', [string]$Cores, [string]$Logical, 'Enabled', '1.2 MB', '11.5 MB', '24.0 MB', '1', '')
    $m.perf_mem = @('10.4 GB (412 MB)', '21.3 GB', '14.0/36.0 GB', '8.2 GB', '540 MB', '380 MB', '4800 MT/s', '2 of 2', 'SODIMM', '304 MB', 'Compression: 0.5 GB', '', '', '', '', '')

    $sides = New-Object System.Collections.ArrayList
    [void]$sides.Add((New-PerfSide 0 'CPU' '7% 4.30 GHz' 'Processes: 214'))
    [void]$sides.Add((New-PerfSide 1 'Memory' '10.4/32.0 GB (33%)' ''))
    [void]$sides.Add((New-PerfSide 2 'Disk 0 (C:)' 'SSD (NVMe)' '2%'))
    [void]$sides.Add((New-PerfSide 18 'Ethernet' 'Ethernet' 'Send: 8.0 Kbps  Receive: 104 Kbps'))
    [void]$sides.Add((New-PerfSide 34 'GPU 0' 'Intel(R) Iris(R) Xe Graphics' '3%'))
    $m.perf_sides = $sides

    $disks = New-Object System.Collections.ArrayList
    [void]$disks.Add(@(New-DiskRow 'Disk 0 (C:)' 'Samsung SSD 990 PRO 1TB' '2%' '0.4 ms' '12 KB/s' '120 KB/s' '954 GB' '954 GB' 'Yes' 'Yes' 'SSD (NVMe)' '100 KB/s'))
    $m.perf_disks = $disks

    $nets = New-Object System.Collections.ArrayList
    [void]$nets.Add(@(New-NetRow 'Ethernet' 'Intel(R) Ethernet Connection (23) I219-LM' '8.0 Kbps' '104 Kbps' '100 Kbps' '' 'Ethernet' '192.168.1.24' 'fe80::1' 'lan' '2.5 Gbps'))
    $m.perf_nets = $nets

    $dg = U @(0x00B0)
    $gpus = New-Object System.Collections.ArrayList
    [void]$gpus.Add(@(New-GpuRow 'GPU 0' 'Intel(R) Iris(R) Xe Graphics' '3%' '0.4/8.0 GB' '1.2/15.8 GB' '1.6/23.8 GB' ('42 ' + $dg + 'C') '31.0.101.5333' '12/01/2026' '12 (FL 12.1)' 'PCI bus 0, device 2, function 0' '8.0 GB' '15.8 GB' '3D' 'Copy' 'Video Decode' 'Video Processing'))
    $m.perf_gpus = $gpus

    $m.hist_cpu = New-Hist-Wave 7.0 4.0 0.0 24.0
    $m.hist_cpu_kern = New-Hist-Wave 1.5 1.2 0.1 18.0
    $m.hist_mem = New-Hist-Wave 32.5 0.6 0.0 30.0
    $m.hist_cores = New-CoresHists $Logical 8.0 6.0

    $dAct = New-Hist-Wave 2.0 1.5 0.0 20.0
    $dRead = New-Hist-Wave 0.4 0.3 0.1 18.0
    $dWrite = New-Hist-Wave 0.8 0.5 0.2 16.0
    $hdisks = New-Object System.Collections.ArrayList
    [void]$hdisks.Add([ordered]@{ active = $dAct; read = $dRead; write = $dWrite })
    $m.hist_disks = $hdisks

    $nRecv = New-Hist-Wave 1.0 0.5 0.0 22.0
    $nSend = New-Hist-Wave 0.3 0.2 0.1 20.0
    $hnets = New-Object System.Collections.ArrayList
    [void]$hnets.Add([ordered]@{ recv = $nRecv; send = $nSend })
    $m.hist_nets = $hnets

    $gUtil = New-Hist-Wave 3.0 2.0 0.0 22.0
    $gDed = New-Hist-Wave 15.0 1.0 0.0 24.0
    $gShr = New-Hist-Wave 8.0 0.5 0.0 24.0
    $gEng = New-Object System.Collections.ArrayList
    [void]$gEng.Add((New-Hist-Wave 1.5 1.0 0.0 20.0))
    [void]$gEng.Add((New-Hist-Wave 0.8 0.5 0.2 18.0))
    [void]$gEng.Add((New-Hist-Wave 0.4 0.3 0.4 16.0))
    [void]$gEng.Add((New-Hist-Wave 0.2 0.2 0.6 14.0))
    $hgpus = New-Object System.Collections.ArrayList
    [void]$hgpus.Add([ordered]@{ util = $gUtil; eng = $gEng; ded = $gDed; shr = $gShr })
    $m.hist_gpus = $hgpus

    $m.proc_rows = New-Object System.Collections.ArrayList
    $m.details = New-Object System.Collections.ArrayList
    $m.services = New-Object System.Collections.ArrayList
    $m.startup = New-Object System.Collections.ArrayList
    $m.users = New-Object System.Collections.ArrayList
    $m.history = New-Object System.Collections.ArrayList
    return $m
}

function New-StdRows {
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 0 'Apps (3)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 4100 -Name 'Windows Explorer' -Cpu '1.2%' -Mem '142.6 MB' -Disk '0.0 MB/s' -Net '0.1 Mbps' -Gpu '0%' -GpuEng '3D' -Heat @(1, 2, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 0 -ExeName 'explorer.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 4200 -Name 'Microsoft Edge' -Cpu '4.8%' -Mem '512.4 MB' -Disk '0.1 MB/s' -Net '0.4 Mbps' -Gpu '2%' -GpuEng '3D' -Heat @(2, 3, 1, 1, 1) -ChildCount 6 -Icon 2 -SecId 0 -ExeName 'msedge.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 4300 -Name 'Visual Studio Code' -Cpu '2.1%' -Mem '684.2 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '1%' -GpuEng '3D' -Heat @(1, 3, 0, 0, 1) -ChildCount 4 -Icon 2 -SecId 0 -ExeName 'Code.exe'))
    [void]$rows.Add((New-SecRow 1 'Background processes (5)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 4 -Name 'System' -Cpu '0.1%' -Mem '0.2 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 0, 0, 0, 0) -ChildCount 0 -Icon 2 -SecId 1 -ExeName 'System'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 120 -Name 'Registry' -Cpu '0.0%' -Mem '24.8 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 0, 0, 0, 0) -ChildCount 0 -Icon 2 -SecId 1 -ExeName 'Registry'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 2340 -Name 'Antimalware Service Executable' -Status 'Efficiency mode' -StatusFlags 1 -Cpu '0.6%' -Mem '248.9 MB' -Disk '0.1 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 2, 0, 0, 0) -ChildCount 0 -Icon 2 -SecId 1 -ExeName 'MsMpEng.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 5600 -Name 'Taskmgr.exe' -Cpu '0.9%' -Mem '38.4 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(1, 1, 0, 0, 0) -ChildCount 0 -Icon 2 -SecId 1 -ExeName 'taskmgr-gui.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 2712 -Name 'SearchIndexer.exe' -Status 'Suspended' -StatusFlags 2 -Cpu '0.0%' -Mem '82.1 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 0 -Icon 2 -SecId 1 -ExeName 'SearchIndexer.exe'))
    [void]$rows.Add((New-SecRow 2 'Windows processes (2)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6120 -Name 'Application Frame Host' -Cpu '0.2%' -Mem '44.6 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 2 -ExeName 'ApplicationFrameHost.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 7220 -Name 'StartMenuExperienceHost' -Cpu '0.3%' -Mem '96.3 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '1%' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 2 -ExeName 'StartMenuExperienceHost.exe'))
    return $rows
}

function New-Case {
    param(
        [string]$Name,
        [int]$Tab,
        [int]$Sub,
        [int]$Nav,
        [string]$Pos,
        [string]$Size,
        $Mock,
        [string]$Raw = '',
        [bool]$Deterministic = $false,
        [bool]$Hostile = $false,
        [string]$Notes = ''
    )
    return [ordered]@{
        name = $Name
        tab = $Tab
        sub = $Sub
        nav = $Nav
        pos = $Pos
        size = $Size
        mock = $Mock
        raw = $Raw
        deterministic = $Deterministic
        hostile = $Hostile
        notes = $Notes
        jsonPath = ''
        png = ''
    }
}


function Set-List {
    param($M, [string]$Key, [int]$Idx, $Val)
    $a = @($M[$Key])
    $a[$Idx] = $Val
    $M[$Key] = $a
}

function Set-HistLast {
    param($M, [string]$Key, [double]$Val)
    $a = @($M[$Key])
    $a[59] = $Val
    $M[$Key] = $a
}

function Set-PerfSide {
    param($M, [int]$Id, [string]$Line1, [string]$Line2)
    foreach ($s in $M.perf_sides) {
        if ([int]$s.id -eq $Id) {
            if ($Line1 -ne $null) { $s.line1 = $Line1 }
            if ($Line2 -ne $null) { $s.line2 = $Line2 }
        }
    }
}

function Build-Cases {
    $cases = New-Object System.Collections.ArrayList
    $dPos = '109,30'
    $dSize = '1804x1352'
    $U_JP = U @(0x65E5, 0x672C, 0x8A9E, 0x30D7, 0x30ED, 0x30BB, 0x30B9)
    $U_CN = U @(0x8FDB, 0x7A0B, 0x7BA1, 0x7406, 0x5668)
    $U_KR = U @(0xD55C, 0xAD6D, 0xC5B4, 0x0020, 0xD504, 0xB85C, 0xC138, 0xC2A4)
    $U_RU = U @(0x0414, 0x0438, 0x0441, 0x043F, 0x0435, 0x0442, 0x0447, 0x0435, 0x0440, 0x0020, 0x0437, 0x0430, 0x0434, 0x0430, 0x0447)
    $U_AR = U @(0x0645, 0x062F, 0x064A, 0x0631, 0x0020, 0x0627, 0x0644, 0x0645, 0x0647, 0x0627, 0x0645)
    $U_ACC = U @(0x0043, 0x0061, 0x0066, 0x00E9, 0x0020, 0x0052, 0x00E9, 0x0073, 0x0075, 0x006D, 0x00E9, 0x0020, 0x00D1, 0x006F, 0x00F1, 0x006F)
    $U_SYM = U @(0x26A1, 0x2605, 0x2713, 0x2192)
    $U_EMO = U @(0xD83D, 0xDE80, 0xD83D, 0xDD25, 0xD83E, 0xDDEA)
    $U_DEG = U @(0x00B0)

    # ------------------------------------------------------------------------
    # 01_empty_procs
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_cpu = '0%'; $m.hdr_mem = '0%'; $m.hdr_disk = '0%'; $m.hdr_net = '0%'; $m.hdr_gpu = '0%'
    $m.mem_pct = 0.0; $m.mem_used_gb = 0.0; $m.mem_avail_gb = 32.0; $m.cpu_ghz = 0.0
    $m.hist_cpu = New-Hist-Flat 0.0
    $m.hist_cpu_kern = New-Hist-Flat 0.0
    $m.hist_mem = New-Hist-Flat 0.0
    $cores = New-Object System.Collections.ArrayList
    for ($ci = 0; $ci -lt 20; $ci++) { [void]$cores.Add((New-Hist-Flat 0.0)) }
    $m.hist_cores = $cores
    $m.perf_cpu = @('0%', '0.00 GHz', '0', '0', '0', '0:00:00:00', '2.40 GHz', '1', '14', '20', 'Disabled', '0 MB', '0 MB', '0 MB', '1', '')
    $m.perf_mem = @('0.0 GB (0 MB)', '32.0 GB', '0.0/36.0 GB', '0.0 GB', '0 MB', '0 MB', '4800 MT/s', '2 of 2', 'SODIMM', '0 MB', 'Compression: 0.0 GB', '', '', '', '', '')
    $sides = New-Object System.Collections.ArrayList
    [void]$sides.Add((New-PerfSide 0 'CPU' '0% 0.00 GHz' 'Processes: 0'))
    [void]$sides.Add((New-PerfSide 1 'Memory' '0.0/32.0 GB (0%)' ''))
    [void]$sides.Add((New-PerfSide 2 'Disk 0 (C:)' 'SSD (NVMe)' '0%'))
    [void]$sides.Add((New-PerfSide 18 'Ethernet' 'Ethernet' 'Send: 0 Kbps  Receive: 0 Kbps'))
    [void]$sides.Add((New-PerfSide 34 'GPU 0' 'Intel(R) Iris(R) Xe Graphics' '0%'))
    $m.perf_sides = $sides
    $z = New-Hist-Flat 0.0
    $hd = New-Object System.Collections.ArrayList
    [void]$hd.Add([ordered]@{ active = $z; read = $z; write = $z })
    $m.hist_disks = $hd
    $hn = New-Object System.Collections.ArrayList
    [void]$hn.Add([ordered]@{ recv = $z; send = $z })
    $m.hist_nets = $hn
    $zEng = New-Object System.Collections.ArrayList
    for ($k = 0; $k -lt 4; $k++) { [void]$zEng.Add((New-Hist-Flat 0.0)) }
    $hg = New-Object System.Collections.ArrayList
    [void]$hg.Add([ordered]@{ util = $z; eng = $zEng; ded = $z; shr = $z })
    $m.hist_gpus = $hg
    $m.proc_rows = New-Object System.Collections.ArrayList
    [void]$cases.Add((New-Case -Name '01_empty_procs' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '0 rows, 0% headers'))

    # ------------------------------------------------------------------------
    # 02_single_proc
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 0 'Apps (1)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 5100 -Name 'Widgets' -Cpu '0.4%' -Mem '18.2 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(1, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 0 -ExeName 'Widgets.exe'))
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '02_single_proc' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '1 section + 1 row'))

    # ------------------------------------------------------------------------
    # 03_many_procs_500
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_cpu = '38%'; $m.hdr_mem = '64%'
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 1 'Background processes (500)'))
    for ($i = 0; $i -lt 500; $i++) {
        $cval = ((($i * 37) % 1000) / 10.0).ToString('0.0', $script:Inv) + '%'
        $mval = (Fmt1 (8.0 + (($i * 13) % 4000) / 10.0)) + ' MB'
        $dval = ((($i * 29) % 200) / 10.0).ToString('0.0', $script:Inv) + ' MB/s'
        $cc = 1
        if (($i % 17) -eq 5) { $cc = 3 }
        $sval = ''
        $sf = 0
        if (($i % 23) -eq 3) { $sval = 'Efficiency mode'; $sf = 1 }
        if (($i % 31) -eq 8) { $sval = 'Suspended'; $sf = 2 }
        $nm = 'Background Worker {0:000} - Service Host {1}' -f $i, (($i * 7) % 97)
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (1000 + $i) -Name $nm -Status $sval -StatusFlags $sf -Cpu $cval -Mem $mval -Disk $dval -Net '0.0 Mbps' -Gpu '0%' -Heat @(($i % 5), (($i * 2) % 5), (($i * 3) % 5), (($i * 4) % 5), (($i + 1) % 5)) -ChildCount $cc -Icon 2 -SecId 1 -ExeName ('worker{0:000}.exe' -f $i)))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '03_many_procs_500' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '500 rows with scrollbar'))

    # ------------------------------------------------------------------------
    # 04_long_names_120
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $rows = New-Object System.Collections.ArrayList
    $unit = 'Long Segment Name With Spaces 0123456789 '
    $unit2 = 'C:\Program Files\Very Long Vendor Directory Name\Application\bin\'
    [void]$rows.Add((New-SecRow 0 'Apps (3)'))
    for ($i = 0; $i -lt 3; $i++) {
        $nm = Pad-Dup ('LongAppName_' + $i + '_') $unit 120
        $desc = Pad-Dup ('C:\Program Files\LongVendor_' + $i + '\') $unit2 120
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (6101 + $i) -Name $nm -Cpu ((($i + 1) * 3.3).ToString('0.0', $script:Inv) + '%') -Mem ((Fmt1 (100.0 + $i * 77.7)) + ' MB') -Disk '0.1 MB/s' -Net '0.2 Mbps' -Gpu '1%' -GpuEng '3D' -Heat @(2, 3, 1, 1, 1) -ChildCount 1 -Icon 2 -SecId 0 -ExeName (Pad-Dup 'very_long_executable_name_' 'abcdefghij ' 120) -Cmdline $desc -Publisher (Pad-Dup 'Publisher ' $unit 120)))
    }
    [void]$rows.Add((New-SecRow 1 'Background processes (3)'))
    for ($i = 0; $i -lt 3; $i++) {
        $nm = Pad-Dup ('BackgroundLongName_' + $i + '_') $unit 120
        $desc = Pad-Dup ('C:\Windows\System32\LongServiceHost_' + $i + '_') $unit2 120
        $st = ''
        if ($i -eq 1) { $st = 'Efficiency mode' }
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (6201 + $i) -Name $nm -Status $st -StatusFlags $i -Cpu '0.5%' -Mem '34.2 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(1, 2, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName (Pad-Dup 'background_service_executable_' 'abcdefghij ' 120) -Cmdline $desc -Publisher (Pad-Dup 'Long Publisher Incorporated ' $unit 120)))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '04_long_names_120' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '120-char names, descriptions, cmdlines'))

    # ------------------------------------------------------------------------
    # 05_unicode_cjk_emoji
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 0 'Apps (4)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6501 -Name ($U_JP + ' ' + 'Explorer') -Cpu '2.4%' -Mem '212.4 MB' -Disk '0.1 MB/s' -Net '0.3 Mbps' -Gpu '1%' -GpuEng ($U_JP) -Heat @(1, 2, 1, 1, 0) -ChildCount 1 -Icon 2 -SecId 0 -Cmdline ($U_JP + ' / ' + $U_CN + ' / ' + $U_KR)))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6502 -Name ($U_CN + ' - ' + $U_CN + ' ' + 'Manager') -Cpu '5.6%' -Mem '512.8 MB' -Disk '0.2 MB/s' -Net '1.1 Mbps' -Gpu '3%' -Heat @(2, 3, 1, 1, 1) -ChildCount 3 -Icon 2 -SecId 0 -Publisher ($U_CN + ' Corporation')))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6503 -Name ($U_KR + ' Service') -Status 'Efficiency mode' -StatusFlags 1 -Cpu '0.9%' -Mem '96.4 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(1, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 0))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6504 -Name ($U_ACC + ' ' + $U_SYM) -Cpu '1.7%' -Mem '144.2 MB' -Disk '0.0 MB/s' -Net '0.1 Mbps' -Gpu '0%' -Heat @(1, 2, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 0))
    [void]$rows.Add((New-SecRow 1 'Background processes (5)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6601 -Name ($U_RU + ' (x64)') -Cpu '0.6%' -Mem '64.1 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -Cmdline ($U_RU + ' --service --background')))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6602 -Name ($U_AR + ' Update') -Cpu '0.3%' -Mem '48.9 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6603 -Name ($U_EMO + ' ' + $U_JP + ' ' + $U_SYM) -Status 'Suspended' -StatusFlags 2 -Cpu '0.0%' -Mem '72.5 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 2 -Icon 2 -SecId 1))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6604 -Name ($U_JP + $U_CN + $U_KR + $U_RU) -Cpu '3.2%' -Mem '320.7 MB' -Disk '0.1 MB/s' -Net '0.2 Mbps' -Gpu '1%' -Heat @(1, 2, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -Publisher ($U_ACC + ' ' + $U_AR)))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6605 -Name ($U_EMO + ' ' + $U_ACC + ' ' + $U_DEG + 'C') -Cpu '0.8%' -Mem '55.0 MB' -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1))
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '05_unicode_cjk_emoji' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'CJK, Cyrillic, Arabic, accents, symbols, emoji'))

    # ------------------------------------------------------------------------
    # 06_extreme_numbers (deterministic)
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_cpu = '100%'; $m.hdr_mem = '99%'; $m.hdr_disk = '100%'; $m.hdr_net = '100%'; $m.hdr_gpu = '100%'
    $m.sel_row = 1
    $m.hist_cpu = New-Hist-Spiky 20.0 100.0 0.5 60.0
    Set-HistLast $m 'hist_cpu' 100.0
    $m.perf_cpu = @('100%', '4.85 GHz', '214', '3,842', '142,310', '1:04:22:18', '2.40 GHz', '1', '14', '20', 'Enabled', '1.2 MB', '11.5 MB', '24.0 MB', '1', '')
    Set-PerfSide $m 0 '100% 4.85 GHz' 'Processes: 214'
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 0 'Apps (1)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 6666 -Name 'Max Load Extreme' -Cpu '100%' -Mem '99,999.9 MB' -Disk '9,999.9 MB/s' -Net '10,000.0 Mbps' -Gpu '100%' -GpuEng '3D' -Heat @(4, 4, 4, 4, 4) -ChildCount 1 -Icon 2 -SecId 0 -ExeName 'extreme.exe'))
    [void]$rows.Add((New-SecRow 1 'Background processes (5)'))
    $tierCpu = @('0%', '25%', '50%', '75%', '100%')
    $tierMem = @('0.0 MB', '4,096.0 MB', '32,768.0 MB', '65,536.0 MB', '99,999.9 MB')
    $tierDisk = @('0.0 MB/s', '9.9 MB/s', '99.9 MB/s', '999.9 MB/s', '9,999.9 MB/s')
    $tierNet = @('0.0 Mbps', '10.0 Mbps', '100.0 Mbps', '1,000.0 Mbps', '10,000.0 Mbps')
    for ($t = 0; $t -lt 5; $t++) {
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (6700 + $t) -Name ('Heat Tier ' + $t) -Cpu $tierCpu[$t] -Mem $tierMem[$t] -Disk $tierDisk[$t] -Net $tierNet[$t] -Gpu $tierCpu[$t] -GpuEng 'Copy' -Heat @($t, $t, $t, $t, $t) -ChildCount 1 -Icon 2 -SecId 1 -ExeName ('tier' + $t + '.exe')))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '06_extreme_numbers' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Deterministic $true -Notes '100% / 99,999.9 MB / 9,999.9 MB/s / 10,000.0 Mbps, heat tiers 0..4'))

    # ------------------------------------------------------------------------
    # 07_all_statuses
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 1 'Background processes (5)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 7001 -Name 'Status None' -Status '' -StatusFlags 0 -Cpu '0.1%' -Mem '4.0 MB' -Heat @(0, 0, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName 'none.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 7002 -Name 'Efficiency Only' -Status 'Efficiency mode' -StatusFlags 1 -Cpu '0.4%' -Mem '42.5 MB' -Heat @(1, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName 'eff.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 7003 -Name 'Suspended Only' -Status 'Suspended' -StatusFlags 2 -Cpu '0.0%' -Mem '18.7 MB' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName 'susp.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 7004 -Name 'Hung Window App' -Status 'Not responding' -StatusFlags 0 -Cpu '0.2%' -Mem '126.9 MB' -Heat @(0, 2, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName 'hung.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 7005 -Name 'Both Flags' -Status 'Efficiency mode' -StatusFlags 3 -Cpu '0.0%' -Mem '9.3 MB' -Heat @(1, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName 'both.exe'))
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '07_all_statuses' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'empty, efficiency(1), suspended(2), not responding, both(3)'))

    # ------------------------------------------------------------------------
    # 08_expanded_group
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 0 'Apps (1)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 8000 -Name 'Chromium Browser' -Cpu '14.2%' -Mem '1,240.8 MB' -Disk '0.2 MB/s' -Net '1.4 Mbps' -Gpu '5%' -GpuEng '3D' -Heat @(3, 3, 1, 1, 2) -ChildCount 12 -Expanded 1 -Icon 2 -SecId 0 -ExeName 'chrome.exe'))
    for ($i = 1; $i -le 12; $i++) {
        $sval = ''
        $sf = 0
        if (($i % 4) -eq 2) { $sval = 'Efficiency mode'; $sf = 1 }
        [void]$rows.Add((New-ProcRow -Kind 2 -ProcId (8000 + $i) -Name ('Chromium Browser - Renderer {0:00}' -f $i) -Status $sval -StatusFlags $sf -Cpu (((($i * 13) % 90) / 10.0).ToString('0.0', $script:Inv) + '%') -Mem ((Fmt1 (20.0 + $i * 37.5)) + ' MB') -Disk '0.0 MB/s' -Net '0.1 Mbps' -Gpu '1%' -GpuEng '3D' -Heat @((($i % 5)), ((($i + 1) % 5)), 0, 0, 0) -ChildCount 0 -Icon 2 -SecId 0 -GroupId 8000 -ExeName 'chrome.exe'))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '08_expanded_group' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'expanded=1, child_count=12, 12 indented children'))

    # ------------------------------------------------------------------------
    # 09_flat_ungrouped (80 rows, Memory desc)
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.group_by_type = 0
    $m.sort_col = 3
    $m.sort_asc = 0
    $rows = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 80; $i++) {
        $memMb = (80 - $i) * 123.4
        $cval = (((($i * 23) % 320) / 10.0).ToString('0.0', $script:Inv) + '%')
        $mh = [int][Math]::Floor(((80 - $i) / 16.0))
        if ($mh -gt 4) { $mh = 4 }
        $nm = 'Process {0:00} - {1} Module' -f $i, @('Kernel', 'Service', 'Desktop', 'Runtime', 'Network')[$i % 5]
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (9000 + $i) -Name $nm -Cpu $cval -Mem ((Fmt1 $memMb) + ' MB') -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @((($i % 5)), $mh, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 0 -ExeName ('proc{0:00}.exe' -f $i)))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '09_flat_ungrouped' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'group_by_type=0, 80 rows, sort Memory desc'))

    # ------------------------------------------------------------------------
    # 10_sort_cpu_desc
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.sort_col = 2
    $m.sort_asc = 0
    $rows = New-Object System.Collections.ArrayList
    [void]$rows.Add((New-SecRow 0 'Apps (2)'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 9101 -Name 'Compiler Daemon' -Cpu '42.5%' -Mem '820.0 MB' -Disk '0.4 MB/s' -Net '0.0 Mbps' -Gpu '6%' -GpuEng '3D' -Heat @(4, 4, 1, 0, 1) -ChildCount 3 -Icon 2 -SecId 0 -ExeName 'compile.exe'))
    [void]$rows.Add((New-ProcRow -Kind 1 -ProcId 9102 -Name 'Browser Engine' -Cpu '31.2%' -Mem '644.5 MB' -Disk '0.1 MB/s' -Net '0.8 Mbps' -Gpu '12%' -GpuEng '3D' -Heat @(4, 4, 1, 1, 2) -ChildCount 5 -Icon 2 -SecId 0 -ExeName 'browser.exe'))
    [void]$rows.Add((New-SecRow 1 'Background processes (10)'))
    $cpuVals = @(18.7, 12.4, 8.1, 5.6, 3.2, 1.9, 0.8, 0.4, 0.2, 0.1)
    $memVals = @(240.0, 180.0, 320.0, 96.0, 64.0, 42.0, 28.0, 16.0, 8.0, 4.0)
    for ($i = 0; $i -lt 10; $i++) {
        $h = 0
        if ($cpuVals[$i] -ge 15.0) { $h = 3 }
        elseif ($cpuVals[$i] -ge 8.0) { $h = 2 }
        elseif ($cpuVals[$i] -ge 3.0) { $h = 1 }
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (9200 + $i) -Name ('Service Host {0:00}' -f $i) -Cpu ($cpuVals[$i].ToString('0.0', $script:Inv) + '%') -Mem ((Fmt1 $memVals[$i]) + ' MB') -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @($h, ($h), 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 1 -ExeName ('svchost{0}.exe' -f $i)))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '10_sort_cpu_desc' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'sort_col=2, sort_asc=0'))

    # ------------------------------------------------------------------------
    # 11_narrow_min
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.proc_rows = New-StdRows
    [void]$cases.Add((New-Case -Name '11_narrow_min' -Tab 0 -Sub 0 -Nav 0 -Pos '300,120' -Size '1072x806' -Mock $m -Notes 'near min window, collapsed 50pt rail'))

    # ------------------------------------------------------------------------
    # 12_compact_sbs
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.proc_rows = New-StdRows
    [void]$cases.Add((New-Case -Name '12_compact_sbs' -Tab 0 -Sub 0 -Nav 0 -Pos '200,60' -Size '1200x1304' -Mock $m -Notes 'video side-by-side size, collapsed rail'))

    # ------------------------------------------------------------------------
    # 13_ultrawide
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $rows = New-Object System.Collections.ArrayList
    $stdRows = New-StdRows
    foreach ($srow in $stdRows) { [void]$rows.Add($srow) }
    for ($i = 0; $i -lt 4; $i++) {
        [void]$rows.Add((New-ProcRow -Kind 1 -ProcId (9500 + $i) -Name ('Wide Auxiliary Helper ' + $i) -Cpu '0.5%' -Mem ((Fmt1 (30.0 + $i * 11.1)) + ' MB') -Disk '0.0 MB/s' -Net '0.0 Mbps' -Gpu '0%' -Heat @(0, 1, 0, 0, 0) -ChildCount 1 -Icon 2 -SecId 2 -ExeName 'aux.exe'))
    }
    $m.proc_rows = $rows
    [void]$cases.Add((New-Case -Name '13_ultrawide' -Tab 0 -Sub 0 -Nav 1 -Pos '60,40' -Size '2400x1300' -Mock $m -Notes '2400x1300, expanded rail'))

    # ------------------------------------------------------------------------
    # 14_perf_cpu_1core
    # ------------------------------------------------------------------------
    $m = New-BaseMock -Logical 1 -Cores 1
    $m.hdr_cpu = '0%'
    $m.cpu_ghz = 2.4
    $m.hist_cpu = New-Hist-Flat 0.0
    $m.hist_cpu_kern = New-Hist-Flat 0.0
    $cores = New-Object System.Collections.ArrayList
    [void]$cores.Add((New-Hist-Flat 0.0))
    $m.hist_cores = $cores
    $m.perf_cpu = @('0%', '2.40 GHz', '214', '3,842', '142,310', '1:04:22:18', '2.40 GHz', '1', '1', '1', 'Disabled', '1.2 MB', '1.0 MB', '0 MB', '1', '')
    Set-PerfSide $m 0 '0% 2.40 GHz' 'Processes: 214'
    [void]$cases.Add((New-Case -Name '14_perf_cpu_1core' -Tab 1 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '1 logical core, flat 0% graph'))

    # ------------------------------------------------------------------------
    # 15_perf_cpu_spiky
    # ------------------------------------------------------------------------
    $m = New-BaseMock -Logical 20 -Cores 14
    $m.show_kernel_times = 1
    $m.hdr_cpu = '97%'
    $m.cpu_ghz = 4.85
    $m.hist_cpu = New-Hist-Spiky 0.0 100.0 0.55 25.0
    Set-HistLast $m 'hist_cpu' 97.0
    $m.hist_cpu_kern = New-Hist-Spiky 0.0 58.0 0.5 8.0
    Set-HistLast $m 'hist_cpu_kern' 31.0
    $cores = New-Object System.Collections.ArrayList
    for ($ci = 0; $ci -lt 20; $ci++) {
        $hi = 45.0 + (($ci * 7) % 55)
        $bias = 0.32 + (($ci % 5) * 0.09)
        $fl = 10.0 + (($ci % 7) * 5.0)
        [void]$cores.Add((New-Hist-Spiky 0.0 $hi $bias $fl))
    }
    $m.hist_cores = $cores
    $m.perf_cpu = @('97%', '4.85 GHz', '214', '3,842', '142,310', '1:04:22:18', '2.40 GHz', '1', '14', '20', 'Enabled', '1.2 MB', '11.5 MB', '24.0 MB', '1', '')
    Set-PerfSide $m 0 '97% 4.85 GHz' 'Processes: 214'
    [void]$cases.Add((New-Case -Name '15_perf_cpu_spiky' -Tab 1 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '20 logical cores, spiky 0..100% + kernel dashed curve'))

    # ------------------------------------------------------------------------
    # 16_perf_cpu_20grid (deterministic)
    # ------------------------------------------------------------------------
    $m = New-BaseMock -Logical 20 -Cores 14
    $m.show_logical_cpu = 1
    $m.grid_offset = 1234
    $m.hist_cores = New-CoresHists 20 6.0 8.0
    [void]$cases.Add((New-Case -Name '16_perf_cpu_20grid' -Tab 1 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Deterministic $true -Notes '20-core logical processor grid, deterministic grid_offset'))

    # ------------------------------------------------------------------------
    # 17_perf_cpu_64grid
    # ------------------------------------------------------------------------
    $m = New-BaseMock -Logical 64 -Cores 32
    $m.show_logical_cpu = 1
    $m.grid_offset = 777
    $m.hdr_cpu = '12%'
    $m.cpu_ghz = 3.9
    $m.cpu_brand = 'AMD Ryzen Threadripper PRO 7995WX 96-Core Processor'
    $m.hist_cpu = New-Hist-Wave 12.0 6.0 0.0 22.0
    $m.hist_cpu_kern = New-Hist-Wave 3.0 2.0 0.1 18.0
    $m.hist_cores = New-CoresHists 64 5.0 7.0
    $m.perf_cpu = @('12%', '3.90 GHz', '412', '8,842', '342,310', '3:12:44:09', '2.60 GHz', '1', '32', '64', 'Enabled', '2.4 MB', '48.0 MB', '256.0 MB', '1', '')
    Set-PerfSide $m 0 '12% 3.90 GHz' 'Processes: 412'
    [void]$cases.Add((New-Case -Name '17_perf_cpu_64grid' -Tab 1 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes '64-core logical processor grid (instancing stress)'))

    # ------------------------------------------------------------------------
    # 18_perf_mem_full
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_mem = '99%'
    $m.mem_pct = 99.8
    $m.mem_used_gb = 127.7
    $m.mem_total_gb = 128.0
    $m.mem_avail_gb = 0.3
    $m.mem_hdr_right = '128.0 GB DDR5'
    $m.mem_top_scale = '127.7 GB'
    $m.mem_comp = @(0.85, 0.08, 0.06, 0.01)
    $m.mem_slots_total = 4
    $m.mem_slots_used = 4
    $hm = New-Hist-Wave 99.5 0.25 0.0 30.0
    $m.hist_mem = $hm
    Set-HistLast $m 'hist_mem' 99.8
    $m.perf_mem = @('127.7 GB (98 MB)', '0.3 GB', '129.5/140.0 GB', '2.4 GB', '740 MB', '520 MB', '5600 MT/s', '4 of 4', 'DIMM', '512 MB', 'Compression: 4.1 GB', '', '', '', '', '')
    Set-PerfSide $m 1 '127.7/128.0 GB (99.8%)' ''
    [void]$cases.Add((New-Case -Name '18_perf_mem_full' -Tab 1 -Sub 1 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'Memory at 99.8%, comp [0.85,0.08,0.06,0.01], 128 GB DDR5'))

    # ------------------------------------------------------------------------
    # 19_perf_mem_empty
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_mem = '1%'
    $m.mem_pct = 0.5
    $m.mem_used_gb = 0.2
    $m.mem_total_gb = 32.0
    $m.mem_avail_gb = 31.8
    $m.mem_top_scale = '31.9 GB'
    $m.mem_comp = @(0.01, 0.0, 0.02, 0.97)
    $m.hist_mem = New-Hist-Flat 0.5
    $m.perf_mem = @('0.2 GB (64 MB)', '31.8 GB', '0.4/36.0 GB', '0.1 GB', '30 MB', '20 MB', '4800 MT/s', '2 of 2', 'SODIMM', '304 MB', 'Compression: 0.0 GB', '', '', '', '', '')
    Set-PerfSide $m 1 '0.2/32.0 GB (0.5%)' ''
    [void]$cases.Add((New-Case -Name '19_perf_mem_empty' -Tab 1 -Sub 1 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'Memory at 0.5%, comp [0.01,0.0,0.02,0.97]'))

    # ------------------------------------------------------------------------
    # 20_perf_disk_sawtooth
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_disk = '64%'
    $act = New-Hist-Sawtooth 10.0 92.0 2.0 0.0
    $rd = New-Hist-Sawtooth 7.0 60.0 4.0 2.0
    $wr = New-Hist-Sawtooth 12.0 55.0 3.0 5.0
    Set-HistLast_Array $act 64.0
    Set-HistLast_Array $rd 38.0
    Set-HistLast_Array $wr 52.0
    $hdisks = New-Object System.Collections.ArrayList
    [void]$hdisks.Add([ordered]@{ active = $act; read = $rd; write = $wr })
    $m.hist_disks = $hdisks
    $disks = New-Object System.Collections.ArrayList
    [void]$disks.Add(@(New-DiskRow 'Disk 0 (C:)' 'Samsung SSD 990 PRO 1TB' '64%' '2.4 ms' '1,420 KB/s' '1,280 KB/s' '954 GB' '954 GB' 'Yes' 'Yes' 'SSD (NVMe)' '2 MB/s'))
    $m.perf_disks = $disks
    Set-PerfSide $m 2 'SSD (NVMe)' '64%'
    [void]$cases.Add((New-Case -Name '20_perf_disk_sawtooth' -Tab 1 -Sub 2 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'Disk 0 sawtooth active + dashed write'))

    # ------------------------------------------------------------------------
    # 21_perf_net_max
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_net = '87%'
    $recv = New-Hist-Spiky 20.0 95.0 0.35 55.0
    $send = New-Hist-Wave 28.0 14.0 0.1 24.0
    Set-HistLast_Array $recv 87.0
    Set-HistLast_Array $send 24.0
    $hnets = New-Object System.Collections.ArrayList
    [void]$hnets.Add([ordered]@{ recv = $recv; send = $send })
    $m.hist_nets = $hnets
    $nets = New-Object System.Collections.ArrayList
    [void]$nets.Add(@(New-NetRow 'Wi-Fi' 'Intel(R) Wi-Fi 7 BE200 320MHz' '2.4 Gbps' '8.7 Gbps' '10 Gbps' 'HomeNet-6E' '802.11be' '192.168.1.42' 'fe80::a1b2' 'lan' '10 Gbps'))
    $m.perf_nets = $nets
    Set-PerfSide $m 18 'Wi-Fi' 'Send: 2.4 Gbps  Receive: 8.7 Gbps'
    [void]$cases.Add((New-Case -Name '21_perf_net_max' -Tab 1 -Sub 18 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'Wi-Fi 10 Gbps scale, max throughput'))

    # ------------------------------------------------------------------------
    # 22_perf_gpu_dual
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_gpu = '87%'
    $gpus = New-Object System.Collections.ArrayList
    [void]$gpus.Add(@(New-GpuRow 'GPU 0' 'Intel(R) Iris(R) Xe Graphics' '1%' '0.2/8.0 GB' '0.4/15.8 GB' '0.6/23.8 GB' ('40 ' + $U_DEG + 'C') '31.0.101.5333' '12/01/2026' '12 (FL 12.1)' 'PCI bus 0, device 2, function 0' '8.0 GB' '15.8 GB' '3D' 'Copy' '' ''))
    [void]$gpus.Add(@(New-GpuRow 'GPU 1' 'NVIDIA GeForce RTX 5090' '87%' '21.4/32.0 GB' '2.1/15.8 GB' '23.5/47.8 GB' ('72 ' + $U_DEG + 'C') '572.16' '15/01/2026' '12 (FL 12.1)' 'PCI bus 2, device 0, function 0' '32.0 GB' '15.8 GB' '3D' 'Copy' 'Video Decode' 'Video Encode'))
    $m.perf_gpus = $gpus
    $g0u = New-Hist-Wave 1.0 0.6 0.0 22.0
    $g0d = New-Hist-Wave 1.5 0.3 0.0 24.0
    $g0s = New-Hist-Wave 2.5 0.2 0.0 24.0
    $g0e = New-Object System.Collections.ArrayList
    [void]$g0e.Add((New-Hist-Flat 0.2)); [void]$g0e.Add((New-Hist-Flat 0.1)); [void]$g0e.Add((New-Hist-Flat 0.0)); [void]$g0e.Add((New-Hist-Flat 0.0))
    $g1u = New-Hist-Wave 70.0 16.0 0.0 26.0
    $g1d = New-Hist-Wave 66.0 3.0 0.0 30.0
    $g1s = New-Hist-Wave 13.0 1.0 0.0 30.0
    $g1e0 = New-Hist-Spiky 30.0 98.0 0.4 55.0
    $g1e1 = New-Hist-Wave 58.0 10.0 0.1 20.0
    $g1e2 = New-Hist-Wave 42.0 8.0 0.2 18.0
    $g1e3 = New-Hist-Wave 34.0 7.0 0.3 16.0
    Set-HistLast_Array $g1u 87.0
    Set-HistLast_Array $g1e0 82.0
    Set-HistLast_Array $g1e1 64.0
    Set-HistLast_Array $g1e2 45.0
    Set-HistLast_Array $g1e3 37.0
    Set-HistLast_Array $g1d 67.0
    Set-HistLast_Array $g1s 13.0
    $g1e = New-Object System.Collections.ArrayList
    [void]$g1e.Add($g1e0); [void]$g1e.Add($g1e1); [void]$g1e.Add($g1e2); [void]$g1e.Add($g1e3)
    $hgpus = New-Object System.Collections.ArrayList
    [void]$hgpus.Add([ordered]@{ util = $g0u; eng = $g0e; ded = $g0d; shr = $g0s })
    [void]$hgpus.Add([ordered]@{ util = $g1u; eng = $g1e; ded = $g1d; shr = $g1s })
    $m.hist_gpus = $hgpus
    $sides = New-Object System.Collections.ArrayList
    [void]$sides.Add((New-PerfSide 0 'CPU' '7% 4.30 GHz' 'Processes: 214'))
    [void]$sides.Add((New-PerfSide 1 'Memory' '10.4/32.0 GB (33%)' ''))
    [void]$sides.Add((New-PerfSide 2 'Disk 0 (C:)' 'SSD (NVMe)' '2%'))
    [void]$sides.Add((New-PerfSide 18 'Ethernet' 'Ethernet' 'Send: 8.0 Kbps  Receive: 104 Kbps'))
    [void]$sides.Add((New-PerfSide 34 'GPU 0' 'Intel(R) Iris(R) Xe Graphics' '1%'))
    [void]$sides.Add((New-PerfSide 35 'GPU 1' 'NVIDIA GeForce RTX 5090' '87%'))
    $m.perf_sides = $sides
    [void]$cases.Add((New-Case -Name '22_perf_gpu_dual' -Tab 1 -Sub 35 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'GPU 1 with 4 busy engines'))

    # ------------------------------------------------------------------------
    # 23_details_long
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $m.hdr_cpu = '54%'
    $det = New-Object System.Collections.ArrayList
    $baseNames = @('System', 'Registry', 'csrss.exe', 'explorer.exe', 'msedge.exe', 'Code.exe', 'svchost.exe (netsvcs)', 'WindowsTerminal.exe', 'SearchIndexer.exe', 'SecurityHealthService.exe')
    $users = @('NT AUTHORITY\SYSTEM', 'LUKEM-PC\Lukem', 'LUKEM-PC\Admin', 'NT AUTHORITY\LOCAL SERVICE', 'NT AUTHORITY\NETWORK SERVICE')
    for ($i = 0; $i -lt 200; $i++) {
        $pidv = 4000 + $i
        $nm = [string]$baseNames[$i % $baseNames.Count]
        if (($i % 25) -eq 0) { $nm = Pad-Dup ($nm + ' ' + $i + ' ') 'LongDetailProcessName ' 96 }
        $st = 'Running'
        if (($i % 11) -eq 4) { $st = 'Suspended' }
        if (($i % 19) -eq 7) { $st = 'Not responding' }
        $cpuS = ((($i * 17) % 1000) / 10.0).ToString('0.0', $script:Inv)
        $memS = (Fmt0 (1200 + (($i * 7919) % 48000))) + ' K'
        if ($i -eq 0) { $cpuS = '100'; $memS = '9,999,999 K' }
        elseif ($i -eq 1) { $cpuS = '87.5'; $memS = '512,344 K' }
        $arch = 'x64'
        if (($i % 13) -eq 3) { $arch = 'x86' }
        if (($i % 37) -eq 5) { $arch = 'ARM64' }
        $prio = 'Normal'
        $pc = 3
        if (($i % 17) -eq 2) { $prio = 'High'; $pc = 1 }
        if (($i % 29) -eq 6) { $prio = 'Low'; $pc = 5 }
        $desc = 'Windows service host process instance ' + $i + ' providing background system functionality'
        if (($i % 10) -eq 0) { $desc = Pad-Dup ('Description ' + $i + ' ') 'Long description text for details row ' 120 }
        $cmd = 'C:\Windows\System32\svchost.exe -k netsvcs -p -s Schedule ' + $i
        if (($i % 8) -eq 3) { $cmd = Pad-Dup ('C:\Program Files\Vendor_' + $i + '\') 'LongPathSegment\Service\bin\' 160 }
        [void]$det.Add((New-DetailRow -ProcId $pidv -Icon 2 -StatusCode 0 -Threads (1 + ($i % 64)) -Handles (10 + ($i * 13) % 5000) -Session 1 -PriorityCode $pc -Name $nm -Status $st -User ([string]$users[$i % $users.Count]) -Cpu $cpuS -Mem $memS -Desc $desc -Cmd $cmd -Arch $arch -Priority $prio -IoR (Fmt0 (1000 + ($i * 37) % 90000)) -IoW (Fmt0 (2000 + ($i * 53) % 120000)) -CpuTime ('0:' + ('{0:00}' -f ($i % 60)) + ':' + ('{0:00}' -f (($i * 3) % 60))) -Commit ((Fmt0 (2048 + ($i * 97) % 80000)) + ' K') -Paged ((Fmt0 (512 + ($i * 31) % 4000)) + ' K') -Np ((Fmt0 (256 + ($i * 17) % 2000)) + ' K') -Path ('C:\Windows\System32\' + ($baseNames[$i % $baseNames.Count] -replace ' \(.*\)', ''))))
    }
    $m.details = $det
    $m.detail_sel_pid = 4000
    [void]$cases.Add((New-Case -Name '23_details_long' -Tab 5 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'Details tab 200 rows, selected PID 4000, 100 CPU, 9,999,999 K'))

    # ------------------------------------------------------------------------
    # 24_services_mixed
    # ------------------------------------------------------------------------
    $m = New-BaseMock
    $svcs = New-Object System.Collections.ArrayList
    $svcStatus = @('Stopped', 'Running', 'Paused', 'Pending')
    $svcGroups = @('netsvcs', 'LocalSystemNetworkRestricted', 'NetSetupSvcGroup', 'ShellSvcGroup', '')
    for ($i = 0; $i -lt 40; $i++) {
        $running = $i % 4
        $st = [string]$svcStatus[$running]
        $pidv = 2000 + $i * 3
        $pidS = $null
        if (($i % 4) -eq 1) { $pidv = 0; $pidS = '' }
        if (($i % 9) -eq 7) { $pidS = '' }
        $grp = [string]$svcGroups[$i % $svcGroups.Count]
        if ($grp -eq '') { $grp = '' }
        $nm = 'Service_{0:00}_{1}' -f $i, @('Network', 'Audio', 'Update', 'Security', 'Print', 'Time', 'Store', 'Search')[$i % 8]
        $desc = @('Provides network connection management', 'Manages audio endpoint devices', 'Windows Update service', 'Antimalware and security health', 'Print spooler service', 'Synchronizes system clock', 'Microsoft Store install service', 'Windows Search indexer')[$i % 8]
        $stArg = $st
        if (($i % 7) -eq 3) { $stArg = '' }
        $h = New-SvcRow -ProcId $pidv -Running $running -Name $nm -Desc $desc -Status $stArg -Group $grp -PidS $pidS
        [void]$svcs.Add($h)
    }
    $m.services = $svcs
    [void]$cases.Add((New-Case -Name '24_services_mixed' -Tab 6 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $m -Notes 'Services tab Running/Stopped/Paused/Pending + empty PIDs/groups'))

    # ------------------------------------------------------------------------
    # 25_malformed_json (hostile)
    # ------------------------------------------------------------------------
    [void]$cases.Add((New-Case -Name '25_malformed_json' -Tab 0 -Sub 0 -Nav 1 -Pos $dPos -Size $dSize -Mock $null -Raw '{"proc_rows": [{{{INVALID' -Hostile $true -Notes 'hostile truncated garbage JSON'))

    return $cases
}

function Set-HistLast_Array {
    param($Arr, [double]$Val)
    if ($Arr -ne $null -and $Arr.Length -ge 60) { $Arr[59] = $Val }
}


# ============================================================================
# Process / environment helpers
# ============================================================================
function Clear-TmEnv {
    foreach ($n in @('TASKMGR_ALLOW_MULTI', 'TASKMGR_POS', 'TASKMGR_SIZE', 'TASKMGR_TAB', 'TASKMGR_SUB', 'TASKMGR_NAV', 'TASKMGR_OPAQUE', 'TASKMGR_MOCK_JSON', 'TASKMGR_MOCK_ICONS', 'TASKMGR_NO_PERSIST')) {
        Remove-Item ('Env:' + $n) -ErrorAction SilentlyContinue
    }
}

function Start-BgHelper {
    if (-not (Test-Path -LiteralPath $script:BgScript)) { return $null }
    try {
        $shellExe = 'powershell.exe'
        $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($null -ne $pwshCmd) { $shellExe = $pwshCmd.Source }
        $p = Start-Process -FilePath $shellExe -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', $script:BgScript) -PassThru -WindowStyle Hidden
        Start-Sleep -Milliseconds 900
        return $p
    } catch { return $null }
}

function Stop-BgHelper {
    if ($script:BgProc -ne $null) {
        try { if (-not $script:BgProc.HasExited) { Stop-Process -Id $script:BgProc.Id -Force -ErrorAction SilentlyContinue } } catch { }
    }
    try {
        Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and ($_.CommandLine -like '*bg.ps1*') } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    } catch { }
}

function Stop-AllTaskMgrs {
    foreach ($sp in $script:SpawnedPids) {
        try {
            $p = Get-Process -Id ([int]$sp) -ErrorAction SilentlyContinue
            if ($null -ne $p) {
                if ($p.ProcessName.ToLowerInvariant() -eq 'taskmgr-gui') {
                    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                }
            }
        } catch { }
    }
    try { Get-Process -Name 'taskmgr-gui' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue } catch { }
}

function Invoke-Launch {
    param($Case, [string]$PngPath)
    $r = @{
        alive = $false
        exited = $false
        exit_code = $null
        hwnd = [IntPtr]::Zero
        ping_ms = -1
        frame = $null
        stat = $null
        width = 0
        height = 0
        png = $PngPath
        note = ''
    }
    Clear-TmEnv
    $env:TASKMGR_ALLOW_MULTI = '1'
    $env:TASKMGR_NO_PERSIST = '1'
    $env:TASKMGR_MOCK_JSON = [string]$Case.jsonPath
    $env:TASKMGR_TAB = [string]$Case.tab
    $env:TASKMGR_SUB = [string]$Case.sub
    $env:TASKMGR_NAV = [string]$Case.nav
    $env:TASKMGR_POS = [string]$Case.pos
    $env:TASKMGR_SIZE = [string]$Case.size
    $env:TASKMGR_OPAQUE = '1'
    try { [TmMockFuzz]::SetCursorPos(2, 2) | Out-Null } catch { }
    $p = $null
    try {
        $p = Start-Process -FilePath $script:Exe -PassThru
    } catch {
        Clear-TmEnv
        $r.note = 'start_failed: ' + $_.Exception.Message
        return $r
    }
    [void]$script:SpawnedPids.Add($p.Id)
    Clear-TmEnv

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $h = [IntPtr]::Zero
    while ($sw.ElapsedMilliseconds -lt 9000) {
        $dead = $false
        try { if ($p.HasExited) { $dead = $true } } catch { }
        if ($dead) { break }
        $h = [TmMockFuzz]::FindWindowForPid([uint32]$p.Id)
        if ($h -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 25
    }
    $r.hwnd = $h

    if ($h -ne [IntPtr]::Zero) {
        $px = 0; $py = 0; $pw = 0; $ph = 0
        $parts = ([string]$Case.pos).Split(',')
        if ($parts.Length -ge 2) { $px = [int]$parts[0]; $py = [int]$parts[1] }
        $sp = ([string]$Case.size).ToLowerInvariant().Split('x')
        if ($sp.Length -ge 2) { $pw = [int]$sp[0]; $ph = [int]$sp[1] }
        try { [TmMockFuzz]::ShowWindow($h, 5) | Out-Null } catch { }
        if ($pw -gt 0 -and $ph -gt 0) { [TmMockFuzz]::PlaceWindow($h, $px, $py, $pw, $ph) }
        Start-Sleep -Milliseconds 120
        try { [TmMockFuzz]::FocusClick(($px + 220), ($py + 20)) } catch { }
        Start-Sleep -Milliseconds 60
        try { [TmMockFuzz]::SetCursorPos(2, 2) | Out-Null } catch { }
        try { [TmMockFuzz]::SetForegroundWindow($h) | Out-Null } catch { }
        Start-Sleep -Milliseconds 1150
        $aliveNow = $false
        try { if (-not $p.HasExited) { $aliveNow = $true } } catch { }
        $r.alive = $aliveNow
        if ($aliveNow) {
            $r.ping_ms = [TmMockFuzz]::Ping($h, [uint32]1500)
            $fr = [TmMockFuzz]::WaitStable($h, 4200, 220)
            if ($fr -ne $null -and $fr.W -gt 0 -and $fr.H -gt 0) {
                $r.frame = $fr
                $r.width = $fr.W
                $r.height = $fr.H
                $r.stat = [TmMockFuzz]::InspectFrame($fr)
                try { [TmMockFuzz]::SavePng($fr, $PngPath) } catch { $r.note = 'save_failed' }
            }
        }
    }

    try { if ($p.HasExited) { $r.exited = $true; $r.exit_code = $p.ExitCode; $r.alive = $false } } catch { }
    if ($h -ne [IntPtr]::Zero) {
        try { if (-not $p.HasExited) { [TmMockFuzz]::PostMessageW($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null } } catch { }
        try { [void]$p.WaitForExit(1400) } catch { }
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        try { [void]$p.WaitForExit(1200) } catch { }
    } else {
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
    }
    try {
        $p.Refresh()
        if ($p.HasExited) { $r.exited = $true; $r.exit_code = $p.ExitCode }
    } catch { }
    try { $p.Dispose() } catch { }
    return $r
}

# ============================================================================
# Main
# ============================================================================
$cases = @(Build-Cases)

if ($GenerateOnly) {
    foreach ($c in $cases) {
        $jsonPath = Join-Path $OutDir ($c.name + '.json')
        if ([string]::IsNullOrEmpty([string]$c.raw)) {
            $txt = ConvertTo-Json -InputObject $c.mock -Depth 30 -Compress
        } else {
            $txt = [string]$c.raw
        }
        [System.IO.File]::WriteAllText($jsonPath, $txt, $script:Utf8NoBom)
        $len = (Get-Item -LiteralPath $jsonPath).Length
        Write-Host ('{0}  {1} bytes' -f $c.name, $len)
    }
    Write-Host ('GENERATED {0} mock JSON files in {1}' -f $cases.Count, $OutDir)
    return
}

try { [TmMockFuzz]::InitDpi() | Out-Null } catch { }

$caseRecords = New-Object System.Collections.ArrayList
$detChecks = New-Object System.Collections.ArrayList
$sheetPaths = New-Object System.Collections.ArrayList
$sheetLabels = New-Object System.Collections.ArrayList
$sheetPass = New-Object System.Collections.ArrayList
$sheetPath = Join-Path $OutDir 'mock_fuzz_sheet.png'
$reportPath = Join-Path $OutDir 'mock_fuzz_report.json'
$summary = @{ total = 0; passed = 0; failed = 0 }
$sheetBuilt = $false

$script:BgProc = Start-BgHelper

try {
    Write-Log ('=== Blood Task Manager mock fuzz + pixel-repro suite (blade) | exe={0} | host={1} ===' -f $script:Exe, $env:COMPUTERNAME) 'Cyan'

    foreach ($c in $cases) {
        $jsonPath = Join-Path $OutDir ($c.name + '.json')
        if ([string]::IsNullOrEmpty([string]$c.raw)) {
            $txt = ConvertTo-Json -InputObject $c.mock -Depth 30 -Compress
        } else {
            $txt = [string]$c.raw
        }
        [System.IO.File]::WriteAllText($jsonPath, $txt, $script:Utf8NoBom)
        $c.jsonPath = $jsonPath
        $png = Join-Path $OutDir ($c.name + '.png')
        $c.png = $png

        $r1 = Invoke-Launch $c $png
        $nonBlank = $false
        $distinct = 0
        $meanLuma = 0.0
        $maxCh = 0
        if ($r1.stat -ne $null) {
            $distinct = [int]$r1.stat.DistinctColors
            $meanLuma = [double]$r1.stat.MeanLuma
            $maxCh = [int]$r1.stat.MaxChannel
            $nonBlank = (-not [bool]$r1.stat.Blank) -and ($distinct -ge 4) -and ($maxCh -gt 8)
        }

        $pass = $false
        $notes = [string]$c.notes
        if ($c.hostile) {
            if ($r1.alive) {
                if (($r1.ping_ms -ge 0) -and ($r1.frame -ne $null) -and $nonBlank) {
                    $pass = $true
                    $notes = 'alive + safe render'
                } else {
                    $notes = ('alive but ping={0} nonblank={1} frame={2}' -f $r1.ping_ms, $nonBlank, ($r1.frame -ne $null))
                }
            } elseif ($r1.exited) {
                $code = $r1.exit_code
                if (($null -ne $code) -and (($code -eq 0) -or ($code -eq 1))) {
                    $pass = $true
                    $notes = ('clean exit code={0}' -f $code)
                } else {
                    $notes = ('CRASH exit code={0}' -f $code)
                }
            } else {
                $notes = 'no window and still running'
            }
        } else {
            $pass = [bool]$r1.alive -and ($r1.ping_ms -ge 0) -and ($r1.frame -ne $null) -and $nonBlank
            if (-not $pass) {
                $notes = ('alive={0} ping={1} frame={2} nonblank={3} distinct={4} maxCh={5} exit={6} code={7} {8}' -f $r1.alive, $r1.ping_ms, ($r1.frame -ne $null), $nonBlank, $distinct, $maxCh, $r1.exited, $r1.exit_code, $r1.note)
            }
        }

        $detPass = $null
        $detMae = $null
        $detDiff = $null
        $detMax = $null
        $run2Png = ''
        if ($c.deterministic) {
            $run2Png = Join-Path $OutDir ($c.name + '_run2.png')
            $r2 = Invoke-Launch $c $run2Png
            $cmpPng = $null
            if ((Test-Path -LiteralPath $png) -and (Test-Path -LiteralPath $run2Png)) {
                $cmpPng = [TmMockFuzz]::ComparePngs($png, $run2Png)
            }
            $cmpMem = [TmMockFuzz]::CompareFrames($r1.frame, $r2.frame)
            if ($cmpPng -ne $null) {
                $detMae = [double]$cmpPng.Mae
                $detDiff = [long]$cmpPng.Differing
                $detMax = [int]$cmpPng.MaxDiff
                $detPass = [bool]$cmpPng.SameSize -and ($detMae -eq 0.0) -and ($detDiff -eq 0) -and [bool]$cmpPng.Identical -and [bool]$cmpMem.Identical
                $dd = ('run1={0}x{1} run2={2}x{3} MAE={4:0.0000} differing_pixels={5} max_channel_diff={6} in_memory_identical={7}' -f $cmpPng.WA, $cmpPng.HA, $cmpPng.WB, $cmpPng.HB, $detMae, $detDiff, $detMax, $cmpMem.Identical)
            } else {
                $detPass = $false
                $dd = ('missing capture: run1_exists={0} run2_exists={1} run2_alive={2} run2_code={3}' -f (Test-Path -LiteralPath $png), (Test-Path -LiteralPath $run2Png), $r2.alive, $r2.exit_code)
            }
            [void]$detChecks.Add([ordered]@{ name = ('det_' + $c.name); ok = [bool]$detPass; detail = $dd })
        }

        Add-Check $c.name ([bool]$pass) $notes

        [void]$sheetPaths.Add($png)
        [void]$sheetLabels.Add([string]$c.name)
        [void]$sheetPass.Add([bool]$pass)

        $cs2 = [string]$c.size
        $rec = [ordered]@{
            name = [string]$c.name
            tab = [int]$c.tab
            sub = [int]$c.sub
            nav = [int]$c.nav
            pos = [string]$c.pos
            size = [string]$cs2
            json = $jsonPath
            json_bytes = (Get-Item -LiteralPath $jsonPath).Length
            png = $png
            run2_png = $run2Png
            alive = [bool]$r1.alive
            exited = [bool]$r1.exited
            exit_code = $r1.exit_code
            responsive = ($r1.ping_ms -ge 0)
            ping_ms = $r1.ping_ms
            width = [int]$r1.width
            height = [int]$r1.height
            distinct_colors = $distinct
            mean_luma = [Math]::Round($meanLuma, 2)
            max_channel = $maxCh
            non_blank = [bool]$nonBlank
            deterministic = [bool]$c.deterministic
            det_mae = $detMae
            det_differing_pixels = $detDiff
            det_max_channel_diff = $detMax
            det_pass = $detPass
            pass = [bool]$pass
            notes = $notes
        }
        [void]$caseRecords.Add($rec)
    }

    foreach ($dc in $detChecks) {
        Add-Check ([string]$dc.name) ([bool]$dc.ok) ([string]$dc.detail)
    }

    # 5x5 contact sheet (2500x1875)
    try {
        [TmMockFuzz]::BuildSheet([string[]]$sheetPaths.ToArray(), [string[]]$sheetLabels.ToArray(), [bool[]]$sheetPass.ToArray(), 5, 5, 500, 375, $sheetPath)
        $sheetBuilt = $true
        Write-Log ('Sheet: {0} (2500x1875, 25 tiles)' -f $sheetPath) 'Gray'
    } catch {
        Write-Host ('Sheet build failed: ' + $_.Exception.Message) -ForegroundColor Red
    }

    $passed = 0; $failed = 0
    foreach ($res in $script:Results) {
        if ($res.status -eq 'FAIL') { $failed++ } else { $passed++ }
    }
    $total = $script:Results.Count
    $summary = @{ total = $total; passed = $passed; failed = $failed }
    $endTime = Get-Date
    $report = [ordered]@{
        tool = 'mock_fuzz_blade.ps1'
        exe = $script:Exe
        host = $env:COMPUTERNAME
        startedAt = $script:StartTime.ToString('o')
        finishedAt = $endTime.ToString('o')
        durationMs = [Math]::Round(($endTime - $script:StartTime).TotalMilliseconds, 1)
        outDir = $OutDir
        sheet = $sheetPath
        sheet_built = $sheetBuilt
        summary = [ordered]@{ total = $total; passed = $passed; failed = $failed }
        cases = @($caseRecords)
        checks = @($script:Results)
    }
    try {
        $json = ConvertTo-Json -InputObject $report -Depth 12
        [System.IO.File]::WriteAllText($reportPath, $json, $script:Utf8NoBom)
    } catch {
        Write-Host ('Failed to write mock_fuzz_report.json: ' + $_.Exception.Message) -ForegroundColor Red
    }

    Write-Host ''
    Write-Host ('==================== BLOOD TASK MANAGER MOCK FUZZ SCORECARD (' + $env:COMPUTERNAME + ') ====================') -ForegroundColor Cyan
    $idx = 0
    foreach ($res in $script:Results) {
        $idx++
        $col = 'Green'
        if ($res.status -eq 'FAIL') { $col = 'Red' }
        $det = [string]$res.detail
        if ($det.Length -gt 140) { $det = $det.Substring(0, 140) + '...' }
        Write-Host ('{0,-3} {1,-5} {2,-28} {3}' -f $idx, $res.status, $res.name, $det) -ForegroundColor $col
    }
    Write-Host ''
    $sumCol = 'Green'
    if ($failed -gt 0) { $sumCol = 'Red' }
    Write-Host ('MOCK_FUZZ PASSED {0} / FAILED {1} / TOTAL {2}' -f $passed, $failed, $total) -ForegroundColor $sumCol
    Write-Host ('REPORT {0}' -f $reportPath) -ForegroundColor Gray
    Write-Host ''
}
finally {
    Clear-TmEnv
    try { Stop-AllTaskMgrs } catch { }
    try { Stop-BgHelper } catch { }
}
