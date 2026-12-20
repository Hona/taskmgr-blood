param(
  [string]$RefDir = "C:\tmp\tm-blade-ref",
  [string]$OutDir = "C:\tmp\tm-blade-diff",
  [string]$Exe = "C:\blood-work\taskmgr-blood\taskmgr-gui.exe"
)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -ReferencedAssemblies System.Drawing @"
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;

public class FastDiff {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint f);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  public delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public static IntPtr FindPid(uint pid) {
    IntPtr r = IntPtr.Zero;
    EnumWindows((h, l) => {
      uint p2 = 0; GetWindowThreadProcessId(h, out p2);
      if (p2 == pid && IsWindowVisible(h)) { r = h; return false; }
      return true;
    }, IntPtr.Zero);
    return r;
  }

  public static void Grab(int x, int y, int w, int h, string path) {
    using (var b = new Bitmap(w, h, PixelFormat.Format24bppRgb))
    using (var g = Graphics.FromImage(b)) {
      g.CopyFromScreen(x, y, 0, 0, b.Size);
      b.Save(path, ImageFormat.Png);
    }
  }

  public static double[] Compare(string refPath, string ourPath, string diffPath) {
    using (var ra = new Bitmap(refPath))
    using (var rb = new Bitmap(ourPath)) {
      int w = Math.Min(ra.Width, rb.Width);
      int h = Math.Min(ra.Height, rb.Height);
      double sum = 0, csum = 0; long cn = 0;
      using (var oa = new Bitmap(w, h, PixelFormat.Format24bppRgb))
      using (var ob = new Bitmap(w, h, PixelFormat.Format24bppRgb))
      using (var od = new Bitmap(w * 3, h, PixelFormat.Format24bppRgb)) {
        using (var g = Graphics.FromImage(oa)) g.DrawImage(ra, 0, 0, new Rectangle(0,0,w,h), GraphicsUnit.Pixel);
        using (var g = Graphics.FromImage(ob)) g.DrawImage(rb, 0, 0, new Rectangle(0,0,w,h), GraphicsUnit.Pixel);
        var bdA = oa.LockBits(new Rectangle(0,0,w,h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        var bdB = ob.LockBits(new Rectangle(0,0,w,h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        var bdO = od.LockBits(new Rectangle(0,0,w*3,h), ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
        byte[] a = new byte[bdA.Stride * h];
        byte[] b = new byte[bdB.Stride * h];
        byte[] o = new byte[bdO.Stride * h];
        Marshal.Copy(bdA.Scan0, a, 0, a.Length);
        Marshal.Copy(bdB.Scan0, b, 0, b.Length);
        for (int y = 0; y < h; y++) {
          int oA = y * bdA.Stride, oB = y * bdB.Stride, oO = y * bdO.Stride;
          for (int x = 0; x < w; x++) {
            int i3 = x * 3;
            int ba = a[oA+i3], ga = a[oA+i3+1], r0 = a[oA+i3+2];
            int bb = b[oB+i3], gb = b[oB+i3+1], r1 = b[oB+i3+2];
            int db = Math.Abs(ba-bb), dg = Math.Abs(ga-gb), dr = Math.Abs(r0-r1);
            double d = (dr + dg + db) / 3.0;
            sum += d;
            int railPx = (w < 1500) ? 76 : 364; if (y < 155 || x < railPx) { csum += d; cn++; }
            o[oO+i3] = (byte)ba; o[oO+i3+1] = (byte)ga; o[oO+i3+2] = (byte)r0;
            int m3 = (w + x) * 3;
            o[oO+m3] = (byte)bb; o[oO+m3+1] = (byte)gb; o[oO+m3+2] = (byte)r1;
            int d3 = (w * 2 + x) * 3;
            o[oO+d3] = (byte)Math.Min(255, db * 4);
            o[oO+d3+1] = (byte)Math.Min(255, dg * 4);
            o[oO+d3+2] = (byte)Math.Min(255, dr * 4);
          }
        }
        Marshal.Copy(o, 0, bdO.Scan0, o.Length);
        oa.UnlockBits(bdA); ob.UnlockBits(bdB); od.UnlockBits(bdO);
        int sw = (int)(w * 1.5), sh = (int)(h * 0.5);
        using (var small = new Bitmap(sw, sh, PixelFormat.Format24bppRgb))
        using (var gs = Graphics.FromImage(small)) {
          gs.InterpolationMode = InterpolationMode.HighQualityBicubic;
          gs.DrawImage(od, 0, 0, sw, sh);
          small.Save(diffPath, ImageFormat.Png);
        }
      }
      return new double[] { w, h, sum / (w * h), cn > 0 ? csum / cn : 0 };
    }
  }
}
"@
[FastDiff]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null

# Wait: make sure no stale bg.ps1 or taskmgr-gui is running
Get-Process -Name taskmgr-gui -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

$bg = $null
try {
  $bg = Start-Process pwsh -ArgumentList @("-NoProfile","-WindowStyle","Hidden","-File","C:\tmp\tm-blade-golden\bg.ps1") -PassThru
  for ($k=0; $k -lt 60; $k++) {
    $bh = [FastDiff]::FindPid([uint32]$bg.Id)
    if ($bh -ne [IntPtr]::Zero) { [FastDiff]::SetWindowPos($bh, [IntPtr](1), 0, 0, 0, 0, 0x0013) | Out-Null; break }
    Start-Sleep -Milliseconds 50
  }
  Start-Sleep -Milliseconds 500
  $cases = @(
    @("0_processes", 0, 0, 1, 109, 30, 1804, 1352),
    @("1_perf_mem", 1, 1, 1, 109, 30, 1804, 1352),
    @("1_perf_cpu", 1, 0, 1, 109, 30, 1804, 1352),
    @("2_app_history", 2, 0, 1, 109, 30, 1804, 1352),
    @("3_startup", 3, 0, 1, 109, 30, 1804, 1352),
    @("4_users", 4, 0, 1, 109, 30, 1804, 1352),
    @("5_details", 5, 0, 1, 109, 30, 1804, 1352),
    @("6_services", 6, 0, 1, 109, 30, 1804, 1352),
    @("7_settings", 7, 0, 1, 109, 30, 1804, 1352),
    @("sbs_0_processes", 0, 0, 0, 89, 40, 1224, 1322)
  )
  foreach ($c in $cases) {
    $name,$tab,$sub,$nav,$px,$py,$pw,$ph = $c
    $env:TASKMGR_ALLOW_MULTI = "1"
    $env:TASKMGR_POS = "$px,$py"
    $env:TASKMGR_SIZE = "${pw}x${ph}"
    $env:TASKMGR_TAB = "$tab"
    $env:TASKMGR_SUB = "$sub"
    $env:TASKMGR_NAV = "$nav"
    $p = Start-Process -FilePath $Exe -PassThru
    $hw = [IntPtr]::Zero
    for ($k=0; $k -lt 120; $k++) {
      $hw = [FastDiff]::FindPid([uint32]$p.Id)
      if ($hw -ne [IntPtr]::Zero) { break }
      Start-Sleep -Milliseconds 20
    }
    if ($hw -ne [IntPtr]::Zero) {
      [FastDiff]::ShowWindow($hw, 5) | Out-Null
      [FastDiff]::SetWindowPos($hw, [IntPtr](-1), $px, $py, $pw, $ph, 0x0040) | Out-Null
      [FastDiff]::SetForegroundWindow($hw) | Out-Null
    }
    Start-Sleep -Milliseconds 1800
    $oursPath = "$OutDir\ours_$name.png"
    [FastDiff]::Grab($px, $py, $pw, $ph, $oursPath)
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 60
    $refPath = "$RefDir\$name.png"
    if (Test-Path $refPath) {
      $m = [FastDiff]::Compare($refPath, $oursPath, "$OutDir\diff_$name.png")
      Write-Output ("DIFF {0,-18} {1}x{2} MAE={3,5:F2}  chromeMAE={4,5:F2}" -f $name, [int]$m[0], [int]$m[1], $m[2], $m[3])
    } else {
      Write-Output "CAPTURED $name"
    }
  }
} finally {
  if ($bg -and -not $bg.HasExited) { Stop-Process -Id $bg.Id -Force -ErrorAction SilentlyContinue }
  Get-Process -Name taskmgr-gui -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Remove-Item Env:TASKMGR_ALLOW_MULTI,Env:TASKMGR_POS,Env:TASKMGR_SIZE,Env:TASKMGR_TAB,Env:TASKMGR_SUB,Env:TASKMGR_NAV -ErrorAction SilentlyContinue
}