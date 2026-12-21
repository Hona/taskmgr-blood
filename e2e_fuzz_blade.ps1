#requires -Version 5.1
<#
.SYNOPSIS
  Comprehensive drop-in replacement E2E hell & fuzzing suite for Blood Task Manager (taskmgr-gui.exe).
  Runs STRICTLY on blade against the live C:\blood-work\taskmgr-blood\taskmgr-gui.exe.

.DESCRIPTION
  Single-instance / CLI / env startup checks, scripted Settings -> view-change verification with
  pixel-level screenshot diffs, full navigation & sub-view torture, search/sort/scroll/overlay E2E,
  real safe process lifecycle tests (disposable ping.exe / cmd.exe children only), window geometry &
  resize storm, a seeded 250-step fuzz monkey, and a GDI/USER/handle/working-set leak gate.

  Emits C:\tmp\tm-blade-fuzz\fuzz_report.json, failure screenshots (fail_*.png) and prints a
  PASSED / FAILED / TOTAL scorecard. Windows PowerShell 5.1 safe.

  NEVER kills unrelated user processes. Only processes spawned by this script are ever terminated,
  and each dummy child is matched by PID + image name (ping/cmd) before cleanup.
#>
param(
    [string]$Exe = 'C:\blood-work\taskmgr-blood\taskmgr-gui.exe',
    [string]$OutDir = 'C:\tmp\tm-blade-fuzz',
    [int]$Seed = 1337,
    [int]$FuzzSteps = 250
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

try { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null } catch { }

# ============================================================================
# Native helper (C# 5 compatible for Windows PowerShell 5.1)
# ============================================================================
if (-not ('TmFuzz' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Diagnostics;
using System.Threading;

public sealed class TmFrame {
    public int W;
    public int H;
    public int OffX;
    public int OffY;
    public byte[] Px;
    public ulong Hash;
}

public sealed class TmDiff {
    public int Total;
    public int Changed;
    public double Fraction;
    public double Mean;
}

public sealed class TmRng {
    private uint s;
    public TmRng(uint seed) { s = (seed == 0u) ? 1u : seed; }
    public uint Next() { s = unchecked(s * 1664525u + 1013904223u); return s; }
    public int Range(int lo, int hi) {
        if (hi < lo) { int t = lo; lo = hi; hi = t; }
        ulong span = (ulong)((long)hi - (long)lo + 1L);
        return lo + (int)(((ulong)Next() * span) >> 32);
    }
    public double NextDouble() { return (double)Next() / 4294967296.0; }
}

public static class TmFuzz {
    public delegate bool EnumProc(IntPtr hwnd, IntPtr lparam);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

    [DllImport("user32.dll", SetLastError=true)] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hwnd, out RECT rc);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rc);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hwnd, ref POINT pt);
    [DllImport("user32.dll")] public static extern bool ScreenToClient(IntPtr hwnd, ref POINT pt);
    [DllImport("user32.dll", SetLastError=true)] public static extern bool PostMessageW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError=true)] public static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    [DllImport("user32.dll", EntryPoint="GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtrW(IntPtr hwnd, int index);
    [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lparam);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hwnd, StringBuilder sb, int cap);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hwnd, StringBuilder sb, int cap);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int idx);
    [DllImport("user32.dll")] public static extern uint GetGuiResources(IntPtr hProcess, uint flags);
    [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] public static extern uint GetActiveProcessorCount(ushort groupNumber);

    [DllImport("user32.dll", SetLastError=true)] private static extern bool OpenClipboard(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern bool CloseClipboard();
    [DllImport("user32.dll")] private static extern bool EmptyClipboard();
    [DllImport("user32.dll")] private static extern IntPtr GetClipboardData(uint fmt);
    [DllImport("user32.dll")] private static extern IntPtr SetClipboardData(uint fmt, IntPtr mem);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalLock(IntPtr h);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(IntPtr h);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalFree(IntPtr h);
    [DllImport("kernel32.dll")] private static extern UIntPtr GlobalSize(IntPtr h);

    // ---- DPI awareness ----
    public static bool InitDpi() {
        try {
            if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return true;
            if (SetProcessDpiAwarenessContext(new IntPtr(-3))) return true;
        } catch { }
        try { return SetProcessDPIAware(); } catch { return false; }
    }

    // ---- Text metrics (GDI+ on a 96-DPI 1x1 bitmap; calibrated to Segoe UI DirectWrite line metrics) ----
    public static double TextWidth(string s, double px, bool bold) {
        if (s == null) s = "";
        using (Bitmap b = new Bitmap(1, 1))
        using (Graphics g = Graphics.FromImage(b))
        using (Font f = new Font("Segoe UI", (float)px, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel)) {
            SizeF sz = g.MeasureString(s, f, 4000, StringFormat.GenericTypographic);
            return (double)sz.Width;
        }
    }
    public static double TextHeight(double px, bool bold) {
        using (Bitmap b = new Bitmap(1, 1))
        using (Graphics g = Graphics.FromImage(b))
        using (Font f = new Font("Segoe UI", (float)px, bold ? FontStyle.Bold : FontStyle.Regular, GraphicsUnit.Pixel)) {
            SizeF sz = g.MeasureString("Ag", f, 1000, StringFormat.GenericTypographic);
            return (double)sz.Height;
        }
    }

    // ---- Window discovery / geometry ----
    public static IntPtr FindWindowForPid(uint pid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p = 0;
            GetWindowThreadProcessId(h, out p);
            if (p != pid) return true;
            if (!IsWindowVisible(h)) return true;
            StringBuilder sb = new StringBuilder(128);
            GetClassNameW(h, sb, 128);
            if (sb.ToString() == "BloodUiWindowClass") { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
    public static int[] WindowRect(IntPtr h) {
        RECT r; GetWindowRect(h, out r);
        return new int[] { r.Left, r.Top, r.Right, r.Bottom };
    }
    public static int[] ClientSize(IntPtr h) {
        RECT r; GetClientRect(h, out r);
        return new int[] { r.Right - r.Left, r.Bottom - r.Top };
    }
    public static int[] ClientOrigin(IntPtr h) {
        POINT p; p.X = 0; p.Y = 0; ClientToScreen(h, ref p);
        return new int[] { p.X, p.Y };
    }
    public static string WindowTitle(IntPtr h) {
        StringBuilder sb = new StringBuilder(256);
        GetWindowTextW(h, sb, 256);
        return sb.ToString();
    }
    public static string WindowClass(IntPtr h) {
        StringBuilder sb = new StringBuilder(128);
        GetClassNameW(h, sb, 128);
        return sb.ToString();
    }
    public static long Ping(IntPtr h, uint timeoutMs) {
        Stopwatch sw = Stopwatch.StartNew();
        IntPtr res;
        IntPtr ok = SendMessageTimeoutW(h, 0u, IntPtr.Zero, IntPtr.Zero, 2u, timeoutMs, out res);
        sw.Stop();
        if (ok == IntPtr.Zero) return -1;
        return sw.ElapsedMilliseconds;
    }
    public static long[] GuiResources(uint pid) {
        IntPtr hp = OpenProcess(0x0400u, false, pid);
        if (hp == IntPtr.Zero) hp = OpenProcess(0x1000u, false, pid);
        if (hp == IntPtr.Zero) return new long[] { -1, -1 };
        uint g = GetGuiResources(hp, 0u);
        uint u = GetGuiResources(hp, 1u);
        CloseHandle(hp);
        return new long[] { (long)g, (long)u };
    }
    public static int LogicalCpuCount() {
        try { return (int)GetActiveProcessorCount(0xFFFF); } catch { return Environment.ProcessorCount; }
    }
    public static bool BringToTop(IntPtr h) {
        // HWND_TOP, SWP_NOSIZE|SWP_NOMOVE|SWP_NOACTIVATE
        return SetWindowPos(h, IntPtr.Zero, 0, 0, 0, 0, 0x0001u | 0x0002u | 0x0010);
    }
    public static bool ResizeWindow(IntPtr h, int x, int y, int w, int hgt) {
        // SWP_NOZORDER|SWP_NOACTIVATE
        return SetWindowPos(h, IntPtr.Zero, x, y, w, hgt, 0x0004u | 0x0010);
    }

    // ---- Input posting ----
    private static IntPtr Lp(int x, int y) {
        return new IntPtr(unchecked((int)(((uint)(y & 0xFFFF) << 16) | (uint)(x & 0xFFFF))));
    }
    public static bool PostMove(IntPtr h, int x, int y) { return PostMessageW(h, 0x0200u, IntPtr.Zero, Lp(x, y)); }
    public static bool PostLButtonDown(IntPtr h, int x, int y) { return PostMessageW(h, 0x0201u, new IntPtr(1), Lp(x, y)); }
    public static bool PostLButtonUp(IntPtr h, int x, int y) { return PostMessageW(h, 0x0202u, IntPtr.Zero, Lp(x, y)); }
    public static bool PostRButtonDown(IntPtr h, int x, int y) { return PostMessageW(h, 0x0204u, new IntPtr(2), Lp(x, y)); }
    public static bool PostRButtonUp(IntPtr h, int x, int y) { return PostMessageW(h, 0x0205u, IntPtr.Zero, Lp(x, y)); }
    public static bool PostLButtonDblClk(IntPtr h, int x, int y) { return PostMessageW(h, 0x0203u, new IntPtr(1), Lp(x, y)); }
    public static bool PostChar(IntPtr h, int ch) { return PostMessageW(h, 0x0102u, new IntPtr(ch), new IntPtr(1)); }
    public static bool PostKeyDown(IntPtr h, int vk) { return PostMessageW(h, 0x0100u, new IntPtr(vk), new IntPtr(1)); }
    public static bool PostKeyUp(IntPtr h, int vk) { return PostMessageW(h, 0x0101u, new IntPtr(vk), new IntPtr(unchecked((int)0xC0000001))); }
    public static bool PostExtTab(IntPtr h, int tab, int sub) { return PostMessageW(h, 0x802Au, new IntPtr(tab), new IntPtr(sub)); }
    public static bool PostWheel(IntPtr h, int clientPxX, int clientPxY, int delta) {
        POINT p; p.X = clientPxX; p.Y = clientPxY;
        ClientToScreen(h, ref p);
        IntPtr wp = new IntPtr(unchecked((int)((uint)(ushort)delta << 16)));
        return PostMessageW(h, 0x020Au, wp, Lp(p.X, p.Y));
    }

    // ---- Clipboard ----
    public static string GetClipboardText() {
        for (int attempt = 0; attempt < 25; attempt++) {
            if (OpenClipboard(IntPtr.Zero)) {
                try {
                    IntPtr h = GetClipboardData(13u);
                    if (h == IntPtr.Zero) return "";
                    UIntPtr sz = GlobalSize(h);
                    IntPtr p = GlobalLock(h);
                    if (p == IntPtr.Zero) return "";
                    try {
                        int n = (int)(sz.ToUInt64() / 2UL);
                        if (n <= 0) return "";
                        string s = Marshal.PtrToStringUni(p, n);
                        if (s == null) return "";
                        int z = s.IndexOf('\0');
                        if (z >= 0) s = s.Substring(0, z);
                        return s;
                    } finally { GlobalUnlock(h); }
                } finally { CloseClipboard(); }
            }
            Thread.Sleep(20);
        }
        return null;
    }
    public static bool SetClipboardText(string text) {
        if (text == null) text = "";
        for (int attempt = 0; attempt < 25; attempt++) {
            if (OpenClipboard(IntPtr.Zero)) {
                try {
                    EmptyClipboard();
                    byte[] bytes = Encoding.Unicode.GetBytes(text + "\0");
                    IntPtr h = GlobalAlloc(2u, (UIntPtr)(uint)bytes.Length);
                    if (h == IntPtr.Zero) return false;
                    IntPtr p = GlobalLock(h);
                    if (p == IntPtr.Zero) { GlobalFree(h); return false; }
                    Marshal.Copy(bytes, 0, p, bytes.Length);
                    GlobalUnlock(h);
                    if (SetClipboardData(13u, h) == IntPtr.Zero) { GlobalFree(h); return false; }
                    return true;
                } finally { CloseClipboard(); }
            }
            Thread.Sleep(20);
        }
        return false;
    }

    // ---- Screen capture ----
    private static ulong HashBytes(byte[] b) {
        ulong h = 14695981039346656037UL;
        for (int i = 0; i < b.Length; i++) { h ^= b[i]; h *= 1099511628211UL; }
        return h;
    }
    public static TmFrame CaptureClient(IntPtr hwnd) {
        int[] cs = ClientSize(hwnd);
        int cw = cs[0]; int ch = cs[1];
        if (cw < 1) cw = 1;
        if (ch < 1) ch = 1;
        int[] o = ClientOrigin(hwnd);
        int vx = GetSystemMetrics(76), vy = GetSystemMetrics(77), vw = GetSystemMetrics(78), vh = GetSystemMetrics(79);
        if (vw <= 0 || vh <= 0) { vx = 0; vy = 0; vw = GetSystemMetrics(0); vh = GetSystemMetrics(1); }
        if (vw <= 0) vw = 1;
        if (vh <= 0) vh = 1;
        int x0 = Math.Max(o[0], vx), y0 = Math.Max(o[1], vy);
        int x1 = Math.Min(o[0] + cw, vx + vw), y1 = Math.Min(o[1] + ch, vy + vh);
        if (x1 <= x0 || y1 <= y0) { x0 = o[0]; y0 = o[1]; x1 = o[0] + cw; y1 = o[1] + ch; }
        int w = x1 - x0, h = y1 - y0;
        TmFrame f = new TmFrame();
        f.W = w; f.H = h; f.OffX = x0 - o[0]; f.OffY = y0 - o[1];
        f.Px = new byte[w * h * 3];
        using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format24bppRgb)) {
            using (Graphics g = Graphics.FromImage(bmp)) {
                g.CopyFromScreen(x0, y0, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy);
            }
            BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
            try {
                int stride = bd.Stride;
                byte[] row = new byte[stride];
                for (int y = 0; y < h; y++) {
                    Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)y * stride), row, 0, stride);
                    Buffer.BlockCopy(row, 0, f.Px, y * w * 3, w * 3);
                }
            } finally { bmp.UnlockBits(bd); }
        }
        f.Hash = HashBytes(f.Px);
        return f;
    }
    public static void SavePng(TmFrame f, string path) {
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
    // ROI coordinates are CLIENT PIXELS: [rx, rx+rw) x [ry, ry+rh)
    public static TmDiff Diff(TmFrame a, TmFrame b, int rx, int ry, int rw, int rh, int tol) {
        TmDiff d = new TmDiff();
        int ax0 = Math.Max(a.OffX, Math.Max(b.OffX, rx));
        int ay0 = Math.Max(a.OffY, Math.Max(b.OffY, ry));
        int ax1 = Math.Min(a.OffX + a.W, Math.Min(b.OffX + b.W, rx + rw));
        int ay1 = Math.Min(a.OffY + a.H, Math.Min(b.OffY + b.H, ry + rh));
        if (ax1 <= ax0 || ay1 <= ay0) {
            d.Total = 0; d.Changed = 0; d.Mean = 0;
            bool same = (a.W == b.W && a.H == b.H && a.OffX == b.OffX && a.OffY == b.OffY);
            d.Fraction = same ? 0.0 : 1.0;
            return d;
        }
        long sum = 0; int changed = 0; int total = 0;
        for (int y = ay0; y < ay1; y++) {
            int ia = ((y - a.OffY) * a.W + (ax0 - a.OffX)) * 3;
            int ib = ((y - b.OffY) * b.W + (ax0 - b.OffX)) * 3;
            for (int x = ax0; x < ax1; x++) {
                int db = Math.Abs((int)a.Px[ia] - (int)b.Px[ib]);
                int dg = Math.Abs((int)a.Px[ia + 1] - (int)b.Px[ib + 1]);
                int dr = Math.Abs((int)a.Px[ia + 2] - (int)b.Px[ib + 2]);
                int s = db + dg + dr;
                sum += (long)s;
                total++;
                if (s > tol) changed++;
                ia += 3; ib += 3;
            }
        }
        d.Total = total;
        d.Changed = changed;
        d.Fraction = (total > 0) ? ((double)changed / (double)total) : 0.0;
        d.Mean = (total > 0) ? ((double)sum / ((double)total * 3.0)) : 0.0;
        return d;
    }
    public static double[] MedianPatch(TmFrame f, int cx, int cy, int half) {
        int x0 = Math.Max(f.OffX, cx - half), x1 = Math.Min(f.OffX + f.W - 1, cx + half);
        int y0 = Math.Max(f.OffY, cy - half), y1 = Math.Min(f.OffY + f.H - 1, cy + half);
        int n = Math.Max(0, x1 - x0 + 1) * Math.Max(0, y1 - y0 + 1);
        if (n <= 0) return new double[] { -1, -1, -1 };
        byte[] rs = new byte[n]; byte[] gs = new byte[n]; byte[] bs = new byte[n];
        int k = 0;
        for (int y = y0; y <= y1; y++) {
            for (int x = x0; x <= x1; x++) {
                int i = ((y - f.OffY) * f.W + (x - f.OffX)) * 3;
                bs[k] = f.Px[i]; gs[k] = f.Px[i + 1]; rs[k] = f.Px[i + 2]; k++;
            }
        }
        Array.Sort(rs); Array.Sort(gs); Array.Sort(bs);
        int m = n / 2;
        return new double[] { (double)rs[m], (double)gs[m], (double)bs[m] };
    }
    public static double MeanLuma(TmFrame f, int rx, int ry, int rw, int rh) {
        int ax0 = Math.Max(f.OffX, rx), ay0 = Math.Max(f.OffY, ry);
        int ax1 = Math.Min(f.OffX + f.W, rx + rw), ay1 = Math.Min(f.OffY + f.H, ry + rh);
        if (ax1 <= ax0 || ay1 <= ay0) return 0.0;
        double sum = 0.0; long n = 0;
        for (int y = ay0; y < ay1; y++) {
            int i = ((y - f.OffY) * f.W + (ax0 - f.OffX)) * 3;
            for (int x = ax0; x < ax1; x++) {
                sum += 0.0722 * (double)f.Px[i] + 0.7152 * (double)f.Px[i + 1] + 0.2126 * (double)f.Px[i + 2];
                n++; i += 3;
            }
        }
        return (n > 0) ? (sum / (double)n) : 0.0;
    }
    public static double FullLuma(TmFrame f) {
        return MeanLuma(f, f.OffX, f.OffY, f.W, f.H);
    }
    public static double NonBgFraction(TmFrame f, int rx, int ry, int rw, int rh, int bgR, int bgG, int bgB, int tol) {
        int ax0 = Math.Max(f.OffX, rx), ay0 = Math.Max(f.OffY, ry);
        int ax1 = Math.Min(f.OffX + f.W, rx + rw), ay1 = Math.Min(f.OffY + f.H, ry + rh);
        if (ax1 <= ax0 || ay1 <= ay0) return 0.0;
        long n = 0; long diff = 0;
        for (int y = ay0; y < ay1; y++) {
            int i = ((y - f.OffY) * f.W + (ax0 - f.OffX)) * 3;
            for (int x = ax0; x < ax1; x++) {
                int db = Math.Abs((int)f.Px[i] - bgB);
                int dg = Math.Abs((int)f.Px[i + 1] - bgG);
                int dr = Math.Abs((int)f.Px[i + 2] - bgR);
                if (db + dg + dr > tol) diff++;
                n++; i += 3;
            }
        }
        return (n > 0) ? ((double)diff / (double)n) : 0.0;
    }
}
'@
}

# Enable Per-Monitor-V2 DPI awareness for this PowerShell process so all Win32 coordinates,
# GetDpiForWindow, GetWindowRect and CopyFromScreen are in real physical pixels.
try { [TmFuzz]::InitDpi() | Out-Null } catch { }

# ============================================================================
# Global state
# ============================================================================
$script:Exe = $Exe
$script:OutDir = $OutDir
$script:Seed = $Seed
$script:FuzzSteps = $FuzzSteps
$script:Results = New-Object System.Collections.ArrayList
$script:LogLines = New-Object System.Collections.ArrayList
$script:SpawnedPids = New-Object System.Collections.ArrayList
$script:DummyProcs = New-Object System.Collections.ArrayList
$script:Hwnd = [IntPtr]::Zero
$script:ProcA = $null
$script:PidA = 0
$script:Dpi = 144
$script:Scale = 1.5
$script:CwPx = 1500
$script:ChPx = 1125
$script:WW = 1000
$script:WH = 750
$script:RailW = 242.0
$script:NavUserSet = $false
$script:NavOpen = $true
$script:StartTime = Get-Date
$script:LeakReport = [ordered]@{}
$script:FuzzReport = [ordered]@{}
$script:Summary = @{ total = 0; passed = 0; failed = 0; warned = 0; json = '' }
$script:LogicalCpu = 1
$script:ExeBaseName = [System.IO.Path]::GetFileNameWithoutExtension($Exe)

# ============================================================================
# Logging & result recording
# ============================================================================
function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    [void]$script:LogLines.Add($Message)
    Write-Host $Message -ForegroundColor $Color
}

function Add-Pass {
    param([string]$Name, [string]$Detail = '', [double]$Latency = 0)
    $script:Results.Add([pscustomobject]@{ name = $Name; status = 'PASS'; latencyMs = [Math]::Round($Latency, 1); detail = $Detail; screenshot = '' }) | Out-Null
    Write-Log ("[PASS] {0}  {1}" -f $Name, $Detail) 'Green'
}

function Add-Warn {
    param([string]$Name, [string]$Detail = '', [double]$Latency = 0)
    $script:Results.Add([pscustomobject]@{ name = $Name; status = 'WARN'; latencyMs = [Math]::Round($Latency, 1); detail = $Detail; screenshot = '' }) | Out-Null
    Write-Log ("[WARN] {0}  {1}" -f $Name, $Detail) 'Yellow'
}

function Save-FailureShot {
    param([string]$Name)
    try {
        if ($script:Hwnd -ne [IntPtr]::Zero -and [TmFuzz]::IsWindow($script:Hwnd)) {
            $f = [TmFuzz]::CaptureClient($script:Hwnd)
            $safe = ($Name -replace '[^A-Za-z0-9_.-]', '_')
            $path = Join-Path $script:OutDir ("fail_" + $safe + ".png")
            [TmFuzz]::SavePng($f, $path)
            return $path
        }
    } catch { }
    return ''
}

function Add-Fail {
    param([string]$Name, [string]$Detail = '', [double]$Latency = 0, [switch]$NoShot)
    $shot = ''
    if (-not $NoShot) { $shot = Save-FailureShot $Name }
    if ($shot -ne '') { $Detail = $Detail + ' | screenshot=' + $shot }
    $script:Results.Add([pscustomobject]@{ name = $Name; status = 'FAIL'; latencyMs = [Math]::Round($Latency, 1); detail = $Detail; screenshot = $shot }) | Out-Null
    Write-Log ("[FAIL] {0}  {1}" -f $Name, $Detail) 'Red'
}

# ============================================================================
# Small numeric / pixel helpers
# ============================================================================
function MaxD { param([double]$a, [double]$b) if ($a -gt $b) { return $a } else { return $b } }
function MinD { param([double]$a, [double]$b) if ($a -lt $b) { return $a } else { return $b } }
function ClampD { param([double]$v, [double]$lo, [double]$hi) if ($v -lt $lo) { return $lo }; if ($v -gt $hi) { return $hi }; return $v }

function TextW { param([string]$s, [double]$px, [bool]$bold = $false) return [TmFuzz]::TextWidth($s, $px, $bold) }
function TextH { param([double]$px, [bool]$bold = $false) return [TmFuzz]::TextHeight($px, $bold) }

function Pt2Px { param([double]$pt) return [int][Math]::Round($pt * $script:Scale) }
function Px2Pt { param([double]$px) return [double]$px * 96.0 / [double]$script:Dpi }

function Update-UiMetrics {
    if ($script:Hwnd -eq [IntPtr]::Zero -or -not [TmFuzz]::IsWindow($script:Hwnd)) { return }
    $d = [int][TmFuzz]::GetDpiForWindow($script:Hwnd)
    if ($d -lt 96) { $d = 96 }
    $script:Dpi = $d
    $script:Scale = [double]$d / 96.0
    $cs = [TmFuzz]::ClientSize($script:Hwnd)
    $script:CwPx = [int]$cs[0]
    $script:ChPx = [int]$cs[1]
    $script:WW = [int][Math]::Round([double]$script:CwPx * 96.0 / [double]$script:Dpi)
    $script:WH = [int][Math]::Round([double]$script:ChPx * 96.0 / [double]$script:Dpi)
    if (-not $script:NavUserSet) {
        if ($script:WW -ge 1000) { $script:NavOpen = $true } else { $script:NavOpen = $false }
    }
    if ($script:NavOpen) { $script:RailW = 242.0 } else { $script:RailW = 50.0 }
}

function Get-RailW { if ($script:NavOpen) { return 242.0 } else { return 50.0 } }

function Get-RoiPx {
    param([double]$x0, [double]$y0, [double]$x1, [double]$y1)
    $rx = Pt2Px $x0; $ry = Pt2Px $y0
    $rw = (Pt2Px $x1) - $rx; $rh = (Pt2Px $y1) - $ry
    if ($rw -lt 1) { $rw = 1 }
    if ($rh -lt 1) { $rh = 1 }
    return @($rx, $ry, $rw, $rh)
}

function Invoke-Diff {
    param([TmFrame]$a, [TmFrame]$b, [double]$x0, [double]$y0, [double]$x1, [double]$y1, [int]$tol = 24)
    $r = Get-RoiPx $x0 $y0 $x1 $y1
    return [TmFuzz]::Diff($a, $b, $r[0], $r[1], $r[2], $r[3], $tol)
}

function Get-PatchMedian {
    param([TmFrame]$f, [double]$ptX, [double]$ptY, [double]$halfPt = 6.0)
    $cx = Pt2Px $ptX; $cy = Pt2Px $ptY; $half = [int][Math]::Round($halfPt * $script:Scale)
    return [TmFuzz]::MedianPatch($f, $cx, $cy, $half)
}

function Get-FullLuma { param([TmFrame]$f) return [TmFuzz]::FullLuma($f) }

function Get-RoiLuma {
    param([TmFrame]$f, [double]$x0, [double]$y0, [double]$x1, [double]$y1)
    $r = Get-RoiPx $x0 $y0 $x1 $y1
    return [TmFuzz]::MeanLuma($f, $r[0], $r[1], $r[2], $r[3])
}

function Test-FrameRendered {
    param([TmFrame]$f)
    $x0 = $script:RailW; $y0 = 102.0; $x1 = [double]$script:WW - 2.0; $y1 = [double]$script:WH - 2.0
    $r = Get-RoiPx $x0 $y0 $x1 $y1
    $l = [TmFuzz]::MeanLuma($f, $r[0], $r[1], $r[2], $r[3])
    $nb = [TmFuzz]::NonBgFraction($f, $r[0], $r[1], $r[2], $r[3], 25, 25, 25, 45)
    $ok = (($l -gt 9.0) -and ($nb -gt 0.002))
    return @{ ok = $ok; luma = [Math]::Round($l, 2); nonBg = [Math]::Round($nb, 4) }
}

function Get-ContentRoi {
    return @{ x0 = (Get-RailW); y0 = 102.0; x1 = ([double]$script:WW - 2.0); y1 = ([double]$script:WH - 2.0) }
}

function Get-PingMs { param([int]$Timeout = 1500) return [TmFuzz]::Ping($script:Hwnd, [uint32]$Timeout) }

# ============================================================================
# Input posting helpers (logical pt -> physical client px via live DPI scale)
# ============================================================================
function Post-Click {
    param([double]$x, [double]$y, [int]$SettleMs = 260)
    $px = Pt2Px $x; $py = Pt2Px $y
    [TmFuzz]::PostMove($script:Hwnd, $px, $py) | Out-Null
    Start-Sleep -Milliseconds 22
    [TmFuzz]::PostLButtonDown($script:Hwnd, $px, $py) | Out-Null
    Start-Sleep -Milliseconds 38
    [TmFuzz]::PostLButtonUp($script:Hwnd, $px, $py) | Out-Null
    if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }
}

function Post-RightClick {
    param([double]$x, [double]$y, [int]$SettleMs = 340)
    $px = Pt2Px $x; $py = Pt2Px $y
    [TmFuzz]::PostMove($script:Hwnd, $px, $py) | Out-Null
    Start-Sleep -Milliseconds 22
    [TmFuzz]::PostRButtonDown($script:Hwnd, $px, $py) | Out-Null
    Start-Sleep -Milliseconds 32
    [TmFuzz]::PostRButtonUp($script:Hwnd, $px, $py) | Out-Null
    if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }
}

function Post-DblClick {
    param([double]$x, [double]$y, [int]$SettleMs = 260)
    $px = Pt2Px $x; $py = Pt2Px $y
    [TmFuzz]::PostMove($script:Hwnd, $px, $py) | Out-Null
    Start-Sleep -Milliseconds 25
    [TmFuzz]::PostLButtonDblClk($script:Hwnd, $px, $py) | Out-Null
    if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }
}

function Park-Mouse {
    [TmFuzz]::PostMove($script:Hwnd, (Pt2Px 10.0), (Pt2Px 26.0)) | Out-Null
    Start-Sleep -Milliseconds 115
}

function Post-Key {
    param([int]$Vk, [int]$SettleMs = 80)
    [TmFuzz]::PostKeyDown($script:Hwnd, $Vk) | Out-Null
    Start-Sleep -Milliseconds 25
    [TmFuzz]::PostKeyUp($script:Hwnd, $Vk) | Out-Null
    if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }
}

function Post-Text {
    param([string]$Text, [int]$PerCharMs = 10)
    foreach ($ch in $Text.ToCharArray()) {
        [TmFuzz]::PostChar($script:Hwnd, [int]$ch) | Out-Null
        Start-Sleep -Milliseconds $PerCharMs
    }
}

function Post-WheelAt {
    param([double]$x, [double]$y, [int]$Notches, [int]$PerNotchDelayMs = 20)
    $px = Pt2Px $x; $py = Pt2Px $y
    [TmFuzz]::PostMove($script:Hwnd, $px, $py) | Out-Null
    Start-Sleep -Milliseconds 40
    $delta = -120
    if ($Notches -gt 0) { $delta = 120 }
    $n = [Math]::Abs($Notches)
    for ($i = 0; $i -lt $n; $i++) {
        [TmFuzz]::PostWheel($script:Hwnd, $px, $py, $delta) | Out-Null
        Start-Sleep -Milliseconds $PerNotchDelayMs
    }
}

# ============================================================================
# Capture helpers
# ============================================================================
function Capture-Main {
    param([int]$PreSettleMs = 0)
    if ($PreSettleMs -gt 0) { Start-Sleep -Milliseconds $PreSettleMs }
    [TmFuzz]::BringToTop($script:Hwnd) | Out-Null
    Start-Sleep -Milliseconds 62
    return [TmFuzz]::CaptureClient($script:Hwnd)
}

function Capture-Parked {
    param([int]$SettleMs = 110)
    Park-Mouse
    Start-Sleep -Milliseconds $SettleMs
    return (Capture-Main)
}

# ============================================================================
# Window / layout math helpers (logical pt, mirroring theme.blood / shell.blood)
# ============================================================================
# Exact shell.blood navigation centers: nav_y0 = TITLEBAR_H(52) + rail pad 4 + SH_NAV_H(36) + SH_NAV_TOP_GAP(6.6667) = 98.6667; row 36 + gap 4 => centers 116.6667 + 40*i
$script:NavY = @{ Processes = 116.6667; Performance = 156.6667; AppHistory = 196.6667; Startup = 236.6667; Users = 276.6667; Details = 316.6667; Services = 356.6667 }

function Click-NavTab {
    param([string]$Name, [int]$SettleMs = 380)
    $rw = Get-RailW
    $y = 118.0
    if ($Name -eq 'Settings') { $y = [double]$script:WH - 26.0 } else { $y = [double]$script:NavY[$Name] }
    Post-Click ($rw / 2.0) $y $SettleMs
}

function Click-Hamburger {
    param([int]$SettleMs = 380)
    $rw = Get-RailW
    Post-Click ($rw / 2.0) 74.0 $SettleMs
    $eff = $false
    if ($script:NavUserSet) { $eff = $script:NavOpen } else { $eff = ($script:WW -ge 1000) }
    $script:NavUserSet = $true
    $script:NavOpen = -not $eff
    Update-UiMetrics
}

function Get-SearchGeom {
    # Exact mirrors of theme.blood calc_search_w / calc_search_x:
    #   window 816 pt -> x = 254.667 pt, w = 276.0 pt; window 1202.667 pt -> x = 382.667 pt, w = 405.333 pt.
    $sw = ClampD (276.0 + ([double]$script:WW - 816.0) * 0.33448276) 230.0 440.0
    $sx = ClampD (254.66667 + ([double]$script:WW - 816.0) * 0.33103448) 40.0 620.0
    # Search box: SH_SEARCH_Y 9.3333, SH_SEARCH_H 32.6667 -> center y = 25.67. Clear button sits 6 pt from the right edge (24 pt wide).
    return @{ w = $sw; x = $sx; fieldX = ($sx + 70.0); fieldY = 25.67; clearX = ($sx + $sw - 18.0); clearY = 25.67 }
}

function Clear-SearchBox {
    param([int]$SettleMs = 340)
    $g = Get-SearchGeom
    Post-Click $g.clearX $g.clearY $SettleMs
}

function Set-SearchText {
    param([string]$Text, [int]$SettleMs = 430)
    $g = Get-SearchGeom
    Post-Click $g.fieldX $g.fieldY 150
    Post-Text $Text 12
    Start-Sleep -Milliseconds $SettleMs
}

function Get-CmdButtons {
    param([int]$Tab)
    # Card interior starts at TITLEBAR_H 52 + card seam 1.3333 = 53.3333; cmd bar is CMDBAR_H 48.6667 tall -> center 77.67.
    $y = 77.6667
    $defs = @()
    switch ($Tab) {
        0 { $defs = @(@('run', 'g', 'Run new task'), @('sep', 'l', ''), @('end', 'g', 'End task'), @('eff', 'g', 'Efficiency mode'), @('more', 'g', '')) }
        1 { $defs = @(@('run', 'g', 'Run new task'), @('more', 'g', '')) }
        2 { $defs = @(@('run', 'g', 'Run new task'), @('more', 'g', '')) }
        3 { $defs = @(@('run', 'g', 'Run new task'), @('sep', 'l', ''), @('en', 'g', 'Enable'), @('dis', 'g', 'Disable'), @('prop', 'g', 'Properties'), @('more', 'g', '')) }
        4 { $defs = @(@('run', 'g', 'Run new task'), @('sep', 'l', ''), @('disc', 'g', 'Disconnect'), @('manage', 'g', 'Manage user accounts'), @('more', 'g', '')) }
        5 { $defs = @(@('run', 'g', 'Run new task'), @('sep', 'l', ''), @('end', 'g', 'End task'), @('more', 'g', '')) }
        6 { $defs = @(@('run', 'g', 'Run new task'), @('sep', 'l', ''), @('start', 'g', 'Start'), @('stop', 'g', 'Stop'), @('restart', 'g', 'Restart'), @('open_ext', 'g', 'Open Services'), @('more', 'g', '')) }
        7 { $defs = @() }
    }
    $items = New-Object System.Collections.ArrayList
    # Processes pr_cmd_bar: right pad 15.3333, 2 px vline (1.3333). Table tabs draw_cmd_bar: right pad 12.0, 1 pt vline.
    $rightPad = 12.0
    $sepW = 1.0
    if ($Tab -eq 0) { $rightPad = 15.3333; $sepW = 1.3333 }
    foreach ($d in $defs) {
        $kind = [string]$d[1]
        $label = [string]$d[2]
        $w = 0.0
        if ($kind -eq 'l') { $w = $sepW }
        elseif ($label.Length -gt 0 -and $kind -eq 'g') { $w = 20.0 + 16.0 + 7.0 + [TmFuzz]::TextWidth($label, 12.5, $false) }
        elseif ($kind -eq 'g') { $w = 36.0 }
        else { $w = 20.0 + [TmFuzz]::TextWidth($label, 12.5, $false) }
        [void]$items.Add(@{ name = [string]$d[0]; w = $w; x0 = 0.0; x1 = 0.0 })
    }
    # Card right seam (1.3333) sits outside the cmd bar content.
    $cursor = [double]$script:WW - 1.3333 - $rightPad
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $items[$i].x1 = $cursor
        $items[$i].x0 = $cursor - [double]$items[$i].w
        $cursor = [double]$items[$i].x0 - 4.0
    }
    $map = @{}
    foreach ($it in $items) {
        $map[[string]$it.name] = @{ cx = (([double]$it.x0 + [double]$it.x1) / 2.0); cy = $y; x0 = [double]$it.x0; x1 = [double]$it.x1 }
    }
    return $map
}

function Get-MenuPanel {
    param([double]$RawX, [double]$RawY, [double]$Mw, [double]$Mh, [double]$Ww, [double]$Wh)
    $hiX = $Ww - $Mw - 8.0
    if ($hiX -lt 8.0) { $hiX = 8.0 }
    $hiY = $Wh - $Mh - 8.0
    if ($hiY -lt 8.0) { $hiY = 8.0 }
    $mx = ClampD $RawX 8.0 $hiX
    $my = ClampD $RawY 8.0 $hiY
    return @{ x = $mx; y = $my }
}

function Get-SettingsMetrics {
    # Exact mirror of settings.blood draw_settings() block flow (logical pt).
    # Constants: SET_CMD_BAR_H=50, TITLEBAR_H=52, CMDBAR_H=48.6667, set_view_top()=52+1.3333+48.6667+1=103.0;
    # SET_SCROLL_PAD_TOP=18, SET_SCROLL_PAD_BOTTOM=28, SET_SEC_GAP=12, SET_HDR_H=24, SET_CARD_GAP=4,
    # SET_CARD_PADX=16, SET_CARD_PADY=10, SET_CARD_TITLE_H=20, SET_CARD_ROW_GAP=2, SET_ROW_H=30, SET_CHECK_H=30,
    # SET_DD_W=160, SET_ABOUT_T_H=22, SET_ABOUT_L_H=17, SET_ABOUT_BTN_H=32.
    $rw = Get-RailW
    $ww = [double]$script:WW
    $wh = [double]$script:WH
    $cw0 = MaxD 300.0 ($ww - $rw)             # card_w()
    $padX = 28.0
    if ($cw0 -lt 680.0) { $padX = 16.0 }      # set_pad_x()
    $avail = $cw0 - 2.0 * $padX
    $cap = 780.0
    if ($cw0 -gt 1000.0) { $cap = 920.0 }
    $cw = ClampD $avail 200.0 $cap            # set_content_w()
    $cardX = $rw + 1.3333 + $padX             # set_card_x()
    $xh = $cardX + $cw - 16.0 - 160.0         # set_dd_x()
    $viewTop = 52.0 + 1.3333 + 48.6667 + 1.0  # set_view_top() = 103.0
    $hDdCard = 10.0 * 2.0 + 30.0              # 50
    $hWin = 10.0 * 2.0 + 20.0 + 3.0 * 30.0 + 3.0 * 2.0             # 136
    $hOther = 10.0 * 2.0 + 20.0 + 8.0 * 30.0 + 8.0 * 2.0           # 296
    $hAbout = 10.0 * 2.0 + 22.0 + 3.0 * 17.0 + 32.0 + 4.0 * 2.0    # 133
    $y0 = 18.0
    $y1 = $y0 + 24.0 + 4.0                    # 46  Default start page card
    $y2 = $y1 + $hDdCard + 4.0                # 100 Real-time update speed card
    $y3 = $y2 + $hDdCard + 12.0               # 162 Window management header
    $y4 = $y3 + 24.0 + 4.0                    # 190 Window behavior card
    $y5 = $y4 + $hWin + 12.0                  # 338 Other options header
    $y6 = $y5 + 24.0 + 4.0                    # 366 Process list & Performance options card
    $y7 = $y6 + $hOther + 12.0                # 674 About Task Manager header
    $y8 = $y7 + 24.0 + 4.0                    # 702 About card
    $totalH = $y8 + $hAbout + 28.0            # 863
    $cardH = MaxD 200.0 ($wh - 52.0)          # card_h()
    $viewH = $cardH - 50.0 - 2.3333           # set_view_h()
    if ($viewH -lt 0.0) { $viewH = 0.0 }
    $maxScroll = MaxD 0.0 ($totalH - $viewH)
    # Card top at scroll=0: y_abs = set_view_top() + blk_y; interactive rows start at y_abs + SET_CARD_PADY.
    $startRowY = $viewTop + $y1 + 10.0 + 15.0      # 174 (row 159..189)
    $speedRowY = $viewTop + $y2 + 10.0 + 15.0      # 228 (row 213..243)
    $winCb0 = $viewTop + $y4 + 10.0 + 20.0 + 2.0   # 325
    $cbTopY = $winCb0 + 15.0                       # 340 Always on top
    $cbMinUseY = $cbTopY + 32.0                    # 372 Minimize on use
    $cbHideMinY = $cbMinUseY + 32.0                # 404 Hide when minimized
    $otherCb0 = $viewTop + $y6 + 10.0 + 20.0 + 2.0 # 501
    $cbGroupY = $otherCb0 + 15.0                   # 516 Group by type
    $cbHistY = $cbGroupY + 32.0                    # 548 Show history for all processes
    $cbUserY = $cbHistY + 32.0                     # 580 Show full account name
    $cbMemY = $cbUserY + 32.0                      # 612 Memory resource values
    $cbDiskY = $cbMemY + 32.0                      # 644 Disk resource values
    $cbNetY = $cbDiskY + 32.0                      # 676 Network resource values
    $cbLogicalY = $cbNetY + 32.0                   # 708 Show logical processors on CPU graph
    $cbKernelY = $cbLogicalY + 32.0                # 740 Show kernel times on CPU graph
    $rowX = $cardX + $cw / 2.0
    return @{
        rw = $rw; cw = $cw; cardX = $cardX; rowX = $rowX; ddX = ($xh + 80.0); xh = $xh
        startRowY = $startRowY; speedRowY = $speedRowY
        cbTopY = $cbTopY; cbMinUseY = $cbMinUseY; cbHideMinY = $cbHideMinY
        cbGroupY = $cbGroupY; cbHistY = $cbHistY; cbUserY = $cbUserY
        cbMemY = $cbMemY; cbDiskY = $cbDiskY; cbNetY = $cbNetY
        cbValsY = $cbMemY; cbLogicalY = $cbLogicalY; cbKernelY = $cbKernelY
        contentBottom = $totalH; maxScroll = $maxScroll; viewTop = $viewTop
    }
}

function Reset-SettingsScroll {
    param([switch]$ToBottom)
    $m = Get-SettingsMetrics
    $px = $m.rw + 300.0
    $py = 400.0
    # NOTE: tm_win.c accumulates WM_MOUSEWHEEL zDelta directly; main.blood maps rows = -delta/40 and
    # settings_scroll += rows*40, so positive Notches (delta +120) scroll UP toward the top and
    # negative Notches (delta -120) scroll DOWN toward the bottom.
    if ($ToBottom) {
        Post-WheelAt $px $py -16 18
        Start-Sleep -Milliseconds 1200
    } else {
        Post-WheelAt $px $py 16 18
        Start-Sleep -Milliseconds 900
    }
}

function Open-SettingsTop {
    Click-NavTab 'Settings' 400
    Reset-SettingsScroll
    return (Get-SettingsMetrics)
}

function Get-SettingsSpeedMenuPos {
    $m = Get-SettingsMetrics
    $anchorX = $m.xh
    $anchorY = ($m.speedRowY - 15.0) + 30.0 + 4.0   # y_a_speed = dd row top + SET_ROW_H 30 + 4 = 247
    $pm = Get-MenuPanel $anchorX $anchorY 152.0 120.0 ([double]$script:WW) ([double]$script:WH)
    # Menu panel pad 4, item height 28: item centers = my + 4 + 14 + 28*i
    return @{ mx = $pm.x; my = $pm.y; x = ($pm.x + 76.0); itemHigh = ($pm.y + 18.0); itemNormal = ($pm.y + 46.0); itemLow = ($pm.y + 74.0); itemPaused = ($pm.y + 102.0) }
}

function Get-SettingsStartMenuPos {
    $m = Get-SettingsMetrics
    $anchorX = $m.xh
    $anchorY = ($m.startRowY - 15.0) + 30.0 + 4.0   # y_a_start = dd row top + SET_ROW_H 30 + 4 = 193
    $pm = Get-MenuPanel $anchorX $anchorY 188.0 204.0 ([double]$script:WW) ([double]$script:WH)
    return @{
        mx = $pm.x; my = $pm.y; x = ($pm.x + 94.0)
        itemProcesses = ($pm.y + 18.0); itemPerf = ($pm.y + 46.0); itemAppHist = ($pm.y + 74.0)
        itemStartup = ($pm.y + 102.0); itemUsers = ($pm.y + 130.0); itemDetails = ($pm.y + 158.0); itemServices = ($pm.y + 186.0)
    }
}

function Set-UpdateSpeed {
    param([string]$Label)
    Click-NavTab 'Settings' 400
    Reset-SettingsScroll
    $m = Get-SettingsMetrics
    Post-Click $m.ddX $m.speedRowY 330
    $mp = Get-SettingsSpeedMenuPos
    $iy = $mp.itemNormal
    if ($Label -eq 'High') { $iy = $mp.itemHigh }
    elseif ($Label -eq 'Low') { $iy = $mp.itemLow }
    elseif ($Label -eq 'Paused') { $iy = $mp.itemPaused }
    Post-Click $mp.x $iy 450
    return (Get-PingMs)
}

# ---- Modal layout helpers ----
function Get-RunTaskLayout {
    param([double]$Ww, [double]$Wh)
    # Exact overlays.blood ov_modal_run(): w=440, body_h=202, OV_FOOT_H=61.
    # NOTE: the ui Col ignores align: .Center, so modals render flush-left at x=0 (see int_modal_run.png).
    $W = 440.0
    $bodyH = 202.0
    $H = $bodyH + 61.0                 # 263
    $left = ($Ww - $W) / 2.0
    $top = ($Wh - $H) / 2.0            # 243.5 at wh=750
    # body pad top 20 + tr 28 + gap 12 + sub 40 + gap 12 + orow 32 (field center +16) = top + 128
    $fieldY = $top + 20.0 + 28.0 + 12.0 + 40.0 + 12.0 + 16.0
    # footer: btn_y = top + body_h + 15; button height 32 => center + 16
    $footerY = $top + $bodyH + 15.0 + 16.0
    $cancelX = $left + $W - 20.0 - 46.0   # Cancel center = left + w - 66 = 374
    $okX = $left + $W - 166.0             # OK center = left + w - 166 = 274
    return @{ W = $W; H = $H; left = $left; top = $top; right = ($left + $W); bottom = ($top + $H); bodyH = $bodyH; fieldX = ($left + $W / 2.0); fieldY = $fieldY; cancelX = $cancelX; okX = $okX; footerY = $footerY }
}

function Get-EndModalLayout {
    param([double]$Ww, [double]$Wh, [bool]$IsTree, [bool]$HasName)
    # Exact overlays.blood ov_modal_end(): w=420, flush-left at x=0.
    $W = 420.0
    $warnH = 40.0; if ($IsTree) { $warnH = 60.0 }
    $nameH = 0.0; if ($HasName) { $nameH = 22.0 }
    $gapsH = 10.0; if ($HasName) { $gapsH = 20.0 }
    $bodyH = 40.0 + 28.0 + $nameH + $warnH + $gapsH
    $H = $bodyH + 61.0
    $left = ($Ww - $W) / 2.0
    $top = ($Wh - $H) / 2.0
    $footerY = $top + $bodyH + 15.0 + 16.0
    return @{ W = $W; H = $H; left = $left; top = $top; right = ($left + $W); bottom = ($top + $H); bodyH = $bodyH; cancelX = ($left + $W - 66.0); primaryX = ($left + $W - 166.0); footerY = $footerY }
}

function Get-AffinityLayout {
    param([double]$Ww, [double]$Wh, [int]$N)
    # Exact overlays.blood ov_modal_affinity(): w=400, cols=4, row_h 28 (22 when N>32),
    # body_h=128+grid_h, OV_FOOT_H=61.
    $W = 400.0
    $cols = 4
    $rows = [int][Math]::Ceiling([double]$N / [double]$cols)
    $rowH = 28.0
    if ($N -gt 32) { $rowH = 22.0 }
    $visRows = $rows
    if ($visRows -gt 12) { $visRows = 12 }
    $gridH = [double]$visRows * $rowH
    $bodyH = 128.0 + $gridH
    $H = $bodyH + 61.0
    $left = ($Ww - $W) / 2.0
    $top = ($Wh - $H) / 2.0
    # body pad top 20 + tr 28 + gap 6 + sr 18 + gap 6 + all-check 28 + gap 6 = top + 112 = grid row 0 top
    $gridTop = $top + 20.0 + 28.0 + 6.0 + 18.0 + 6.0 + 28.0 + 6.0
    # CPU 0 cell: x 24..109 (85 wide); checkbox visual 16x16 at cell x 24..40 => center x=32
    $cancelLeft = $left + $W - 20.0 - 112.0
    return @{
        W = $W; H = $H; left = $left; top = $top; right = ($left + $W); bottom = ($top + $H); bodyH = $bodyH
        cpu0X = ($left + 24.0 + 8.0); cpu0Y = ($gridTop + ($rowH / 2.0))
        cellX0 = ($left + 24.0); cellW = 85.0; colStep = 89.0; rowH = $rowH
        gridH = $gridH; affTop = $gridTop
        cancelX = ($cancelLeft + 56.0); okX = ($cancelLeft - 8.0 - 112.0 + 56.0)
        footerY = ($top + $bodyH + 15.0 + 16.0)
    }
}

function Get-SelectColsLayout {
    param([double]$Ww, [double]$Wh)
    # Exact overlays.blood ov_modal_cols(): w=480, row_h=24 (2 cols x 10 rows), grid_h=240,
    # body_h=300, OV_FOOT_H=61. Left column = cols 0..9, right column = cols 10..19.
    $W = 480.0
    $bodyH = 300.0
    $H = $bodyH + 61.0
    $left = ($Ww - $W) / 2.0
    $top = ($Wh - $H) / 2.0
    # body pad top 12 + tr 24 + gap 2 + sr 16 + gap 2 = top + 56 = grid row 0 top; row 24 + gap 0 = 24 pitch
    $gridTop = $top + 12.0 + 24.0 + 2.0 + 16.0 + 2.0
    $resetLeft = $left + 20.0
    $cancelLeft = $left + $W - 20.0 - 112.0
    $okLeft = $cancelLeft - 8.0 - 112.0
    return @{
        W = $W; H = $H; left = $left; top = $top; right = ($left + $W); bottom = ($top + $H); bodyH = $bodyH
        rowX = ($left + 24.0 + 8.0); firstRowY = ($gridTop + 12.0); rowStep = 24.0
        leftCellX0 = ($left + 24.0); leftCellW = 210.0
        rightCellX0 = ($left + 24.0 + 210.0 + 12.0); rightCellW = 210.0
        resetX = ($resetLeft + 56.0); okX = ($okLeft + 56.0); cancelX = ($cancelLeft + 56.0)
        footerY = ($top + $bodyH + 15.0 + 16.0)
    }
}

function Get-DetailMenuPos {
    param([double]$Rx, [double]$Ry, [double]$Ww, [double]$Wh)
    # Exact overlays.blood ov_menu_detail(): w=276, 14 items + 3 dividers => h=8 + 14*28 + 3*7 = 421; panel pad 4.
    $mw = 276.0
    $mh = 4.0 * 2.0 + 14.0 * 28.0 + 3.0 * 7.0
    $mx = ClampD $Rx 8.0 (MaxD 8.0 ($Ww - $mw - 8.0))
    $my = ClampD $Ry 8.0 (MaxD 8.0 ($Wh - $mh - 8.0))
    $subW = 176.0
    $subH = 4.0 * 2.0 + 6.0 * 28.0
    $subXRight = $mx + $mw - 2.0
    $subXRaw = $subXRight
    if (($subXRight + $subW) -gt ($Ww - 8.0)) { $subXRaw = $mx - $subW + 2.0 }
    $sx = ClampD $subXRaw 8.0 (MaxD 8.0 ($Ww - $subW - 8.0))
    # DetailRow items: End task(0) End process tree(28) Restart(56) Efficiency mode(84) | div d1(112,7) |
    # Set priority(119) Set affinity(147) Analyze wait chain(175) | div d2(203,7) | Suspend(210) Resume(238) |
    # div d3(266,7) | Create memory dump(273) Go to service(s)(301) Open file location(329) Search online(357) Properties(385)
    # The submenu y anchor is computed after d1, so item_y=119: sub_y = my + OV_PANEL_PAD 4 + 119.
    $sy = ClampD ($my + 4.0 + 119.0) 8.0 (MaxD 8.0 ($Wh - $subH - 8.0))
    return @{
        x = $mx; y = $my; w = $mw; h = $mh
        setPriorityX = ($mx + 100.0); setPriorityY = ($my + 4.0 + 119.0 + 14.0)
        setAffinityX = ($mx + 100.0); setAffinityY = ($my + 4.0 + 147.0 + 14.0)
        subX = $sx; subY = $sy; subW = $subW; subH = $subH
        belowNormalX = ($sx + 88.0); belowNormalY = ($sy + 4.0 + 4.0 * 28.0 + 14.0)
        priority = @{ x = $sx; y = $sy; w = $subW; h = $subH }
    }
}

# ---- Table header centers ----
function Get-DetailsCols {
    param([int]$Mask)
    $rw = Get-RailW
    $cw = MaxD 300.0 ([double]$script:WW - $rw)
    # Exact tables.blood tbl_detail_base_w(): 144,50,100,80,40,80,60,260,88,64,68,260
    $base = @(144.0, 50.0, 100.0, 80.0, 40.0, 80.0, 60.0, 260.0, 88.0, 64.0, 68.0, 260.0)
    $labels = @('Name', 'PID', 'Status', 'User name', 'CPU', 'Memory (active pri...)', 'Architecture', 'Description', 'Base priority', 'Threads', 'Handles', 'Command line')
    $other = 0.0
    for ($c = 0; $c -lt 12; $c++) {
        if ($c -ne 7 -and ((($Mask -shr $c) -band 1) -ne 0)) { $other += $base[$c] }
    }
    $hasAfter = (($Mask -band 0xF00) -ne 0)
    $descW = 260.0
    if (((($Mask -shr 7) -band 1) -ne 0) -and (-not $hasAfter)) {
        $rem = $cw - 20.0 - $other
        if ($rem -lt 120.0) { $descW = 120.0 } elseif ($rem -gt 520.0) { $descW = 520.0 } else { $descW = $rem }
    }
    $cols = New-Object System.Collections.ArrayList
    $x = 0.0
    for ($c = 0; $c -lt 12; $c++) {
        if ((($Mask -shr $c) -band 1) -ne 0) {
            $w = $base[$c]
            if ($c -eq 7) { $w = $descW }
            [void]$cols.Add(@{ name = $labels[$c]; x0 = $x; w = $w })
            $x += $w
        }
    }
    return $cols
}

function Get-HeaderCenters {
    param([int]$Tab)
    $rw = Get-RailW
    # Card interior starts one seam (1.3333) right of the rail (shell.blood card pad left).
    $cardX = $rw + 1.3333
    $map = @{}
    $y = 0.0
    $cols = @()
    switch ($Tab) {
        # Content base = TITLEBAR_H 52 + card seam 1.3333 + CMDBAR_H 48.6667 + cmdbar divider 1.3333 = 103.3333.
        # Processes: PROC_HDR_H 51.3333 -> header 103.3333..154.6667 (center 129.0); first row 156.0, section header 38.6667, row 28.0.
        # Columns from processes.blood PR_C_* + PR_VLINE 1.3333: 234.0 | 120.0 | 72.6667 x4.
        0 { $y = 129.0; $cols = @(@('Name', 0.0, 234.0), @('Status', 234.0, 120.0), @('CPU', 354.0, 72.6667), @('Memory', 426.6667, 72.6667), @('Disk', 499.3334, 72.6667), @('Network', 572.0, 72.6667)) }
        # App history: AH sub 59.3333 + TBL_HDR_H 36 -> header 162.6667..198.6667 (center 180.67); first row 200.0. Cols 198.0 | 106.667 x3.
        2 { $y = 180.67; $cols = @(@('Name', 0.0, 198.0), @('CPU time', 198.0, 106.667), @('Network', 304.667, 106.667), @('Notifications', 411.334, 106.667)) }
        # Startup: BIOS sub 48.667 + TBL_HDR_H 36 -> header 152.0..188.0 (center 170.0); first row 189.3333. Cols 214.667 | 150 | 100 | 100.
        3 { $y = 170.0; $cols = @(@('Name', 0.0, 214.667), @('Publisher', 214.667, 150.0), @('Status', 364.667, 100.0), @('Startup impact', 464.667, 100.0)) }
        # Users: TBL_USERS_HDR_H 51.333 -> header 103.3333..154.6667 (center 129.0); first row 156.0. Cols 214.67 | 119.66 | 72.67 x4.
        4 { $y = 129.0; $cols = @(@('User', 0.0, 214.67), @('Status', 214.67, 119.66), @('CPU', 334.33, 72.67), @('Memory', 407.0, 72.67), @('Disk', 479.67, 72.67), @('Network', 552.34, 72.67)) }
        # Details: COMPACT_HDR_H 21.3333 -> header 103.3333..124.6667 (center 114.0); first row 124.6667, row height 19.3333.
        5 {
            $y = 114.0
            $dc = Get-DetailsCols 255
            foreach ($c in $dc) { $map[[string]$c.name] = @{ x = ($cardX + [double]$c.x0 + ([double]$c.w / 2.0)); y = $y; x0 = ($cardX + [double]$c.x0); x1 = ($cardX + [double]$c.x0 + [double]$c.w) } }
            return $map
        }
        # Services: header 103.3333..126.6667 (center 115.0); first row 126.6667, row height 21.3333. Cols 179.67 | 50 | desc_w | 100 | 100.
        6 {
            $y = 115.0
            $cw6 = MaxD 300.0 ([double]$script:WW - $rw)
            $desc6 = MaxD 140.0 ($cw6 - 20.0 - 429.67)
            $cols = @(@('Name', 0.0, 179.67), @('PID', 179.67, 50.0), @('Description', 229.67, $desc6), @('Status', (229.67 + $desc6), 100.0), @('Group', (329.67 + $desc6), 100.0))
        }
    }
    foreach ($c in $cols) {
        $map[[string]$c[0]] = @{ x = ($cardX + [double]$c[1] + ([double]$c[2] / 2.0)); y = $y; x0 = ($cardX + [double]$c[1]); x1 = ($cardX + [double]$c[1] + [double]$c[2]) }
    }
    return $map
}

# ============================================================================
# Process / environment helpers (only ever touch processes spawned by us)
# ============================================================================
function Clear-TmEnv {
    foreach ($n in @('TASKMGR_ALLOW_MULTI', 'TASKMGR_POS', 'TASKMGR_SIZE', 'TASKMGR_TAB', 'TASKMGR_SUB', 'TASKMGR_NAV', 'TASKMGR_OPAQUE')) {
        Remove-Item ('Env:' + $n) -ErrorAction SilentlyContinue
    }
}

function Find-WindowForPid {
    param([int]$ProcessId, [int]$TimeoutMs = 10000)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $h = [TmFuzz]::FindWindowForPid([uint32]$ProcessId)
        if ($h -ne [IntPtr]::Zero) { return $h }
        Start-Sleep -Milliseconds 25
    }
    return [IntPtr]::Zero
}

function Stop-DummyProc {
    param($Entry)
    try {
        $p = Get-Process -Id ([int]$Entry.Id) -ErrorAction SilentlyContinue
        if ($null -ne $p) {
            $nm = $p.ProcessName.ToLowerInvariant()
            $want = ([string]$Entry.Name).ToLowerInvariant()
            if ($nm -eq $want -or $nm -eq 'ping' -or $nm -eq 'cmd') {
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            }
        }
    } catch { }
}

function Stop-AllDummyProcs {
    foreach ($d in $script:DummyProcs) { Stop-DummyProc $d }
}

function Stop-AllSpawnedTaskMgrs {
    foreach ($sp in $script:SpawnedPids) {
        try {
            $p = Get-Process -Id ([int]$sp) -ErrorAction SilentlyContinue
            if ($null -ne $p) {
                if ($p.ProcessName.ToLowerInvariant() -eq $script:ExeBaseName.ToLowerInvariant()) {
                    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                }
            }
        } catch { }
    }
}

# ============================================================================
# Report writer & scorecard (defined before the try block so finally can always call them)
# ============================================================================
function Write-Report {
    $passed = 0; $failed = 0; $warned = 0
    foreach ($r in $script:Results) {
        if ($r.status -eq 'FAIL') { $failed++ } else { $passed++; if ($r.status -eq 'WARN') { $warned++ } }
    }
    $total = $script:Results.Count
    $endTime = Get-Date
    $report = [ordered]@{
        tool = 'e2e_fuzz_blade.ps1'
        exe = $script:Exe
        host = $env:COMPUTERNAME
        startedAt = $script:StartTime.ToString('o')
        finishedAt = $endTime.ToString('o')
        durationMs = [Math]::Round(($endTime - $script:StartTime).TotalMilliseconds, 1)
        seed = $script:Seed
        fuzzSteps = $script:FuzzSteps
        dpi = $script:Dpi
        scale = $script:Scale
        logicalCpuCount = $script:LogicalCpu
        summary = [ordered]@{ total = $total; passed = $passed; failed = $failed; warned = $warned }
        leak = $script:LeakReport
        fuzz = $script:FuzzReport
        tests = @($script:Results)
    }
    $jsonPath = Join-Path $script:OutDir 'fuzz_report.json'
    try {
        $json = ConvertTo-Json -InputObject $report -Depth 12
        Set-Content -Path $jsonPath -Value $json -Encoding UTF8
    } catch {
        Write-Host ('Failed to write fuzz_report.json: ' + $_.Exception.Message) -ForegroundColor Red
    }
    $script:Summary = @{ total = $total; passed = $passed; failed = $failed; warned = $warned; json = $jsonPath }
}

function Print-Scorecard {
    $s = $script:Summary
    Write-Host ''
    Write-Host ('==================== BLOOD TASK MANAGER E2E FUZZ SCORECARD (' + $env:COMPUTERNAME + ') ====================') -ForegroundColor Cyan
    Write-Host ("{0,-4} {1,-6} {2,-46} {3,9}  {4}" -f '#', 'STATUS', 'TEST', 'LAT ms', 'DETAIL') -ForegroundColor DarkGray
    $idx = 0
    foreach ($r in $script:Results) {
        $idx++
        $col = 'Green'
        if ($r.status -eq 'FAIL') { $col = 'Red' } elseif ($r.status -eq 'WARN') { $col = 'Yellow' }
        $det = [string]$r.detail
        if ($det.Length -gt 130) { $det = $det.Substring(0, 130) + '...' }
        Write-Host ("{0,-4} {1,-6} {2,-46} {3,9}  {4}" -f $idx, $r.status, $r.name, $r.latencyMs, $det) -ForegroundColor $col
    }
    Write-Host ''
    if (($script:LeakReport.Count -gt 0) -and $script:LeakReport.Contains('deltas')) {
        $d = $script:LeakReport.deltas; $b = $script:LeakReport.baseline; $p = $script:LeakReport.postFuzz
        Write-Host ("LEAK DELTAS  GDI {0}->{1} (d {2})  USER {3}->{4} (d {5})  Handles {6}->{7} (d {8})  WS {9}->{10} MB (d {11} MB)" -f $b.gdi, $p.gdi, $d.gdi, $b.user, $p.user, $d.user, $b.handles, $p.handles, $d.handles, $b.workingSetMB, $p.workingSetMB, $d.workingSetMB) -ForegroundColor Gray
    }
    $sumColor = 'Green'
    if ($s.failed -gt 0) { $sumColor = 'Red' }
    Write-Host ("SUMMARY  PASSED / TOTAL = {0} / {1}    FAILED = {2}    WARN = {3}    REPORT = {4}" -f $s.passed, $s.total, $s.failed, $s.warned, $s.json) -ForegroundColor $sumColor
    Write-Host ''
}

# ============================================================================
# Main test body
# ============================================================================
$script:LogicalCpu = [TmFuzz]::LogicalCpuCount()
if ($script:LogicalCpu -lt 1) { $script:LogicalCpu = 1 }

try {
    Write-Log ("=== Blood Task Manager E2E fuzz suite (blade) | exe={0} | seed={1} | steps={2} | CPU logical={3} ===" -f $script:Exe, $script:Seed, $script:FuzzSteps, $script:LogicalCpu) 'Cyan'

    # ========================================================================
    # PHASE 1: Single-instance & CLI/env startup checks
    # ========================================================================
    Write-Log '== Phase 1: Single-instance & CLI/env startup checks ==' 'Cyan'
    Clear-TmEnv
    $preExisting = @(Get-Process -Name $script:ExeBaseName -ErrorAction SilentlyContinue)
    if ($preExisting.Count -gt 0) {
        $pids = ($preExisting | ForEach-Object { $_.Id }) -join ','
        Add-Fail 'startup.noPreexistingInstance' ("pre-existing {0} PID(s)={1}; cannot validate single-instance cleanly" -f $script:ExeBaseName, $pids) 0 -NoShot
        throw ("pre-existing instance of {0} is running (PID {1}); aborting" -f $script:ExeBaseName, $pids)
    }

    # Instance A: main test window, no TASKMGR_ALLOW_MULTI, explicit POS/SIZE
    $env:TASKMGR_POS = '100,40'
    $env:TASKMGR_SIZE = '1500x1125'
    $swA = [System.Diagnostics.Stopwatch]::StartNew()
    $script:ProcA = Start-Process -FilePath $script:Exe -PassThru
    [void]$script:SpawnedPids.Add($script:ProcA.Id)
    Clear-TmEnv
    $hA = Find-WindowForPid $script:ProcA.Id 10000
    $swA.Stop()
    if ($hA -eq [IntPtr]::Zero) {
        throw ("Instance A main window not found (exited={0})" -f $script:ProcA.HasExited)
    }
    $script:Hwnd = $hA
    $script:PidA = $script:ProcA.Id
    Start-Sleep -Milliseconds 1600
    Update-UiMetrics
    [TmFuzz]::ShowWindow($script:Hwnd, 5) | Out-Null
    [TmFuzz]::BringToTop($script:Hwnd) | Out-Null
    [TmFuzz]::SetForegroundWindow($script:Hwnd) | Out-Null
    Start-Sleep -Milliseconds 260
    $wrA = [TmFuzz]::WindowRect($script:Hwnd)
    $titleA = [TmFuzz]::WindowTitle($script:Hwnd)
    $clsA = [TmFuzz]::WindowClass($script:Hwnd)
    $geomOk = ([Math]::Abs($wrA[0] - 100) -le 2) -and ([Math]::Abs($wrA[1] - 40) -le 2) -and ([Math]::Abs(($wrA[2] - $wrA[0]) - 1500) -le 2) -and ([Math]::Abs(($wrA[3] - $wrA[1]) - 1125) -le 2)
    $aliveA = (-not $script:ProcA.HasExited)
    $fA = Capture-Main
    $rendA = Test-FrameRendered $fA
    $pA0 = Get-PingMs 1500
    if ($aliveA -and $geomOk -and ($titleA -eq 'Task Manager') -and ($clsA -eq 'BloodUiWindowClass') -and $rendA.ok -and ($pA0 -ge 0)) {
        Add-Pass 'startup.launchInstanceA' ("title='{0}' class={1} dpi={2} scale={3:F2} rect=({4},{5}) {6}x{7} logical={8}x{9} launch={10}ms luma={11}" -f $titleA, $clsA, $script:Dpi, $script:Scale, $wrA[0], $wrA[1], ($wrA[2] - $wrA[0]), ($wrA[3] - $wrA[1]), $script:WW, $script:WH, $swA.ElapsedMilliseconds, $rendA.luma) $pA0
    } else {
        Add-Fail 'startup.launchInstanceA' ("alive={0} geomOk={1} title='{2}' class={3} dpi={4} rect=({5},{6},{7},{8}) logical={9}x{10} rendered={11} luma={12} ping={13}" -f $aliveA, $geomOk, $titleA, $clsA, $script:Dpi, $wrA[0], $wrA[1], $wrA[2], $wrA[3], $script:WW, $script:WH, $rendA.ok, $rendA.luma, $pA0) $pA0
    }

    # Instance B: without TASKMGR_ALLOW_MULTI -> must exit 0 within 2000 ms, A must stay alive
    Clear-TmEnv
    $swB = [System.Diagnostics.Stopwatch]::StartNew()
    $procB = Start-Process -FilePath $script:Exe -PassThru
    [void]$script:SpawnedPids.Add($procB.Id)
    $bExited = $procB.WaitForExit(2800)
    $swB.Stop()
    $bElapsed = [double]$swB.ElapsedMilliseconds
    $bCode = $null
    if ($bExited) { try { $bCode = $procB.ExitCode } catch { } }
    if (-not $bExited) { try { $procB.Kill() } catch { } }
    try { $script:ProcA.Refresh() } catch { }
    $aAliveAfterB = (-not $script:ProcA.HasExited)
    $pAfterB = Get-PingMs 1500
    $okB = $bExited -and ($bElapsed -le 2000.0) -and ($bCode -eq 0) -and $aAliveAfterB -and ($pAfterB -ge 0) -and [TmFuzz]::IsWindow($script:Hwnd)
    if ($okB) {
        Add-Pass 'startup.singleInstance' ("instance B exited code={0} in {1}ms (<=2000ms); instance A alive ping={2}ms" -f $bCode, $bElapsed, $pAfterB) $pAfterB
    } else {
        Add-Fail 'startup.singleInstance' ("exited={0} elapsed={1}ms code={2} A_alive={3} A_ping={4}" -f $bExited, $bElapsed, $bCode, $aAliveAfterB, $pAfterB) $pAfterB
    }

    # Instance C: TASKMGR_ALLOW_MULTI=1, TASKMGR_TAB=5, TASKMGR_NAV=0 -> opens, responds, closes cleanly via WM_CLOSE
    Clear-TmEnv
    $env:TASKMGR_ALLOW_MULTI = '1'
    $env:TASKMGR_TAB = '5'
    $env:TASKMGR_NAV = '0'
    $env:TASKMGR_POS = '100,40'
    $env:TASKMGR_SIZE = '1500x1125'
    $procC = Start-Process -FilePath $script:Exe -PassThru
    [void]$script:SpawnedPids.Add($procC.Id)
    Clear-TmEnv
    $hC = Find-WindowForPid $procC.Id 9000
    $okC = $false
    $detailC = 'window not found'
    if ($hC -ne [IntPtr]::Zero) {
        Start-Sleep -Milliseconds 1300
        $aliveC = (-not $procC.HasExited)
        $pC = [TmFuzz]::Ping($hC, 1500)
        [TmFuzz]::BringToTop($hC) | Out-Null
        [TmFuzz]::SetForegroundWindow($hC) | Out-Null
        Start-Sleep -Milliseconds 170
        $fC = [TmFuzz]::CaptureClient($hC)
        $medC = [TmFuzz]::MedianPatch($fC, (Pt2Px 200.0), (Pt2Px 300.0), [int][Math]::Round(6.0 * $script:Scale))
        $navCollapsed = ($medC[0] -le 29.0) -and ([Math]::Abs($medC[0] - 25.0) -le 5.0) -and ($medC[1] -le 29.0) -and ($medC[2] -le 29.0)
        $lumaC = [TmFuzz]::FullLuma($fC)
        [TmFuzz]::PostMessageW($hC, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
        $swC = [System.Diagnostics.Stopwatch]::StartNew()
        $cExited = $procC.WaitForExit(3500)
        $swC.Stop()
        $cCode = $null
        if ($cExited) { try { $cCode = $procC.ExitCode } catch { } }
        if (-not $cExited) { try { $procC.Kill() } catch { } }
        $okC = $aliveC -and ($pC -ge 0) -and ($lumaC -gt 8.0) -and $cExited -and ($cCode -eq 0)
        $detailC = ("TAB=5 NAV=0 ALLOW_MULTI=1: alive={0} ping={1}ms luma={2:F1} navPx=({3:F0},{4:F0},{5:F0}) collapsedPx={6}; WM_CLOSE exited={7} in {8}ms code={9}" -f $aliveC, $pC, $lumaC, $medC[0], $medC[1], $medC[2], $navCollapsed, $cExited, $swC.ElapsedMilliseconds, $cCode)
    }
    if ($okC -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'startup.instanceC.envAndClose' $detailC 0
    } else {
        Add-Fail 'startup.instanceC.envAndClose' ($detailC + (" A_alive={0}" -f (-not $script:ProcA.HasExited))) 0 -NoShot
    }
    Clear-TmEnv
    [TmFuzz]::BringToTop($script:Hwnd) | Out-Null
    [TmFuzz]::SetForegroundWindow($script:Hwnd) | Out-Null
    Start-Sleep -Milliseconds 250
    Update-UiMetrics

    # ========================================================================
    # PHASE 2: Scripted E2E Settings -> View-Change Verification
    # ========================================================================
    Write-Log '== Phase 2: Scripted E2E Settings -> view-change verification ==' 'Cyan'

    # 2.1 Always on top
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbTopY 420
    $ping = Get-PingMs
    $ex1 = [TmFuzz]::GetWindowLongPtrW($script:Hwnd, -20).ToInt64()
    if (((($ex1 -band 0x8) -ne 0)) -and ($ping -ge 0)) { Add-Pass 'settings.alwaysOnTop.on' ("WS_EX_TOPMOST set (exstyle=0x{0:X})" -f $ex1) $ping } else { Add-Fail 'settings.alwaysOnTop.on' ("expected WS_EX_TOPMOST; exstyle=0x{0:X} ping={1}" -f $ex1, $ping) $ping }
    Post-Click $m.rowX $m.cbTopY 420
    $ping = Get-PingMs
    $ex2 = [TmFuzz]::GetWindowLongPtrW($script:Hwnd, -20).ToInt64()
    if ((($ex2 -band 0x8) -eq 0) -and ($ping -ge 0)) { Add-Pass 'settings.alwaysOnTop.off' ("WS_EX_TOPMOST cleared (exstyle=0x{0:X})" -f $ex2) $ping } else { Add-Fail 'settings.alwaysOnTop.off' ("expected no WS_EX_TOPMOST; exstyle=0x{0:X} ping={1}" -f $ex2, $ping) $ping }

    # 2.2 Group by type (ON -> OFF -> ON)
    Click-NavTab 'Processes' 460
    Park-Mouse; Start-Sleep -Milliseconds 130
    $gPre1 = Capture-Main
    Start-Sleep -Milliseconds 330
    $gPre2 = Capture-Main
    $vw = Get-ContentRoi
    $gNoise = Invoke-Diff $gPre1 $gPre2 $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $gBaseline = $gPre2
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbGroupY 420
    Click-NavTab 'Processes' 500
    $gUn = Capture-Parked 130
    $gDU = Invoke-Diff $gBaseline $gUn $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $needG = MaxD 2500.0 ($gNoise.Changed * 2.5 + 150.0)
    if (($gDU.Changed -gt $needG) -and ($gDU.Fraction -gt 0.004)) {
        Add-Pass 'settings.groupByType.off' ("Processes view changed: changed={0} frac={1:P2} noise={2}" -f $gDU.Changed, $gDU.Fraction, $gNoise.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.groupByType.off' ("no visual change: changed={0} frac={1:P2} noise={2} need>{3}" -f $gDU.Changed, $gDU.Fraction, $gNoise.Changed, [int]$needG) (Get-PingMs)
    }
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbGroupY 420
    Click-NavTab 'Processes' 500
    $gBack = Capture-Parked 130
    $gDB = Invoke-Diff $gBaseline $gBack $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $gDUB = Invoke-Diff $gUn $gBack $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    if (($gDUB.Changed -gt $needG) -and ($gDB.Fraction -lt ($gDU.Fraction * 0.45))) {
        Add-Pass 'settings.groupByType.on' ("grouped view restored: back-vs-base changed={0} frac={1:P2}; ungrouped-vs-back changed={2}" -f $gDB.Changed, $gDB.Fraction, $gDUB.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.groupByType.on' ("back-vs-base changed={0} frac={1:P2}; ungrouped-vs-back changed={2} (need group diff>{3})" -f $gDB.Changed, $gDB.Fraction, $gDUB.Changed, [int]$needG) (Get-PingMs)
    }

    # 2.3 Memory resource values (Memory column MB -> %)
    Park-Mouse; Start-Sleep -Milliseconds 130
    $vPre1 = Capture-Main
    Start-Sleep -Milliseconds 330
    $vPre2 = Capture-Main
    # Exact Memory column (CPU ends at 426.6667, Memory spans 426.6667..499.3334): process.blood PR_C_* + 1.3333 dividers.
    $memX0 = [double]$script:RailW + 426.67; $memX1 = [double]$script:RailW + 499.33
    $vNoise = Invoke-Diff $vPre1 $vPre2 $memX0 102.0 $memX1 ([double]$script:WH - 2.0) 24
    $vBaseline = $vPre2
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbValsY 420
    Click-NavTab 'Processes' 500
    $vPct = Capture-Parked 130
    $vDP = Invoke-Diff $vBaseline $vPct $memX0 102.0 $memX1 ([double]$script:WH - 2.0) 24
    $needV = MaxD 260.0 ($vNoise.Changed * 2.5 + 90.0)
    if (($vDP.Changed -gt $needV) -and ($vDP.Fraction -gt 0.008)) {
        Add-Pass 'settings.showValues.off' ("Memory column changed (MB -> %): changed={0} frac={1:P2} noise={2}" -f $vDP.Changed, $vDP.Fraction, $vNoise.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.showValues.off' ("Memory column did not change: changed={0} frac={1:P2} noise={2} need>{3}" -f $vDP.Changed, $vDP.Fraction, $vNoise.Changed, [int]$needV) (Get-PingMs)
    }
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbValsY 420
    Click-NavTab 'Processes' 500
    $vBack = Capture-Parked 130
    $vDB = Invoke-Diff $vBaseline $vBack $memX0 102.0 $memX1 ([double]$script:WH - 2.0) 24
    $vDPB = Invoke-Diff $vPct $vBack $memX0 102.0 $memX1 ([double]$script:WH - 2.0) 24
    if (($vDPB.Changed -gt $needV) -and ($vDB.Fraction -lt ($vDP.Fraction * 0.5))) {
        Add-Pass 'settings.showValues.on' ("values restored: back-vs-base changed={0} frac={1:P2}; pct-vs-back changed={2}" -f $vDB.Changed, $vDB.Fraction, $vDPB.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.showValues.on' ("back-vs-base changed={0} frac={1:P2}; pct-vs-back changed={2}" -f $vDB.Changed, $vDB.Fraction, $vDPB.Changed) (Get-PingMs)
    }

    # 2.4 Performance: logical processors grid ON, kernel times ON, logical OFF
    Click-NavTab 'Performance' 560
    Park-Mouse; Start-Sleep -Milliseconds 180
    $pPre1 = Capture-Main
    Start-Sleep -Milliseconds 360
    $pPre2 = Capture-Main
    $sideW2 = 222.0
    if ((([double]$script:WW - (Get-RailW)) -lt 700.0)) { $sideW2 = 180.0 }
    $prX0 = (Get-RailW) + $sideW2 + 8.0; $prY0 = 102.0; $prX1 = [double]$script:WW - 4.0; $prY1 = [double]$script:WH - 4.0
    $pNoise = Invoke-Diff $pPre1 $pPre2 $prX0 $prY0 $prX1 $prY1 24
    $m = Open-SettingsTop
    Reset-SettingsScroll -ToBottom
    $m = Get-SettingsMetrics
    Post-Click $m.rowX ($m.cbLogicalY - $m.maxScroll) 440
    Click-NavTab 'Performance' 600
    Park-Mouse; Start-Sleep -Milliseconds 140
    $pMulti = Capture-Main
    $dMulti = Invoke-Diff $pPre2 $pMulti $prX0 $prY0 $prX1 $prY1 24
    $needP = MaxD 4000.0 ($pNoise.Changed * 2.0 + 500.0)
    if (($dMulti.Changed -gt $needP) -and ($dMulti.Fraction -gt 0.01)) {
        Add-Pass 'settings.perfLogicalCpu.on' ("CPU right pane changed (single -> multi-core grid): changed={0} frac={1:P2} noise={2}" -f $dMulti.Changed, $dMulti.Fraction, $pNoise.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.perfLogicalCpu.on' ("no grid change: changed={0} frac={1:P2} noise={2} need>{3}" -f $dMulti.Changed, $dMulti.Fraction, $pNoise.Changed, [int]$needP) (Get-PingMs)
    }
    $m = Open-SettingsTop
    Reset-SettingsScroll -ToBottom
    $m = Get-SettingsMetrics
    Post-Click $m.rowX ($m.cbKernelY - $m.maxScroll) 440
    Click-NavTab 'Performance' 600
    $pk = Get-PingMs
    $pKernel = Capture-Parked 140
    $dKernel = Invoke-Diff $pMulti $pKernel $prX0 $prY0 $prX1 $prY1 24
    $rendK = Test-FrameRendered $pKernel
    if (($pk -ge 0) -and ($pk -lt 1500) -and (-not $script:ProcA.HasExited) -and $rendK.ok) {
        Add-Pass 'settings.perfKernelTimes.on' ("alive & rendering; graph diff changed={0} frac={1:P2} luma={2}" -f $dKernel.Changed, $dKernel.Fraction, $rendK.luma) $pk
    } else {
        Add-Fail 'settings.perfKernelTimes.on' ("alive={0} ping={1} rendered={2} luma={3}" -f (-not $script:ProcA.HasExited), $pk, $rendK.ok, $rendK.luma) $pk
    }
    $m = Open-SettingsTop
    Reset-SettingsScroll -ToBottom
    $m = Get-SettingsMetrics
    Post-Click $m.rowX ($m.cbLogicalY - $m.maxScroll) 440
    Click-NavTab 'Performance' 600
    Park-Mouse; Start-Sleep -Milliseconds 140
    $pSingle2 = Capture-Main
    $dMO = Invoke-Diff $pMulti $pSingle2 $prX0 $prY0 $prX1 $prY1 24
    if (($dMO.Changed -gt $needP) -and ($dMO.Fraction -gt 0.02)) {
        Add-Pass 'settings.perfLogicalCpu.off' ("CPU right pane changed back (grid -> single): changed={0} frac={1:P2}" -f $dMO.Changed, $dMO.Fraction) (Get-PingMs)
    } else {
        Add-Fail 'settings.perfLogicalCpu.off' ("no change after turning logical off: changed={0} frac={1:P2} need>{2}" -f $dMO.Changed, $dMO.Fraction, [int]$needP) (Get-PingMs)
    }
    # clean up: kernel times back OFF
    $m = Open-SettingsTop
    Reset-SettingsScroll -ToBottom
    $m = Get-SettingsMetrics
    Post-Click $m.rowX ($m.cbKernelY - $m.maxScroll) 400
    $m = Get-SettingsMetrics

    # 2.5 Show full account name (Details user column "Lukem" -> "LUKEBLADE\Lukem")
    Click-NavTab 'Details' 520
    Park-Mouse; Start-Sleep -Milliseconds 140
    $dPre1 = Capture-Main
    Start-Sleep -Milliseconds 330
    $dPre2 = Capture-Main
    $unX0 = [double]$script:RailW + 294.0; $unX1 = [double]$script:RailW + 374.0
    $unY1 = [double]$script:WH - 2.0
    $dNoise = Invoke-Diff $dPre1 $dPre2 $unX0 102.0 $unX1 $unY1 24
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbUserY 440
    Click-NavTab 'Details' 520
    $dOn = Capture-Parked 140
    $dOnDiff = Invoke-Diff $dPre2 $dOn $unX0 102.0 $unX1 $unY1 24
    $needU = MaxD 260.0 ($dNoise.Changed * 2.5 + 90.0)
    if (($dOnDiff.Changed -gt $needU) -and ($dOnDiff.Fraction -gt 0.008)) {
        Add-Pass 'settings.showFullAccountName.on' ("Details user column changed: changed={0} frac={1:P2} noise={2}" -f $dOnDiff.Changed, $dOnDiff.Fraction, $dNoise.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.showFullAccountName.on' ("no change: changed={0} frac={1:P2} noise={2} need>{3}" -f $dOnDiff.Changed, $dOnDiff.Fraction, $dNoise.Changed, [int]$needU) (Get-PingMs)
    }
    $m = Open-SettingsTop
    Post-Click $m.rowX $m.cbUserY 440
    Click-NavTab 'Details' 520
    $dOff = Capture-Parked 140
    $dCancel = Invoke-Diff $dOn $dOff $unX0 102.0 $unX1 $unY1 24
    $dRestore = Invoke-Diff $dPre2 $dOff $unX0 102.0 $unX1 $unY1 24
    if (($dCancel.Changed -gt $needU) -and ($dRestore.Fraction -lt ($dOnDiff.Fraction * 0.45))) {
        Add-Pass 'settings.showFullAccountName.off' ("full account name cleared: on-vs-off changed={0}; off-vs-base changed={1} frac={2:P2}" -f $dCancel.Changed, $dRestore.Changed, $dRestore.Fraction) (Get-PingMs)
    } else {
        Add-Fail 'settings.showFullAccountName.off' ("on-vs-off changed={0}; off-vs-base changed={1} frac={2:P2}" -f $dCancel.Changed, $dRestore.Changed, $dRestore.Fraction) (Get-PingMs)
    }

    # 2.6 Real-time update speed dropdown: High -> Paused (stable) -> Normal
    $m = Open-SettingsTop
    Park-Mouse; Start-Sleep -Milliseconds 150
    $sBase = Capture-Main
    $lblX0 = $m.xh - 4.0; $lblY0 = $m.speedRowY - 18.0; $lblX1 = $m.xh + 164.0; $lblY1 = $m.speedRowY + 18.0
    Post-Click $m.ddX $m.speedRowY 380
    $mp = Get-SettingsSpeedMenuPos
    $sMenu = Capture-Main
    Post-Click $mp.x $mp.itemHigh 560
    $sHigh = Capture-Parked 150
    $dH = Invoke-Diff $sBase $sHigh $lblX0 $lblY0 $lblX1 $lblY1 24
    if ($dH.Changed -gt 25) { Add-Pass 'settings.updateSpeed.high' ("clicked High (500ms); dropdown label changed={0}" -f $dH.Changed) (Get-PingMs) } else { Add-Fail 'settings.updateSpeed.high' ("label did not change after High: changed={0}" -f $dH.Changed) (Get-PingMs) }
    Post-Click $m.ddX $m.speedRowY 380
    $mp2 = Get-SettingsSpeedMenuPos
    Post-Click $mp2.x $mp2.itemPaused 950
    Park-Mouse; Start-Sleep -Milliseconds 160
    $sP1 = Capture-Main
    $dLblP = Invoke-Diff $sHigh $sP1 $lblX0 $lblY0 $lblX1 $lblY1 24
    $stableR = Get-RoiPx $vw.x0 $vw.y0 $vw.x1 $vw.y1
    $dStable1 = [TmFuzz]::Diff($sP1, $sP1, $stableR[0], $stableR[1], $stableR[2], $stableR[3], 12)
    Start-Sleep -Milliseconds 1250
    $sP2 = Capture-Main
    $dStable = [TmFuzz]::Diff($sP1, $sP2, $stableR[0], $stableR[1], $stableR[2], $stableR[3], 12)
    if (($dLblP.Changed -gt 25) -and ($dStable.Changed -le 25) -and ($dStable.Fraction -lt 0.0005)) {
        Add-Pass 'settings.updateSpeed.paused' ("clicked Paused (0ms); label changed={0}; screenshot stable over 1.25s: changed={1} frac={2:P4}" -f $dLblP.Changed, $dStable.Changed, $dStable.Fraction) (Get-PingMs)
    } else {
        Add-Fail 'settings.updateSpeed.paused' ("label changed={0}; stable changed={1} frac={2:P4} (limit <=25 px)" -f $dLblP.Changed, $dStable.Changed, $dStable.Fraction) (Get-PingMs)
    }
    Post-Click $m.ddX $m.speedRowY 380
    $mp3 = Get-SettingsSpeedMenuPos
    Post-Click $mp3.x $mp3.itemNormal 560
    $sNorm = Capture-Parked 150
    $dN = Invoke-Diff $sP1 $sNorm $lblX0 $lblY0 $lblX1 $lblY1 24
    if ($dN.Changed -gt 25) { Add-Pass 'settings.updateSpeed.normal' ("clicked Normal (1000ms); label changed={0}" -f $dN.Changed) (Get-PingMs) } else { Add-Fail 'settings.updateSpeed.normal' ("label did not change after Normal: changed={0}" -f $dN.Changed) (Get-PingMs) }

    # 2.7 Default start page dropdown -> Performance, menu must close cleanly
    $m = Open-SettingsTop
    Park-Mouse; Start-Sleep -Milliseconds 140
    $sdBase = Capture-Main
    $lblRX0 = $m.xh - 4.0; $lblRY0 = $m.startRowY - 18.0; $lblRX1 = $m.xh + 164.0; $lblRY1 = $m.startRowY + 18.0
    Post-Click $m.ddX $m.startRowY 380
    $mpS = Get-SettingsStartMenuPos
    $sdMenu = Capture-Main
    $menuRoi = @{ x0 = ($mpS.mx + 2.0); y0 = ($mpS.my + 2.0); x1 = (MinD ([double]$script:WW) ($mpS.mx + 186.0)); y1 = (MinD ([double]$script:WH) ($mpS.my + 202.0)) }
    $dMenuOpen = Invoke-Diff $sdBase $sdMenu $menuRoi.x0 $menuRoi.y0 $menuRoi.x1 $menuRoi.y1 24
    Post-Click $mpS.x $mpS.itemPerf 560
    $sdAfter = Capture-Parked 160
    $dLblS = Invoke-Diff $sdBase $sdAfter $lblRX0 $lblRY0 $lblRX1 $lblRY1 24
    $dClosedS = Invoke-Diff $sdBase $sdAfter $menuRoi.x0 $menuRoi.y0 $menuRoi.x1 $menuRoi.y1 24
    if (($dMenuOpen.Changed -gt 500) -and ($dLblS.Changed -gt 25) -and ($dClosedS.Changed -le 60)) {
        Add-Pass 'settings.defaultStartPage.performance' ("menu opened changed={0}; label changed={1}; menu closed cleanly residual={2}" -f $dMenuOpen.Changed, $dLblS.Changed, $dClosedS.Changed) (Get-PingMs)
    } else {
        Add-Fail 'settings.defaultStartPage.performance' ("menuOpenChanged={0} labelChanged={1} residualAfterClose={2}" -f $dMenuOpen.Changed, $dLblS.Changed, $dClosedS.Changed) (Get-PingMs)
    }

    # ========================================================================
    # PHASE 3: Full Navigation & Sub-View Torture (Paused snapshots for crisp pixel diffs)
    # ========================================================================
    Write-Log '== Phase 3: Full navigation & sub-view torture ==' 'Cyan'
    $pp = Set-UpdateSpeed 'Paused'
    Click-NavTab 'Processes' 500
    Update-UiMetrics

    # 3.1 Hamburger collapse/expand with pixel patch at logical (200, 300)
    Park-Mouse; Start-Sleep -Milliseconds 150
    $hBefore = Capture-Main
    $medOpen = Get-PatchMedian $hBefore 200.0 300.0 6.0
    Click-Hamburger 460
    Park-Mouse; Start-Sleep -Milliseconds 150
    $hCollapsed = Capture-Main
    $medClosed = Get-PatchMedian $hCollapsed 200.0 300.0 6.0
    $openChrome = ($medOpen[0] -ge 29.0) -and ($medOpen[0] -le 40.0) -and ($medOpen[1] -ge 27.0) -and ($medOpen[1] -le 39.0) -and ($medOpen[2] -ge 25.0) -and ($medOpen[2] -le 38.0)
    $closedCard = ([Math]::Abs($medClosed[0] - 25.0) -le 4.0) -and ([Math]::Abs($medClosed[1] - 25.0) -le 4.0) -and ([Math]::Abs($medClosed[2] - 25.0) -le 4.0)
    if ($openChrome -and $closedCard -and (($medOpen[0] - $medClosed[0]) -ge 3.0)) {
        Add-Pass 'nav.hamburger.collapse' ("rail pixel @(200,300): open=({0:F0},{1:F0},{2:F0}) -> collapsed=({3:F0},{4:F0},{5:F0}); railW={6}" -f $medOpen[0], $medOpen[1], $medOpen[2], $medClosed[0], $medClosed[1], $medClosed[2], (Get-RailW)) (Get-PingMs)
    } else {
        Add-Fail 'nav.hamburger.collapse' ("open=({0:F0},{1:F0},{2:F0}) collapsed=({3:F0},{4:F0},{5:F0}) openChrome={6} closedCard={7}" -f $medOpen[0], $medOpen[1], $medOpen[2], $medClosed[0], $medClosed[1], $medClosed[2], $openChrome, $closedCard) (Get-PingMs)
    }
    Click-Hamburger 460
    Park-Mouse; Start-Sleep -Milliseconds 150
    $hExpanded = Capture-Main
    $medExp = Get-PatchMedian $hExpanded 200.0 300.0 6.0
    if (($medExp[0] -ge 29.0) -and ($medExp[0] -le 40.0) -and ([Math]::Abs($medExp[0] - $medOpen[0]) -le 3.0)) {
        Add-Pass 'nav.hamburger.expand' ("rail pixel restored @(200,300)=({0:F0},{1:F0},{2:F0}); railW={3}" -f $medExp[0], $medExp[1], $medExp[2], (Get-RailW)) (Get-PingMs)
    } else {
        Add-Fail 'nav.hamburger.expand' ("expected chrome pixel, got ({0:F0},{1:F0},{2:F0}); railW={3}" -f $medExp[0], $medExp[1], $medExp[2], (Get-RailW)) (Get-PingMs)
    }

    # 3.2 Cycle all 8 tabs with real nav clicks, expanded AND collapsed
    $tabCycle = @(
        @{ nav = 'Performance'; key = 'performance' },
        @{ nav = 'AppHistory'; key = 'app_history' },
        @{ nav = 'Startup'; key = 'startup' },
        @{ nav = 'Users'; key = 'users' },
        @{ nav = 'Details'; key = 'details' },
        @{ nav = 'Services'; key = 'services' },
        @{ nav = 'Settings'; key = 'settings' },
        @{ nav = 'Processes'; key = 'processes' }
    )
    foreach ($seqName in @('expanded', 'collapsed')) {
        if ($seqName -eq 'collapsed') { Click-Hamburger 460 }
        foreach ($t in $tabCycle) {
            $before = Capture-Main
            $hb = $before.Hash
            Click-NavTab $t.nav 420
            $pTab = Get-PingMs
            $after = Capture-Main
            $ha = $after.Hash
            $rTab = Get-RoiPx 0.0 54.0 ([double]$script:WW - 4.0) ([double]$script:WH - 4.0)
            $dTab = [TmFuzz]::Diff($before, $after, $rTab[0], $rTab[1], $rTab[2], $rTab[3], 24)
            $aliveTab = -not $script:ProcA.HasExited
            $okTab = $aliveTab -and ($pTab -ge 0) -and ($pTab -lt 500) -and ($hb -ne $ha) -and ($dTab.Changed -gt 1500)
            $nmTab = "nav.$seqName.$($t.key)"
            $detTab = ("railW={0} ping={1}ms hash {2:X8}->{3:X8} changed={4} frac={5:P1}" -f [int](Get-RailW), $pTab, [uint32](([uint64]$hb) -band [uint64]4294967295), [uint32](([uint64]$ha) -band [uint64]4294967295), $dTab.Changed, $dTab.Fraction)
            if ($okTab) { Add-Pass $nmTab $detTab $pTab } else { Add-Fail $nmTab $detTab $pTab }
        }
    }
    # restore expanded rail for the rest of the suite
    if (-not $script:NavOpen) { Click-Hamburger 460 }
    Update-UiMetrics

    # 3.3 Performance sidebar: click EVERY item
    Click-NavTab 'Performance' 560
    Update-UiMetrics
    $rwNow = Get-RailW
    $sideW3 = 222.0
    if ((([double]$script:WW - $rwNow) -lt 700.0)) { $sideW3 = 180.0 }
    $sbX = $rwNow + 8.0 + ($sideW3 - 16.0) / 2.0
    # Exact performance.blood sidebar: PERF_CARD_TOP = 52 + 1.333 card seam; top = 53.333 + CMDBAR_H 48.667 + PERF_CMD_DIV_H 1.333 + PERF_SIDE_PAD_T 8.0 = 111.333; gap 0;
    # item height 60.67 with empty line2 (CPU, Memory), 70.0 with line2 (Disk 0, Wi-Fi, GPU 0, GPU 1).
    $sbH = @(60.67, 60.67, 70.0, 70.0, 70.0, 70.0)
    $sbC = @()
    $sbY = 52.0 + 1.333 + 48.667 + 1.333 + 8.0
    for ($k = 0; $k -lt 6; $k++) { $sbC += ($sbY + ($sbH[$k] / 2.0)); $sbY += $sbH[$k] }
    Post-Click $sbX $sbC[1] 540      # start on Memory so the first loop click (CPU) changes view
    $perfNames = @('CPU', 'Memory', 'Disk_0', 'Wi-Fi', 'GPU_0', 'GPU_1')
    for ($i = 0; $i -lt 6; $i++) {
        Park-Mouse; Start-Sleep -Milliseconds 120
        $before = Capture-Main
        Post-Click $sbX $sbC[$i] 560
        $pSide = Get-PingMs
        $after = Capture-Main
        $rSide = Get-RoiPx ($rwNow + $sideW3 + 2.0) 102.0 ([double]$script:WW - 4.0) ([double]$script:WH - 4.0)
        $dSide = [TmFuzz]::Diff($before, $after, $rSide[0], $rSide[1], $rSide[2], $rSide[3], 24)
        $aliveSide = -not $script:ProcA.HasExited
        $okSide = $aliveSide -and ($pSide -ge 0) -and ($dSide.Fraction -gt 0.001) -and ($dSide.Changed -gt 900)
        $nmSide = 'perf.sidebar.' + $perfNames[$i]
        if ($okSide) { Add-Pass $nmSide ("clicked sidebar item {0}; right-pane changed={1} frac={2:P1} ping={3}ms" -f $i, $dSide.Changed, $dSide.Fraction, $pSide) $pSide } else { Add-Fail $nmSide ("clicked sidebar item {0}; changed={1} frac={2:P2} ping={3}ms" -f $i, $dSide.Changed, $dSide.Fraction, $pSide) $pSide }
    }

    # 3.4 Performance graph right-click -> context menu -> Copy -> clipboard contains CPU/Memory
    Post-Click $sbX $sbC[0] 560   # back to CPU
    Park-Mouse; Start-Sleep -Milliseconds 130
    $preClip = Capture-Main
    $origClip = [TmFuzz]::GetClipboardText()
    [TmFuzz]::SetClipboardText('TM_FUZZ_SENTINEL') | Out-Null
    $gx = $rwNow + $sideW3 + 250.0
    $gy = 360.0
    $pxg = Pt2Px $gx; $pyg = Pt2Px $gy
    [TmFuzz]::PostMove($script:Hwnd, $pxg, $pyg) | Out-Null
    Start-Sleep -Milliseconds 140
    $hoverG = Capture-Main
    [TmFuzz]::PostRButtonDown($script:Hwnd, $pxg, $pyg) | Out-Null
    Start-Sleep -Milliseconds 30
    [TmFuzz]::PostRButtonUp($script:Hwnd, $pxg, $pyg) | Out-Null
    Start-Sleep -Milliseconds 400
    $menuG = Capture-Main
    # PerfGraph (CPU, perf_sub==0) menu: w=244, h=8 + 10*28 + 3*7 = 309.
    # Items: Overall util(0) Logical procs(28) Kernel times(56) | div(84,7) | Graph summary(91) Summary view(119)
    # Hide graphs(147) | div(175,7) | Copy(182) Open Resource Monitor(210) Open Performance Monitor(238) | div(266,7) | Refresh now(273).
    # Copy center = my + panel pad 4 + 182 + 14 = my + 200 (non-CPU menu has h=218 and Copy center my + 109).
    $pmG = Get-MenuPanel $gx $gy 244.0 309.0 ([double]$script:WW) ([double]$script:WH)
    $rg = Get-RoiPx ($pmG.x - 2.0) ($pmG.y - 2.0) (MinD ([double]$script:WW) ($pmG.x + 252.0)) (MinD ([double]$script:WH) ($pmG.y + 317.0))
    $dMenuG = [TmFuzz]::Diff($hoverG, $menuG, $rg[0], $rg[1], $rg[2], $rg[3], 24)
    Post-Click ($pmG.x + 118.0) ($pmG.y + 200.0) 500
    $clip = $null
    for ($k = 0; $k -lt 12; $k++) {
        $clip = [TmFuzz]::GetClipboardText()
        if ($null -ne $clip -and ($clip -match 'CPU' -or $clip -match 'Memory')) { break }
        Start-Sleep -Milliseconds 120
    }
    $clipOk = ($null -ne $clip) -and (($clip -match 'CPU') -or ($clip -match 'Memory'))
    $clipFirst = ''
    if ($null -ne $clip -and $clip.Length -gt 0) { $clipFirst = ($clip -split "`r?`n")[0] }
    Park-Mouse; Start-Sleep -Milliseconds 160
    $afterClip = Capture-Main
    $dClosedG = [TmFuzz]::Diff($preClip, $afterClip, $rg[0], $rg[1], $rg[2], $rg[3], 24)
    $pClip = Get-PingMs
    $okClip = ($dMenuG.Changed -gt 300) -and $clipOk -and ($dClosedG.Changed -le 80) -and ($pClip -ge 0) -and (-not $script:ProcA.HasExited)
    if ($okClip) {
        Add-Pass 'perf.graphContextMenu.copy' ("menu appeared changed={0}; clipboard first line='{1}'; menu closed residual={2}" -f $dMenuG.Changed, $clipFirst, $dClosedG.Changed) $pClip
    } else {
        Add-Fail 'perf.graphContextMenu.copy' ("menuChanged={0} clipOk={1} clipFirst='{2}' closedResidual={3} ping={4}" -f $dMenuG.Changed, $clipOk, $clipFirst, $dClosedG.Changed, $pClip) $pClip
    }
    if ($null -ne $origClip) { [TmFuzz]::SetClipboardText($origClip) | Out-Null }

    # ========================================================================
    # PHASE 4: Search, Sort, Scroll, Expand/Collapse, Overlays E2E (still Paused)
    # ========================================================================
    Write-Log '== Phase 4: Search, sort, scroll, expand/collapse & overlays E2E ==' 'Cyan'
    Click-NavTab 'Processes' 500
    Update-UiMetrics
    $vw = Get-ContentRoi

    # 4.1 Search: name filter, gibberish, PID, unicode/symbols 180 chars
    Park-Mouse; Start-Sleep -Milliseconds 140
    $procFull = Capture-Main
    Set-SearchText 'taskmgr' 540
    $pS = Get-PingMs
    $procFiltered = Capture-Main
    $dFilt = Invoke-Diff $procFull $procFiltered ($vw.x0 + 4.0) 150.0 $vw.x1 $vw.y1 24
    $rendF = Test-FrameRendered $procFiltered
    if (($pS -ge 0) -and (-not $script:ProcA.HasExited) -and ($dFilt.Changed -gt 1500) -and ($dFilt.Fraction -gt 0.006) -and $rendF.ok) {
        Add-Pass 'search.nameFilter' ("'taskmgr' narrowed Processes: changed={0} frac={1:P1} luma={2}" -f $dFilt.Changed, $dFilt.Fraction, $rendF.luma) $pS
    } else {
        Add-Fail 'search.nameFilter' ("changed={0} frac={1:P2} ping={2} rendered={3}" -f $dFilt.Changed, $dFilt.Fraction, $pS, $rendF.ok) $pS
    }
    Clear-SearchBox 480
    $procCleared = Capture-Parked 140
    $dClr = Invoke-Diff $procFull $procCleared $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $dClrVsFilt = Invoke-Diff $procFiltered $procCleared $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    if (($dClr.Changed -le 80) -and ($dClrVsFilt.Changed -gt 1500)) {
        Add-Pass 'search.clearButton' ("full list restored: residual={0}; cleared-vs-filtered changed={1}" -f $dClr.Changed, $dClrVsFilt.Changed) (Get-PingMs)
    } else {
        Add-Fail 'search.clearButton' ("residual={0} cleared-vs-filtered={1}" -f $dClr.Changed, $dClrVsFilt.Changed) (Get-PingMs)
    }
    Set-SearchText 'zzzz_no_such_proc_9999' 540
    $pE = Get-PingMs
    $procEmpty = Capture-Main
    $dEmpty = Invoke-Diff $procCleared $procEmpty $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $rendE = Test-FrameRendered $procEmpty
    if (($pE -ge 0) -and (-not $script:ProcA.HasExited) -and ($dEmpty.Changed -gt 1500) -and $rendE.ok) {
        Add-Pass 'search.noMatchClean' ("gibberish query: zero crash, empty/clean state changed={0} luma={1}; ping={2}ms" -f $dEmpty.Changed, $rendE.luma, $pE) $pE
    } else {
        Add-Fail 'search.noMatchClean' ("changed={0} ping={1} rendered={2}" -f $dEmpty.Changed, $pE, $rendE.ok) $pE
    }
    Clear-SearchBox 480
    $procCleared2 = Capture-Parked 140
    $dRest2 = Invoke-Diff $procFull $procCleared2 $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    if ($dRest2.Changed -le 80) { Add-Pass 'search.noMatchClearRestores' ("full list restored residual={0}" -f $dRest2.Changed) (Get-PingMs) } else { Add-Fail 'search.noMatchClearRestores' ("residual={0}" -f $dRest2.Changed) (Get-PingMs) }

    # PID search using a disposable hidden ping.exe (force a snapshot refresh while paused)
    $pingExe = Join-Path $env:SystemRoot 'System32\ping.exe'
    $searchPingProc = Start-Process -FilePath $pingExe -ArgumentList @('-n', '300', '127.0.0.1') -WindowStyle Hidden -PassThru
    $searchPing = @{ Id = $searchPingProc.Id; Name = 'ping' }
    [void]$script:DummyProcs.Add($searchPing)
    Start-Sleep -Milliseconds 550
    $btns0 = Get-CmdButtons 0
    Post-Click $btns0['more'].cx $btns0['more'].cy 380
    # ProcMore menu: w=240, h=8 + 7*28 + 3*7 = 225. Items: Resource values(0) | div(28,7) | Group by type(35)
    # Collapse all groups(63) Expand all groups(91) | div(119,7) | Show values(126) | div(154,7) |
    # Refresh now(161) Always on top(189). Refresh now center = my + 4 + 161 + 14 = my + 179.
    $mpMorePid = Get-MenuPanel ([double]$script:WW - 220.0) 96.6667 240.0 225.0 ([double]$script:WW) ([double]$script:WH)
    Post-Click ($mpMorePid.x + 110.0) ($mpMorePid.y + 179.0) 950
    Set-SearchText ([string]$searchPingProc.Id) 560
    $pPid = Get-PingMs
    $procPid = Capture-Main
    $dPid = Invoke-Diff $procFull $procPid $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $rendPid = Test-FrameRendered $procPid
    if (($pPid -ge 0) -and (-not $script:ProcA.HasExited) -and ($dPid.Changed -gt 1500) -and $rendPid.ok) {
        Add-Pass 'search.byPid' ("dummy ping PID {0} filter changed={1} frac={2:P1} luma={3}" -f $searchPingProc.Id, $dPid.Changed, $dPid.Fraction, $rendPid.luma) $pPid
    } else {
        Add-Fail 'search.byPid' ("PID {0}: changed={1} frac={2:P2} ping={3} rendered={4}" -f $searchPingProc.Id, $dPid.Changed, $dPid.Fraction, $pPid, $rendPid.ok) $pPid
    }
    Clear-SearchBox 480
    Stop-DummyProc $searchPing

    # Unicode / symbols / 180 chars
    $procBeforeUni = Capture-Parked 140
    $chunk = 'Ωπ∑€中文★☆⚡✓éüñçÅøΔλ←→↑↓©®™°±×÷'
    $uni = ''
    while ($uni.Length -lt 180) { $uni += $chunk }
    $uni = $uni.Substring(0, 180)
    Set-SearchText $uni 700
    $pU = Get-PingMs
    $procUni = Capture-Main
    $rendU = Test-FrameRendered $procUni
    if ((-not $script:ProcA.HasExited) -and ($pU -ge 0) -and $rendU.ok) {
        Add-Pass 'search.unicodeSymbols180' ("typed 180 unicode/symbol chars; zero crash/hang ping={0}ms luma={1}" -f $pU, $rendU.luma) $pU
    } else {
        Add-Fail 'search.unicodeSymbols180' ("alive={0} ping={1} rendered={2}" -f (-not $script:ProcA.HasExited), $pU, $rendU.ok) $pU
    }
    Clear-SearchBox 650
    $procAfterUni = Capture-Parked 180
    $dUniRest = Invoke-Diff $procBeforeUni $procAfterUni $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    if ($dUniRest.Changed -le 2000) { Add-Pass 'search.unicodeClearRestores' ("full list restored residual={0}" -f $dUniRest.Changed) (Get-PingMs) } else { Add-Fail 'search.unicodeClearRestores' ("residual={0}" -f $dUniRest.Changed) (Get-PingMs) }

    # 4.2 Processes column header sorting: every column twice (asc/desc)
    $procCols = @('Name', 'Status', 'CPU', 'Memory', 'Disk', 'Network')
    $hc0 = Get-HeaderCenters 0
    Park-Mouse; Start-Sleep -Milliseconds 140
    $curSortFrame = Capture-Main
    foreach ($cn in $procCols) {
        $hp = $hc0[$cn]
        Post-Click $hp.x $hp.y 420
        $p1 = Get-PingMs
        $f1 = Capture-Main
        $d1 = Invoke-Diff $curSortFrame $f1 ($vw.x0 + 2.0) 102.0 $vw.x1 $vw.y1 24
        Post-Click $hp.x $hp.y 420
        $p2 = Get-PingMs
        $f2 = Capture-Main
        $d2 = Invoke-Diff $f1 $f2 ($vw.x0 + 2.0) 102.0 $vw.x1 $vw.y1 24
        $aliveS = -not $script:ProcA.HasExited
        $okS = $aliveS -and ($p1 -ge 0) -and ($p2 -ge 0) -and ($d1.Changed -gt 10) -and ($d2.Changed -gt 4)
        if ($okS) { Add-Pass ('proc.sort.' + $cn) ("asc changed={0} (frac {1:P2}), desc changed={2} (frac {3:P2}), ping={4}/{5}ms" -f $d1.Changed, $d1.Fraction, $d2.Changed, $d2.Fraction, $p1, $p2) $p1 } else { Add-Fail ('proc.sort.' + $cn) ("alive={0} changed1={1} changed2={2} pings={3}/{4}" -f $aliveS, $d1.Changed, $d2.Changed, $p1, $p2) $p1 }
        $curSortFrame = $f2
    }
    # restore default sort: Name asc
    Post-Click $hc0['Name'].x $hc0['Name'].y 420

    # 4.3 Details, Services, Startup, App history, Users: 4 column headers x2 + scroll down/up 30 notches
    $tableTabs = @(
        @{ key = 'details'; tab = 5; nav = 'Details'; cols = @('Name', 'PID', 'Status', 'User name'); scrollMustChange = $true },
        @{ key = 'services'; tab = 6; nav = 'Services'; cols = @('Name', 'PID', 'Description', 'Status'); scrollMustChange = $true },
        @{ key = 'startup'; tab = 3; nav = 'Startup'; cols = @('Name', 'Publisher', 'Status', 'Startup impact'); scrollMustChange = $false },
        @{ key = 'app_history'; tab = 2; nav = 'AppHistory'; cols = @('Name', 'CPU time', 'Network', 'Notifications'); scrollMustChange = $false },
        @{ key = 'users'; tab = 4; nav = 'Users'; cols = @('User', 'Status', 'CPU', 'Memory'); scrollMustChange = $false }
    )
    foreach ($tt in $tableTabs) {
        Click-NavTab $tt.nav 500
        Park-Mouse; Start-Sleep -Milliseconds 140
        $centers = Get-HeaderCenters $tt.tab
        $curT = Capture-Main
        $sortOk = $true
        $sortNotes = @()
        $maxLatT = 0.0
        foreach ($cn in $tt.cols) {
            $hp = $centers[$cn]
            if ($null -eq $hp) { $sortOk = $false; $sortNotes += ('missing:' + $cn); continue }
            Post-Click $hp.x $hp.y 420
            $p1 = Get-PingMs
            if ($p1 -lt 0 -or $p1 -gt 1500) { $sortOk = $false }
            if ($p1 -gt $maxLatT) { $maxLatT = [double]$p1 }
            $f1 = Capture-Main
            $d1 = Invoke-Diff $curT $f1 ([double]$script:RailW + 2.0) 102.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
            Post-Click $hp.x $hp.y 420
            $p2 = Get-PingMs
            if ($p2 -lt 0 -or $p2 -gt 1500) { $sortOk = $false }
            $f2 = Capture-Main
            $d2 = Invoke-Diff $f1 $f2 ([double]$script:RailW + 2.0) 102.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
            if (($d1.Changed -le 4) -or ($d2.Changed -le 2)) { $sortOk = $false }
            $sortNotes += ('{0}:{1}/{2}' -f $cn, $d1.Changed, $d2.Changed)
            $curT = $f2
        }
        if ($sortOk -and (-not $script:ProcA.HasExited)) { Add-Pass ('table.' + $tt.key + '.sortHeaders') ("4 headers x2 clicks; " + ($sortNotes -join ' ') + ('; maxPing=' + $maxLatT + 'ms')) $maxLatT } else { Add-Fail ('table.' + $tt.key + '.sortHeaders') ("sortOk={0} alive={1} notes={2}" -f $sortOk, (-not $script:ProcA.HasExited), ($sortNotes -join ' ')) $maxLatT }

        Park-Mouse; Start-Sleep -Milliseconds 140
        $sTop = Capture-Main
        $bodyX = [double]$script:RailW + 300.0
        $bodyY = 420.0
        Post-WheelAt $bodyX $bodyY -30 16
        Start-Sleep -Milliseconds 620
        $pDown = Get-PingMs
        $sDown = Capture-Main
        $dsDown = Invoke-Diff $sTop $sDown ([double]$script:RailW + 2.0) 102.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
        Post-WheelAt $bodyX $bodyY 30 16
        Start-Sleep -Milliseconds 620
        Park-Mouse; Start-Sleep -Milliseconds 140
        $pUp = Get-PingMs
        $sUp = Capture-Main
        $dsUp = Invoke-Diff $sTop $sUp ([double]$script:RailW + 2.0) 102.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
        $rendT = Test-FrameRendered $sUp
        $aliveT = -not $script:ProcA.HasExited
        $scrollOk = $aliveT -and ($pDown -ge 0) -and ($pUp -ge 0) -and $rendT.ok
        if ($tt.scrollMustChange -and ($dsDown.Changed -le 100)) { $scrollOk = $false }
        if ($tt.scrollMustChange -and ($dsUp.Changed -gt 120)) { $scrollOk = $false }
        if ($scrollOk) { Add-Pass ('table.' + $tt.key + '.scroll30') ("wheel -30 changed={0} frac={1:P1}; +30 back residual={2}; luma={3}; pings={4}/{5}ms" -f $dsDown.Changed, $dsDown.Fraction, $dsUp.Changed, $rendT.luma, $pDown, $pUp) $pDown } else { Add-Fail ('table.' + $tt.key + '.scroll30') ("scrollOk={0} alive={1} downChanged={2} residual={3} pings={4}/{5} rendered={6} luma={7}" -f $scrollOk, $aliveT, $dsDown.Changed, $dsUp.Changed, $pDown, $pUp, $rendT.ok, $rendT.luma) $pDown }
    }

    # 4.4 Processes "..." overflow menu: Expand all groups -> Collapse all groups
    Click-NavTab 'Processes' 500
    Park-Mouse; Start-Sleep -Milliseconds 140
    $pxBase = Capture-Main
    $btns0 = Get-CmdButtons 0
    Post-Click $btns0['more'].cx $btns0['more'].cy 400
    # ProcMore menu: w=240, h=8 + 7*28 + 3*7 = 225; anchored at (WW - 220, TITLEBAR_H + CMDBAR_H - 4 = 96.67).
    # Expand all groups (item y 91..119) center = my + 4 + 91 + 14 = my + 109.
    $mpMore = Get-MenuPanel ([double]$script:WW - 220.0) 96.6667 240.0 225.0 ([double]$script:WW) ([double]$script:WH)
    Post-Click ($mpMore.x + 110.0) ($mpMore.y + 109.0) 520
    $pxExp = Capture-Parked 140
    $dExpAll = Invoke-Diff $pxBase $pxExp $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    if (($dExpAll.Changed -gt 300) -and (-not $script:ProcA.HasExited)) { Add-Pass 'proc.overflow.expandAllGroups' ("verification changed={0} frac={1:P1}" -f $dExpAll.Changed, $dExpAll.Fraction) (Get-PingMs) } else { Add-Fail 'proc.overflow.expandAllGroups' ("changed={0} frac={1:P2} alive={2}" -f $dExpAll.Changed, $dExpAll.Fraction, (-not $script:ProcA.HasExited)) (Get-PingMs) }
    $btns0 = Get-CmdButtons 0
    Post-Click $btns0['more'].cx $btns0['more'].cy 400
    $mpMore = Get-MenuPanel ([double]$script:WW - 220.0) 96.6667 240.0 225.0 ([double]$script:WW) ([double]$script:WH)
    # Collapse all groups (item y 63..91) center = my + 4 + 63 + 14 = my + 81.
    Post-Click ($mpMore.x + 110.0) ($mpMore.y + 81.0) 520
    $pxCol = Capture-Parked 140
    $dColAll = Invoke-Diff $pxExp $pxCol $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $dResAll = Invoke-Diff $pxBase $pxCol $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    if (($dColAll.Changed -gt 300) -and ($dResAll.Changed -le 100) -and (-not $script:ProcA.HasExited)) { Add-Pass 'proc.overflow.collapseAllGroups' ("collapse changed={0} frac={1:P1}; restored residual={2}" -f $dColAll.Changed, $dColAll.Fraction, $dResAll.Changed) (Get-PingMs) } else { Add-Fail 'proc.overflow.collapseAllGroups' ("collapseChanged={0} residual={1} alive={2}" -f $dColAll.Changed, $dResAll.Changed, (-not $script:ProcA.HasExited)) (Get-PingMs) }

    # 4.5 Right-click process row -> End process tree confirmation modal -> Cancel
    # Processes list_top = TITLEBAR_H 52 + card seam 1.3333 + CMDBAR_H 48.6667 + cmdbar divider 1.3333 + PROC_HDR_H 51.3333 = 156.0.
    # Rows use variable heights: section headers PR_SEC_H 38.6667, process rows PROC_ROW_H 28.0.
    #   Apps (N) header 156.0..194.667; Task Manager 194.667..222.667 (center 208.7); Terminal 222.667..250.667 (center 236.7);
    #   Background processes (N) header 250.667..289.333; first background rows centered 303.3, 331.3, 359.3, 387.3 ...
    $rcx = [double]$script:RailW + 100.0
    $cands = @(209.0, 237.0, 304.0, 332.0, 360.0, 388.0)
    $opened = $false; $menuMx = 0.0; $menuMy = 0.0; $hoverRef = $null; $menuFrame = $null; $chosenRy = 0.0; $endTreeOff = 102.0
    foreach ($ry in $cands) {
        Park-Mouse; Start-Sleep -Milliseconds 100
        $pxr = Pt2Px $rcx; $pyr = Pt2Px $ry
        [TmFuzz]::PostMove($script:Hwnd, $pxr, $pyr) | Out-Null
        Start-Sleep -Milliseconds 140
        $hover = Capture-Main
        [TmFuzz]::PostRButtonDown($script:Hwnd, $pxr, $pyr) | Out-Null
        Start-Sleep -Milliseconds 30
        [TmFuzz]::PostRButtonUp($script:Hwnd, $pxr, $pyr) | Out-Null
        Start-Sleep -Milliseconds 380
        $after = Capture-Main
        $mx = ClampD $rcx 8.0 (MaxD 8.0 ([double]$script:WW - 252.0 - 8.0))
        $my = ClampD $ry 8.0 (MaxD 8.0 ([double]$script:WH - 302.0 - 8.0))
        $rr = Get-RoiPx ($mx - 2.0) ($my - 2.0) (MinD ([double]$script:WW) ($mx + 256.0)) (MinD ([double]$script:WH) ($my + 306.0))
        $dTry = [TmFuzz]::Diff($hover, $after, $rr[0], $rr[1], $rr[2], $rr[3], 24)
        if ($dTry.Changed -gt 400) { $opened = $true; $menuMx = $mx; $menuMy = $my; $hoverRef = $hover; $menuFrame = $after; $chosenRy = $ry; break }
    }
    if ($opened) {
        # ProcRow menu: Collapse/Expand(28) is item 0; Apps rows prepend Switch to(28).
        #   Apps row:       Switch to(0) | Collapse/Expand(28) | End task(56) | End process tree(84)
        #                   => center = panel y + pad 4 + 84 + 14 = menuMy + 102.
        #   Background row: Collapse/Expand(0) | End task(28) | End process tree(56)
        #                   => center = panel y + pad 4 + 56 + 14 = menuMy + 74.
        # End process tree always opens the confirmation modal (ordinary End task on pid > 4 kills immediately per Win11).
        if ($chosenRy -lt 250.667) { $endTreeOff = 102.0 } else { $endTreeOff = 74.0 }
        Post-Click ($menuMx + 100.0) ($menuMy + $endTreeOff) 480
        $modalFrame = Capture-Main
        $lB = Get-FullLuma $hoverRef
        $lM = Get-FullLuma $modalFrame
        $el = Get-EndModalLayout ([double]$script:WW) ([double]$script:WH) $true $true
        $scrimOk = ($lM -lt ($lB * 0.82)) -and (($lB - $lM) -gt 5.0)
        Post-Click $el.cancelX $el.footerY 480
        Park-Mouse; Start-Sleep -Milliseconds 150
        $afterCancel = Capture-Main
        $lA = Get-FullLuma $afterCancel
        $lifted = ([Math]::Abs($lA - $lB) -lt 3.5)
        $dResM = Invoke-Diff $hoverRef $afterCancel $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
        $okM = $scrimOk -and $lifted -and ($dResM.Fraction -lt 0.08) -and (-not $script:ProcA.HasExited)
        $detM = ("rowY={0} menu opened; modal luma {1:F1}->{2:F1} scrim={3}; Cancel restored luma={4:F1} lifted={5} residualFrac={6:P1}" -f $chosenRy, $lB, $lM, $scrimOk, $lA, $lifted, $dResM.Fraction)
        if ($okM) { Add-Pass 'proc.contextMenu.endProcessTreeModal' $detM (Get-PingMs) } else { Add-Fail 'proc.contextMenu.endProcessTreeModal' $detM (Get-PingMs) }
    } else {
        Add-Fail 'proc.contextMenu.endProcessTreeModal' 'right-click never opened ProcRow menu on candidate rows' 0
    }

    # 4.6 Run new task modal: open, type "cmd.exe /c echo ok", Cancel
    Park-Mouse; Start-Sleep -Milliseconds 140
    $nBase = Capture-Main
    $lNB = Get-FullLuma $nBase
    $btns0 = Get-CmdButtons 0
    Post-Click $btns0['run'].cx $btns0['run'].cy 460
    $nModal = Capture-Main
    $lNM = Get-FullLuma $nModal
    $rl = Get-RunTaskLayout ([double]$script:WW) ([double]$script:WH)
    $scrimN = ($lNM -lt ($lNB * 0.82)) -and (($lNB - $lNM) -gt 5.0)
    Post-Click $rl.fieldX $rl.fieldY 180
    Post-Text 'cmd.exe /c echo ok' 12
    Start-Sleep -Milliseconds 340
    $nTyped = Capture-Main
    $dType = Invoke-Diff $nModal $nTyped ($rl.left + 24.0) ($rl.fieldY - 15.0) ($rl.right - 24.0) ($rl.fieldY + 15.0) 24
    Post-Click $rl.cancelX $rl.footerY 480
    Park-Mouse; Start-Sleep -Milliseconds 150
    $nAfter = Capture-Main
    $lNA = Get-FullLuma $nAfter
    $dResN = Invoke-Diff $nBase $nAfter $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $okN = $scrimN -and ($dType.Changed -gt 25) -and ([Math]::Abs($lNA - $lNB) -lt 3.5) -and ($dResN.Fraction -lt 0.12) -and (-not $script:ProcA.HasExited)
    $detN = ("scrim luma {0:F1}->{1:F1}; typed changed={2}; Cancel restored luma={3:F1} residualFrac={4:P1}" -f $lNB, $lNM, $dType.Changed, $lNA, $dResN.Fraction)
    if ($okN) { Add-Pass 'proc.runNewTaskModal' $detN (Get-PingMs) } else { Add-Fail 'proc.runNewTaskModal' $detN (Get-PingMs) }

    # 4.7 Details: "..." overflow -> DetailMore menu -> first item "Select columns..." -> Select columns modal -> toggle Base priority & Threads -> OK
    Click-NavTab 'Details' 520
    Park-Mouse; Start-Sleep -Milliseconds 140
    $scBase = Capture-Main
    $lSB = Get-FullLuma $scBase
    $btns5 = Get-CmdButtons 5
    Post-Click $btns5['more'].cx $btns5['more'].cy 480
    $scMenu = Capture-Main
    $lMenu = Get-FullLuma $scMenu
    $moreOk = $true
    $moreNote = ''
    if (($lMenu -lt ($lSB * 0.82)) -and (($lSB - $lMenu) -gt 5.0)) {
        # Legacy: "..." opened the Select columns modal directly (full-window scrim dims the whole frame).
        $scModal = $scMenu
        $lSM = $lMenu
        $moreNote = 'more->modal direct'
    } else {
        # Wave 3: "..." opens the DetailMore overflow menu: w=220, h=8 + 3*28 + 1*7 = 99, anchored at
        # (WW - 220, TITLEBAR_H + CMDBAR_H - 4 = 96.6667). "Select columns..." is item 0 (center = my + 4 + 14 = my + 18).
        $dmMore = Get-MenuPanel ([double]$script:WW - 220.0) 96.6667 220.0 99.0 ([double]$script:WW) ([double]$script:WH)
        $mRoi = Get-RoiPx ($dmMore.x - 2.0) ($dmMore.y - 2.0) (MinD ([double]$script:WW) ($dmMore.x + 228.0)) (MinD ([double]$script:WH) ($dmMore.y + 107.0))
        $menuOpenChanged = ([TmFuzz]::Diff($scBase, $scMenu, $mRoi[0], $mRoi[1], $mRoi[2], $mRoi[3], 24)).Changed
        Post-Click ([double]$script:WW - 110.0) ($dmMore.y + 18.0) 560
        $scModal = Capture-Main
        $lSM = Get-FullLuma $scModal
        $moreOk = ($menuOpenChanged -gt 300)
        $moreNote = ("DetailMore menu changed={0}" -f $menuOpenChanged)
    }
    $cl = Get-SelectColsLayout ([double]$script:WW) ([double]$script:WH)
    $scrimS = ($lSM -lt ($lSB * 0.82)) -and (($lSB - $lSM) -gt 5.0)
    # 2-col x 10-row grid: left column cols 0..9 (Base priority=8, Threads=9); right column cols 10..19.
    $row8Y = $cl.firstRowY + 8.0 * $cl.rowStep
    $row9Y = $cl.firstRowY + 9.0 * $cl.rowStep
    Post-Click $cl.rowX $row8Y 320
    $scT1 = Capture-Main
    $rr8 = Get-RoiPx $cl.leftCellX0 ($row8Y - 12.0) ($cl.leftCellX0 + $cl.leftCellW) ($row8Y + 12.0)
    $dT1 = [TmFuzz]::Diff($scModal, $scT1, $rr8[0], $rr8[1], $rr8[2], $rr8[3], 24)
    Post-Click $cl.rowX $row9Y 320
    $scT2 = Capture-Main
    $rr9 = Get-RoiPx $cl.leftCellX0 ($row9Y - 12.0) ($cl.leftCellX0 + $cl.leftCellW) ($row9Y + 12.0)
    $dT2 = [TmFuzz]::Diff($scT1, $scT2, $rr9[0], $rr9[1], $rr9[2], $rr9[3], 24)
    Post-Click $cl.okX $cl.footerY 540
    $scAfter = Capture-Main
    $lSA = Get-FullLuma $scAfter
    $dNewCols = Invoke-Diff $scBase $scAfter $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $okSC = $moreOk -and $scrimS -and ($dT1.Changed -gt 15) -and ($dT2.Changed -gt 15) -and ([Math]::Abs($lSA - $lSB) -lt 3.5) -and ($dNewCols.Changed -gt 500) -and (-not $script:ProcA.HasExited)
    $detSC = ("{0}; scrim luma {1:F1}->{2:F1}; BasePriority toggle changed={3}; Threads toggle changed={4}; after OK luma={5:F1}; Details view changed={6} frac={7:P1}" -f $moreNote, $lSB, $lSM, $dT1.Changed, $dT2.Changed, $lSA, $dNewCols.Changed, $dNewCols.Fraction)
    if ($okSC) { Add-Pass 'details.selectColumnsModal' $detSC (Get-PingMs) } else { Add-Fail 'details.selectColumnsModal' $detSC (Get-PingMs) }

    # 4.8 Details right-click -> Set priority submenu -> dismiss; Set affinity modal -> toggle CPU 0 -> Cancel
    $rxD = [double]$script:RailW + 100.0
    $ryD = 134.33  # Details row 0 center: base 103.3333 + COMPACT_HDR_H 21.3333 + COMPACT_ROW_H 19.3333/2 = 134.33
    Park-Mouse; Start-Sleep -Milliseconds 140
    $dpPre = Capture-Main
    $dm = Get-DetailMenuPos $rxD $ryD ([double]$script:WW) ([double]$script:WH)
    $mxD = $dm.x; $myD = $dm.y
    $pxd = Pt2Px $rxD; $pyd = Pt2Px $ryD
    [TmFuzz]::PostMove($script:Hwnd, $pxd, $pyd) | Out-Null
    Start-Sleep -Milliseconds 140
    $dpHover = Capture-Main
    [TmFuzz]::PostRButtonDown($script:Hwnd, $pxd, $pyd) | Out-Null
    Start-Sleep -Milliseconds 30
    [TmFuzz]::PostRButtonUp($script:Hwnd, $pxd, $pyd) | Out-Null
    Start-Sleep -Milliseconds 400
    $dpMenu = Capture-Main
    $rmD = Get-RoiPx ($mxD - 2.0) ($myD - 2.0) (MinD ([double]$script:WW) ($mxD + $dm.w + 2.0)) (MinD ([double]$script:WH) ($myD + $dm.h + 2.0))
    $dMenuD = [TmFuzz]::Diff($dpHover, $dpMenu, $rmD[0], $rmD[1], $rmD[2], $rmD[3], 24)
    Post-Click $dm.setPriorityX $dm.setPriorityY 400
    $dpSub = Capture-Main
    $rsD = Get-RoiPx ($dm.subX - 2.0) ($dm.subY - 2.0) (MinD ([double]$script:WW) ($dm.subX + $dm.subW + 2.0)) (MinD ([double]$script:WH) ($dm.subY + $dm.subH + 2.0))
    $dSubD = [TmFuzz]::Diff($dpMenu, $dpSub, $rsD[0], $rsD[1], $rsD[2], $rsD[3], 24)
    Post-Click 10.0 26.0 440
    $dpDismiss = Capture-Main
    $dDismissD = [TmFuzz]::Diff($dpPre, $dpDismiss, $rsD[0], $rsD[1], $rsD[2], $rsD[3], 24)
    $okPD = ($dMenuD.Changed -gt 300) -and ($dSubD.Changed -gt 200) -and ($dDismissD.Changed -le 80) -and (-not $script:ProcA.HasExited)
    $detPD = ("menu changed={0}; Set priority submenu changed={1}; dismissed residual={2}" -f $dMenuD.Changed, $dSubD.Changed, $dDismissD.Changed)
    if ($okPD) { Add-Pass 'details.setPrioritySubmenu' $detPD (Get-PingMs) } else { Add-Fail 'details.setPrioritySubmenu' $detPD (Get-PingMs) }

    # Set affinity modal
    [TmFuzz]::PostMove($script:Hwnd, $pxd, $pyd) | Out-Null
    Start-Sleep -Milliseconds 130
    [TmFuzz]::PostRButtonDown($script:Hwnd, $pxd, $pyd) | Out-Null
    Start-Sleep -Milliseconds 30
    [TmFuzz]::PostRButtonUp($script:Hwnd, $pxd, $pyd) | Out-Null
    Start-Sleep -Milliseconds 400
    Post-Click $dm.setAffinityX $dm.setAffinityY 480
    $afModal = Capture-Main
    $lAFM = Get-FullLuma $afModal
    $nCpu = $script:LogicalCpu
    if ($nCpu -lt 1) { $nCpu = 1 }
    if ($nCpu -gt 64) { $nCpu = 64 }
    $al = Get-AffinityLayout ([double]$script:WW) ([double]$script:WH) $nCpu
    $lAFP = Get-FullLuma $dpDismiss
    $scrimA = ($lAFM -lt ($lAFP * 0.82)) -and (($lAFP - $lAFM) -gt 5.0)
    Post-Click $al.cpu0X $al.cpu0Y 360
    $afTog = Capture-Main
    $raD = Get-RoiPx $al.cellX0 ($al.cpu0Y - 14.0) ($al.cellX0 + $al.cellW) ($al.cpu0Y + 14.0)
    $dTog = [TmFuzz]::Diff($afModal, $afTog, $raD[0], $raD[1], $raD[2], $raD[3], 24)
    Post-Click $al.cancelX $al.footerY 480
    Park-Mouse; Start-Sleep -Milliseconds 150
    $afAfter = Capture-Main
    $lAFA = Get-FullLuma $afAfter
    $liftA = ([Math]::Abs($lAFA - $lAFP) -lt 3.5)
    $okA = $scrimA -and ($dTog.Changed -gt 10) -and $liftA -and (-not $script:ProcA.HasExited)
    $detA = ("logicalCpus={0} gridH={1:F0}; modal luma {2:F1}->{3:F1}; CPU 0 toggle changed={4}; Cancel restored luma={5:F1}" -f $nCpu, $al.gridH, $lAFP, $lAFM, $dTog.Changed, $lAFA)
    if ($okA) { Add-Pass 'details.affinityModal' $detA (Get-PingMs) } else { Add-Fail 'details.affinityModal' $detA (Get-PingMs) }

    # 4.9 Users: disclose chevron on first user (Lukem) expand -> collapse
    Click-NavTab 'Users' 520
    Park-Mouse; Start-Sleep -Milliseconds 140
    $uPre = Capture-Main
    # Users chevron hot zone in tables.blood tbl_user_row: card interior x (rail + seam 1.3333) + ov pad 10 .. +22 wide
    # => [rail + 11.3333, rail + 33.3333]; click at rail + 22.0 sits squarely inside it.
    $ucx = [double]$script:RailW + 22.0
    $ucy = 156.3333 + 14.0                   # row 0 (156.3333..184.3333, PROC_ROW_H 28) center; first row starts after header 103.3333..154.667 + 1.333 rule
    Post-Click $ucx $ucy 520
    Park-Mouse; Start-Sleep -Milliseconds 140
    $uExp = Capture-Main
    $duE = Invoke-Diff $uPre $uExp ([double]$script:RailW + 2.0) 155.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
    Post-Click $ucx $ucy 520
    Park-Mouse; Start-Sleep -Milliseconds 140
    $uCol = Capture-Main
    $duC = Invoke-Diff $uExp $uCol ([double]$script:RailW + 2.0) 155.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
    $duR = Invoke-Diff $uPre $uCol ([double]$script:RailW + 2.0) 155.0 ([double]$script:WW - 2.0) ([double]$script:WH - 2.0) 24
    $okU = ($duE.Changed -gt 300) -and ($duC.Changed -gt 300) -and ($duR.Changed -le 100) -and (-not $script:ProcA.HasExited)
    $detU = ("expand changed={0} frac={1:P1}; collapse changed={2}; restored residual={3}" -f $duE.Changed, $duE.Fraction, $duC.Changed, $duR.Changed)
    if ($okU) { Add-Pass 'users.chevron.expandCollapse' $detU (Get-PingMs) } else { Add-Fail 'users.chevron.expandCollapse' $detU (Get-PingMs) }

    # ========================================================================
    # PHASE 5: Real Safe Process Lifecycle E2E (disposable ping.exe / cmd.exe only)
    # ========================================================================
    Write-Log '== Phase 5: Real safe process lifecycle E2E (disposable ping.exe only) ==' 'Cyan'
    $pNorm = Set-UpdateSpeed 'Normal'
    Start-Sleep -Milliseconds 550
    $pingExe = Join-Path $env:SystemRoot 'System32\ping.exe'
    $dummy1 = Start-Process -FilePath $pingExe -ArgumentList @('-n', '300', '127.0.0.1') -WindowStyle Hidden -PassThru
    $dummy1Entry = @{ Id = $dummy1.Id; Name = 'ping' }
    [void]$script:DummyProcs.Add($dummy1Entry)
    $dummy1Pid = [int]$dummy1.Id
    Start-Sleep -Milliseconds 1500
    $d1Alive = $null -ne (Get-Process -Id $dummy1Pid -ErrorAction SilentlyContinue)
    Click-NavTab 'Details' 540
    Park-Mouse; Start-Sleep -Milliseconds 140
    $dtBefore = Capture-Main
    Set-SearchText ([string]$dummy1Pid) 650
    $pD1 = Get-PingMs
    $dtFiltered = Capture-Main
    $dF1 = Invoke-Diff $dtBefore $dtFiltered $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $rendD1 = Test-FrameRendered $dtFiltered
    if ($d1Alive -and ($pD1 -ge 0) -and ($dF1.Changed -gt 800) -and (-not $script:ProcA.HasExited) -and $rendD1.ok) {
        Add-Pass 'lifecycle.dummyPickup' ("dummy ping.exe PID {0} spawned; Details filtered to it (changed={1} frac={2:P1})" -f $dummy1Pid, $dF1.Changed, $dF1.Fraction) $pD1
    } else {
        Add-Fail 'lifecycle.dummyPickup' ("dummyAlive={0} changed={1} frac={2:P2} ping={3} rendered={4}" -f $d1Alive, $dF1.Changed, $dF1.Fraction, $pD1, $rendD1.ok) $pD1
    }

    # Details: select row 0 (center y = base 103.3333 + header 21.3333 + row 19.3333/2 = 134.33), right-click -> Set priority -> Below normal
    $dCardX = Get-RailW
    $detRowY = 134.33
    Post-Click ($dCardX + 120.0) $detRowY 400
    $dm = Get-DetailMenuPos ($dCardX + 100.0) $detRowY ([double]$script:WW) ([double]$script:WH)
    Post-RightClick ($dCardX + 100.0) $detRowY 440
    Post-Click $dm.setPriorityX $dm.setPriorityY 420
    Post-Click $dm.belowNormalX $dm.belowNormalY 750
    $prioAfter = ''
    try {
        $ppD = Get-Process -Id $dummy1Pid -ErrorAction SilentlyContinue
        if ($null -ne $ppD) { $prioAfter = [string]$ppD.PriorityClass }
    } catch { }
    $pPr = Get-PingMs
    if (($prioAfter -eq 'BelowNormal') -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'lifecycle.setPriorityBelowNormal' ("Set priority -> Below normal applied to dummy PID {0}; PriorityClass={1}" -f $dummy1Pid, $prioAfter) $pPr
    } else {
        Add-Fail 'lifecycle.setPriorityBelowNormal' ("expected BelowNormal, got '{0}' (row menu {1:F0},{2:F0}; belowNormal {3:F0},{4:F0})" -f $prioAfter, $dm.x, $dm.y, $dm.belowNormalX, $dm.belowNormalY) $pPr
    }

    # Details: click End task button -> dummy (pid > 4) terminates within 2500 ms, executing immediately with no confirm modal (Win11 behavior;
    # only End process tree and pid <= 4 system processes raise a confirmation dialog).
    $btns5 = Get-CmdButtons 5
    $endBtn = $btns5['end']
    $swK = [System.Diagnostics.Stopwatch]::StartNew()
    Post-Click $endBtn.cx $endBtn.cy 200
    $gone = $false
    while ($swK.ElapsedMilliseconds -lt 2500) {
        $chk = Get-Process -Id $dummy1Pid -ErrorAction SilentlyContinue
        if ($null -eq $chk) { $gone = $true; break }
        Start-Sleep -Milliseconds 40
    }
    $swK.Stop()
    $killMs = [double]$swK.ElapsedMilliseconds
    if (-not $gone) { Stop-DummyProc $dummy1Entry }
    $pK = Get-PingMs
    if ($gone -and ($killMs -le 2500.0) -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'lifecycle.endTaskTerminates' ("End task button (x={0:F0},y={1:F0}) terminated dummy PID {2} in {3}ms (<=2500ms)" -f $endBtn.cx, $endBtn.cy, $dummy1Pid, $killMs) $pK
    } else {
        Add-Fail 'lifecycle.endTaskTerminates' ("gone={0} elapsed={1}ms aliveA={2} ping={3}" -f $gone, $killMs, (-not $script:ProcA.HasExited), $pK) $pK
    }
    Clear-SearchBox 480

    # Second dummy: cmd.exe /c ping -n 300 127.0.0.1 (disposable parent + child), search & clean cleanup
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $dummy2 = Start-Process -FilePath $cmdExe -ArgumentList @('/c', 'ping -n 300 127.0.0.1') -WindowStyle Hidden -PassThru
    $dummy2Pid = [int]$dummy2.Id
    $dummy2Entries = New-Object System.Collections.ArrayList
    [void]$dummy2Entries.Add(@{ Id = $dummy2Pid; Name = 'cmd' })
    [void]$script:DummyProcs.Add(@{ Id = $dummy2Pid; Name = 'cmd' })
    Start-Sleep -Milliseconds 650
    $children = @()
    try { $children = @(Get-CimInstance Win32_Process -Filter ("ParentProcessId={0}" -f $dummy2Pid) -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessId) } catch { }
    if ($children.Count -eq 0) {
        try { $children = @(Get-WmiObject Win32_Process -Filter ("ParentProcessId={0}" -f $dummy2Pid) -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessId) } catch { }
    }
    foreach ($cp in $children) {
        $cpid = [int]$cp
        $cpn = 'ping'
        try { $cpo = Get-Process -Id $cpid -ErrorAction SilentlyContinue; if ($null -ne $cpo) { $cpn = $cpo.ProcessName.ToLowerInvariant() } } catch { }
        $ce = @{ Id = $cpid; Name = $cpn }
        [void]$dummy2Entries.Add($ce)
        [void]$script:DummyProcs.Add($ce)
    }
    Start-Sleep -Milliseconds 1400
    Click-NavTab 'Processes' 540
    Park-Mouse; Start-Sleep -Milliseconds 150
    $d2Before = Capture-Main
    Set-SearchText ([string]$dummy2Pid) 680
    $pD2 = Get-PingMs
    $d2Filtered = Capture-Main
    $dF2 = Invoke-Diff $d2Before $d2Filtered $vw.x0 $vw.y0 $vw.x1 $vw.y1 24
    $rendD2 = Test-FrameRendered $d2Filtered
    $d2Alive = $null -ne (Get-Process -Id $dummy2Pid -ErrorAction SilentlyContinue)
    Clear-SearchBox 480
    foreach ($e in $dummy2Entries) { Stop-DummyProc $e }
    Start-Sleep -Milliseconds 320
    $leftOver = @()
    foreach ($e in $dummy2Entries) {
        $still = Get-Process -Id ([int]$e.Id) -ErrorAction SilentlyContinue
        if ($null -ne $still) { $leftOver += [string]$e.Id }
    }
    $okD2 = $d2Alive -and ($pD2 -ge 0) -and ($dF2.Changed -gt 1500) -and $rendD2.ok -and ($leftOver.Count -eq 0) -and (-not $script:ProcA.HasExited)
    $detD2 = ("cmd.exe PID {0} (+{1} child) searched on Processes: changed={2} frac={3:P1}; cleaned tracked PIDs; leftover={4}" -f $dummy2Pid, ($dummy2Entries.Count - 1), $dF2.Changed, $dF2.Fraction, ($leftOver -join ','))
    if ($okD2) {
        Add-Pass 'lifecycle.parentCmdSearchAndCleanup' $detD2 $pD2
    } else {
        Add-Fail 'lifecycle.parentCmdSearchAndCleanup' ("aliveCmd={0} ping={1} changed={2} rendered={3} leftover={4} A_alive={5}" -f $d2Alive, $pD2, $dF2.Changed, $rendD2.ok, ($leftOver -join ','), (-not $script:ProcA.HasExited)) $pD2
    }

    # ========================================================================
    # PHASE 6: Window Geometry & Resize Storm
    # ========================================================================
    Write-Log '== Phase 6: Window geometry & resize storm ==' 'Cyan'
    Click-NavTab 'Processes' 520
    Update-UiMetrics
    $sizes = @(@(1804, 1352), @(1050, 750), @(1224, 1322), @(2200, 1300), @(1500, 1125))
    $stormOk = $true
    $stormMaxPing = 0.0
    $stormRan = 0
    $obs = @()
    for ($i = 0; $i -lt 12; $i++) {
        $sz = $sizes[$i % 5]
        $wpx = [int]$sz[0]; $hpx = [int]$sz[1]
        $resW = [TmFuzz]::ResizeWindow($script:Hwnd, 100, 40, $wpx, $hpx)
        if (-not $resW) { $stormOk = $false }
        Start-Sleep -Milliseconds 100
        Update-UiMetrics
        $stormRan++
        $expW = [int][Math]::Round([double]$wpx * 96.0 / [double]$script:Dpi)
        $expH = [int][Math]::Round([double]$hpx * 96.0 / [double]$script:Dpi)
        $obs += ("{0}x{1}=>{2}x{3}" -f $wpx, $hpx, $script:WW, $script:WH)
        $sizeOk = (([Math]::Abs($script:WW - $expW) -le 2) -and ([Math]::Abs($script:WH - $expH) -le 2))
        if (-not $sizeOk) {
            # shell_win.c adds non-client frame margin to min_w_pt/min_h_pt, so a 1050x750 px (700x500 pt) request
            # clamps to 715x537 pt on blade. Accept that min-size clamp window only for the 700x500 request.
            if (($expW -eq 700) -and ($expH -eq 500) -and ($script:WW -ge 700) -and ($script:WW -le 730) -and ($script:WH -ge 500) -and ($script:WH -le 550)) {
                $sizeOk = $true
            }
        }
        if (-not $sizeOk) { $stormOk = $false }
        $pSt = Get-PingMs 1500
        if ($pSt -lt 0 -or $pSt -gt 500) { $stormOk = $false } elseif ([double]$pSt -gt $stormMaxPing) { $stormMaxPing = [double]$pSt }
        if (($i % 3) -eq 2) {
            try { $script:ProcA.Refresh() } catch { }
            if ($script:ProcA.HasExited) { $stormOk = $false }
        }
    }
    if ($stormRan -ne 12) { $stormOk = $false }
    [TmFuzz]::ResizeWindow($script:Hwnd, 100, 40, 1500, 1125) | Out-Null
    Start-Sleep -Milliseconds 540
    Update-UiMetrics
    $wrEnd = [TmFuzz]::WindowRect($script:Hwnd)
    $rendEnd = Test-FrameRendered (Capture-Parked 140)
    if ($stormOk -and ($script:WW -eq 1000) -and ($script:WH -eq 750) -and $rendEnd.ok -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'geometry.resizeStorm12' ("12 rapid resizes @100ms over [1804x1352,1050x750,1224x1322,2200x1300,1500x1125]; " + ($obs -join ' ') + ("; maxPing={0}ms; restored 1500x1125 -> logical {1}x{2}" -f $stormMaxPing, $script:WW, $script:WH)) $stormMaxPing
    } else {
        Add-Fail 'geometry.resizeStorm12' ("stormOk={0} logical={1}x{2} rect=({3},{4},{5},{6}) rendered={7} maxPing={8} obs={9}" -f $stormOk, $script:WW, $script:WH, $wrEnd[0], $wrEnd[1], $wrEnd[2], $wrEnd[3], $rendEnd.ok, $stormMaxPing, ($obs -join ' ')) $stormMaxPing
    }

    # Maximize via caption button
    Update-UiMetrics
    $wwM = [double]$script:WW
    Post-Click ($wwM - 69.0) 16.0 780
    $pMax = Get-PingMs
    $zoomed1 = [TmFuzz]::IsZoomed($script:Hwnd)
    $fMax = Capture-Main
    $rendMax = Test-FrameRendered $fMax
    if ($zoomed1 -and ($pMax -ge 0) -and $rendMax.ok -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'geometry.maximize' ("caption Maximize click -> IsZoomed=true; logical={0}x{1} luma={2}" -f $script:WW, $script:WH, $rendMax.luma) $pMax
    } else {
        Add-Fail 'geometry.maximize' ("IsZoomed={0} ping={1} rendered={2}" -f $zoomed1, $pMax, $rendMax.ok) $pMax
    }
    # Restore via caption button
    Update-UiMetrics
    $wwM2 = [double]$script:WW
    Post-Click ($wwM2 - 69.0) 16.0 780
    $pRes = Get-PingMs
    $zoomed2 = [TmFuzz]::IsZoomed($script:Hwnd)
    Update-UiMetrics
    $wrR = [TmFuzz]::WindowRect($script:Hwnd)
    $restoredGeom = ([Math]::Abs($wrR[0] - 100) -le 2) -and ([Math]::Abs($wrR[1] - 40) -le 2) -and ([Math]::Abs(($wrR[2] - $wrR[0]) - 1500) -le 2) -and ([Math]::Abs(($wrR[3] - $wrR[1]) - 1125) -le 2)
    if ((-not $zoomed2) -and $restoredGeom -and ($pRes -ge 0) -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'geometry.restore' ("caption Restore click -> IsZoomed=false; rect=({0},{1}) {2}x{3}; ping={4}ms" -f $wrR[0], $wrR[1], ($wrR[2] - $wrR[0]), ($wrR[3] - $wrR[1]), $pRes) $pRes
    } else {
        Add-Fail 'geometry.restore' ("IsZoomed={0} restoredGeom={1} rect=({2},{3},{4},{5}) ping={6}" -f $zoomed2, $restoredGeom, $wrR[0], $wrR[1], $wrR[2], $wrR[3], $pRes) $pRes
    }
    # Minimize via caption button
    Update-UiMetrics
    if (($script:WW -ne 1000) -or ($script:WH -ne 750)) {
        [TmFuzz]::ResizeWindow($script:Hwnd, 100, 40, 1500, 1125) | Out-Null
        Start-Sleep -Milliseconds 320
        Update-UiMetrics
    }
    Post-Click ([double]$script:WW - 115.0) 16.0 780
    $pMin = Get-PingMs
    $iconic = [TmFuzz]::IsIconic($script:Hwnd)
    if ($iconic -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'geometry.minimize' ("caption Minimize click -> IsIconic=true (ping={0}ms)" -f $pMin) $pMin
    } else {
        Add-Fail 'geometry.minimize' ("IsIconic={0} ping={1}" -f $iconic, $pMin) $pMin
    }
    # Restore via ShowWindow(SW_RESTORE)
    [TmFuzz]::ShowWindow($script:Hwnd, 9) | Out-Null
    Start-Sleep -Milliseconds 780
    Update-UiMetrics
    $iconic2 = [TmFuzz]::IsIconic($script:Hwnd)
    $pSw = Get-PingMs
    $wrS = [TmFuzz]::WindowRect($script:Hwnd)
    $fSw = Capture-Parked 150
    $rendSw = Test-FrameRendered $fSw
    $restoredSw = ([Math]::Abs($wrS[0] - 100) -le 2) -and ([Math]::Abs($wrS[1] - 40) -le 2) -and ([Math]::Abs(($wrS[2] - $wrS[0]) - 1500) -le 2) -and ([Math]::Abs(($wrS[3] - $wrS[1]) - 1125) -le 2)
    if ((-not $iconic2) -and $restoredSw -and ($pSw -ge 0) -and $rendSw.ok -and (-not $script:ProcA.HasExited)) {
        Add-Pass 'geometry.swRestore' ("ShowWindow(SW_RESTORE) -> IsIconic=false; rect restored; rendered luma={0}; ping={1}ms" -f $rendSw.luma, $pSw) $pSw
    } else {
        Add-Fail 'geometry.swRestore' ("IsIconic={0} restoredGeom={1} rect=({2},{3},{4},{5}) ping={6} rendered={7}" -f $iconic2, $restoredSw, $wrS[0], $wrS[1], $wrS[2], $wrS[3], $pSw, $rendSw.ok) $pSw
    }

    # ========================================================================
    # PHASE 7: 250-step seeded randomized chaos / fuzz monkey
    # ========================================================================
    Write-Log '== Phase 7: Seeded randomized chaos / fuzz monkey ==' 'Cyan'
    function Get-ResSnapshot {
        try {
            $rp = Get-Process -Id $script:PidA -ErrorAction SilentlyContinue
            if ($null -eq $rp) { return $null }
            $rp.Refresh()
            $gr = [TmFuzz]::GuiResources([uint32]$script:PidA)
            return @{ gdi = [int]$gr[0]; user = [int]$gr[1]; handles = [int]$rp.HandleCount; ws = [Math]::Round(([double]$rp.WorkingSet64) / 1MB, 2); priv = [Math]::Round(([double]$rp.PrivateMemorySize64) / 1MB, 2) }
        } catch { return $null }
    }
    function Test-LeftSafe2 {
        param([double]$X, [double]$Y, [double]$Ww, [double]$Wh, $Excl)
        if (($X -ge ($Ww - 150.0)) -and ($Y -lt 44.0)) { return $false }
        if (($Y -ge 52.0) -and ($Y -le 102.0) -and ($X -ge ($Ww - 660.0))) { return $false }
        if (($X -ge ($Ww / 2.0 + 30.0)) -and ($X -le ($Ww / 2.0 + 215.0)) -and ($Y -ge ($Wh / 2.0 + 10.0)) -and ($Y -le ($Wh / 2.0 + 150.0))) { return $false }
        if ($null -ne $Excl) {
            foreach ($r in $Excl) {
                if (($X -ge $r.x0) -and ($X -le $r.x1) -and ($Y -ge $r.y0) -and ($Y -le $r.y1)) { return $false }
            }
        }
        return $true
    }

    # Settle on Processes tab for the pre-fuzz (post-warmup) baseline
    [TmFuzz]::PostExtTab($script:Hwnd, 0, 0) | Out-Null
    Start-Sleep -Milliseconds 280
    Post-Click 25.0 118.0 380
    $sgR0 = Get-SearchGeom
    Post-Click $sgR0.clearX $sgR0.clearY 320
    Park-Mouse
    Start-Sleep -Milliseconds 2000
    Update-UiMetrics
    $leakBase = Get-ResSnapshot

    $rng = [TmRng]::new([uint32]$Seed)
    $fLog = New-Object System.Collections.ArrayList
    $fCounts = @{ leftClick = 0; rightClick = 0; dblClick = 0; wheel = 0; sweep = 0; keyText = 0; tabJump = 0; resize = 0 }
    $fuzzOk = $true
    $failStep = 0; $failReason = ''; $failDesc = ''
    $maxPingF = 0.0; $checkpoints = 0
    $menuExcl = $null
    $vks = @(8, 9, 13, 27, 46)
    for ($step = 1; $step -le $script:FuzzSteps; $step++) {
        Update-UiMetrics
        $ww = [double]$script:WW; $wh = [double]$script:WH
        $roll = $rng.NextDouble()
        $desc = ''
        if ($roll -lt 0.35) {
            $x = 0.0; $y = 0.0; $foundPt = $false
            for ($try = 0; $try -lt 10; $try++) {
                $x = [double]$rng.Range(0, [Math]::Max(1, $script:WW - 1))
                $y = [double]$rng.Range(0, [Math]::Max(1, $script:WH - 1))
                if (Test-LeftSafe2 $x $y $ww $wh $menuExcl) { $foundPt = $true; break }
            }
            if (-not $foundPt) { $x = $ww * 0.45; $y = $wh * 0.30 }
            Post-Click $x $y 46
            $menuExcl = $null
            $fCounts.leftClick++
            $desc = ("LCLICK {0:F0},{1:F0}" -f $x, $y)
        } elseif ($roll -lt 0.45) {
            $x = 0.0; $y = 0.0
            for ($try = 0; $try -lt 8; $try++) {
                $x = [double]$rng.Range(0, [Math]::Max(1, $script:WW - 1))
                $y = [double]$rng.Range(0, [Math]::Max(1, $script:WH - 1))
                if (-not (($x -ge ($ww - 150.0)) -and ($y -lt 44.0))) { break }
            }
            $pxf = Pt2Px $x; $pyf = Pt2Px $y
            [TmFuzz]::PostMove($script:Hwnd, $pxf, $pyf) | Out-Null
            Start-Sleep -Milliseconds 20
            [TmFuzz]::PostRButtonDown($script:Hwnd, $pxf, $pyf) | Out-Null
            Start-Sleep -Milliseconds 30
            [TmFuzz]::PostRButtonUp($script:Hwnd, $pxf, $pyf) | Out-Null
            Start-Sleep -Milliseconds 110
            $menuExcl = New-Object System.Collections.ArrayList
            [void]$menuExcl.Add(@{ x0 = (MaxD 0.0 ($x - 18.0)); y0 = (MaxD 0.0 ($y - 18.0)); x1 = (MinD $ww ($x + 310.0)); y1 = (MinD $wh ($y + 390.0)) })
            if ($x -gt ($ww - 300.0)) { [void]$menuExcl.Add(@{ x0 = (MaxD 0.0 ($ww - 340.0)); y0 = 40.0; x1 = $ww; y1 = $wh }) }
            if ($y -gt ($wh - 360.0)) { [void]$menuExcl.Add(@{ x0 = 0.0; y0 = (MaxD 40.0 ($wh - 390.0)); x1 = $ww; y1 = $wh }) }
            $fCounts.rightClick++
            $desc = ("RCLICK {0:F0},{1:F0}" -f $x, $y)
        } elseif ($roll -lt 0.50) {
            $rwF = Get-RailW
            $x = $rwF + [double]$rng.Range(4, [Math]::Max(5, [int]($ww - $rwF - 10.0)))
            $y = 104.0 + [double]$rng.Range(4, [Math]::Max(5, [int]($wh - 110.0)))
            $pxf = Pt2Px $x; $pyf = Pt2Px $y
            [TmFuzz]::PostMove($script:Hwnd, $pxf, $pyf) | Out-Null
            Start-Sleep -Milliseconds 18
            [TmFuzz]::PostLButtonDblClk($script:Hwnd, $pxf, $pyf) | Out-Null
            Start-Sleep -Milliseconds 100
            $fCounts.dblClick++
            $desc = ("DBLCLK {0:F0},{1:F0}" -f $x, $y)
        } elseif ($roll -lt 0.60) {
            $x = 60.0 + [double]$rng.Range(0, [Math]::Max(1, [int]($ww - 90.0)))
            $y = 104.0 + [double]$rng.Range(0, [Math]::Max(1, [int]($wh - 130.0)))
            $nn = $rng.Range(1, 4)
            if ($rng.Range(0, 1) -eq 0) { $nn = -$nn }
            $pxf = Pt2Px $x; $pyf = Pt2Px $y
            [TmFuzz]::PostMove($script:Hwnd, $pxf, $pyf) | Out-Null
            Start-Sleep -Milliseconds 28
            $dd = -120
            if ($nn -gt 0) { $dd = 120 }
            $tot = [Math]::Abs($nn)
            for ($wi = 0; $wi -lt $tot; $wi++) {
                [TmFuzz]::PostWheel($script:Hwnd, $pxf, $pyf, $dd) | Out-Null
                Start-Sleep -Milliseconds 18
            }
            Start-Sleep -Milliseconds 80
            $fCounts.wheel++
            $desc = ("WHEEL {0} notches at {1:F0},{2:F0}" -f $nn, $x, $y)
        } elseif ($roll -lt 0.65) {
            $x0s = [double]$rng.Range(30, [Math]::Max(31, $script:WW - 30))
            $y0s = [double]$rng.Range(30, [Math]::Max(31, $script:WH - 30))
            $x1s = [double]$rng.Range(30, [Math]::Max(31, $script:WW - 30))
            $y1s = [double]$rng.Range(55, [Math]::Max(56, $script:WH - 30))
            for ($mi = 0; $mi -lt 8; $mi++) {
                $tx = $x0s + ($x1s - $x0s) * ($mi / 7.0)
                $ty = $y0s + ($y1s - $y0s) * ($mi / 7.0)
                [TmFuzz]::PostMove($script:Hwnd, (Pt2Px $tx), (Pt2Px $ty)) | Out-Null
                Start-Sleep -Milliseconds 14
            }
            $fCounts.sweep++
            $desc = ("SWEEP {0:F0},{1:F0}->{2:F0},{3:F0}" -f $x0s, $y0s, $x1s, $y1s)
        } elseif ($roll -lt 0.85) {
            $kind = $rng.Range(0, 10)
            if ($kind -lt 6) {
                $len = $rng.Range(1, 6)
                $sbTxt = ''
                for ($ci = 0; $ci -lt $len; $ci++) { $sbTxt += [char]$rng.Range(33, 126) }
                foreach ($ch in $sbTxt.ToCharArray()) {
                    [TmFuzz]::PostChar($script:Hwnd, [int]$ch) | Out-Null
                    Start-Sleep -Milliseconds 12
                }
                $desc = ("TEXT '{0}'" -f $sbTxt)
            } else {
                $idx = $kind - 6
                if ($idx -ge $vks.Count) { $idx = $vks.Count - 1 }
                $vk = [int]$vks[$idx]
                [TmFuzz]::PostKeyDown($script:Hwnd, $vk) | Out-Null
                Start-Sleep -Milliseconds 20
                [TmFuzz]::PostKeyUp($script:Hwnd, $vk) | Out-Null
                Start-Sleep -Milliseconds 45
                $desc = ("KEY vk={0}" -f $vk)
            }
            $fCounts.keyText++
        } elseif ($roll -lt 0.95) {
            $tj = $rng.Range(0, 7)
            $sj = $rng.Range(0, 40)
            [TmFuzz]::PostExtTab($script:Hwnd, $tj, $sj) | Out-Null
            Start-Sleep -Milliseconds 60
            $menuExcl = $null
            $fCounts.tabJump++
            $desc = ("TABJUMP tab={0} sub={1}" -f $tj, $sj)
        } else {
            $rwPx = $rng.Range(1050, 1900)
            $rhPx = $rng.Range(750, 1300)
            [TmFuzz]::ResizeWindow($script:Hwnd, 100, 40, $rwPx, $rhPx) | Out-Null
            Start-Sleep -Milliseconds 80
            $fCounts.resize++
            $desc = ("RESIZE {0}x{1}" -f $rwPx, $rhPx)
        }
        [void]$fLog.Add(("step {0}: {1}" -f $step, $desc))
        while ($fLog.Count -gt 40) { $fLog.RemoveAt(0) }
        if (($step % 10) -eq 0) {
            $checkpoints++
            $aliveF = $true
            try {
                $script:ProcA.Refresh()
                if ($script:ProcA.HasExited) { $aliveF = $false }
            } catch { $aliveF = $false }
            $pf = -1
            if ($aliveF -and [TmFuzz]::IsWindow($script:Hwnd)) { $pf = [TmFuzz]::Ping($script:Hwnd, 1500) }
            if ($pf -lt 0) { $aliveF = $false } elseif ($pf -gt $maxPingF) { $maxPingF = [double]$pf }
            if (-not $aliveF) {
                $fuzzOk = $false
                $failStep = $step
                $failDesc = $desc
                $failReason = ("alive=False ping={0} windowAlive={1}" -f $pf, [TmFuzz]::IsWindow($script:Hwnd))
                break
            }
        }
    }
    $fuzzLast20 = @($fLog | Select-Object -Last 20)
    if ($fuzzOk) {
        $actSummary = ($fCounts.Keys | Sort-Object | ForEach-Object { "$_=$($fCounts[$_])" }) -join ' '
        $script:FuzzReport = [ordered]@{ ok = $true; steps = $script:FuzzSteps; checkpoints = $checkpoints; maxPingMs = $maxPingF; counts = $fCounts }
        Add-Pass 'fuzz.monkey' ("{0} randomized actions completed; alive & ping<1500ms at {1} checkpoints (maxPing={2}ms); {3}" -f $script:FuzzSteps, $checkpoints, $maxPingF, $actSummary) $maxPingF
    } else {
        $shotF = Save-FailureShot 'fuzz.monkey'
        $script:FuzzReport = [ordered]@{ ok = $false; stepsCompleted = ($failStep - 1); failedStep = $failStep; failedAction = $failDesc; reason = $failReason; checkpoints = $checkpoints; maxPingMs = $maxPingF; counts = $fCounts; screenshot = $shotF; last20 = $fuzzLast20 }
        try { Set-Content -Path (Join-Path $script:OutDir 'fuzz_last20.txt') -Value ($fuzzLast20 -join "`r`n") -Encoding UTF8 } catch { }
        Add-Fail 'fuzz.monkey' ("failed at step {0} ({1}): {2}; last20 saved" -f $failStep, $failDesc, $failReason) $maxPingF -NoShot
    }

    # ---- Fuzz settle: 1500x1125, Processes tab, clear search/menus, 2s quiet ----
    [TmFuzz]::ResizeWindow($script:Hwnd, 100, 40, 1500, 1125) | Out-Null
    Start-Sleep -Milliseconds 320
    Update-UiMetrics
    if (-not $script:NavOpen) { Click-Hamburger 380 }
    Update-UiMetrics
    [TmFuzz]::PostExtTab($script:Hwnd, 0, 0) | Out-Null
    Start-Sleep -Milliseconds 280
    Post-Click 25.0 118.0 340
    Post-Click 25.0 118.0 340
    $sgR = Get-SearchGeom
    Post-Click $sgR.clearX $sgR.clearY 340
    Park-Mouse
    Start-Sleep -Milliseconds 2000
    $leakPost = Get-ResSnapshot

    # ========================================================================
    # PHASE 8: Resource leak gate
    # ========================================================================
    Write-Log '== Phase 8: Resource leak gate ==' 'Cyan'
    $gdiLimit = 30; $userLimit = 20; $handleLimit = 100; $wsWarn = 40.0
    if (($null -eq $leakBase) -or ($null -eq $leakPost)) {
        Add-Fail 'leak.resourceSnapshot' 'unable to read process resource counters' 0 -NoShot
    } else {
        $gdiDelta = $leakPost.gdi - $leakBase.gdi
        $userDelta = $leakPost.user - $leakBase.user
        $hDelta = $leakPost.handles - $leakBase.handles
        $wsDelta = [Math]::Round($leakPost.ws - $leakBase.ws, 2)
        $script:LeakReport = [ordered]@{
            baseline = [ordered]@{ gdi = $leakBase.gdi; user = $leakBase.user; handles = $leakBase.handles; workingSetMB = $leakBase.ws; privateMB = $leakBase.priv }
            postFuzz = [ordered]@{ gdi = $leakPost.gdi; user = $leakPost.user; handles = $leakPost.handles; workingSetMB = $leakPost.ws; privateMB = $leakPost.priv }
            deltas = [ordered]@{ gdi = $gdiDelta; user = $userDelta; handles = $hDelta; workingSetMB = $wsDelta }
            limits = [ordered]@{ gdi = $gdiLimit; user = $userLimit; handles = $handleLimit; workingSetWarnMB = $wsWarn }
        }
        if (($leakBase.gdi -le 0) -or ($leakPost.gdi -le 0)) {
            Add-Fail 'leak.gdiObjects' ("GetGuiResources unavailable: base={0} post={1}" -f $leakBase.gdi, $leakPost.gdi) 0 -NoShot
        } elseif ($gdiDelta -le $gdiLimit) {
            Add-Pass 'leak.gdiObjects' ("GDI objects {0} -> {1} (delta {2}, limit +{3})" -f $leakBase.gdi, $leakPost.gdi, $gdiDelta, $gdiLimit) 0
        } else {
            Add-Fail 'leak.gdiObjects' ("GDI objects {0} -> {1} (delta {2} > limit +{3})" -f $leakBase.gdi, $leakPost.gdi, $gdiDelta, $gdiLimit) 0 -NoShot
        }
        if (($leakBase.user -le 0) -or ($leakPost.user -le 0)) {
            Add-Fail 'leak.userObjects' ("GetGuiResources USER unavailable: base={0} post={1}" -f $leakBase.user, $leakPost.user) 0 -NoShot
        } elseif ($userDelta -le $userLimit) {
            Add-Pass 'leak.userObjects' ("USER objects {0} -> {1} (delta {2}, limit +{3})" -f $leakBase.user, $leakPost.user, $userDelta, $userLimit) 0
        } else {
            Add-Fail 'leak.userObjects' ("USER objects {0} -> {1} (delta {2} > limit +{3})" -f $leakBase.user, $leakPost.user, $userDelta, $userLimit) 0 -NoShot
        }
        if ($hDelta -le $handleLimit) {
            Add-Pass 'leak.handles' ("Handle count {0} -> {1} (delta {2}, limit +{3})" -f $leakBase.handles, $leakPost.handles, $hDelta, $handleLimit) 0
        } else {
            Add-Fail 'leak.handles' ("Handle count {0} -> {1} (delta {2} > limit +{3})" -f $leakBase.handles, $leakPost.handles, $hDelta, $handleLimit) 0 -NoShot
        }
        if ($wsDelta -gt $wsWarn) {
            Add-Warn 'leak.workingSetMB' ("WARN working set {0} -> {1} MB (delta +{2} MB > +{3} MB)" -f $leakBase.ws, $leakPost.ws, $wsDelta, $wsWarn) 0
        } else {
            Add-Pass 'leak.workingSetMB' ("Working set {0} -> {1} MB (delta {2} MB, warn > +{3} MB)" -f $leakBase.ws, $leakPost.ws, $wsDelta, $wsWarn) 0
        }
    }

    # Clean close of instance A
    $swClose = [System.Diagnostics.Stopwatch]::StartNew()
    [TmFuzz]::PostMessageW($script:Hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    $aClosed = $script:ProcA.WaitForExit(4500)
    $swClose.Stop()
    $aCode = $null
    if ($aClosed) { try { $aCode = $script:ProcA.ExitCode } catch { } }
    if ($aClosed -and ($aCode -eq 0)) {
        Add-Pass 'cleanup.instanceA.close' ("WM_CLOSE -> exited cleanly code=0 in {0}ms" -f $swClose.ElapsedMilliseconds) 0
    } else {
        Add-Fail 'cleanup.instanceA.close' ("closed={0} code={1} elapsed={2}ms" -f $aClosed, $aCode, $swClose.ElapsedMilliseconds) 0 -NoShot
        try { if (-not $script:ProcA.HasExited) { $script:ProcA.Kill() } } catch { }
    }
    $script:Hwnd = [IntPtr]::Zero
}
catch {
    $msg = $_.Exception.Message
    $pos = ''
    try { $pos = [string]$_.InvocationInfo.PositionMessage } catch { }
    Add-Fail 'harness.unhandledException' ("{0} @ {1}" -f $msg, ($pos -replace "`r?`n", ' ')) 0
}
finally {
    try { Stop-AllDummyProcs } catch { }
    try { Stop-AllSpawnedTaskMgrs } catch { }
    try { Clear-TmEnv } catch { }
    try { Write-Report } catch { Write-Host ('report error: ' + $_.Exception.Message) -ForegroundColor Red }
    try { Print-Scorecard } catch { Write-Host ('scorecard error: ' + $_.Exception.Message) -ForegroundColor Red }
    try { Set-Content -Path (Join-Path $script:OutDir 'fuzz_run.log') -Value ($script:LogLines -join "`r`n") -Encoding UTF8 } catch { }
}
if ($script:Summary.failed -gt 0) { exit 1 } else { exit 0 }