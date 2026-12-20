param([int]$Runs = 5)
$ErrorActionPreference = 'Continue'
$cfgPath = "$env:LOCALAPPDATA\Microsoft\Windows\TaskManager\settings.json"
$bakPath = "C:\tmp\tm-blade-golden\settings.bak.json"
$defPath = "C:\tmp\tm-blade-ref\settings.default.json"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$baseJson = [System.IO.File]::ReadAllText($defPath, $utf8NoBom)
$exe = "C:\blood-work\taskmgr-blood\taskmgr-gui.exe"

Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @"
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
public class PBench {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  public delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
  [DllImport("gdi32.dll")] public static extern uint GetPixel(IntPtr dc, int x, int y);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out RC r, int s);
  [StructLayout(LayoutKind.Sequential)] public struct RC { public int L,T,R,B; }
  public static bool IsReady(int x, int y) {
    IntPtr dc = GetDC(IntPtr.Zero);
    uint tb = GetPixel(dc, x + 200, y + 20);
    uint cb = GetPixel(dc, x + 500, y + 100);
    uint bd = GetPixel(dc, x + 480, y + 320);
    ReleaseDC(IntPtr.Zero, dc);
    int tbR = (int)(tb & 0xFF), cbR = (int)(cb & 0xFF), cbG = (int)((cb >> 8) & 0xFF), bdR = (int)(bd & 0xFF);
    return tbR > 15 && tbR < 70 && cbR >= 20 && cbR <= 30 && cbG >= 20 && cbG <= 30 && bdR >= 20 && bdR <= 35;
  }
  public static IntPtr FindClass(string cls, uint pid) {
    IntPtr r = IntPtr.Zero;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(64);
      GetClassNameW(h, sb, 64);
      if (sb.ToString() == cls) {
        if (pid != 0) { uint p2=0; GetWindowThreadProcessId(h, out p2); if (p2 != pid) return true; }
        r = h; return false;
      }
      return true;
    }, IntPtr.Zero);
    return r;
  }
}
"@
[PBench]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null

function Median($a){ $s=$a|Sort-Object; $n=$s.Count; if($n%2-eq 1){$s[[int]($n/2)]}else{($s[$n/2-1]+$s[$n/2])/2.0} }

try {
  # Configure stock position 100,30 -> DWM 109,30
  $j = $baseJson | ConvertFrom-Json
  $j | Add-Member -NotePropertyName FullPosition -NotePropertyValue ([PSCustomObject]@{Left=100;Top=30;Right=1922;Bottom=1391}) -Force
  $j | Add-Member -NotePropertyName IsNavigationMenuOpened -NotePropertyValue $true -Force
  $j | Add-Member -NotePropertyName CurrentView -NotePropertyValue 0 -Force
  $j | Add-Member -NotePropertyName DefaultStartPage -NotePropertyValue 0 -Force
  [System.IO.File]::WriteAllText($cfgPath, ($j | ConvertTo-Json -Depth 12 -Compress), $utf8NoBom)

  $bg = Start-Process pwsh -ArgumentList @("-NoProfile","-WindowStyle","Hidden","-File","C:\tmp\tm-blade-golden\bg.ps1") -PassThru
  Start-Sleep -Milliseconds 1000

  Write-Output "=== Time to First Rendered Dark Frame (apples-to-apples) ==="
  $oArr = @(); $sArr = @()
  for ($i=1; $i -le $Runs; $i++) {
    # Ours
    $env:TASKMGR_ALLOW_MULTI = "1"; $env:TASKMGR_POS = "109,30"; $env:TASKMGR_SIZE = "1804x1352"
    $env:TASKMGR_TAB = "0"; $env:TASKMGR_NAV = "1"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $exe -PassThru
    while ($sw.ElapsedMilliseconds -lt 6000) {
      if ([PBench]::FindClass("BloodUiWindowClass", [uint32]$p.Id) -ne [IntPtr]::Zero -and [PBench]::IsReady(109, 30)) { break }
      Start-Sleep -Milliseconds 2
    }
    $om = $sw.Elapsed.TotalMilliseconds; $oArr += $om
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300

    # Stock
    Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 200
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Process "C:\Windows\System32\Taskmgr.exe"
    while ($sw2.ElapsedMilliseconds -lt 8000) {
      if ([PBench]::FindClass("TaskManagerWindow", 0) -ne [IntPtr]::Zero -and [PBench]::IsReady(109, 30)) { break }
      Start-Sleep -Milliseconds 2
    }
    $sm = $sw2.Elapsed.TotalMilliseconds; $sArr += $sm
    Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
    Write-Output ("  pair {0}: ours={1,6:F1} ms   stock={2,6:F1} ms   ({3:F1}x faster)" -f $i, $om, $sm, ($sm/$om))
  }
  Write-Output ("MEDIAN painted frame: ours={0:F1} ms  stock={1:F1} ms  ({2:F1}x faster)" -f (Median $oArr), (Median $sArr), ((Median $sArr)/(Median $oArr)))
} finally {
  Get-Process -Name Taskmgr,taskmgr-gui -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  if ($bg -and -not $bg.HasExited) { Stop-Process -Id $bg.Id -Force -ErrorAction SilentlyContinue }
  Copy-Item $bakPath $cfgPath -Force
  Remove-Item Env:TASKMGR_ALLOW_MULTI,Env:TASKMGR_POS,Env:TASKMGR_SIZE,Env:TASKMGR_TAB,Env:TASKMGR_NAV -ErrorAction SilentlyContinue
}