param(
  [string]$Exe = "C:\blood-work\taskmgr-blood\taskmgr-gui.exe",
  [string]$RefDir = "C:\tmp\tm-blade-ref",
  [string]$OutDir = "C:\tmp\tm-blade-final",
  [int]$Runs = 5
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:OurPid = $PID
$script:OutDir = $OutDir
$script:BgProc = $null
$script:IntMap = @{}

$cfgPath  = Join-Path $env:LOCALAPPDATA "Microsoft\Windows\TaskManager\settings.json"
$bakPath  = "C:\tmp\tm-blade-golden\settings.bak.json"
$bgScript = "C:\tmp\tm-blade-golden\bg.ps1"
$stockExe = Join-Path $env:WINDIR "System32\Taskmgr.exe"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

if ($Runs -lt 1) { $Runs = 1 }

if (-not (Test-Path -LiteralPath $OutDir)) {
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
}

# Always create the one-time golden backup before anything can touch settings.json.
$cfgExistedBefore = Test-Path -LiteralPath $cfgPath
if ($cfgExistedBefore -and (-not (Test-Path -LiteralPath $bakPath))) {
  $bakDir = Split-Path -Parent $bakPath
  if (-not (Test-Path -LiteralPath $bakDir)) { New-Item -ItemType Directory -Force -Path $bakDir | Out-Null }
  Copy-Item -LiteralPath $cfgPath -Destination $bakPath -Force
}

Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public delegate bool EnumProc(IntPtr h, IntPtr l);

[StructLayout(LayoutKind.Sequential)]
public struct RECT {
  public int Left;
  public int Top;
  public int Right;
  public int Bottom;
}

public class TmImageStats {
  public bool exists;
  public int width;
  public int height;
  public double mean_luma;
  public double non_dark_pct;
  public int distinct_colors;
  public bool blank;
}

public class TmDiffResult {
  public bool ok;
  public string status;
  public int ref_w;
  public int ref_h;
  public int our_w;
  public int our_h;
  public int w;
  public int h;
  public double mae;
  public double chrome_mae;
  public double pct_within_8;
  public double pct_within_16;
  public double rmse;
  public int max_channel_diff;
  public long pixels;
}

public class TmVerify {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lparam);
  [DllImport("user32.dll", EntryPoint = "GetClassNameW", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, StringBuilder sb, int maxCount);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, int dx, int dy, int d, UIntPtr e);
  public static void FocusClick(int x, int y) { SetCursorPos(x, y); System.Threading.Thread.Sleep(40); mouse_event(2,0,0,0,UIntPtr.Zero); mouse_event(4,0,0,0,UIntPtr.Zero); }
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll", EntryPoint = "PostMessageW", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool PostMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rc);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out RECT rc, int size);
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hdc);
  [DllImport("gdi32.dll")] public static extern uint GetPixel(IntPtr hdc, int x, int y);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdc, uint flags);

  // ---- Window discovery ---------------------------------------------------

  public static IntPtr FindWindowByPid(uint pid, string className) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      uint p = 0;
      GetWindowThreadProcessId(h, out p);
      if (p != pid) return true;
      if (className != null && className.Length > 0) {
        StringBuilder sb = new StringBuilder(128);
        GetClassNameW(h, sb, 128);
        if (sb.ToString() != className) return true;
      }
      found = h;
      return false;
    }, IntPtr.Zero);
    return found;
  }

  public static IntPtr FindWindowByClass(string className, uint pidFilter) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      if (className != null && className.Length > 0) {
        StringBuilder sb = new StringBuilder(128);
        GetClassNameW(h, sb, 128);
        if (sb.ToString() != className) return true;
      }
      if (pidFilter != 0) {
        uint p = 0;
        GetWindowThreadProcessId(h, out p);
        if (p != pidFilter) return true;
      }
      found = h;
      return false;
    }, IntPtr.Zero);
    return found;
  }

  public static RECT GetVisibleRect(IntPtr hWnd) {
    RECT rc;
    int hr = DwmGetWindowAttribute(hWnd, 9, out rc, 16);
    if (hr == 0) return rc;
    GetWindowRect(hWnd, out rc);
    return rc;
  }

  public static long GetScreenPixel(int x, int y) {
    IntPtr dc = GetDC(IntPtr.Zero);
    try {
      return (long)GetPixel(dc, x, y);
    } finally {
      ReleaseDC(IntPtr.Zero, dc);
    }
  }

  // ---- Painted-frame readiness check (CopyFromScreen, actual DWM rect) ------

  static Bitmap readyBmp = null;
  static Graphics readyG = null;
  static byte[] readyBuf = null;

  static void EnsureReadyBuffers() {
    if (readyBmp == null) {
      Bitmap b = new Bitmap(600, 360, PixelFormat.Format24bppRgb);
      Graphics g = Graphics.FromImage(b);
      g.CompositingMode = CompositingMode.SourceCopy;
      BitmapData bd = b.LockBits(new Rectangle(0, 0, 600, 360), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
      int stride = bd.Stride;
      b.UnlockBits(bd);
      readyBuf = new byte[stride * 360];
      readyBmp = b;
      readyG = g;
    }
  }

  public static bool IsReady(IntPtr hwnd) {
    if (hwnd == IntPtr.Zero || !IsWindowVisible(hwnd)) return false;
    RECT rc = GetVisibleRect(hwnd);
    int rw = rc.Right - rc.Left;
    int rh = rc.Bottom - rc.Top;
    if (rw < 580 || rh < 200) return false;
    const int SW = 600;
    const int SH = 360;
    try {
      EnsureReadyBuffers();
      readyG.CopyFromScreen(rc.Left, rc.Top, 0, 0, new Size(SW, SH), CopyPixelOperation.SourceCopy);
      BitmapData bd = readyBmp.LockBits(new Rectangle(0, 0, SW, SH), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
      int stride = bd.Stride;
      try {
        Marshal.Copy(bd.Scan0, readyBuf, 0, readyBuf.Length);
      } finally {
        readyBmp.UnlockBits(bd);
      }

      // 1) Title bar around (200, 20): not a white splash (R < 80) and not the flat dark backdrop.
      int tbOff = 20 * stride + 200 * 3;
      int tbB = readyBuf[tbOff];
      int tbG = readyBuf[tbOff + 1];
      int tbR = readyBuf[tbOff + 2];
      bool tbOk = (tbR < 80) && (tbR > 20 || tbG > 20 || tbB > 20);

      // 2) Card around (450, 95): #191919 within +-6, sampled over a small patch so title glyphs
      //    overlapping the point cannot produce a false negative.
      int cardMatch = 0;
      int cardTotal = 0;
      for (int y = 85; y <= 105; y++) {
        for (int x = 440; x <= 460; x++) {
          int off = y * stride + x * 3;
          int b = readyBuf[off];
          int g = readyBuf[off + 1];
          int r = readyBuf[off + 2];
          cardTotal++;
          if (Math.Abs(r - 25) <= 6 && Math.Abs(g - 25) <= 6 && Math.Abs(b - 25) <= 6) cardMatch++;
        }
      }
      double cardRatio = cardTotal > 0 ? ((double)cardMatch / (double)cardTotal) : 0.0;

      // 3) "Processes" title text: at least 30 bright pixels in x=370..560, y=90..135.
      int textCount = 0;
      for (int y = 90; y <= 135; y++) {
        for (int x = 370; x <= 560; x++) {
          int off = y * stride + x * 3;
          if (readyBuf[off + 2] > 120) textCount++;
        }
      }
      return tbOk && (cardRatio >= 0.25) && (textCount >= 30);
    } catch {
      return false;
    }
  }

  // ---- Capture / input helpers ---------------------------------------------

  public static void Grab(int x, int y, int w, int h, string path) {
    using (Bitmap b = new Bitmap(w, h, PixelFormat.Format24bppRgb)) {
      using (Graphics g = Graphics.FromImage(b)) {
        g.CopyFromScreen(x, y, 0, 0, new Size(w, h), CopyPixelOperation.SourceCopy);
      }
      b.Save(path, ImageFormat.Png);
    }
  }

  public static bool GrabPrintWindow(IntPtr hwnd, int w, int h, string path) {
    try {
      using (Bitmap b = new Bitmap(w, h, PixelFormat.Format24bppRgb)) {
        using (Graphics g = Graphics.FromImage(b)) {
          IntPtr hdc = g.GetHdc();
          bool ok = PrintWindow(hwnd, hdc, 2);
          g.ReleaseHdc(hdc);
          if (!ok) return false;
        }
        b.Save(path, ImageFormat.Png);
        return true;
      }
    } catch {
      return false;
    }
  }

  public static IntPtr MakeLParam(int x, int y) {
    long v = (((long)(uint)(y & 0xFFFF)) << 16) | (long)(uint)(x & 0xFFFF);
    return new IntPtr(v);
  }

  public static IntPtr MakeWheelWParam(int delta) {
    uint v = ((uint)(delta & 0xFFFF)) << 16;
    return new IntPtr(unchecked((int)v));
  }

  public static void PostTab(IntPtr h, int tab, int sub) {
    PostMessageW(h, 0x8000u + 42u, new IntPtr(tab), new IntPtr(sub));
  }

  public static void Click(IntPtr h, int x, int y) {
    IntPtr lp = MakeLParam(x, y);
    PostMessageW(h, 0x0200u, IntPtr.Zero, lp);
    Thread.Sleep(25);
    PostMessageW(h, 0x0201u, new IntPtr(1), lp);
    Thread.Sleep(55);
    PostMessageW(h, 0x0202u, IntPtr.Zero, lp);
  }

  public static void RightClick(IntPtr h, int x, int y) {
    IntPtr lp = MakeLParam(x, y);
    PostMessageW(h, 0x0200u, new IntPtr(2), lp);
    Thread.Sleep(25);
    PostMessageW(h, 0x0204u, new IntPtr(2), lp);
    Thread.Sleep(55);
    PostMessageW(h, 0x0205u, IntPtr.Zero, lp);
  }

  public static void Wheel(IntPtr h, int delta, int screenX, int screenY, int notches) {
    IntPtr wp = MakeWheelWParam(delta);
    IntPtr lp = MakeLParam(screenX, screenY);
    for (int i = 0; i < notches; i++) {
      PostMessageW(h, 0x020Au, wp, lp);
      Thread.Sleep(90);
    }
  }

  public static void PostChar(IntPtr h, char c) {
    PostMessageW(h, 0x0102u, new IntPtr((int)c), IntPtr.Zero);
  }

  // ---- Image helpers -------------------------------------------------------

  static Bitmap To24(Bitmap src) {
    Bitmap b = new Bitmap(src.Width, src.Height, PixelFormat.Format24bppRgb);
    using (Graphics g = Graphics.FromImage(b)) {
      g.CompositingMode = CompositingMode.SourceCopy;
      g.InterpolationMode = InterpolationMode.NearestNeighbor;
      g.PixelOffsetMode = PixelOffsetMode.Half;
      g.SmoothingMode = SmoothingMode.None;
      g.DrawImage(src, new Rectangle(0, 0, src.Width, src.Height), new Rectangle(0, 0, src.Width, src.Height), GraphicsUnit.Pixel);
    }
    return b;
  }

  public static TmImageStats InspectImage(string path) {
    TmImageStats s = new TmImageStats();
    if (!File.Exists(path)) { s.blank = true; return s; }
    s.exists = true;
    using (Bitmap src = new Bitmap(path)) {
      s.width = src.Width;
      s.height = src.Height;
      using (Bitmap b = To24(src)) {
        BitmapData bd = b.LockBits(new Rectangle(0, 0, b.Width, b.Height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        int stride = bd.Stride;
        byte[] buf = new byte[stride * b.Height];
        Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
        b.UnlockBits(bd);
        int step = 4;
        long total = 0;
        long nonDark = 0;
        double lsum = 0.0;
        Dictionary<int, bool> colors = new Dictionary<int, bool>();
        for (int y = 0; y < b.Height; y += step) {
          for (int x = 0; x < b.Width; x += step) {
            int off = y * stride + x * 3;
            int bb = buf[off];
            int gg = buf[off + 1];
            int rr = buf[off + 2];
            total++;
            double luma = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb;
            lsum += luma;
            if (luma > 16.0) nonDark++;
            if (colors.Count < 5000) {
              int key = (rr << 16) | (gg << 8) | bb;
              if (!colors.ContainsKey(key)) colors[key] = true;
            }
          }
        }
        s.mean_luma = total > 0 ? (lsum / (double)total) : 0.0;
        s.non_dark_pct = total > 0 ? (100.0 * (double)nonDark / (double)total) : 0.0;
        s.distinct_colors = colors.Count;
        s.blank = (s.non_dark_pct < 2.0) || (s.distinct_colors < 8);
      }
    }
    return s;
  }

  // Full-resolution pixel diff + 3-way diff PNG: ref | ours | 4x |dRGB|.
  public static TmDiffResult Analyze(string refPath, string ourPath, string diffPath) {
    TmDiffResult res = new TmDiffResult();
    res.status = "not_run";
    if (!File.Exists(refPath)) { res.status = "missing_ref"; return res; }
    if (!File.Exists(ourPath)) { res.status = "missing_ours"; return res; }
    using (Bitmap ra0 = new Bitmap(refPath))
    using (Bitmap rb0 = new Bitmap(ourPath)) {
      res.ref_w = ra0.Width;
      res.ref_h = ra0.Height;
      res.our_w = rb0.Width;
      res.our_h = rb0.Height;
      int w = Math.Min(ra0.Width, rb0.Width);
      int h = Math.Min(ra0.Height, rb0.Height);
      res.w = w;
      res.h = h;
      if (w <= 0 || h <= 0) { res.status = "empty"; return res; }
      using (Bitmap ra = To24(ra0))
      using (Bitmap rb = To24(rb0))
      using (Bitmap od = new Bitmap(w * 3, h, PixelFormat.Format24bppRgb)) {
        BitmapData bdA = ra.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        BitmapData bdB = rb.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        BitmapData bdO = od.LockBits(new Rectangle(0, 0, w * 3, h), ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
        try {
          int sA = bdA.Stride;
          int sB = bdB.Stride;
          int sO = bdO.Stride;
          byte[] a = new byte[sA * h];
          byte[] b = new byte[sB * h];
          byte[] o = new byte[sO * h];
          Marshal.Copy(bdA.Scan0, a, 0, a.Length);
          Marshal.Copy(bdB.Scan0, b, 0, b.Length);
          double sum = 0.0;
          double csum = 0.0;
          long cn = 0;
          long within8 = 0;
          long within16 = 0;
          double sumsq = 0.0;
          int maxDiff = 0;
          int railPx = (w < 1500) ? 76 : 364;
          for (int y = 0; y < h; y++) {
            int oA = y * sA;
            int oB = y * sB;
            int oO = y * sO;
            for (int x = 0; x < w; x++) {
              int i3 = x * 3;
              int ba = a[oA + i3];
              int ga = a[oA + i3 + 1];
              int r0 = a[oA + i3 + 2];
              int bb = b[oB + i3];
              int gb = b[oB + i3 + 1];
              int r1 = b[oB + i3 + 2];
              int db = Math.Abs(ba - bb);
              int dg = Math.Abs(ga - gb);
              int dr = Math.Abs(r0 - r1);
              double d = (dr + dg + db) / 3.0;
              sum += d;
              sumsq += (double)(dr * dr + dg * dg + db * db);
              if (dr > maxDiff) maxDiff = dr;
              if (dg > maxDiff) maxDiff = dg;
              if (db > maxDiff) maxDiff = db;
              if (dr <= 8 && dg <= 8 && db <= 8) within8++;
              if (dr <= 16 && dg <= 16 && db <= 16) within16++;
              if (y < 155 || x < railPx) {
                csum += d;
                cn++;
              }
              o[oO + i3] = (byte)ba;
              o[oO + i3 + 1] = (byte)ga;
              o[oO + i3 + 2] = (byte)r0;
              int m3 = (w + x) * 3;
              o[oO + m3] = (byte)bb;
              o[oO + m3 + 1] = (byte)gb;
              o[oO + m3 + 2] = (byte)r1;
              int d3 = (w * 2 + x) * 3;
              o[oO + d3] = (byte)Math.Min(255, db * 4);
              o[oO + d3 + 1] = (byte)Math.Min(255, dg * 4);
              o[oO + d3 + 2] = (byte)Math.Min(255, dr * 4);
            }
          }
          Marshal.Copy(o, 0, bdO.Scan0, o.Length);
          long pixels = (long)w * (long)h;
          res.pixels = pixels;
          res.mae = pixels > 0 ? (sum / (double)pixels) : 0.0;
          res.chrome_mae = cn > 0 ? (csum / (double)cn) : 0.0;
          res.pct_within_8 = pixels > 0 ? (100.0 * (double)within8 / (double)pixels) : 0.0;
          res.pct_within_16 = pixels > 0 ? (100.0 * (double)within16 / (double)pixels) : 0.0;
          res.rmse = pixels > 0 ? Math.Sqrt(sumsq / (3.0 * (double)pixels)) : 0.0;
          res.max_channel_diff = maxDiff;
        } finally {
          ra.UnlockBits(bdA);
          rb.UnlockBits(bdB);
          od.UnlockBits(bdO);
        }
        if (diffPath != null && diffPath.Length > 0) od.Save(diffPath, ImageFormat.Png);
      }
      if (res.ref_w != res.our_w || res.ref_h != res.our_h) res.status = "size_mismatch";
      else res.status = "ok";
      res.ok = true;
    }
    return res;
  }

  // ---- 1:1 native-pixel stacked zoom crop ----------------------------------

  static void BlitCrop(Bitmap src, Bitmap dst, int sx, int sy, int dx, int dy, int cw, int ch) {
    BitmapData sd = src.LockBits(new Rectangle(0, 0, src.Width, src.Height), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
    BitmapData dd = dst.LockBits(new Rectangle(0, 0, dst.Width, dst.Height), ImageLockMode.ReadWrite, PixelFormat.Format24bppRgb);
    try {
      int sstride = sd.Stride;
      int dstride = dd.Stride;
      byte[] sbuf = new byte[sstride * src.Height];
      byte[] dbuf = new byte[dstride * dst.Height];
      Marshal.Copy(sd.Scan0, sbuf, 0, sbuf.Length);
      Marshal.Copy(dd.Scan0, dbuf, 0, dbuf.Length);
      for (int y = 0; y < ch; y++) {
        int syy = sy + y;
        if (syy < 0 || syy >= src.Height) continue;
        int dyy = dy + y;
        if (dyy < 0 || dyy >= dst.Height) continue;
        for (int x = 0; x < cw; x++) {
          int sxx = sx + x;
          if (sxx < 0 || sxx >= src.Width) continue;
          int dxx = dx + x;
          if (dxx < 0 || dxx >= dst.Width) continue;
          int si = syy * sstride + sxx * 3;
          int di = dyy * dstride + dxx * 3;
          dbuf[di] = sbuf[si];
          dbuf[di + 1] = sbuf[si + 1];
          dbuf[di + 2] = sbuf[si + 2];
        }
      }
      Marshal.Copy(dbuf, 0, dd.Scan0, dbuf.Length);
    } finally {
      src.UnlockBits(sd);
      dst.UnlockBits(dd);
    }
  }

  public static bool MakeZoom(string refPath, string ourPath, int sx, int sy, int cw, int ch, string outPath) {
    if (!File.Exists(refPath) || !File.Exists(ourPath)) return false;
    if (cw <= 0 || ch <= 0) return false;
    int totalH = ch * 2 + 42;
    using (Bitmap ra0 = new Bitmap(refPath))
    using (Bitmap rb0 = new Bitmap(ourPath))
    using (Bitmap ra = To24(ra0))
    using (Bitmap rb = To24(rb0))
    using (Bitmap o = new Bitmap(cw, totalH, PixelFormat.Format24bppRgb)) {
      using (Graphics g = Graphics.FromImage(o)) {
        g.Clear(Color.FromArgb(12, 12, 12));
        using (SolidBrush band = new SolidBrush(Color.FromArgb(18, 18, 18))) {
          g.FillRectangle(band, 0, 0, cw, 20);
          g.FillRectangle(band, 0, 22 + ch, cw, 20);
        }
        using (SolidBrush mag = new SolidBrush(Color.FromArgb(255, 0, 255))) {
          g.FillRectangle(mag, 0, 20 + ch, cw, 2);
        }
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        using (Font f = new Font("Segoe UI", 9f, FontStyle.Regular, GraphicsUnit.Point))
        using (SolidBrush ink = new SolidBrush(Color.FromArgb(235, 235, 235))) {
          g.DrawString("REF", f, ink, 8f, 1f);
          g.DrawString("OURS", f, ink, 8f, 23f + ch);
        }
      }
      BlitCrop(ra, o, sx, sy, 0, 20, cw, ch);
      BlitCrop(rb, o, sx, sy, 0, 42 + ch, cw, ch);
      o.Save(outPath, ImageFormat.Png);
    }
    return true;
  }

  // ---- 4x2 contact sheet ---------------------------------------------------

  public static bool MakeContactSheet(string outPath, string[] imgPaths, string[] labels, int cols, int thumbW, int thumbH) {
    int n = imgPaths.Length;
    if (n == 0) return false;
    int rows = (n + cols - 1) / cols;
    int margin = 18;
    int gap = 14;
    int labelH = 26;
    int titleH = 38;
    int W = margin * 2 + cols * thumbW + (cols - 1) * gap;
    int H = margin + titleH + rows * (labelH + thumbH) + (rows - 1) * gap + margin;
    using (Bitmap sheet = new Bitmap(W, H, PixelFormat.Format24bppRgb)) {
      using (Graphics g = Graphics.FromImage(sheet)) {
        g.Clear(Color.FromArgb(14, 14, 16));
        g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.PixelOffsetMode = PixelOffsetMode.HighQuality;
        g.SmoothingMode = SmoothingMode.HighQuality;
        using (Font tf = new Font("Segoe UI", 14f, FontStyle.Bold, GraphicsUnit.Point))
        using (Font lf = new Font("Segoe UI", 10f, FontStyle.Regular, GraphicsUnit.Point))
        using (SolidBrush titleBrush = new SolidBrush(Color.FromArgb(240, 240, 240)))
        using (SolidBrush labelBrush = new SolidBrush(Color.FromArgb(210, 210, 210)))
        using (SolidBrush missBrush = new SolidBrush(Color.FromArgb(150, 150, 150)))
        using (SolidBrush cellBg = new SolidBrush(Color.FromArgb(24, 24, 26)))
        using (Pen framePen = new Pen(Color.FromArgb(52, 52, 58), 1f)) {
          g.DrawString("Blood Task Manager - interactive states & performance sub-views (blade, 1.5x)", tf, titleBrush, margin, 12f);
          for (int i = 0; i < n; i++) {
            int col = i % cols;
            int row = i / cols;
            int cx = margin + col * (thumbW + gap);
            int cy = margin + titleH + row * (labelH + thumbH + gap);
            string label = (labels != null && i < labels.Length) ? labels[i] : Path.GetFileName(imgPaths[i]);
            g.DrawString(label, lf, labelBrush, cx + 2, cy + 3);
            Rectangle imgRect = new Rectangle(cx, cy + labelH, thumbW, thumbH);
            g.FillRectangle(cellBg, imgRect);
            if (imgPaths[i] != null && File.Exists(imgPaths[i])) {
              try {
                using (Image img = Image.FromFile(imgPaths[i])) {
                  double scale = Math.Min((double)thumbW / (double)img.Width, (double)thumbH / (double)img.Height);
                  int dw = (int)Math.Round((double)img.Width * scale);
                  int dh = (int)Math.Round((double)img.Height * scale);
                  int ox = cx + (thumbW - dw) / 2;
                  int oy = cy + labelH + (thumbH - dh) / 2;
                  g.DrawImage(img, new Rectangle(ox, oy, dw, dh));
                }
              } catch {
                g.DrawString("(unreadable)", lf, missBrush, cx + 12, cy + labelH + 12);
              }
            } else {
              g.DrawString("(missing)", lf, missBrush, cx + 12, cy + labelH + 12);
            }
            g.DrawRectangle(framePen, imgRect);
          }
        }
      }
      sheet.Save(outPath, ImageFormat.Png);
    }
    return true;
  }
}
'@

[void][TmVerify]::SetProcessDpiAwarenessContext([IntPtr](-4))

# ---------------------------------------------------------------------------
# Process / helper management
# ---------------------------------------------------------------------------

function Stop-TaskmgrGui {
  Get-Process -Name "taskmgr-gui" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

function Stop-Stock {
  $ourPid = $script:OurPid
  for ($w = 0; $w -lt 80; $w++) {
    $ps = @(Get-Process -Name "Taskmgr" -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $ourPid -and $_.ProcessName -eq "Taskmgr" })
    foreach ($x in $ps) {
      try { Stop-Process -Id $x.Id -Force -ErrorAction SilentlyContinue } catch {}
      try { & taskkill.exe /F /PID $x.Id 2>$null | Out-Null } catch {}
    }
    $h = [TmVerify]::FindWindowByClass("TaskManagerWindow", 0)
    if ($ps.Count -eq 0 -and $h -eq [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 50
  }
}

function Stop-BgHelper {
  param([System.Diagnostics.Process]$Proc = $null)
  if ($Proc -ne $null) {
    try {
      if (-not $Proc.HasExited) { Stop-Process -Id $Proc.Id -Force -ErrorAction SilentlyContinue }
    } catch {}
  }
  try {
    $ourPid = $script:OurPid
    Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
      Where-Object { $_.ProcessId -ne $ourPid -and $_.CommandLine -and ($_.CommandLine -like '*tm-blade-golden*bg.ps1*') } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
}

function Reset-GuiProcesses {
  Stop-TaskmgrGui
  Stop-Stock
  Start-Sleep -Milliseconds 300
}

function Start-BgHelper {
  if (-not (Test-Path -LiteralPath $bgScript)) {
    Write-Warning "bg.ps1 helper not found at $bgScript; continuing without it."
    Start-Sleep -Milliseconds 1000
    return $null
  }
  $shellExe = "powershell.exe"
  $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
  if ($pwshCmd -ne $null) { $shellExe = $pwshCmd.Source }
  $p = Start-Process -FilePath $shellExe -ArgumentList @("-NoProfile", "-WindowStyle", "Hidden", "-File", $bgScript) -PassThru -WindowStyle Hidden
  $bh = [IntPtr]::Zero
  for ($k = 0; $k -lt 120; $k++) {
    if ($p.HasExited) { break }
    $bh = [TmVerify]::FindWindowByPid([uint32]$p.Id, "")
    if ($bh -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 50
  }
  if ($bh -ne [IntPtr]::Zero) {
    # HWND_BOTTOM = 1; SWP_NOSIZE(1) | SWP_NOMOVE(2) | SWP_NOACTIVATE(0x10) = 0x13
    [void][TmVerify]::SetWindowPos($bh, [IntPtr](1), 0, 0, 0, 0, 0x0013)
  } else {
    Write-Warning "bg.ps1 helper window was not found; continuing."
  }
  Start-Sleep -Milliseconds 1000
  return $p
}

function Ensure-BgHelper {
  if (($script:BgProc -eq $null) -or $script:BgProc.HasExited) {
    $script:BgProc = Start-BgHelper
  }
}

function Get-Median {
  param($Values)
  $arr = @($Values)
  if ($arr.Count -eq 0) { return 0.0 }
  $s = @($arr | Sort-Object)
  $n = $s.Count
  if (($n % 2) -eq 1) { return [double]$s[[int]($n / 2)] }
  return ([double]$s[$n / 2 - 1] + [double]$s[$n / 2]) / 2.0
}

function Get-RunningProcess {
  param([string]$Name)
  return Get-Process -Name $Name -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $script:OurPid } | Select-Object -First 1
}

try {

# ---------------------------------------------------------------------------
# Part 1: full-resolution pixel diff + zooms
# ---------------------------------------------------------------------------

Write-Output "=== Part 1: Full-Resolution Pixel Diff (blade) ==="
Write-Output "Exe: $Exe"
Write-Output "Ref: $RefDir"
Write-Output "Out: $OutDir"

Reset-GuiProcesses
Stop-BgHelper -Proc $null
$script:BgProc = Start-BgHelper

$cases = @(
  @("0_processes",    0, 0, 1, 109, 30, 1804, 1352),
  @("1_perf_mem",     1, 1, 1, 109, 30, 1804, 1352),
  @("1_perf_cpu",     1, 0, 1, 109, 30, 1804, 1352),
  @("2_app_history",  2, 0, 1, 109, 30, 1804, 1352),
  @("3_startup",      3, 0, 1, 109, 30, 1804, 1352),
  @("4_users",        4, 0, 1, 109, 30, 1804, 1352),
  @("5_details",      5, 0, 1, 109, 30, 1804, 1352),
  @("6_services",     6, 0, 1, 109, 30, 1804, 1352),
  @("7_settings",     7, 0, 1, 109, 30, 1804, 1352),
  @("sbs_0_processes",0, 0, 0, 89, 40, 1224, 1322)
)

$diffEntries = @()
foreach ($c in $cases) {
  $name = [string]$c[0]
  $tab  = [int]$c[1]
  $sub  = [int]$c[2]
  $nav  = [int]$c[3]
  $px   = [int]$c[4]
  $py   = [int]$c[5]
  $pw   = [int]$c[6]
  $ph   = [int]$c[7]

  $env:TASKMGR_ALLOW_MULTI = "1"
  $env:TASKMGR_POS  = "$px,$py"
  $env:TASKMGR_SIZE = "${pw}x${ph}"
  $env:TASKMGR_TAB  = "$tab"
  $env:TASKMGR_SUB  = "$sub"
  $env:TASKMGR_NAV  = "$nav"

  Stop-TaskmgrGui
  Start-Sleep -Milliseconds 120
  $p = Start-Process -FilePath $Exe -PassThru
  $hw = [IntPtr]::Zero
  for ($k = 0; $k -lt 250; $k++) {
    if ($p.HasExited) { break }
    $hw = [TmVerify]::FindWindowByPid([uint32]$p.Id, "BloodUiWindowClass")
    if ($hw -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 20
  }
  if ($hw -ne [IntPtr]::Zero) {
    [void][TmVerify]::ShowWindow($hw, 5)
    [void][TmVerify]::SetWindowPos($hw, [IntPtr](-1), $px, $py, $pw, $ph, 0x0040)
    [void][TmVerify]::SetWindowPos($hw, [IntPtr](-1), $px, $py, $pw, $ph, 0x0040)
    Start-Sleep -Milliseconds 120
    [void][TmVerify]::SetForegroundWindow($hw)
    [TmVerify]::FocusClick($px + 220, $py + 20)
  }

  # 2000 ms after the window is visible so icons and telemetry fully settle.
  Start-Sleep -Milliseconds 2000

  $shotPath = Join-Path $OutDir ("ours_{0}.png" -f $name)
  $refPath  = Join-Path $RefDir ("{0}.png" -f $name)
  $diffPath = Join-Path $OutDir ("diff_{0}.png" -f $name)
  $st = $null
  $blank = $true
  $grabErr = ""
  for ($try = 0; $try -lt 3; $try++) {
    try {
      [TmVerify]::Grab($px, $py, $pw, $ph, $shotPath)
      $grabErr = ""
      $st = [TmVerify]::InspectImage($shotPath)
      if (-not $st.blank) { $blank = $false; break }
    } catch {
      $grabErr = $_.Exception.Message
    }
    Start-Sleep -Milliseconds 1500
  }
  if ($st -eq $null) { $st = [TmVerify]::InspectImage($shotPath) }
  $captured = ($hw -ne [IntPtr]::Zero) -and (Test-Path -LiteralPath $shotPath)

  if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 80

  $refExists = Test-Path -LiteralPath $refPath
  $diff = $null
  if ($refExists) {
    $diff = [TmVerify]::Analyze($refPath, $shotPath, $diffPath)
  }
  $statusText = "missing_ref"
  if ($refExists) {
    $statusText = $diff.status
    if ($blank) { $statusText = $statusText + "+blank_ours" }
    if ($grabErr -ne "") { $statusText = $statusText + "+grab_error" }
  }
  $entry = [ordered]@{
    name = $name
    tab = $tab
    sub = $sub
    nav = $nav
    rect = @($px, $py, $pw, $ph)
    ref = $refPath
    ours = $shotPath
    diff = $diffPath
    ref_exists = $refExists
    captured = $captured
    blank = $blank
    status = $statusText
    error = $grabErr
    image_width = $st.width
    image_height = $st.height
    non_dark_pct = [math]::Round($st.non_dark_pct, 2)
    distinct_colors = $st.distinct_colors
    ref_width = 0
    ref_height = 0
    width = 0
    height = 0
    mae = 0.0
    chrome_mae = 0.0
    pct_within_8 = 0.0
    pct_within_16 = 0.0
    rmse = 0.0
    max_channel_diff = 0
  }
  if ($diff -ne $null -and $refExists) {
    $entry["ref_width"] = $diff.ref_w
    $entry["ref_height"] = $diff.ref_h
    $entry["width"] = $diff.w
    $entry["height"] = $diff.h
    $entry["mae"] = [math]::Round($diff.mae, 3)
    $entry["chrome_mae"] = [math]::Round($diff.chrome_mae, 3)
    $entry["pct_within_8"] = [math]::Round($diff.pct_within_8, 2)
    $entry["pct_within_16"] = [math]::Round($diff.pct_within_16, 2)
    $entry["rmse"] = [math]::Round($diff.rmse, 3)
    $entry["max_channel_diff"] = $diff.max_channel_diff
  }
  $diffEntries += $entry
  if ($refExists) {
    Write-Output ("  DIFF {0,-17} {1}x{2}  MAE={3,6:F2}  chromeMAE={4,6:F2}  within8={5,6:F2}%  blank={6}  status={7}" -f $name, $entry["width"], $entry["height"], $entry["mae"], $entry["chrome_mae"], $entry["pct_within_8"], $blank, $statusText)
  } else {
    Write-Output ("  DIFF {0,-17} captured={1} blank={2} status={3} (ref missing: {4})" -f $name, $captured, $blank, $statusText, $refPath)
  }
}

# 1:1 native-pixel stacked zoom crops.
$zoomSpecs = @(
  @{ file = "zoom_proc.png";     ref = "0_processes.png";  x = 0;   y = 0;   w = 1804; h = 420  },
  @{ file = "zoom_perf_mem.png"; ref = "1_perf_mem.png";   x = 364; y = 140; w = 1440; h = 1120 },
  @{ file = "zoom_perf_cpu.png"; ref = "1_perf_cpu.png";   x = 364; y = 140; w = 1440; h = 1120 },
  @{ file = "zoom_details.png";  ref = "5_details.png";    x = 0;   y = 0;   w = 1804; h = 420  },
  @{ file = "zoom_services.png"; ref = "6_services.png";   x = 0;   y = 0;   w = 1804; h = 420  }
)
$zoomEntries = @()
foreach ($z in $zoomSpecs) {
  $zRef = Join-Path $RefDir $z.ref
  $zOurName = "ours_" + $z.ref
  $zOur = Join-Path $OutDir $zOurName
  $zOut = Join-Path $OutDir $z.file
  $zOk = $false
  $zStatus = "missing_input"
  $zErr = ""
  if ((Test-Path -LiteralPath $zRef) -and (Test-Path -LiteralPath $zOur)) {
    try {
      $zOk = [TmVerify]::MakeZoom($zRef, $zOur, [int]$z.x, [int]$z.y, [int]$z.w, [int]$z.h, $zOut)
      if ($zOk) { $zStatus = "ok" } else { $zStatus = "failed" }
    } catch {
      $zErr = $_.Exception.Message
      $zStatus = "error"
    }
  } elseif (-not (Test-Path -LiteralPath $zRef)) {
    $zStatus = "missing_ref"
  } else {
    $zStatus = "missing_ours"
  }
  $zoomEntries += [ordered]@{
    file = $zOut
    ref = $zRef
    ours = $zOur
    crop = @([int]$z.x, [int]$z.y, [int]$z.w, [int]$z.h)
    ok = $zOk
    status = $zStatus
    error = $zErr
  }
  Write-Output ("  ZOOM {0,-18} crop=({1},{2} {3}x{4}) {5}" -f $z.file, $z.x, $z.y, $z.w, $z.h, $zStatus)
}

# ---------------------------------------------------------------------------
# Part 2: interactive states & performance sub-views (persistent instance)
# ---------------------------------------------------------------------------

Write-Output ""
Write-Output "=== Part 2: Interactive States & Performance Sub-Views ==="

$intSpecs = @(
  @{ name = "int_perf_disk";     label = "int_perf_disk.png - Performance: Disk";           desc = "WM_APP+42 tab=1 sub=2 (Disk 0)" },
  @{ name = "int_perf_net";      label = "int_perf_net.png - Performance: Network";         desc = "WM_APP+42 tab=1 sub=18 (Network 0)" },
  @{ name = "int_perf_gpu0";     label = "int_perf_gpu0.png - Performance: GPU 0";          desc = "WM_APP+42 tab=1 sub=34 (GPU 0)" },
  @{ name = "int_perf_gpu1";     label = "int_perf_gpu1.png - Performance: GPU 1";          desc = "WM_APP+42 tab=1 sub=35 (GPU 1)" },
  @{ name = "int_proc_menu";     label = "int_proc_menu.png - Processes: row 3 menu";       desc = "Right-click row 3 at physical (600,390)" },
  @{ name = "int_proc_sort_mem"; label = "int_proc_sort_mem.png - Processes: Memory sort";  desc = "Click Memory header at physical (1057,195)" },
  @{ name = "int_proc_scroll";   label = "int_proc_scroll.png - Processes: scrolled";       desc = "6 WM_MOUSEWHEEL notches down (screen coords)" },
  @{ name = "int_modal_run";     label = "int_modal_run.png - Run new task modal";          desc = "Click Run new task near top-right of command bar" }
)

function Save-IntShot {
  param([string]$Name, [string]$Desc)
  $path = Join-Path $script:OutDir ($Name + ".png")
  $blank = $true
  $err = ""
  $st = $null
  try {
    [TmVerify]::Grab(109, 30, 1804, 1352, $path)
    $st = [TmVerify]::InspectImage($path)
    if ($st.blank) {
      Start-Sleep -Milliseconds 900
      [TmVerify]::Grab(109, 30, 1804, 1352, $path)
      $st = [TmVerify]::InspectImage($path)
    }
    $blank = [bool]$st.blank
  } catch {
    $err = $_.Exception.Message
  }
  $entry = [ordered]@{
    name = $Name
    file = $path
    description = $Desc
    exists = (Test-Path -LiteralPath $path)
    blank = $blank
    error = $err
    width = 0
    height = 0
    non_dark_pct = 0.0
    distinct_colors = 0
  }
  if ($st -ne $null) {
    $entry["width"] = $st.width
    $entry["height"] = $st.height
    $entry["non_dark_pct"] = [math]::Round($st.non_dark_pct, 2)
    $entry["distinct_colors"] = $st.distinct_colors
  }
  $script:IntMap[$Name] = $entry
  $flag = "ok"
  if ($blank) { $flag = "BLANK" }
  if ($err -ne "") { $flag = "ERROR: " + $err }
  Write-Output ("  INT {0,-22} {1}" -f $Name, $flag)
}

Reset-GuiProcesses
$env:TASKMGR_ALLOW_MULTI = "1"
$env:TASKMGR_POS  = "109,30"
$env:TASKMGR_SIZE = "1804x1352"
$env:TASKMGR_TAB  = "0"
$env:TASKMGR_SUB  = "0"
$env:TASKMGR_NAV  = "1"

$ip = Start-Process -FilePath $Exe -PassThru
$ih = [IntPtr]::Zero
for ($k = 0; $k -lt 250; $k++) {
  if ($ip.HasExited) { break }
  $ih = [TmVerify]::FindWindowByPid([uint32]$ip.Id, "BloodUiWindowClass")
  if ($ih -ne [IntPtr]::Zero) { break }
  Start-Sleep -Milliseconds 20
}

if ($ih -eq [IntPtr]::Zero) {
  Write-Warning "Interactive instance window was not found."
} else {
  [void][TmVerify]::ShowWindow($ih, 5)
  [void][TmVerify]::SetWindowPos($ih, [IntPtr](-1), 109, 30, 1804, 1352, 0x0040)
  [void][TmVerify]::SetWindowPos($ih, [IntPtr](-1), 109, 30, 1804, 1352, 0x0040)
  Start-Sleep -Milliseconds 150
  [void][TmVerify]::SetForegroundWindow($ih)
  [TmVerify]::FocusClick(330, 50)

  $readySw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($readySw.ElapsedMilliseconds -lt 10000) {
    if ([TmVerify]::IsReady($ih)) { break }
    Start-Sleep -Milliseconds 50
  }
  $readySw.Stop()
  Start-Sleep -Milliseconds 600

  # Performance sub-views via WM_APP+42 (tab=1, sub=2/18/34/35).
  $perfSubs = @(
    @{ name = "int_perf_disk"; sub = 2;  desc = "WM_APP+42 tab=1 sub=2 (Disk 0)" },
    @{ name = "int_perf_net";  sub = 18; desc = "WM_APP+42 tab=1 sub=18 (Network 0)" },
    @{ name = "int_perf_gpu0"; sub = 34; desc = "WM_APP+42 tab=1 sub=34 (GPU 0)" },
    @{ name = "int_perf_gpu1"; sub = 35; desc = "WM_APP+42 tab=1 sub=35 (GPU 1)" }
  )
  foreach ($psub in $perfSubs) {
    [TmVerify]::PostTab($ih, 1, [int]$psub.sub)
    Start-Sleep -Milliseconds 1500
    Save-IntShot -Name $psub.name -Desc $psub.desc
  }

  # Back to Processes (tab=0).
  [TmVerify]::PostTab($ih, 0, 0)
  Start-Sleep -Milliseconds 1500

  # Row 3 context menu: logical (400,260) -> physical (600,390) at 1.5x.
  [TmVerify]::RightClick($ih, 600, 390)
  Start-Sleep -Milliseconds 1000
  Save-IntShot -Name "int_proc_menu" -Desc "Right-click row 3 at physical (600,390)"

  # Close menu by clicking outside it on the dismiss overlay: logical (900,150) -> physical (1350,225).
  [TmVerify]::Click($ih, 1350, 225)
  Start-Sleep -Milliseconds 700

  # Memory column header: logical (705,130) -> physical (1057,195).
  [TmVerify]::Click($ih, 1057, 195)
  Start-Sleep -Milliseconds 1200
  Save-IntShot -Name "int_proc_sort_mem" -Desc "Click Memory header at physical (1057,195)"

  # 6 wheel notches down; WM_MOUSEWHEEL lParam is screen coords (window origin 109,30).
  [TmVerify]::Wheel($ih, -120, 1309, 830, 6)
  Start-Sleep -Milliseconds 1200
  Save-IntShot -Name "int_proc_scroll" -Desc "6 WM_MOUSEWHEEL notches down (screen coords)"

  # Run new task button near the top-right of the command bar.
  [TmVerify]::Click($ih, 1275, 115)
  Start-Sleep -Milliseconds 1200
  Save-IntShot -Name "int_modal_run" -Desc "Click Run new task near top-right of command bar"

  if (-not $ip.HasExited) { Stop-Process -Id $ip.Id -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 200
}

# Build ordered interaction results and the 4x2 contact sheet (always all 8).
$interactionResults = @()
$sheetPaths = @()
$sheetLabels = @()
foreach ($spec in $intSpecs) {
  $sheetPaths += (Join-Path $OutDir ($spec.name + ".png"))
  $sheetLabels += $spec.label
  if ($script:IntMap.ContainsKey($spec.name)) {
    $interactionResults += $script:IntMap[$spec.name]
  } else {
    $interactionResults += [ordered]@{
      name = $spec.name
      file = (Join-Path $OutDir ($spec.name + ".png"))
      description = $spec.desc
      exists = $false
      blank = $true
      error = "not_captured"
      width = 0
      height = 0
      non_dark_pct = 0.0
      distinct_colors = 0
    }
  }
}
$sheetPath = Join-Path $OutDir "interactions_sheet.png"
$sheetOk = $false
$sheetErr = ""
try {
  $sheetOk = [TmVerify]::MakeContactSheet($sheetPath, [string[]]$sheetPaths, [string[]]$sheetLabels, 4, 480, 360)
} catch {
  $sheetErr = $_.Exception.Message
}
if ($sheetOk) {
  Write-Output "  SHEET interactions_sheet.png (4x2, 8 int_*.png) ok"
} else {
  Write-Output ("  SHEET interactions_sheet.png failed: " + $sheetErr)
}

# ---------------------------------------------------------------------------
# Part 3: honest apples-to-apples benchmarks
# ---------------------------------------------------------------------------

Write-Output ""
Write-Output "=== Part 3: Honest Apples-to-Apples Benchmarks (ours vs stock Taskmgr.exe) ==="

$hwInfo = [ordered]@{
  cpu = ""
  ram_gb = 0.0
  os_build = ""
  gpu = ""
  os = ""
  host = $env:COMPUTERNAME
}
try { $hwInfo["cpu"] = [string]((Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name).Trim() } catch {}
try {
  $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
  $hwInfo["ram_gb"] = [math]::Round([double]$cs.TotalPhysicalMemory / 1GB, 1)
} catch {}
try {
  $osObj = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
  $hwInfo["os_build"] = [string]$osObj.BuildNumber
  $hwInfo["os"] = ([string]$osObj.Caption).Trim() + " " + [string]$osObj.Version
} catch {
  $hwInfo["os_build"] = [string][System.Environment]::OSVersion.Version.Build
}
try {
  $gpuNames = @(Get-CimInstance Win32_VideoController -ErrorAction Stop | ForEach-Object { [string]$_.Name })
  $hwInfo["gpu"] = ($gpuNames -join "; ")
} catch {}

$stackNames = @("Taskmgr.exe", "Windows.UI.Xaml.dll", "Windows.UI.dll", "CoreUIComponents.dll", "twinui.appcore.dll", "dcomp.dll")
$stackFiles = @()
$stackTotal = [int64]0
foreach ($sn in $stackNames) {
  $sp = Join-Path $env:WINDIR ("System32\" + $sn)
  $sbytes = [int64]0
  $sfound = $false
  if (Test-Path -LiteralPath $sp) {
    $sbytes = [int64](Get-Item -LiteralPath $sp).Length
    $sfound = $true
    $stackTotal += $sbytes
  }
  $stackFiles += [ordered]@{ name = $sn; path = $sp; bytes = $sbytes; found = $sfound }
}

# Configure stock Task Manager exactly like the reference captures.
$defPath = Join-Path $RefDir "settings.default.json"
if (-not (Test-Path -LiteralPath $defPath)) { $defPath = "C:\tmp\tm-blade-golden\settings.default.json" }
if (-not (Test-Path -LiteralPath $defPath)) { throw "settings.default.json not found in $RefDir or C:\tmp\tm-blade-golden" }
$cfgDir = Split-Path -Parent $cfgPath
if (-not (Test-Path -LiteralPath $cfgDir)) { New-Item -ItemType Directory -Force -Path $cfgDir | Out-Null }
$baseJson = [System.IO.File]::ReadAllText($defPath, $utf8NoBom)
$cfgObj = $baseJson | ConvertFrom-Json
$cfgObj | Add-Member -NotePropertyName FullPosition -NotePropertyValue ([PSCustomObject]@{ Left = 100; Top = 30; Right = 1922; Bottom = 1391 }) -Force
$cfgObj | Add-Member -NotePropertyName CurrentView -NotePropertyValue 0 -Force
$cfgObj | Add-Member -NotePropertyName IsNavigationMenuOpened -NotePropertyValue $true -Force
$cfgObj | Add-Member -NotePropertyName DefaultStartPage -NotePropertyValue 0 -Force
$cfgText = $cfgObj | ConvertTo-Json -Depth 16 -Compress
[System.IO.File]::WriteAllText($cfgPath, $cfgText, $utf8NoBom)

Ensure-BgHelper

$HwndTimeoutMs = 8000.0
$PaintedTimeoutMs = 12000.0

function Measure-OursRun {
  param([string]$ExePath)
  Reset-GuiProcesses
  $env:TASKMGR_ALLOW_MULTI = "1"
  $env:TASKMGR_POS  = "109,30"
  $env:TASKMGR_SIZE = "1804x1352"
  $env:TASKMGR_TAB  = "0"
  $env:TASKMGR_SUB  = "0"
  $env:TASKMGR_NAV  = "1"
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process -FilePath $ExePath -PassThru
  $hw = [IntPtr]::Zero
  $hwndMs = -1.0
  $paintedMs = -1.0
  $ready = $false
  while ($sw.Elapsed.TotalMilliseconds -lt $HwndTimeoutMs) {
    if ($p.HasExited) { break }
    $cand = [TmVerify]::FindWindowByPid([uint32]$p.Id, "BloodUiWindowClass")
    if ($cand -ne [IntPtr]::Zero) {
      $hw = $cand
      $hwndMs = $sw.Elapsed.TotalMilliseconds
      break
    }
    Start-Sleep -Milliseconds 1
  }
  if ($hw -ne [IntPtr]::Zero) {
    [void][TmVerify]::SetForegroundWindow($hw)
    while ($sw.Elapsed.TotalMilliseconds -lt $PaintedTimeoutMs) {
      if ([TmVerify]::IsReady($hw)) {
        $paintedMs = $sw.Elapsed.TotalMilliseconds
        $ready = $true
        break
      }
      Start-Sleep -Milliseconds 2
    }
    if (-not $ready) { $paintedMs = $sw.Elapsed.TotalMilliseconds }
  } else {
    $hwndMs = $sw.Elapsed.TotalMilliseconds
    $paintedMs = $hwndMs
  }
  $sw.Stop()
  if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  Reset-GuiProcesses
  return [PSCustomObject]@{
    hwnd_ms = [math]::Round($hwndMs, 2)
    painted_ms = [math]::Round($paintedMs, 2)
    ready = $ready
  }
}

function Measure-StockRun {
  Reset-GuiProcesses
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $p = Start-Process -FilePath $stockExe -PassThru
  $hw = [IntPtr]::Zero
  $hwndMs = -1.0
  $paintedMs = -1.0
  $ready = $false
  while ($sw.Elapsed.TotalMilliseconds -lt $HwndTimeoutMs) {
    $cand = [TmVerify]::FindWindowByClass("TaskManagerWindow", 0)
    if ($cand -ne [IntPtr]::Zero) {
      $hw = $cand
      $hwndMs = $sw.Elapsed.TotalMilliseconds
      break
    }
    Start-Sleep -Milliseconds 1
  }
  if ($hw -ne [IntPtr]::Zero) {
    [void][TmVerify]::SetForegroundWindow($hw)
    while ($sw.Elapsed.TotalMilliseconds -lt $PaintedTimeoutMs) {
      if ([TmVerify]::IsReady($hw)) {
        $paintedMs = $sw.Elapsed.TotalMilliseconds
        $ready = $true
        break
      }
      Start-Sleep -Milliseconds 2
    }
    if (-not $ready) { $paintedMs = $sw.Elapsed.TotalMilliseconds }
  } else {
    $hwndMs = $sw.Elapsed.TotalMilliseconds
    $paintedMs = $hwndMs
  }
  $sw.Stop()
  $spid = (Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Select-Object -First 1).Id
  Write-Output ("    [stock pid=$spid] hwnd={0:F1}ms painted={1:F1}ms" -f $hwndMs, $paintedMs)
  Stop-Stock
  Reset-GuiProcesses
  return [PSCustomObject]@{
    hwnd_ms = [math]::Round($hwndMs, 2)
    painted_ms = [math]::Round($paintedMs, 2)
    ready = $ready
  }
}

# Paired launch runs, alternating ours / stock, clean state before each launch.
$pairs = @()
$oursHwndArr = @()
$oursPaintedArr = @()
$stockHwndArr = @()
$stockPaintedArr = @()
$oursReadyAll = $true
$stockReadyAll = $true

for ($i = 1; $i -le $Runs; $i++) {
  $oursFirst = (($i % 2) -eq 1)
  $orderText = "ours_first"
  if (-not $oursFirst) { $orderText = "stock_first" }
  $oRes = $null
  $sRes = $null
  if ($oursFirst) {
    $oRes = Measure-OursRun -ExePath $Exe
    $sRes = Measure-StockRun
  } else {
    $sRes = Measure-StockRun
    $oRes = Measure-OursRun -ExePath $Exe
  }
  $oursHwndArr += [double]$oRes.hwnd_ms
  $oursPaintedArr += [double]$oRes.painted_ms
  $stockHwndArr += [double]$sRes.hwnd_ms
  $stockPaintedArr += [double]$sRes.painted_ms
  if (-not $oRes.ready) { $oursReadyAll = $false }
  if (-not $sRes.ready) { $stockReadyAll = $false }
  $pairs += [ordered]@{
    run = $i
    order = $orderText
    ours_hwnd_ms = $oRes.hwnd_ms
    ours_painted_ms = $oRes.painted_ms
    ours_ready = $oRes.ready
    stock_hwnd_ms = $sRes.hwnd_ms
    stock_painted_ms = $sRes.painted_ms
    stock_ready = $sRes.ready
  }
  Write-Output ("  pair {0} [{1,-11}] ours: hwnd={2,7:F1} ms painted={3,7:F1} ms (ready={4}) | stock: hwnd={5,7:F1} ms painted={6,7:F1} ms (ready={7})" -f $i, $orderText, $oRes.hwnd_ms, $oRes.painted_ms, $oRes.ready, $sRes.hwnd_ms, $sRes.painted_ms, $sRes.ready)
}

$oursHwndMedian = Get-Median $oursHwndArr
$oursPaintedMedian = Get-Median $oursPaintedArr
$stockHwndMedian = Get-Median $stockHwndArr
$stockPaintedMedian = Get-Median $stockPaintedArr
$speedupPainted = 0.0
if ($oursPaintedMedian -gt 0) { $speedupPainted = $stockPaintedMedian / $oursPaintedMedian }
$speedupHwnd = 0.0
if ($oursHwndMedian -gt 0) { $speedupHwnd = $stockHwndMedian / $oursHwndMedian }

Write-Output ("  MEDIAN ours: hwnd={0:F1} ms painted={1:F1} ms | stock: hwnd={2:F1} ms painted={3:F1} ms" -f $oursHwndMedian, $oursPaintedMedian, $stockHwndMedian, $stockPaintedMedian)
Write-Output ("  SPEEDUP painted={0:F2}x hwnd={1:F2}x" -f $speedupPainted, $speedupHwnd)

function Get-PerfInstanceRow {
  param([int]$TargetPid)
  try {
    return Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop | Where-Object { [int]$_.IDProcess -eq $TargetPid } | Select-Object -First 1
  } catch {
    return $null
  }
}

function Get-PrivateWorkingSetBytes {
  param([int]$TargetPid, [string]$FallbackInstance)
  $instName = $FallbackInstance
  $row = Get-PerfInstanceRow -TargetPid $TargetPid
  if ($row -ne $null -and $row.Name) { $instName = [string]$row.Name }
  $fromCounter = -1.0
  try {
    $sample = Get-Counter -Counter ("\Process({0})\Working Set - Private" -f $instName) -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop
    $cs = $sample.CounterSamples | Select-Object -First 1
    if ($cs -ne $null -and $cs.CookedValue -ge 0) { $fromCounter = [double]$cs.CookedValue }
  } catch {}
  if ($fromCounter -ge 0) {
    return [PSCustomObject]@{ bytes = $fromCounter; instance = $instName; source = "Get-Counter" }
  }
  if ($row -ne $null) {
    return [PSCustomObject]@{ bytes = [double]$row.WorkingSetPrivate; instance = $instName; source = "Win32_PerfFormattedData_PerfProc_Process" }
  }
  return [PSCustomObject]@{ bytes = -1.0; instance = $instName; source = "unavailable" }
}

function Measure-SteadyOurs {
  param([string]$ExePath, [int]$WarmupMs = 3000, [int]$WindowMs = 10000)
  Reset-GuiProcesses
  $env:TASKMGR_ALLOW_MULTI = "1"
  $env:TASKMGR_POS  = "109,30"
  $env:TASKMGR_SIZE = "1804x1352"
  $env:TASKMGR_TAB  = "0"
  $env:TASKMGR_SUB  = "0"
  $env:TASKMGR_NAV  = "1"
  $p = Start-Process -FilePath $ExePath -PassThru
  $hw = [IntPtr]::Zero
  for ($k = 0; $k -lt 400; $k++) {
    if ($p.HasExited) { break }
    $hw = [TmVerify]::FindWindowByPid([uint32]$p.Id, "BloodUiWindowClass")
    if ($hw -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 15
  }
  $ready = $false
  if ($hw -ne [IntPtr]::Zero) {
    [void][TmVerify]::SetForegroundWindow($hw)
    $rsw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($rsw.ElapsedMilliseconds -lt 12000) {
      if ([TmVerify]::IsReady($hw)) { $ready = $true; break }
      Start-Sleep -Milliseconds 30
    }
    $rsw.Stop()
  }
  Start-Sleep -Milliseconds $WarmupMs
  $p.Refresh()
  $cpu0 = $p.TotalProcessorTime.TotalMilliseconds
  $t0 = [System.Diagnostics.Stopwatch]::StartNew()
  Start-Sleep -Milliseconds $WindowMs
  $t0.Stop()
  $p.Refresh()
  $cpu1 = $p.TotalProcessorTime.TotalMilliseconds
  $dtSec = $t0.Elapsed.TotalSeconds
  $cpuMsPerSec = 0.0
  if ($dtSec -gt 0) { $cpuMsPerSec = ($cpu1 - $cpu0) / $dtSec }
  $wsMb = [double]$p.WorkingSet64 / 1MB
  $privRes = Get-PrivateWorkingSetBytes -TargetPid $p.Id -FallbackInstance "taskmgr-gui"
  $privMb = -1.0
  if ($privRes.bytes -ge 0) { $privMb = $privRes.bytes / 1MB }
  $commitMb = [double]$p.PrivateMemorySize64 / 1MB
  $threads = $p.Threads.Count
  $handles = $p.HandleCount
  $exeBytes = [int64](Get-Item -LiteralPath $ExePath).Length
  if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
  Reset-GuiProcesses
  return [PSCustomObject]@{
    ready = $ready
    cpu_ms_per_s = [math]::Round($cpuMsPerSec, 2)
    ws_mb = [math]::Round($wsMb, 2)
    priv_ws_mb = [math]::Round($privMb, 2)
    priv_ws_source = $privRes.source
    priv_ws_instance = $privRes.instance
    commit_mb = [math]::Round($commitMb, 2)
    threads = [int]$threads
    handles = [int]$handles
    exe_bytes = $exeBytes
    window_sec = [math]::Round($dtSec, 3)
    warmup_ms = $WarmupMs
    quiet_window_ms = $WindowMs
  }
}

function Measure-SteadyStock {
  param([int]$WarmupMs = 3000, [int]$WindowMs = 10000)
  Reset-GuiProcesses
  $p = Start-Process -FilePath $stockExe -PassThru
  $hw = [IntPtr]::Zero
  for ($k = 0; $k -lt 500; $k++) {
    $hw = [TmVerify]::FindWindowByClass("TaskManagerWindow", 0)
    if ($hw -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 15
  }
  $ready = $false
  if ($hw -ne [IntPtr]::Zero) {
    [void][TmVerify]::SetForegroundWindow($hw)
    $rsw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($rsw.ElapsedMilliseconds -lt 12000) {
      if ([TmVerify]::IsReady($hw)) { $ready = $true; break }
      Start-Sleep -Milliseconds 30
    }
    $rsw.Stop()
  }
  Start-Sleep -Milliseconds $WarmupMs
  $sp = Get-RunningProcess -Name "Taskmgr"
  $cpuMsPerSec = 0.0
  $wsMb = 0.0
  $privMb = -1.0
  $privRes = [PSCustomObject]@{ bytes = -1.0; instance = "Taskmgr"; source = "no_process" }
  $commitMb = 0.0
  $threads = 0
  $handles = 0
  $dtSec = 0.0
  if ($sp -ne $null) {
    $sp.Refresh()
    $cpu0 = $sp.TotalProcessorTime.TotalMilliseconds
    $t0 = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Milliseconds $WindowMs
    $t0.Stop()
    $sp.Refresh()
    $cpu1 = $sp.TotalProcessorTime.TotalMilliseconds
    $dtSec = $t0.Elapsed.TotalSeconds
    if ($dtSec -gt 0) { $cpuMsPerSec = ($cpu1 - $cpu0) / $dtSec }
    $wsMb = [double]$sp.WorkingSet64 / 1MB
    $privRes = Get-PrivateWorkingSetBytes -TargetPid $sp.Id -FallbackInstance "Taskmgr"
    if ($privRes.bytes -ge 0) { $privMb = $privRes.bytes / 1MB }
    $commitMb = [double]$sp.PrivateMemorySize64 / 1MB
    $threads = $sp.Threads.Count
    $handles = $sp.HandleCount
  }
  $exeBytes = [int64](Get-Item -LiteralPath $stockExe).Length
  Stop-Stock
  Reset-GuiProcesses
  return [PSCustomObject]@{
    ready = $ready
    cpu_ms_per_s = [math]::Round($cpuMsPerSec, 2)
    ws_mb = [math]::Round($wsMb, 2)
    priv_ws_mb = [math]::Round($privMb, 2)
    priv_ws_source = $privRes.source
    priv_ws_instance = $privRes.instance
    commit_mb = [math]::Round($commitMb, 2)
    threads = [int]$threads
    handles = [int]$handles
    exe_bytes = $exeBytes
    window_sec = [math]::Round($dtSec, 3)
    warmup_ms = $WarmupMs
    quiet_window_ms = $WindowMs
  }
}

Write-Output "Steady-state: Processes tab, 3s warm-up, 10s quiet window (no mouse movement)..."
$steadyOurs = Measure-SteadyOurs -ExePath $Exe -WarmupMs 3000 -WindowMs 10000
$steadyStock = Measure-SteadyStock -WarmupMs 3000 -WindowMs 10000

$steadyOursObj = [ordered]@{
  ready = $steadyOurs.ready
  cpu_ms_per_s = $steadyOurs.cpu_ms_per_s
  ws_mb = $steadyOurs.ws_mb
  priv_ws_mb = $steadyOurs.priv_ws_mb
  priv_ws_source = $steadyOurs.priv_ws_source
  priv_ws_instance = $steadyOurs.priv_ws_instance
  commit_mb = $steadyOurs.commit_mb
  threads = $steadyOurs.threads
  handles = $steadyOurs.handles
  exe_bytes = $steadyOurs.exe_bytes
  stock_ui_stack_bytes = $stackTotal
  warmup_ms = $steadyOurs.warmup_ms
  quiet_window_ms = $steadyOurs.quiet_window_ms
}
$steadyStockObj = [ordered]@{
  ready = $steadyStock.ready
  cpu_ms_per_s = $steadyStock.cpu_ms_per_s
  ws_mb = $steadyStock.ws_mb
  priv_ws_mb = $steadyStock.priv_ws_mb
  priv_ws_source = $steadyStock.priv_ws_source
  priv_ws_instance = $steadyStock.priv_ws_instance
  commit_mb = $steadyStock.commit_mb
  threads = $steadyStock.threads
  handles = $steadyStock.handles
  exe_bytes = $steadyStock.exe_bytes
  stock_ui_stack_bytes = $stackTotal
  warmup_ms = $steadyStock.warmup_ms
  quiet_window_ms = $steadyStock.quiet_window_ms
}

# ---------------------------------------------------------------------------
# JSON outputs + summary
# ---------------------------------------------------------------------------

$benchObj = [ordered]@{
  generated_at = (Get-Date).ToString("o")
  host = $env:COMPUTERNAME
  hardware = $hwInfo
  config = [ordered]@{
    exe = $Exe
    ref_dir = $RefDir
    out_dir = $OutDir
    runs = $Runs
    stock_exe = $stockExe
    stock_settings_file = $defPath
    stock_full_position = [ordered]@{ Left = 100; Top = 30; Right = 1922; Bottom = 1391 }
    stock_current_view = 0
    stock_default_start_page = 0
    stock_nav_open = $true
    warmup_ms = 3000
    quiet_window_ms = 10000
  }
  stock_ui_stack_bytes = $stackTotal
  stock_ui_stack_files = @($stackFiles)
  launch = [ordered]@{
    ours = [ordered]@{
      hwnd_runs_ms = @($oursHwndArr)
      painted_runs_ms = @($oursPaintedArr)
      hwnd_ms = [math]::Round($oursHwndMedian, 2)
      painted_ms = [math]::Round($oursPaintedMedian, 2)
      hwnd_median_ms = [math]::Round($oursHwndMedian, 2)
      painted_median_ms = [math]::Round($oursPaintedMedian, 2)
      hwnd_min_ms = [math]::Round((($oursHwndArr | Measure-Object -Minimum).Minimum), 2)
      hwnd_max_ms = [math]::Round((($oursHwndArr | Measure-Object -Maximum).Maximum), 2)
      painted_min_ms = [math]::Round((($oursPaintedArr | Measure-Object -Minimum).Minimum), 2)
      painted_max_ms = [math]::Round((($oursPaintedArr | Measure-Object -Maximum).Maximum), 2)
      ready_all = $oursReadyAll
    }
    stock = [ordered]@{
      hwnd_runs_ms = @($stockHwndArr)
      painted_runs_ms = @($stockPaintedArr)
      hwnd_ms = [math]::Round($stockHwndMedian, 2)
      painted_ms = [math]::Round($stockPaintedMedian, 2)
      hwnd_median_ms = [math]::Round($stockHwndMedian, 2)
      painted_median_ms = [math]::Round($stockPaintedMedian, 2)
      hwnd_min_ms = [math]::Round((($stockHwndArr | Measure-Object -Minimum).Minimum), 2)
      hwnd_max_ms = [math]::Round((($stockHwndArr | Measure-Object -Maximum).Maximum), 2)
      painted_min_ms = [math]::Round((($stockPaintedArr | Measure-Object -Minimum).Minimum), 2)
      painted_max_ms = [math]::Round((($stockPaintedArr | Measure-Object -Maximum).Maximum), 2)
      ready_all = $stockReadyAll
    }
    pairs = @($pairs)
    painted_speedup_median = [math]::Round($speedupPainted, 2)
    hwnd_speedup_median = [math]::Round($speedupHwnd, 2)
  }
  steady = [ordered]@{
    ours = $steadyOursObj
    stock = $steadyStockObj
  }
}

$diffObj = [ordered]@{
  generated_at = (Get-Date).ToString("o")
  host = $env:COMPUTERNAME
  exe = $Exe
  ref_dir = $RefDir
  out_dir = $OutDir
  cases = @($diffEntries)
  zooms = @($zoomEntries)
  interactions = @($interactionResults)
  interactions_sheet = $sheetPath
  interactions_sheet_ok = $sheetOk
  interactions_sheet_error = $sheetErr
}

$benchJsonPath = Join-Path $OutDir "bench.json"
$diffJsonPath = Join-Path $OutDir "diff.json"
[System.IO.File]::WriteAllText($benchJsonPath, ($benchObj | ConvertTo-Json -Depth 16), $utf8NoBom)
[System.IO.File]::WriteAllText($diffJsonPath, ($diffObj | ConvertTo-Json -Depth 16), $utf8NoBom)

Write-Output ""
Write-Output "=== Hardware ==="
Write-Output ("  CPU: {0}" -f $hwInfo["cpu"])
Write-Output ("  RAM: {0} GB" -f $hwInfo["ram_gb"])
Write-Output ("  OS Build: {0} ({1})" -f $hwInfo["os_build"], $hwInfo["os"])
Write-Output ("  GPU: {0}" -f $hwInfo["gpu"])

Write-Output ""
Write-Output "=== Launch Summary (median over $Runs paired runs) ==="
Write-Output ("{0,-22} {1,14} {2,14} {3,10}" -f "Metric", "Ours", "Stock", "Speedup")
Write-Output ("{0,-22} {1,14:F1} {2,14:F1} {3,9:F2}x" -f "hwnd visible (ms)", $oursHwndMedian, $stockHwndMedian, $speedupHwnd)
Write-Output ("{0,-22} {1,14:F1} {2,14:F1} {3,9:F2}x" -f "painted frame (ms)", $oursPaintedMedian, $stockPaintedMedian, $speedupPainted)
Write-Output ("{0,-22} {1,14} {2,14}" -f "all ready", $oursReadyAll, $stockReadyAll)

Write-Output ""
Write-Output "=== Steady-State Summary (Processes tab, 3s warm-up, 10s quiet) ==="
Write-Output ("{0,-26} {1,14} {2,14}" -f "Metric", "Ours", "Stock")
Write-Output ("{0,-26} {1,14:F2} {2,14:F2}" -f "CPU (ms/s)", $steadyOurs.cpu_ms_per_s, $steadyStock.cpu_ms_per_s)
Write-Output ("{0,-26} {1,14:F2} {2,14:F2}" -f "Working set (MB)", $steadyOurs.ws_mb, $steadyStock.ws_mb)
Write-Output ("{0,-26} {1,14:F2} {2,14:F2}" -f "Private WS / Memory (MB)", $steadyOurs.priv_ws_mb, $steadyStock.priv_ws_mb)
Write-Output ("{0,-26} {1,14:F2} {2,14:F2}" -f "Commit (MB)", $steadyOurs.commit_mb, $steadyStock.commit_mb)
Write-Output ("{0,-26} {1,14} {2,14}" -f "Threads", $steadyOurs.threads, $steadyStock.threads)
Write-Output ("{0,-26} {1,14} {2,14}" -f "Handles", $steadyOurs.handles, $steadyStock.handles)
Write-Output ("{0,-26} {1,14} {2,14}" -f "Exe bytes", $steadyOurs.exe_bytes, $steadyStock.exe_bytes)
Write-Output ("{0,-26} {1,14} {2,14}" -f "Stock UI stack bytes", $stackTotal, $stackTotal)
Write-Output ("{0,-26} {1,14} {2,14}" -f "Ready", $steadyOurs.ready, $steadyStock.ready)

Write-Output ""
Write-Output "Wrote:"
Write-Output ("  {0}" -f $diffJsonPath)
Write-Output ("  {0}" -f $benchJsonPath)
Write-Output ("  {0}" -f $sheetPath)

}
finally {
  Stop-TaskmgrGui
  Stop-Stock
  Stop-BgHelper -Proc $script:BgProc
  try {
    if (Test-Path -LiteralPath $bakPath) {
      $cfgDir2 = Split-Path -Parent $cfgPath
      if (-not (Test-Path -LiteralPath $cfgDir2)) { New-Item -ItemType Directory -Force -Path $cfgDir2 | Out-Null }
      Copy-Item -LiteralPath $bakPath -Destination $cfgPath -Force
    } elseif ((-not $cfgExistedBefore) -and (Test-Path -LiteralPath $cfgPath)) {
      Remove-Item -LiteralPath $cfgPath -Force -ErrorAction SilentlyContinue
    }
  } catch {}
  Remove-Item Env:TASKMGR_ALLOW_MULTI, Env:TASKMGR_POS, Env:TASKMGR_SIZE, Env:TASKMGR_TAB, Env:TASKMGR_SUB, Env:TASKMGR_NAV, Env:TASKMGR_OPAQUE, Env:TASKMGR_KEEP_CONSOLE -ErrorAction SilentlyContinue
}