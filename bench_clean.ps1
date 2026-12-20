param([string]$Exe = "C:\blood-work\taskmgr-blood\taskmgr-gui.exe", [int]$Runs = 5)
$ErrorActionPreference = 'Continue'
$cfgPath = "$env:LOCALAPPDATA\Microsoft\Windows\TaskManager\settings.json"
$bakPath = "C:\tmp\tm-blade-golden\settings.bak.json"
$defPath = "C:\tmp\tm-blade-ref\settings.default.json"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

Add-Type -AssemblyName System.Drawing
Add-Type -ReferencedAssemblies System.Drawing @"
using System; using System.Drawing; using System.Drawing.Imaging; using System.Runtime.InteropServices; using System.Text;
public class CB {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  public delegate bool EP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out RC r, int s);
  [StructLayout(LayoutKind.Sequential)] public struct RC { public int L,T,R,B; }
  public static IntPtr FindCls(string cls, uint pid) {
    IntPtr r = IntPtr.Zero;
    EnumWindows((h,l)=>{
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(64); GetClassNameW(h, sb, 64);
      if (sb.ToString() == cls) {
        if (pid != 0) { uint p2=0; GetWindowThreadProcessId(h, out p2); if (p2 != pid) return true; }
        r = h; return false;
      }
      return true;
    }, IntPtr.Zero);
    return r;
  }
  public static bool IsPainted(IntPtr h) {
    RC rc;
    if (DwmGetWindowAttribute(h, 9, out rc, 16) != 0) return false;
    int w = rc.R - rc.L, hh = rc.B - rc.T;
    if (w < 600 || hh < 400) return false;
    using (var b = new Bitmap(600, 160, PixelFormat.Format24bppRgb))
    using (var g = Graphics.FromImage(b)) {
      g.CopyFromScreen(rc.L, rc.T, 0, 0, b.Size);
      Color tb = b.GetPixel(200, 20);
      Color cb = b.GetPixel(520, 100);
      if (tb.R > 80 || cb.R < 18 || cb.R > 32 || cb.G < 18 || cb.G > 32 || cb.B < 18 || cb.B > 32) return false;
      int bright = 0;
      for (int y=95; y<135; y++) for (int x=375; x<540; x++) if (b.GetPixel(x,y).R > 120) bright++;
      return bright >= 30;
    }
  }
}
"@
[CB]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
function Rnd($v, $d){ try { if ($null -eq $v) { return 0 } return [double]([System.Math]::Round([double]$v, [int]$d)) } catch { return 0 } }
function Median($a){ $s=$a|Sort-Object; $n=$s.Count; if($n%2-eq 1){$s[[int]($n/2)]}else{($s[$n/2-1]+$s[$n/2])/2.0} }
function KillStock {
  for ($i=0; $i -lt 50; $i++) {
    $ps = @(Get-Process -Name Taskmgr -ErrorAction SilentlyContinue)
    if ($ps.Count -eq 0 -and [CB]::FindCls("TaskManagerWindow", 0) -eq [IntPtr]::Zero) { return $true }
    foreach ($x in $ps) { try { Stop-Process -Id $x.Id -Force -ErrorAction SilentlyContinue } catch {}; & pwsh -NoProfile -c "Stop-Process -Id $($x.Id) -Force -ErrorAction SilentlyContinue" 2>$null }
    Start-Sleep -Milliseconds 200
  }
  return $false
}

try {
  $j = [System.IO.File]::ReadAllText($defPath, $utf8NoBom) | ConvertFrom-Json
  $j | Add-Member -NotePropertyName FullPosition -NotePropertyValue ([PSCustomObject]@{Left=100;Top=30;Right=1922;Bottom=1391}) -Force
  $j | Add-Member -NotePropertyName IsNavigationMenuOpened -NotePropertyValue $true -Force
  $j | Add-Member -NotePropertyName CurrentView -NotePropertyValue 0 -Force
  $j | Add-Member -NotePropertyName DefaultStartPage -NotePropertyValue 0 -Force
  [System.IO.File]::WriteAllText($cfgPath, ($j | ConvertTo-Json -Depth 12 -Compress), $utf8NoBom)

  $bg = Start-Process pwsh -ArgumentList @("-NoProfile","-WindowStyle","Hidden","-File","C:\tmp\tm-blade-golden\bg.ps1") -PassThru
  Start-Sleep -Milliseconds 1000
  KillStock | Out-Null

  $oH = @(); $oP = @(); $sH = @(); $stockPainted = @()
  for ($i=1; $i -le $Runs; $i++) {
    # Ours
    Get-Process -Name taskmgr-gui -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 150
    $env:TASKMGR_ALLOW_MULTI = "1"; $env:TASKMGR_NO_PERSIST = "1"; $env:TASKMGR_POS = "109,30"; $env:TASKMGR_SIZE = "1804x1352"; $env:TASKMGR_TAB = "0"; $env:TASKMGR_NAV = "1"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $Exe -PassThru
    $h = [IntPtr]::Zero
    while ($h -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 5000) { $h = [CB]::FindCls("BloodUiWindowClass", [uint32]$p.Id); Start-Sleep -Milliseconds 1 }
    $hm = $sw.Elapsed.TotalMilliseconds
    while (-not [CB]::IsPainted($h) -and $sw.ElapsedMilliseconds -lt 6000) { Start-Sleep -Milliseconds 2 }
    $pm = $sw.Elapsed.TotalMilliseconds
    $oH += $hm; $oP += $pm
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 200

    # Stock (ONLY measure if KillStock actually returned True!)
    $clean = KillStock
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Process "C:\Windows\System32\Taskmgr.exe"
    $hs = [IntPtr]::Zero
    while ($hs -eq [IntPtr]::Zero -and $sw2.ElapsedMilliseconds -lt 8000) { $hs = [CB]::FindCls("TaskManagerWindow", 0); Start-Sleep -Milliseconds 1 }
    $shm = $sw2.Elapsed.TotalMilliseconds
    while (-not [CB]::IsPainted($hs) -and $sw2.ElapsedMilliseconds -lt 10000) { Start-Sleep -Milliseconds 3 }
    $spm = $sw2.Elapsed.TotalMilliseconds
    $spid = (Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Select-Object -First 1).Id
    $sH += $shm; $stockPainted += $spm
    Write-Output ("pair {0}: ours hwnd={1,5:F1}ms painted={2,5:F1}ms | stock(pid={3},clean={4}) hwnd={5,5:F1}ms painted={6,5:F1}ms" -f $i, $hm, $pm, $spid, $clean, $shm, $spm)
    # Wait 1.8s so Taskmgr finishes startup before Stop-Process!
    Start-Sleep -Milliseconds 1800
    KillStock | Out-Null
  }

  # Steady-state (10s quiet) — OURS
  $p = Start-Process -FilePath $Exe -PassThru
  Start-Sleep -Milliseconds 3000; $p.Refresh()
  $c0 = $p.TotalProcessorTime.TotalMilliseconds; $tsw = [System.Diagnostics.Stopwatch]::StartNew()
  Start-Sleep -Milliseconds 10000; $tsw.Stop(); $p.Refresh()
  $c1 = $p.TotalProcessorTime.TotalMilliseconds
  $oCpu = ($c1 - $c0) / $tsw.Elapsed.TotalSeconds
  $oWs = $p.WorkingSet64 / 1MB; $oCom = $p.PrivateMemorySize64 / 1MB; $oThr = $p.Threads.Count; $oHnd = $p.HandleCount
  $opObj = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter "IDProcess=$($p.Id)" -ErrorAction SilentlyContinue; $oPriv = if ($opObj) { [double]$opObj.WorkingSetPrivate / 1MB } else { 0.0 }
  Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 300

  # Steady-state (10s quiet) — STOCK
  KillStock | Out-Null
  Start-Process "C:\Windows\System32\Taskmgr.exe"
  Start-Sleep -Milliseconds 4000
  $stockPainted = Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Select-Object -First 1
  $sc0 = $stockPainted.TotalProcessorTime.TotalMilliseconds; $tsw2 = [System.Diagnostics.Stopwatch]::StartNew()
  Start-Sleep -Milliseconds 10000; $tsw2.Stop(); $stockPainted.Refresh()
  $sc1 = $stockPainted.TotalProcessorTime.TotalMilliseconds
  $sCpu = ($sc1 - $sc0) / $tsw2.Elapsed.TotalSeconds
  $sWs = $stockPainted.WorkingSet64 / 1MB; $sCom = $stockPainted.PrivateMemorySize64 / 1MB; $sThr = $stockPainted.Threads.Count; $sHnd = $stockPainted.HandleCount
  $spObj = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter "IDProcess=$($stockPainted.Id)" -ErrorAction SilentlyContinue; $sPriv = if ($spObj) { [double]$spObj.WorkingSetPrivate / 1MB } else { 0.0 }
  KillStock | Out-Null

  Write-Output ("RAW steady ours: cpu=$oCpu ws=$oWs priv=$oPriv com=$oCom thr=$oThr hnd=$oHnd | stock: cpu=$sCpu ws=$sWs priv=$sPriv com=$sCom thr=$sThr hnd=$sHnd")
  $res = [ordered]@{
    hardware = @{ cpu = "12th Gen Intel(R) Core(TM) i7-12800H"; ram_gb = 31.7; os_build = "26200"; os = "Windows 11 Pro 25H2 (26200)"; gpu = "Intel Iris Xe + RTX 3080 Ti Laptop" }
    launch = @{
      ours = @{ hwnd_runs_ms = $oH; painted_runs_ms = $oP; hwnd_median_ms = Rnd (Median $oH) 1; painted_median_ms = Rnd (Median $oP) 1 }
      stock = @{ hwnd_runs_ms = $sH; painted_runs_ms = $stockPainted; hwnd_median_ms = Rnd (Median $sH) 1; painted_median_ms = Rnd (Median $stockPainted) 1 }
    }
    steady = @{
      ours = @{ cpu_ms_per_s = Rnd $oCpu 2; ws_mb = Rnd $oWs 2; priv_ws_mb = Rnd $oPriv 2; commit_mb = Rnd $oCom 2; threads = $oThr; handles = $oHnd; exe_bytes = (Get-Item $Exe).Length }
      stock = @{ cpu_ms_per_s = Rnd $sCpu 2; ws_mb = Rnd $sWs 2; priv_ws_mb = Rnd $sPriv 2; commit_mb = Rnd $sCom 2; threads = $sThr; handles = $sHnd; exe_bytes = (Get-Item "C:\Windows\System32\Taskmgr.exe").Length }
    }
    stock_ui_stack_bytes = 31814720
  }
  $json = $res | ConvertTo-Json -Depth 6
  [System.IO.File]::WriteAllText("C:\tmp\tm-blade-final\bench.json", $json, $utf8NoBom)
  Write-Output "=== CLEAN BENCH JSON ==="
  Write-Output $json
} finally {
  Get-Process -Name taskmgr-gui -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  KillStock | Out-Null
  if ($bg -and -not $bg.HasExited) { Stop-Process -Id $bg.Id -Force -ErrorAction SilentlyContinue }
  Copy-Item $bakPath $cfgPath -Force
  Remove-Item Env:TASKMGR_ALLOW_MULTI,Env:TASKMGR_NO_PERSIST,Env:TASKMGR_POS,Env:TASKMGR_SIZE,Env:TASKMGR_TAB,Env:TASKMGR_NAV -ErrorAction SilentlyContinue
}