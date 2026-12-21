#requires -Version 5.1
<#
.SYNOPSIS
  Multi-DPI scaling, responsive widths and column interactions E2E suite for the
  Blood Task Manager (taskmgr-gui.exe), executed strictly on blade.

.DESCRIPTION
  Suite 1 - Multi-DPI scaling: launches mock_0_processes (Processes tab) and mock_1_perf_mem
  (Performance tab) at 100%, 125%, 150%, 175% and 200% via TASKMGR_SCALE, verifies each capture
  (alive, SendMessageTimeoutW responsive, DistinctColors >= 5, non-blank, clean close) and
  stitches dpi_sheet.png (2500x800, 5 cols x 2 rows).

  Suite 2 - Responsive widths: tiny 700x500 pt up to ultrawide 2400 px captures at native 1.5x
  across Processes, Performance, Settings, Details and Services, stitched into
  responsive_sheet.png (2400x1350, 4 cols x 3 rows).

  Suite 3 - Column interactions E2E: header right-click menu, add GPU column, drag-reorder CPU
  to Network, drag-resize the Name divider, reset columns, live drag-resize fluidity with
  SetWindowPos, and Details header right-click; stitched into col_interactions_sheet.png
  (2400x900, 4 cols x 2 rows).

  Emits <OutDir>\resp_report.json and prints a RESP_DPI PASSED X / FAILED Y / TOTAL Z scorecard.
  Windows PowerShell 5.1 safe, pure ASCII source.
#>
param(
    [string]$Exe = 'C:\blood-work\taskmgr-blood\taskmgr-gui.exe',
    [string]$MockDir = 'C:\tmp\tm-blade-mocks',
    [string]$OutDir = 'C:\tmp\tm-blade-resp'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

# ============================================================================
# Host guard: this suite launches GUI windows and must run ONLY on blade.
# ============================================================================
$script:HostName = ''
try { $script:HostName = [string]$env:COMPUTERNAME } catch { }
if ($script:HostName -notmatch '(?i)blade') {
    Write-Host ('REFUSED: responsive_dpi_blade.ps1 runs ONLY on blade (current host: ' + $script:HostName + ').') -ForegroundColor Red
    exit 2
}

try { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null } catch { }

# ============================================================================
# Native helper (C# 5 compatible for Windows PowerShell 5.1)
# ============================================================================
if (-not ('TmResp' -as [type])) {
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

public sealed class TmRFrame {
    public int W;
    public int H;
    public int OffX;
    public int OffY;
    public byte[] Px;
    public ulong Hash;
}

public sealed class TmRCompare {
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
    public double DiffPct;
    public bool RoiValid;
}

public sealed class TmRStat {
    public int W;
    public int H;
    public int DistinctColors;
    public double MeanLuma;
    public double NonBlackFrac;
    public int MaxChannel;
    public bool Blank;
}

public sealed class TmRLive {
    public bool Ok;
    public int Steps;
    public int AliveSteps;
    public int ResponsiveSteps;
    public int NonBlankSteps;
    public long MinPing;
    public long MaxPing;
    public int MinDistinct;
    public int MaxDistinct;
    public long DurationMs;
    public bool FinalAlive;
    public long FinalPing;
    public int FinalDistinct;
    public bool FinalNonBlank;
    public int FinalW;
    public int FinalH;
}

public static class TmResp {
    public delegate bool EnumProc(IntPtr hwnd, IntPtr lparam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rc);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hwnd, out RECT rc);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hwnd, ref POINT pt);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extraInfo);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extraInfo);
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

    public static void MoveCursor(int x, int y) {
        try { SetCursorPos(x, y); } catch { }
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

    private static void WindowToScreen(IntPtr h, int wx, int wy, out int sx, out int sy) {
        POINT p;
        p.X = wx;
        p.Y = wy;
        sx = wx;
        sy = wy;
        try {
            if (ClientToScreen(h, ref p)) { sx = p.X; sy = p.Y; }
        } catch { }
    }

    public static void RightClick(IntPtr h, int wx, int wy) {
        try {
            int sx, sy;
            WindowToScreen(h, wx, wy, out sx, out sy);
            SetCursorPos(sx, sy);
            Thread.Sleep(70);
            mouse_event(0x0008u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(50);
            mouse_event(0x0010u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(40);
        } catch { }
    }

    public static void LeftClick(IntPtr h, int wx, int wy) {
        try {
            int sx, sy;
            WindowToScreen(h, wx, wy, out sx, out sy);
            SetCursorPos(sx, sy);
            Thread.Sleep(70);
            mouse_event(0x0002u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(50);
            mouse_event(0x0004u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(40);
        } catch { }
    }

    public static void KeyEsc() {
        try {
            keybd_event((byte)0x1B, (byte)0, 0u, UIntPtr.Zero);
            Thread.Sleep(40);
            keybd_event((byte)0x1B, (byte)0, 2u, UIntPtr.Zero);
            Thread.Sleep(30);
        } catch { }
    }

    public static TmRFrame DragLeft(IntPtr h, int x0, int y0, int x1, int y1, int steps, int stepDelayMs, int captureStep, string capturePath) {
        TmRFrame captured = null;
        try {
            int sx0, sy0, sx1, sy1;
            WindowToScreen(h, x0, y0, out sx0, out sy0);
            WindowToScreen(h, x1, y1, out sx1, out sy1);
            if (steps < 1) steps = 1;
            SetCursorPos(sx0, sy0);
            Thread.Sleep(90);
            mouse_event(0x0002u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(80);
            for (int i = 1; i <= steps; i++) {
                int cx = sx0 + (int)Math.Round((double)(sx1 - sx0) * (double)i / (double)steps);
                int cy = sy0 + (int)Math.Round((double)(sy1 - sy0) * (double)i / (double)steps);
                if (i == steps) { cx = sx1; cy = sy1; }
                SetCursorPos(cx, cy);
                Thread.Sleep(stepDelayMs);
                if (captureStep > 0 && i == captureStep) {
                    Thread.Sleep(20);
                    captured = CaptureWindow(h);
                    if (capturePath != null && capturePath.Length > 0) {
                        try { SavePng(captured, capturePath); } catch { }
                    }
                }
            }
            Thread.Sleep(140);
            mouse_event(0x0004u, 0u, 0u, 0u, UIntPtr.Zero);
            Thread.Sleep(60);
        } catch {
            try { mouse_event(0x0004u, 0u, 0u, 0u, UIntPtr.Zero); } catch { }
        }
        return captured;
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

    public static TmRLive SmoothResize(IntPtr h, int x, int y, int w0, int h0, int w1, int h1, int steps, int delayMs) {
        TmRLive r = new TmRLive();
        r.Steps = steps;
        r.MinPing = -1;
        r.MinDistinct = -1;
        r.FinalPing = -1;
        Stopwatch sw = Stopwatch.StartNew();
        try {
            SetWindowPos(h, IntPtr.Zero, x, y, w0, h0, 0x0004u | 0x0010u | 0x4000u);
            Thread.Sleep(120);
            for (int i = 1; i <= steps; i++) {
                int w = w0 + (int)Math.Round((double)(w1 - w0) * (double)i / (double)steps);
                int hh = h0 + (int)Math.Round((double)(h1 - h0) * (double)i / (double)steps);
                if (i == steps) { w = w1; hh = h1; }
                SetWindowPos(h, IntPtr.Zero, x, y, w, hh, 0x0004u | 0x0010u | 0x4000u);
                Thread.Sleep(delayMs);
                bool alive = IsWindow(h);
                if (alive) r.AliveSteps++;
                long ping = alive ? Ping(h, 700) : -1;
                if (ping >= 0) {
                    r.ResponsiveSteps++;
                    if (r.MinPing < 0 || ping < r.MinPing) r.MinPing = ping;
                    if (ping > r.MaxPing) r.MaxPing = ping;
                }
                if (alive) {
                    Thread.Sleep(30);
                    TmRFrame f = CaptureWindow(h);
                    TmRStat st = InspectFrame(f);
                    int dist = st.DistinctColors;
                    if (!st.Blank && dist >= 5) r.NonBlankSteps++;
                    if (r.MinDistinct < 0 || dist < r.MinDistinct) r.MinDistinct = dist;
                    if (dist > r.MaxDistinct) r.MaxDistinct = dist;
                }
            }
            Thread.Sleep(200);
            r.FinalAlive = IsWindow(h);
            if (r.FinalAlive) {
                r.FinalPing = Ping(h, 800);
                Thread.Sleep(60);
                TmRFrame ff = CaptureWindow(h);
                TmRStat fst = InspectFrame(ff);
                r.FinalDistinct = fst.DistinctColors;
                r.FinalNonBlank = (!fst.Blank) && fst.DistinctColors >= 5;
                r.FinalW = ff.W;
                r.FinalH = ff.H;
            }
        } catch { }
        sw.Stop();
        r.DurationMs = sw.ElapsedMilliseconds;
        r.Ok = (r.AliveSteps == steps) && (r.ResponsiveSteps == steps) && (r.NonBlankSteps == steps) && r.FinalAlive && (r.FinalPing >= 0) && r.FinalNonBlank;
        return r;
    }

    private static ulong HashBytes(byte[] b) {
        ulong h = 14695981039346656037UL;
        for (int i = 0; i < b.Length; i++) { h ^= b[i]; h *= 1099511628211UL; }
        return h;
    }

    public static TmRFrame CaptureWindow(IntPtr h) {
        RECT r;
        GetWindowRect(h, out r);
        int x0 = r.Left, y0 = r.Top, w = r.Right - r.Left, hgt = r.Bottom - r.Top;
        if (w < 1) w = 1;
        if (hgt < 1) hgt = 1;
        int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
        if (vw <= 0 || vh <= 0) { vx = 0; vy = 0; vw = GetSystemMetrics(0); vh = GetSystemMetrics(1); }
        int cx0 = Math.Max(x0, vx), cy0 = Math.Max(y0, vy);
        int cx1 = Math.Min(x0 + w, vx + vw), cy1 = Math.Min(y0 + hgt, vy + vh);
        TmRFrame f = new TmRFrame();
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

    public static void SavePng(TmRFrame f, string path) {
        if (f == null || f.W < 1 || f.H < 1) return;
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

    private static bool FrameBytesEqual(TmRFrame a, TmRFrame b) {
        if (a.W != b.W || a.H != b.H) return false;
        byte[] pa = a.Px, pb = b.Px;
        if (pa.Length != pb.Length) return false;
        for (int i = 0; i < pa.Length; i++) { if (pa[i] != pb[i]) return false; }
        return true;
    }

    public static TmRFrame WaitStable(IntPtr h, int maxWaitMs, int gapMs) {
        Stopwatch sw = Stopwatch.StartNew();
        TmRFrame prev = null;
        TmRFrame last = null;
        int same = 0;
        while (sw.ElapsedMilliseconds <= (long)maxWaitMs) {
            if (!IsWindow(h)) break;
            TmRFrame f = CaptureWindow(h);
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

    public static TmRCompare CompareFrames(TmRFrame a, TmRFrame b) {
        TmRCompare c = new TmRCompare();
        if (a == null || b == null) {
            c.SameSize = false; c.Identical = false; c.Mae = 255.0; c.Differing = 1; c.MaxDiff = 255; c.DiffPct = 100.0; c.RoiValid = false;
            return c;
        }
        c.WA = a.W; c.HA = a.H; c.WB = b.W; c.HB = b.H;
        if (a.W != b.W || a.H != b.H) {
            c.SameSize = false; c.Identical = false;
            c.Total = Math.Max((long)a.W * a.H, (long)b.W * b.H);
            c.Differing = c.Total; c.Mae = 255.0; c.MaxDiff = 255; c.DiffPct = 100.0; c.RoiValid = false;
            return c;
        }
        c.SameSize = true;
        c.RoiValid = true;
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
        c.DiffPct = (total > 0) ? ((double)diff * 100.0 / (double)total) : 0.0;
        return c;
    }

    public static TmRCompare CompareFramesRoi(TmRFrame a, TmRFrame b, int x0, int y0, int x1, int y1) {
        TmRCompare c = new TmRCompare();
        if (a == null || b == null) {
            c.SameSize = false; c.Identical = false; c.Mae = 255.0; c.Differing = 1; c.MaxDiff = 255; c.DiffPct = 100.0; c.RoiValid = false;
            return c;
        }
        c.WA = a.W; c.HA = a.H; c.WB = b.W; c.HB = b.H;
        if (a.W != b.W || a.H != b.H) {
            c.SameSize = false; c.Identical = false;
            c.Total = Math.Max((long)a.W * a.H, (long)b.W * b.H);
            c.Differing = c.Total; c.Mae = 255.0; c.MaxDiff = 255; c.DiffPct = 100.0; c.RoiValid = false;
            return c;
        }
        c.SameSize = true;
        if (x0 < 0) x0 = 0;
        if (y0 < 0) y0 = 0;
        if (x1 > a.W) x1 = a.W;
        if (y1 > a.H) y1 = a.H;
        if (x1 <= x0 || y1 <= y0) {
            c.RoiValid = false; c.Total = 0; c.Differing = 0; c.Mae = 0.0; c.MaxDiff = 0; c.Identical = true; c.DiffPct = 0.0;
            return c;
        }
        c.RoiValid = true;
        long total = 0, sum = 0, diff = 0;
        int maxD = 0;
        byte[] pa = a.Px, pb = b.Px;
        for (int yy = y0; yy < y1; yy++) {
            int rowBase = yy * a.W * 3;
            for (int xx = x0; xx < x1; xx++) {
                int idx = rowBase + xx * 3;
                int d0 = Math.Abs((int)pa[idx] - (int)pb[idx]);
                int d1 = Math.Abs((int)pa[idx + 1] - (int)pb[idx + 1]);
                int d2 = Math.Abs((int)pa[idx + 2] - (int)pb[idx + 2]);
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
        c.DiffPct = (total > 0) ? ((double)diff * 100.0 / (double)total) : 0.0;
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

    public static TmRStat InspectFrame(TmRFrame f) {
        TmRStat st = new TmRStat();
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

    public static TmRStat InspectPng(string path) {
        TmRStat st = new TmRStat();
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
$script:MockDir = $MockDir
$script:OutDir = $OutDir
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:Results = New-Object System.Collections.ArrayList
$script:SpawnedPids = New-Object System.Collections.ArrayList
$script:StartTime = Get-Date
$script:TmEnvNames = @(
    'TASKMGR_ALLOW_MULTI', 'TASKMGR_NO_PERSIST', 'TASKMGR_OPAQUE', 'TASKMGR_SCALE', 'TASKMGR_SIZE',
    'TASKMGR_POS', 'TASKMGR_TAB', 'TASKMGR_SUB', 'TASKMGR_NAV', 'TASKMGR_MOCK_JSON', 'TASKMGR_MOCK_ICONS',
    'TASKMGR_KEEP_CONSOLE', 'TASKMGR_HEADLESS_RENDER'
)
$script:OrigEnv = @{}
foreach ($n in $script:TmEnvNames) {
    $v = $null
    try { $v = [Environment]::GetEnvironmentVariable($n, 'Process') } catch { }
    if ($null -ne $v) { $script:OrigEnv[$n] = [string]$v }
}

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
# Process / environment helpers
# ============================================================================
function Clear-TmEnv {
    foreach ($n in $script:TmEnvNames) {
        try { [Environment]::SetEnvironmentVariable($n, $null, 'Process') } catch { }
        Remove-Item ('Env:' + $n) -ErrorAction SilentlyContinue
    }
}

function Restore-TmEnv {
    Clear-TmEnv
    foreach ($k in $script:OrigEnv.Keys) {
        try { [Environment]::SetEnvironmentVariable([string]$k, [string]$script:OrigEnv[$k], 'Process') } catch { }
    }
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

function Resolve-MockPaths {
    param([string]$Mock)
    $jsonPath = Join-Path $script:MockDir ('mock_' + $Mock + '.json')
    $iconDir = Join-Path $script:MockDir ('icons_' + $Mock)
    if (-not (Test-Path -LiteralPath $iconDir)) {
        $fb = Join-Path $script:MockDir 'icons_0_processes'
        if (Test-Path -LiteralPath $fb) { $iconDir = $fb }
    }
    return @{ json = $jsonPath; icons = $iconDir; json_exists = (Test-Path -LiteralPath $jsonPath); icons_exists = (Test-Path -LiteralPath $iconDir) }
}

# Launches one instance with a fixed TASKMGR_* environment, waits for a painted stable
# frame, captures it to $PngPath, checks liveness/responsiveness/non-blank, closes via
# WM_CLOSE (clean close), then force-kills if still running.
function Invoke-Capture {
    param(
        [string]$Name,
        [string]$PngPath,
        [string]$Mock,
        [string]$Scale = '1.5',
        [string]$Size = '1804x1352',
        [string]$Pos = '109,30',
        [int]$Tab = 0,
        [int]$Sub = 0,
        [int]$Nav = 1
    )
    $r = [ordered]@{
        name = $Name; png = $PngPath; mock_json = ''; mock_icons = ''; scale = $Scale; size = $Size; pos = $Pos
        tab = $Tab; sub = $Sub; nav = $Nav
        alive = $false; exited = $false; exit_code = $null; clean_close = $false
        hwnd = [IntPtr]::Zero; ping_ms = -1; frame = $null; stat = $null; width = 0; height = 0; note = ''
    }
    Clear-TmEnv
    $mp = Resolve-MockPaths $Mock
    $r.mock_json = [string]$mp.json
    $r.mock_icons = [string]$mp.icons
    if (-not [bool]$mp.json_exists) {
        $r.note = 'mock_missing: ' + [string]$mp.json
        return $r
    }
    $env:TASKMGR_ALLOW_MULTI = '1'
    $env:TASKMGR_NO_PERSIST = '1'
    $env:TASKMGR_OPAQUE = '1'
    $env:TASKMGR_SCALE = $Scale
    $env:TASKMGR_SIZE = $Size
    $env:TASKMGR_POS = $Pos
    $env:TASKMGR_TAB = [string]$Tab
    $env:TASKMGR_SUB = [string]$Sub
    $env:TASKMGR_NAV = [string]$Nav
    $env:TASKMGR_MOCK_JSON = [string]$mp.json
    if ([bool]$mp.icons_exists) { $env:TASKMGR_MOCK_ICONS = [string]$mp.icons }
    try { [void][TmResp]::SetCursorPos(2, 2) } catch { }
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
        $h = [TmResp]::FindWindowForPid([uint32]$p.Id)
        if ($h -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 25
    }
    $r.hwnd = $h

    if ($h -ne [IntPtr]::Zero) {
        $px = 0; $py = 0; $pw = 0; $ph = 0
        $parts = ([string]$Pos).Split(',')
        if ($parts.Length -ge 2) { $px = [int]$parts[0]; $py = [int]$parts[1] }
        $sp = ([string]$Size).ToLowerInvariant().Split('x')
        if ($sp.Length -ge 2) { $pw = [int]$sp[0]; $ph = [int]$sp[1] }
        try { [void][TmResp]::ShowWindow($h, 5) } catch { }
        if ($pw -gt 0 -and $ph -gt 0) { [TmResp]::PlaceWindow($h, $px, $py, $pw, $ph) }
        Start-Sleep -Milliseconds 120
        try { [TmResp]::FocusClick(($px + 220), ($py + 20)) } catch { }
        Start-Sleep -Milliseconds 60
        try { [void][TmResp]::SetCursorPos(2, 2) } catch { }
        try { [void][TmResp]::SetForegroundWindow($h) } catch { }
        Start-Sleep -Milliseconds 1150
        $aliveNow = $false
        try { if (-not $p.HasExited) { $aliveNow = $true } } catch { }
        $r.alive = $aliveNow
        if ($aliveNow) {
            $r.ping_ms = [TmResp]::Ping($h, [uint32]1500)
            $fr = [TmResp]::WaitStable($h, 5200, 220)
            if ($fr -ne $null -and $fr.W -gt 0 -and $fr.H -gt 0) {
                $r.frame = $fr
                $r.width = $fr.W
                $r.height = $fr.H
                $r.stat = [TmResp]::InspectFrame($fr)
                try { [TmResp]::SavePng($fr, $PngPath) } catch { $r.note = 'save_failed' }
            }
        }
    }

    try { if ($p.HasExited) { $r.exited = $true; $r.exit_code = $p.ExitCode; $r.alive = $false } } catch { }
    if ($h -ne [IntPtr]::Zero) {
        $sentClose = $false
        try { if (-not $p.HasExited) { $sentClose = [TmResp]::PostMessageW($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) } } catch { }
        $closedClean = $false
        try { $closedClean = $p.WaitForExit(1800) } catch { }
        $r.clean_close = ($sentClose -and $closedClean)
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        try { [void]$p.WaitForExit(1200) } catch { }
    } else {
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        try { [void]$p.WaitForExit(800) } catch { }
    }
    try {
        $p.Refresh()
        if ($p.HasExited) { $r.exited = $true; $r.exit_code = $p.ExitCode }
    } catch { }
    try { $p.Dispose() } catch { }
    return $r
}

function Get-CapEval {
    param($R, [int]$ExpW = 0, [int]$ExpH = 0, [int]$MinDistinct = 5)
    $distinct = 0
    $blank = $true
    $meanLuma = 0.0
    $maxCh = 0
    if ($R.stat -ne $null) {
        $distinct = [int]$R.stat.DistinctColors
        $blank = [bool]$R.stat.Blank
        $meanLuma = [double]$R.stat.MeanLuma
        $maxCh = [int]$R.stat.MaxChannel
    }
    $nonBlank = (-not $blank) -and ($distinct -ge $MinDistinct) -and ($maxCh -gt 8)
    $sizeOk = $true
    if ($ExpW -gt 0 -and $ExpH -gt 0) {
        $sizeOk = (([int]$R.width) -ge ($ExpW - 64)) -and (([int]$R.height) -ge ($ExpH - 64))
    }
    $ok = [bool]$R.alive -and (([long]$R.ping_ms) -ge 0) -and ($R.stat -ne $null) -and $nonBlank -and $sizeOk -and [bool]$R.clean_close
    $extra = ''
    if (([string]$R.note).Length -gt 0) { $extra = ' note=' + [string]$R.note }
    $detail = ('alive={0} ping={1}ms {2}x{3} distinct={4} luma={5:0.0} nonBlank={6} sizeOk={7} cleanClose={8}{9}' -f [bool]$R.alive, [long]$R.ping_ms, [int]$R.width, [int]$R.height, $distinct, $meanLuma, $nonBlank, $sizeOk, [bool]$R.clean_close, $extra)
    return @{ ok = $ok; detail = $detail; distinct = $distinct; nonblank = $nonBlank; sizeOk = $sizeOk }
}

function New-CapRecord {
    param($R, $Ev)
    return [ordered]@{
        name = [string]$R.name
        scale = [string]$R.scale
        size = [string]$R.size
        pos = [string]$R.pos
        tab = [int]$R.tab
        sub = [int]$R.sub
        nav = [int]$R.nav
        mock_json = [string]$R.mock_json
        mock_icons = [string]$R.mock_icons
        png = [string]$R.png
        alive = [bool]$R.alive
        ping_ms = [long]$R.ping_ms
        width = [int]$R.width
        height = [int]$R.height
        distinct_colors = [int]$Ev.distinct
        non_blank = [bool]$Ev.nonblank
        clean_close = [bool]$R.clean_close
        pass = [bool]$Ev.ok
        detail = [string]$Ev.detail
    }
}

function Save-Frame {
    param([IntPtr]$H, [string]$Path, [int]$MaxWait = 5000, [int]$Gap = 220)
    $fr = [TmResp]::WaitStable($H, $MaxWait, $Gap)
    if ($fr -ne $null -and $fr.W -gt 0 -and $fr.H -gt 0) {
        try { [TmResp]::SavePng($fr, $Path) } catch { }
    }
    return $fr
}

# Launches one long-lived instance at a fixed position (used by Suite 3 interactions).
function Start-Persistent {
    param(
        [string]$Mock,
        [int]$Tab,
        [string]$Size = '1804x1352',
        [string]$Pos = '100,40',
        [string]$Scale = '1.5',
        [int]$Nav = 1,
        [int]$Sub = 0
    )
    Clear-TmEnv
    $mp = Resolve-MockPaths $Mock
    if (-not [bool]$mp.json_exists) {
        $script:LastLaunchNote = 'mock_missing: ' + [string]$mp.json
        return $null
    }
    $env:TASKMGR_ALLOW_MULTI = '1'
    $env:TASKMGR_NO_PERSIST = '1'
    $env:TASKMGR_OPAQUE = '1'
    $env:TASKMGR_SCALE = $Scale
    $env:TASKMGR_SIZE = $Size
    $env:TASKMGR_POS = $Pos
    $env:TASKMGR_TAB = [string]$Tab
    $env:TASKMGR_SUB = [string]$Sub
    $env:TASKMGR_NAV = [string]$Nav
    $env:TASKMGR_MOCK_JSON = [string]$mp.json
    if ([bool]$mp.icons_exists) { $env:TASKMGR_MOCK_ICONS = [string]$mp.icons }
    try { [void][TmResp]::SetCursorPos(2, 2) } catch { }
    $p = $null
    try { $p = Start-Process -FilePath $script:Exe -PassThru } catch { Clear-TmEnv; $script:LastLaunchNote = 'start_failed: ' + $_.Exception.Message; return $null }
    [void]$script:SpawnedPids.Add($p.Id)
    Clear-TmEnv

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $h = [IntPtr]::Zero
    while ($sw.ElapsedMilliseconds -lt 9000) {
        $dead = $false
        try { if ($p.HasExited) { $dead = $true } } catch { }
        if ($dead) { break }
        $h = [TmResp]::FindWindowForPid([uint32]$p.Id)
        if ($h -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 25
    }
    if ($h -eq [IntPtr]::Zero) {
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        return $null
    }
    $px = 0; $py = 0; $pw = 0; $ph = 0
    $parts = $Pos.Split(',')
    if ($parts.Length -ge 2) { $px = [int]$parts[0]; $py = [int]$parts[1] }
    $sp = $Size.ToLowerInvariant().Split('x')
    if ($sp.Length -ge 2) { $pw = [int]$sp[0]; $ph = [int]$sp[1] }
    try { [void][TmResp]::ShowWindow($h, 5) } catch { }
    [TmResp]::PlaceWindow($h, $px, $py, $pw, $ph)
    Start-Sleep -Milliseconds 120
    try { [TmResp]::FocusClick(($px + 220), ($py + 20)) } catch { }
    Start-Sleep -Milliseconds 60
    try { [void][TmResp]::SetCursorPos(2, 2) } catch { }
    try { [void][TmResp]::SetForegroundWindow($h) } catch { }
    return @{ proc = $p; hwnd = $h; px = $px; py = $py; pw = $pw; ph = $ph }
}

function Stop-Persistent {
    param($Inst)
    if ($Inst -eq $null) { return }
    $p = $Inst.proc
    $h = [IntPtr]$Inst.hwnd
    try { if (-not $p.HasExited) { [void][TmResp]::PostMessageW($h, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) } } catch { }
    try { [void]$p.WaitForExit(1800) } catch { }
    try { if (-not $p.HasExited) { $p.Kill() } } catch { }
    try { [void]$p.WaitForExit(1000) } catch { }
    try { $p.Dispose() } catch { }
}

# ============================================================================
# Pre-flight
# ============================================================================
$script:LastLaunchNote = ''
$script:PreflightOk = $true
if (-not (Test-Path -LiteralPath $script:Exe)) {
    Write-Host ('PRE-FLIGHT FAIL: exe not found: ' + $script:Exe) -ForegroundColor Red
    $script:PreflightOk = $false
}
if (-not (Test-Path -LiteralPath $script:MockDir)) {
    Write-Host ('PRE-FLIGHT FAIL: mock dir not found: ' + $script:MockDir) -ForegroundColor Red
    $script:PreflightOk = $false
}
if (-not $script:PreflightOk) {
    Write-Host ('RESP_DPI PASSED 0 / FAILED 1 / TOTAL 1') -ForegroundColor Red
    exit 1
}

try { [TmResp]::InitDpi() | Out-Null } catch { }

$dpiRecords = New-Object System.Collections.ArrayList
$respRecords = New-Object System.Collections.ArrayList
$s3Records = [ordered]@{}
$sheetDpi = Join-Path $OutDir 'dpi_sheet.png'
$sheetResp = Join-Path $OutDir 'responsive_sheet.png'
$sheetCol = Join-Path $OutDir 'col_interactions_sheet.png'
$reportPath = Join-Path $OutDir 'resp_report.json'

try {
    Write-Log ('=== Blood Task Manager responsive / DPI / column suite (blade) | exe={0} | host={1} ===' -f $script:Exe, $script:HostName) 'Cyan'

    # ========================================================================
    # Suite 1 - Multi-DPI Scaling (100%, 125%, 150%, 175%, 200%)
    # ========================================================================
    Write-Log ''
    Write-Log '=== Suite 1: Multi-DPI Scaling (100%..200%) ===' 'Cyan'
    $scales = @('1.0', '1.25', '1.5', '1.75', '2.0')
    $dpiPaths = New-Object System.Collections.ArrayList
    $dpiLabels = New-Object System.Collections.ArrayList
    $dpiPass = New-Object System.Collections.ArrayList
    foreach ($variant in @('proc', 'perf')) {
        foreach ($sc in $scales) {
            $nm = 'dpi_' + $sc + '_' + $variant
            $png = Join-Path $OutDir ($nm + '.png')
            $mock = '0_processes'
            $tab = 0
            $sub = 0
            if ($variant -eq 'perf') { $mock = '1_perf_mem'; $tab = 1; $sub = 1 }
            $rr = Invoke-Capture -Name $nm -PngPath $png -Mock $mock -Scale $sc -Size '1600x1050' -Pos '120,80' -Tab $tab -Sub $sub -Nav 1
            $ev = Get-CapEval $rr 1600 1050 5
            Add-Check $nm ([bool]$ev.ok) ([string]$ev.detail)
            [void]$dpiPaths.Add($png)
            [void]$dpiLabels.Add(('scale ' + $sc + ' ' + $variant))
            [void]$dpiPass.Add([bool]$ev.ok)
            [void]$dpiRecords.Add((New-CapRecord $rr $ev))
        }
    }
    $sheetDpiOk = $false
    try {
        [TmResp]::BuildSheet([string[]]$dpiPaths.ToArray(), [string[]]$dpiLabels.ToArray(), [bool[]]$dpiPass.ToArray(), 5, 2, 500, 400, $sheetDpi)
        $stSh = [TmResp]::InspectPng($sheetDpi)
        $sheetDpiOk = (Test-Path -LiteralPath $sheetDpi) -and ([int]$stSh.W -eq 2500) -and ([int]$stSh.H -eq 800)
        Add-Check 'sheet_dpi' $sheetDpiOk ('{0} ({1}x{2}, 5x2 tiles, 10 captures)' -f $sheetDpi, [int]$stSh.W, [int]$stSh.H)
    } catch {
        Add-Check 'sheet_dpi' $false ('build failed: ' + $_.Exception.Message)
    }

    # ========================================================================
    # Suite 2 - Responsive Widths (tiny -> ultrawide) at native 1.5x
    # ========================================================================
    Write-Log ''
    Write-Log '=== Suite 2: Responsive Widths (tiny 700x500 pt -> ultrawide 2400 px) at scale 1.5 ===' 'Cyan'
    $respCases = @(
        @{ name = 'tiny_700x500_proc';   size = '1050x750';  pos = '120,80'; tab = 0; sub = 0; nav = 1; mock = '0_processes';       label = 'tiny 700x500 proc' },
        @{ name = 'tiny_700x500_perf';   size = '1050x750';  pos = '120,80'; tab = 1; sub = 1; nav = 1; mock = '1_perf_mem';        label = 'tiny 700x500 perf' },
        @{ name = 'tiny_700x500_set';    size = '1050x750';  pos = '120,80'; tab = 7; sub = 0; nav = 1; mock = '0_processes';       label = 'tiny 700x500 settings' },
        @{ name = 'tiny_700x500_det';    size = '1050x750';  pos = '120,80'; tab = 5; sub = 0; nav = 1; mock = '5_details';         label = 'tiny 700x500 details' },
        @{ name = 'compact_sbs_proc';    size = '1224x1322'; pos = '100,40'; tab = 0; sub = 0; nav = 0; mock = 'sbs_0_processes';   label = 'compact side-by-side proc' },
        @{ name = 'std_1804_proc';       size = '1804x1352'; pos = '109,30'; tab = 0; sub = 0; nav = 1; mock = '0_processes';       label = 'std 1804 proc' },
        @{ name = 'wide_2400_proc';      size = '2400x1300'; pos = '80,40';  tab = 0; sub = 0; nav = 1; mock = '0_processes';       label = 'wide 2400 proc' },
        @{ name = 'wide_2400_perf';      size = '2400x1300'; pos = '80,40';  tab = 1; sub = 1; nav = 1; mock = '1_perf_mem';        label = 'wide 2400 perf' },
        @{ name = 'wide_2400_set';       size = '2400x1300'; pos = '80,40';  tab = 7; sub = 0; nav = 1; mock = '0_processes';       label = 'wide 2400 settings' },
        @{ name = 'wide_2400_det';       size = '2400x1300'; pos = '80,40';  tab = 5; sub = 0; nav = 1; mock = '5_details';         label = 'wide 2400 details' },
        @{ name = 'tiny_700x500_svc';    size = '1050x750';  pos = '120,80'; tab = 6; sub = 0; nav = 1; mock = '6_services';        label = 'tiny 700x500 services' },
        @{ name = 'wide_2400_svc';       size = '2400x1300'; pos = '80,40';  tab = 6; sub = 0; nav = 1; mock = '6_services';        label = 'wide 2400 services' }
    )
    $respPaths = New-Object System.Collections.ArrayList
    $respLabels = New-Object System.Collections.ArrayList
    $respPass = New-Object System.Collections.ArrayList
    foreach ($c in $respCases) {
        $nm = [string]$c.name
        $png = Join-Path $OutDir ($nm + '.png')
        $sp = ([string]$c.size).ToLowerInvariant().Split('x')
        $expW = [int]$sp[0]
        $expH = [int]$sp[1]
        $rr = Invoke-Capture -Name $nm -PngPath $png -Mock ([string]$c.mock) -Scale '1.5' -Size ([string]$c.size) -Pos ([string]$c.pos) -Tab ([int]$c.tab) -Sub ([int]$c.sub) -Nav ([int]$c.nav)
        $ev = Get-CapEval $rr $expW $expH 5
        Add-Check $nm ([bool]$ev.ok) ([string]$ev.detail)
        [void]$respPaths.Add($png)
        [void]$respLabels.Add([string]$c.label)
        [void]$respPass.Add([bool]$ev.ok)
        [void]$respRecords.Add((New-CapRecord $rr $ev))
    }
    $sheetRespOk = $false
    try {
        [TmResp]::BuildSheet([string[]]$respPaths.ToArray(), [string[]]$respLabels.ToArray(), [bool[]]$respPass.ToArray(), 4, 3, 600, 450, $sheetResp)
        $stSh = [TmResp]::InspectPng($sheetResp)
        $sheetRespOk = (Test-Path -LiteralPath $sheetResp) -and ([int]$stSh.W -eq 2400) -and ([int]$stSh.H -eq 1350)
        Add-Check 'sheet_responsive' $sheetRespOk ('{0} ({1}x{2}, 4x3 tiles, 12 captures)' -f $sheetResp, [int]$stSh.W, [int]$stSh.H)
    } catch {
        Add-Check 'sheet_responsive' $false ('build failed: ' + $_.Exception.Message)
    }

    # ========================================================================
    # Suite 3 - Column Interactions E2E (scale 1.5, window 1804x1352 at 100,40)
    # ========================================================================
    Write-Log ''
    Write-Log '=== Suite 3: Column interactions E2E (1804x1352 = 1202.7x901.3 pt @ 1.5x, pos 100,40) ===' 'Cyan'
    $LW = 1.5
    $s3X = 100
    $s3Y = 40
    $colTiles = @(
        @{ name = 'col_proc_before';    label = '1 baseline (default 6 cols)' },
        @{ name = 'col_proc_menu';      label = '2 header right-click menu' },
        @{ name = 'col_proc_gpu_on';    label = '3 GPU column added' },
        @{ name = 'col_proc_dragging';  label = '4 dragging CPU -> Network' },
        @{ name = 'col_proc_reordered'; label = '5 reordered' },
        @{ name = 'col_proc_resized';   label = '6 Name divider +60 pt' },
        @{ name = 'col_proc_reset';     label = '7 reset columns' },
        @{ name = 'col_det_menu';       label = '8 details PID header menu' }
    )
    $script:ColPass = @{}
    foreach ($t in $colTiles) { $script:ColPass[[string]$t.name] = $false }

    $inst = Start-Persistent -Mock '0_processes' -Tab 0 -Nav 1 -Size '1804x1352' -Pos '100,40' -Scale '1.5'
    $h = [IntPtr]::Zero
    if ($inst -ne $null) { $h = [IntPtr]$inst.hwnd }
    if ($h -eq [IntPtr]::Zero) {
        Add-Check 's3_proc_launch' $false ('process window not found: ' + [string]$script:LastLaunchNote)
    } else {
        Start-Sleep -Milliseconds 900
        $roiTopY = [int][Math]::Round(72.0 * $LW)

        # ---- 1. baseline Processes (default 6 cols)
        $pngBefore = Join-Path $OutDir 'col_proc_before.png'
        $frBefore = Save-Frame $h $pngBefore 6000 220
        $stB = [TmResp]::InspectFrame($frBefore)
        $pingB = [TmResp]::Ping($h, 1500)
        $aliveB = $false
        try { $aliveB = -not $inst.proc.HasExited } catch { }
        $okB = $aliveB -and ($pingB -ge 0) -and ($stB -ne $null) -and (-not $stB.Blank) -and ([int]$stB.DistinctColors -ge 5)
        $bw = 0; $bh = 0
        if ($frBefore -ne $null) { $bw = [int]$frBefore.W; $bh = [int]$frBefore.H }
        Add-Check 's3_proc_baseline' $okB ('alive={0} ping={1}ms {2}x{3} distinct={4}' -f $aliveB, $pingB, $bw, $bh, [int]$stB.DistinctColors)
        $script:ColPass['col_proc_before'] = $okB
        $s3Records['proc_baseline'] = ('alive={0} ping={1}ms {2}x{3} distinct={4}' -f $aliveB, $pingB, $bw, $bh, [int]$stB.DistinctColors)

        # ---- 2. right-click CPU header at logical (632.7, 129) -> menu
        $cpuX = 632.7
        $hdrY = 129.0
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 80
        [TmResp]::RightClick($h, [int][Math]::Round($cpuX * $LW), [int][Math]::Round($hdrY * $LW))
        Start-Sleep -Milliseconds 250
        $pngMenu = Join-Path $OutDir 'col_proc_menu.png'
        $frMenu = [TmResp]::WaitStable($h, 1800, 140)
        if ($frMenu -ne $null) { [TmResp]::SavePng($frMenu, $pngMenu) }
        $cmpMenu = [TmResp]::CompareFrames($frBefore, $frMenu)
        $menuPct = [double]$cmpMenu.DiffPct
        $okMenu = ($menuPct -gt 0.2) -and ($frBefore -ne $null) -and ($frMenu -ne $null)
        Add-Check 's3_proc_menu_open' $okMenu ('right-click CPU header: diffPct={0:0.000}% (need > 0.200%) differing={1}' -f $menuPct, [long]$cmpMenu.Differing)
        $script:ColPass['col_proc_menu'] = $okMenu
        $s3Records['proc_menu'] = ('diffPct={0:0.000}% differing={1}' -f $menuPct, [long]$cmpMenu.Differing)

        # ---- click "GPU" item: row index 6 in HeaderCols menu
        #      y = menu_y + 8 + 6*28 + 14 (menu top-left anchored at the click point)
        $gpuX = $cpuX + 80.0
        $gpuY = $hdrY + 8.0 + 6.0 * 28.0 + 14.0
        [TmResp]::LeftClick($h, [int][Math]::Round($gpuX * $LW), [int][Math]::Round($gpuY * $LW))
        Start-Sleep -Milliseconds 120
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 250
        $pngGpu = Join-Path $OutDir 'col_proc_gpu_on.png'
        $frGpu = Save-Frame $h $pngGpu 2500 150
        $cmpGpuRoi = [TmResp]::CompareFramesRoi($frBefore, $frGpu, 0, $roiTopY, 6000, 6000)
        $cmpGpuMenu = [TmResp]::CompareFrames($frMenu, $frGpu)
        $gpuPct = [double]$cmpGpuRoi.DiffPct
        $gpuMenuPct = [double]$cmpGpuMenu.DiffPct
        $okGpu = ($gpuPct -gt 0.1) -and ($gpuMenuPct -gt 0.2) -and ($frBefore -ne $null) -and ($frMenu -ne $null) -and ($frGpu -ne $null)
        Add-Check 's3_proc_gpu_added' $okGpu ('table diffPct={0:0.000}% vs baseline (need > 0.100%); menu-closed diffPct={1:0.000}%' -f $gpuPct, $gpuMenuPct)
        $script:ColPass['col_proc_gpu_on'] = $okGpu
        $s3Records['proc_gpu_added'] = ('tableDiffPct={0:0.000}% menuClosedDiffPct={1:0.000}%' -f $gpuPct, $gpuMenuPct)

        # ---- 3. drag-reorder CPU header center (632.7, 129) -> Network header center (850.7, 129)
        $netX = 850.7
        $pngDrag = Join-Path $OutDir 'col_proc_dragging.png'
        $frDrag = [TmResp]::DragLeft($h, [int][Math]::Round($cpuX * $LW), [int][Math]::Round($hdrY * $LW), [int][Math]::Round($netX * $LW), [int][Math]::Round($hdrY * $LW), 12, 35, 8, $pngDrag)
        Start-Sleep -Milliseconds 100
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 250
        $pngReord = Join-Path $OutDir 'col_proc_reordered.png'
        $frReord = Save-Frame $h $pngReord 2500 150
        $cmpReord = [TmResp]::CompareFrames($frGpu, $frReord)
        $cmpReordRoi = [TmResp]::CompareFramesRoi($frGpu, $frReord, 0, $roiTopY, 6000, 6000)
        $stDrag = [TmResp]::InspectFrame($frDrag)
        $dragOk = ($frDrag -ne $null) -and ($stDrag -ne $null) -and (-not $stDrag.Blank) -and ([int]$stDrag.DistinctColors -ge 5)
        $reordPct = [double]$cmpReord.DiffPct
        $reordRoiPct = [double]$cmpReordRoi.DiffPct
        $okReord = ($reordPct -gt 0.2) -and ($reordRoiPct -gt 0.2) -and $dragOk -and ($frGpu -ne $null) -and ($frReord -ne $null)
        Add-Check 's3_proc_drag_reorder' $okReord ('reordered diffPct={0:0.000}% (need > 0.200%) tableDiffPct={1:0.000}% midDragCapture={2}' -f $reordPct, $reordRoiPct, $dragOk)
        $script:ColPass['col_proc_dragging'] = $dragOk
        $script:ColPass['col_proc_reordered'] = $okReord
        $s3Records['proc_drag_reorder'] = ('diffPct={0:0.000}% tableDiffPct={1:0.000}% midDragCapture={2}' -f $reordPct, $reordRoiPct, $dragOk)

        # ---- 4. drag-resize Name right divider (476.7, 129) -> (536.7, 129), +60 pt
        $divX = 476.7
        $divX2 = 536.7
        [void][TmResp]::DragLeft($h, [int][Math]::Round($divX * $LW), [int][Math]::Round($hdrY * $LW), [int][Math]::Round($divX2 * $LW), [int][Math]::Round($hdrY * $LW), 10, 35, -1, '')
        Start-Sleep -Milliseconds 100
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 250
        $pngResized = Join-Path $OutDir 'col_proc_resized.png'
        $frResized = Save-Frame $h $pngResized 2500 150
        $cmpResized = [TmResp]::CompareFrames($frReord, $frResized)
        $cmpResizedRoi = [TmResp]::CompareFramesRoi($frReord, $frResized, 0, $roiTopY, 6000, 6000)
        $resPct = [double]$cmpResized.DiffPct
        $resRoiPct = [double]$cmpResizedRoi.DiffPct
        $okRes = ($resPct -gt 0.3) -and ($resRoiPct -gt 0.3) -and ($frReord -ne $null) -and ($frResized -ne $null)
        Add-Check 's3_proc_drag_resize' $okRes ('resized diffPct={0:0.000}% (need > 0.300%) tableDiffPct={1:0.000}%' -f $resPct, $resRoiPct)
        $script:ColPass['col_proc_resized'] = $okRes
        $s3Records['proc_drag_resize'] = ('diffPct={0:0.000}% tableDiffPct={1:0.000}%' -f $resPct, $resRoiPct)

        # ---- 5. reset columns: right-click header (600, 129), click "Reset columns" near menu bottom
        $rcX = 600.0
        $rcY = 129.0
        [TmResp]::RightClick($h, [int][Math]::Round($rcX * $LW), [int][Math]::Round($rcY * $LW))
        Start-Sleep -Milliseconds 200
        $frResetMenu = [TmResp]::CaptureWindow($h)
        if ($frResetMenu -ne $null) {
            try { [TmResp]::SavePng($frResetMenu, (Join-Path $OutDir 'col_proc_resetmenu.png')) } catch { }
        }
        $resetX = $rcX + 80.0
        $resetY = $rcY + 8.0 + 12.0 * 28.0 + 9.0 + 1.0 * 28.0 + 14.0
        [TmResp]::LeftClick($h, [int][Math]::Round($resetX * $LW), [int][Math]::Round($resetY * $LW))
        Start-Sleep -Milliseconds 120
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 250
        $pngReset = Join-Path $OutDir 'col_proc_reset.png'
        $frReset = Save-Frame $h $pngReset 2500 150
        $cmpStillOpen = [TmResp]::CompareFrames($frResetMenu, $frReset)
        if ([double]$cmpStillOpen.DiffPct -lt 0.2) {
            # menu still open (Reset click missed): dismiss with Esc and recapture
            [TmResp]::KeyEsc()
            Start-Sleep -Milliseconds 220
            $frReset = Save-Frame $h $pngReset 2500 150
        }
        $cmpReset = [TmResp]::CompareFrames($frBefore, $frReset)
        $resetPct = [double]$cmpReset.DiffPct
        $okReset = ($resetPct -lt 0.5) -and ($frBefore -ne $null) -and ($frReset -ne $null)
        Add-Check 's3_proc_reset_columns' $okReset ('reset vs baseline diffPct={0:0.000}% (need < 0.500%) differing={1}' -f $resetPct, [long]$cmpReset.Differing)
        $script:ColPass['col_proc_reset'] = $okReset
        $s3Records['proc_reset'] = ('diffPctVsBaseline={0:0.000}% differing={1}' -f $resetPct, [long]$cmpReset.Differing)

        # ---- 6. live drag-resize fluidity: 1050x750 -> 2200x1250 across 8 intermediate sizes, 40 ms apart
        $live = [TmResp]::SmoothResize($h, $s3X, $s3Y, 1050, 750, 2200, 1250, 8, 40)
        Start-Sleep -Milliseconds 200
        $pngLive = Join-Path $OutDir 'col_live_resized.png'
        $frLive = Save-Frame $h $pngLive 4000 200
        $stLive = [TmResp]::InspectFrame($frLive)
        $liveW = 0; $liveH = 0; $liveDistinct = 0; $liveNonBlank = $false
        if ($frLive -ne $null -and $stLive -ne $null) {
            $liveW = [int]$frLive.W
            $liveH = [int]$frLive.H
            $liveDistinct = [int]$stLive.DistinctColors
            $liveNonBlank = (-not $stLive.Blank) -and ($liveDistinct -ge 5)
        }
        $liveFrameOk = $liveNonBlank -and ($liveW -ge 2100) -and ($liveH -ge 1180)
        $okLive = [bool]$live.Ok -and $liveFrameOk
        Add-Check 's3_live_resize_fluidity' $okLive ('steps={0} alive={1} responsive={2} nonBlank={3} ping={4}..{5}ms distinct={6}..{7} final={8}x{9} finalNonBlank={10} dur={11}ms savedFrame={12}x{13} distinct={14}' -f $live.Steps, $live.AliveSteps, $live.ResponsiveSteps, $live.NonBlankSteps, $live.MinPing, $live.MaxPing, $live.MinDistinct, $live.MaxDistinct, $live.FinalW, $live.FinalH, $live.FinalNonBlank, $live.DurationMs, $liveW, $liveH, $liveDistinct)
        $s3Records['proc_live_resize'] = [ordered]@{
            steps = $live.Steps
            alive_steps = $live.AliveSteps
            responsive_steps = $live.ResponsiveSteps
            non_blank_steps = $live.NonBlankSteps
            min_ping_ms = $live.MinPing
            max_ping_ms = $live.MaxPing
            min_distinct = $live.MinDistinct
            max_distinct = $live.MaxDistinct
            final_w = $liveW
            final_h = $liveH
            final_distinct = $liveDistinct
            duration_ms = $live.DurationMs
            pass = $okLive
        }

        Stop-Persistent $inst
        $inst = $null
    }
    if ($inst -ne $null) { Stop-Persistent $inst; $inst = $null }

    # ---- 7. Details right-click header (mock_5_details.json, tab 5)
    $instD = Start-Persistent -Mock '5_details' -Tab 5 -Nav 1 -Size '1804x1352' -Pos '100,40' -Scale '1.5'
    $hD = [IntPtr]::Zero
    if ($instD -ne $null) { $hD = [IntPtr]$instD.hwnd }
    if ($hD -eq [IntPtr]::Zero) {
        Add-Check 's3_details_launch' $false ('details window not found: ' + [string]$script:LastLaunchNote)
    } else {
        Start-Sleep -Milliseconds 900
        $pngDetBefore = Join-Path $OutDir 'col_det_before.png'
        $frDetBefore = Save-Frame $hD $pngDetBefore 6000 220
        $stDB = [TmResp]::InspectFrame($frDetBefore)
        $pingD = [TmResp]::Ping($hD, 1500)
        $aliveD = $false
        try { $aliveD = -not $instD.proc.HasExited } catch { }
        $okDB = $aliveD -and ($pingD -ge 0) -and ($stDB -ne $null) -and (-not $stDB.Blank) -and ([int]$stDB.DistinctColors -ge 5)
        $dbw = 0; $dbh = 0
        if ($frDetBefore -ne $null) { $dbw = [int]$frDetBefore.W; $dbh = [int]$frDetBefore.H }
        Add-Check 's3_details_baseline' $okDB ('alive={0} ping={1}ms {2}x{3} distinct={4}' -f $aliveD, $pingD, $dbw, $dbh, [int]$stDB.DistinctColors)
        $s3Records['details_baseline'] = ('alive={0} ping={1}ms {2}x{3} distinct={4}' -f $aliveD, $pingD, $dbw, $dbh, [int]$stDB.DistinctColors)

        # right-click PID header at logical (242.7 + 145 + 25, 114) = (412.7, 114)
        $pidX = 242.7 + 145.0 + 25.0
        $detHdrY = 114.0
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 80
        [TmResp]::RightClick($hD, [int][Math]::Round($pidX * $LW), [int][Math]::Round($detHdrY * $LW))
        Start-Sleep -Milliseconds 250
        $pngDetMenu = Join-Path $OutDir 'col_det_menu.png'
        $frDetMenu = [TmResp]::WaitStable($hD, 1800, 140)
        if ($frDetMenu -ne $null) { [TmResp]::SavePng($frDetMenu, $pngDetMenu) }
        $cmpDetMenu = [TmResp]::CompareFrames($frDetBefore, $frDetMenu)
        $detMenuPct = [double]$cmpDetMenu.DiffPct
        $okDetMenu = ($detMenuPct -gt 0.2) -and ($frDetBefore -ne $null) -and ($frDetMenu -ne $null)
        Add-Check 's3_details_menu_open' $okDetMenu ('right-click PID header: diffPct={0:0.000}% (need > 0.200%) differing={1}' -f $detMenuPct, [long]$cmpDetMenu.Differing)
        $script:ColPass['col_det_menu'] = $okDetMenu
        $s3Records['details_menu'] = ('diffPct={0:0.000}% differing={1}' -f $detMenuPct, [long]$cmpDetMenu.Differing)

        # dismiss menu with Esc (fallback: neutral click on the title bar) and compare with baseline
        [TmResp]::KeyEsc()
        [TmResp]::MoveCursor(2, 2)
        Start-Sleep -Milliseconds 250
        $pngDetAfter = Join-Path $OutDir 'col_det_after.png'
        $frDetAfter = Save-Frame $hD $pngDetAfter 2000 150
        $cmpDetStill = [TmResp]::CompareFrames($frDetMenu, $frDetAfter)
        if ([double]$cmpDetStill.DiffPct -lt 0.2) {
            [TmResp]::LeftClick($hD, [int][Math]::Round(700.0 * $LW), [int][Math]::Round(20.0 * $LW))
            Start-Sleep -Milliseconds 150
            [TmResp]::MoveCursor(2, 2)
            Start-Sleep -Milliseconds 250
            $frDetAfter = Save-Frame $hD $pngDetAfter 2000 150
        }
        $cmpDetClosed = [TmResp]::CompareFrames($frDetBefore, $frDetAfter)
        $detClosedPct = [double]$cmpDetClosed.DiffPct
        $okDetClosed = ($detClosedPct -lt 0.5) -and ($frDetBefore -ne $null) -and ($frDetAfter -ne $null)
        Add-Check 's3_details_menu_dismiss' $okDetClosed ('dismissed vs baseline diffPct={0:0.000}% (need < 0.500%)' -f $detClosedPct)
        $s3Records['details_dismiss'] = ('diffPctVsBaseline={0:0.000}%' -f $detClosedPct)

        Stop-Persistent $instD
        $instD = $null
    }
    if ($instD -ne $null) { Stop-Persistent $instD; $instD = $null }

    # ---- interaction contact sheet: 4 cols x 2 rows, 600x450 tiles -> 2400x900
    $sheetColOk = $false
    try {
        $cp = New-Object System.Collections.ArrayList
        $cl = New-Object System.Collections.ArrayList
        $cf = New-Object System.Collections.ArrayList
        foreach ($t in $colTiles) {
            $key = [string]$t.name
            [void]$cp.Add((Join-Path $OutDir ($key + '.png')))
            [void]$cl.Add([string]$t.label)
            [void]$cf.Add([bool]$script:ColPass[$key])
        }
        [TmResp]::BuildSheet([string[]]$cp.ToArray(), [string[]]$cl.ToArray(), [bool[]]$cf.ToArray(), 4, 2, 600, 450, $sheetCol)
        $stSh = [TmResp]::InspectPng($sheetCol)
        $sheetColOk = (Test-Path -LiteralPath $sheetCol) -and ([int]$stSh.W -eq 2400) -and ([int]$stSh.H -eq 900)
        Add-Check 'sheet_col_interactions' $sheetColOk ('{0} ({1}x{2}, 4x2 tiles, 8 captures)' -f $sheetCol, [int]$stSh.W, [int]$stSh.H)
    } catch {
        Add-Check 'sheet_col_interactions' $false ('build failed: ' + $_.Exception.Message)
    }

    # ========================================================================
    # Scorecard + report
    # ========================================================================
    $passed = 0
    $failed = 0
    foreach ($res in $script:Results) {
        if ($res.status -eq 'FAIL') { $failed++ } else { $passed++ }
    }
    $total = $script:Results.Count
    $endTime = Get-Date
    $report = [ordered]@{
        tool = 'responsive_dpi_blade.ps1'
        exe = $script:Exe
        mock_dir = $script:MockDir
        host = $script:HostName
        startedAt = $script:StartTime.ToString('o')
        finishedAt = $endTime.ToString('o')
        durationMs = [Math]::Round(($endTime - $script:StartTime).TotalMilliseconds, 1)
        outDir = $OutDir
        sheets = [ordered]@{
            dpi = $sheetDpi
            dpi_built = $sheetDpiOk
            responsive = $sheetResp
            responsive_built = $sheetRespOk
            col_interactions = $sheetCol
            col_interactions_built = $sheetColOk
        }
        summary = [ordered]@{ total = $total; passed = $passed; failed = $failed }
        dpi_cases = @($dpiRecords)
        responsive_cases = @($respRecords)
        interactions = $s3Records
        checks = @($script:Results)
    }
    try {
        $json = ConvertTo-Json -InputObject $report -Depth 12
        [System.IO.File]::WriteAllText($reportPath, $json, $script:Utf8NoBom)
    } catch {
        Write-Host ('Failed to write resp_report.json: ' + $_.Exception.Message) -ForegroundColor Red
    }

    Write-Host ''
    Write-Host ('==================== BLOOD TASK MANAGER RESPONSIVE / DPI SCORECARD (' + $script:HostName + ') ====================') -ForegroundColor Cyan
    $idx = 0
    foreach ($res in $script:Results) {
        $idx++
        $col = 'Green'
        if ($res.status -eq 'FAIL') { $col = 'Red' }
        $det = [string]$res.detail
        if ($det.Length -gt 160) { $det = $det.Substring(0, 160) + '...' }
        Write-Host ('{0,-3} {1,-5} {2,-26} {3}' -f $idx, $res.status, $res.name, $det) -ForegroundColor $col
    }
    Write-Host ''
    $sumCol = 'Green'
    if ($failed -gt 0) { $sumCol = 'Red' }
    Write-Host ('RESP_DPI PASSED {0} / FAILED {1} / TOTAL {2}' -f $passed, $failed, $total) -ForegroundColor $sumCol
    Write-Host ('SHEETS {0} | {1} | {2}' -f $sheetDpi, $sheetResp, $sheetCol) -ForegroundColor Gray
    Write-Host ('REPORT {0}' -f $reportPath) -ForegroundColor Gray
    Write-Host ''
}
finally {
    try { Restore-TmEnv } catch { }
    try { Stop-AllTaskMgrs } catch { }
}

if ($failed -eq 0) { exit 0 } else { exit 1 }
