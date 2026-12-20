param(
  [string]$Exe = "C:\blood-work\taskmgr-blood\taskmgr.exe",
  [string]$OutJson = "C:\tmp\tm-blade-bench.json",
  [int]$Runs = 5
)
$ErrorActionPreference = 'Continue'
$cfgPath = "$env:LOCALAPPDATA\Microsoft\Windows\TaskManager\settings.json"
$bakPath = "C:\tmp\tm-blade-golden\settings.bak.json"
if ((Test-Path $cfgPath) -and (-not (Test-Path $bakPath))) { Copy-Item $cfgPath $bakPath }

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class BMark {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  public static IntPtr FindClass(string target, uint pidFilter) {
    IntPtr found = IntPtr.Zero;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(128);
      GetClassNameW(h, sb, 128);
      if (sb.ToString() == target) {
        if (pidFilter != 0) {
          uint p = 0; GetWindowThreadProcessId(h, out p);
          if (p != pidFilter) return true;
        }
        found = h; return false;
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
}
"@

function Median($arr) {
  $s = $arr | Sort-Object
  $n = $s.Count
  if ($n -eq 0) { return 0 }
  if ($n % 2 -eq 1) { return $s[[int]($n/2)] }
  return ($s[$n/2 - 1] + $s[$n/2]) / 2.0
}

function Kill-Stock([int]$keepPid = 0) {
  Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $keepPid } | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 250
}

$ourLaunch = @()
$ourWs = 0.0; $ourPriv = 0.0; $ourThr = 0; $ourHnd = 0; $ourCpuMsPerS = 0.0

try {
  Kill-Stock 0
  Write-Output "=== Benchmarking Blood Task Manager ($Exe) ==="
  $exeBytes = (Get-Item $Exe).Length
  for ($i = 1; $i -le $Runs; $i++) {
    $env:TASKMGR_ALLOW_MULTI = "1"
    $env:TASKMGR_POS = "120,60"
    $env:TASKMGR_SIZE = "1224x1322"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $Exe -PassThru
    while ([BMark]::FindClass("BloodUiWindowClass", [uint32]$p.Id) -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 5000) {
      Start-Sleep -Milliseconds 1
    }
    $ms = $sw.Elapsed.TotalMilliseconds
    $ourLaunch += $ms
    Write-Output ("  ours run {0}: {1:F1} ms" -f $i, $ms)
    if ($i -eq $Runs) {
      Start-Sleep -Milliseconds 2000
      $p.Refresh()
      $cpu0 = $p.TotalProcessorTime.TotalMilliseconds
      $t0 = [System.Diagnostics.Stopwatch]::StartNew()
      Start-Sleep -Milliseconds 8000
      $t0.Stop()
      $p.Refresh()
      $cpu1 = $p.TotalProcessorTime.TotalMilliseconds
      $ourCpuMsPerS = ($cpu1 - $cpu0) / $t0.Elapsed.TotalSeconds
      $ourWs = $p.WorkingSet64 / 1MB
      $ourPriv = $p.PrivateMemorySize64 / 1MB
      $ourThr = $p.Threads.Count
      $ourHnd = $p.HandleCount
    }
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 150
  }

  Write-Output "=== Benchmarking Stock Windows 11 Taskmgr.exe ==="
  $stockBytes = (Get-Item "C:\Windows\System32\Taskmgr.exe").Length
  $stockLaunch = @()
  $stockWs = 0.0; $stockPriv = 0.0; $stockThr = 0; $stockHnd = 0; $stockCpuMsPerS = 0.0
  for ($i = 1; $i -le $Runs; $i++) {
    Kill-Stock 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Process "C:\Windows\System32\Taskmgr.exe"
    $h = [IntPtr]::Zero
    while ($h -eq [IntPtr]::Zero -and $sw.ElapsedMilliseconds -lt 10000) {
      $h = [BMark]::FindClass("TaskManagerWindow", 0)
      Start-Sleep -Milliseconds 5
    }
    $ms = $sw.Elapsed.TotalMilliseconds
    $stockLaunch += $ms
    Write-Output ("  stock run {0}: {1:F1} ms" -f $i, $ms)
    if ($i -eq $Runs) {
      Start-Sleep -Milliseconds 2500
      $sp = Get-Process -Name Taskmgr -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($sp) {
        $cpu0 = $sp.TotalProcessorTime.TotalMilliseconds
        $t0 = [System.Diagnostics.Stopwatch]::StartNew()
        Start-Sleep -Milliseconds 8000
        $t0.Stop()
        $sp.Refresh()
        $cpu1 = $sp.TotalProcessorTime.TotalMilliseconds
        $stockCpuMsPerS = ($cpu1 - $cpu0) / $t0.Elapsed.TotalSeconds
        $stockWs = $sp.WorkingSet64 / 1MB
        $stockPriv = $sp.PrivateMemorySize64 / 1MB
        $stockThr = $sp.Threads.Count
        $stockHnd = $sp.HandleCount
      }
    }
    Kill-Stock 0
    Start-Sleep -Milliseconds 200
  }

  $res = [ordered]@{
    ours = [ordered]@{
      exe_bytes = $exeBytes
      launch_runs_ms = $ourLaunch
      launch_median_ms = [math]::Round((Median $ourLaunch), 1)
      cpu_ms_per_s = [math]::Round($ourCpuMsPerS, 1)
      ws_mb = [math]::Round($ourWs, 1)
      priv_mb = [math]::Round($ourPriv, 1)
      threads = $ourThr
      handles = $ourHnd
    }
    stock = [ordered]@{
      exe_bytes = $stockBytes
      launch_runs_ms = $stockLaunch
      launch_median_ms = [math]::Round((Median $stockLaunch), 1)
      cpu_ms_per_s = [math]::Round($stockCpuMsPerS, 1)
      ws_mb = [math]::Round($stockWs, 1)
      priv_mb = [math]::Round($stockPriv, 1)
      threads = $stockThr
      handles = $stockHnd
    }
  }
  $json = $res | ConvertTo-Json -Depth 6
  [System.IO.File]::WriteAllText($OutJson, $json, [System.Text.UTF8Encoding]::new($false))
  Write-Output "=== SUMMARY ==="
  Write-Output $json
} finally {
  Kill-Stock 0
  if (Test-Path $bakPath) { Copy-Item $bakPath $cfgPath -Force }
  Remove-Item Env:TASKMGR_ALLOW_MULTI,Env:TASKMGR_POS,Env:TASKMGR_SIZE -ErrorAction SilentlyContinue
}