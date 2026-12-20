param(
    [string]$Exe = 'C:\blood-work\taskmgr-blood\taskmgr-gui.exe',
    [string]$OutDir = '',
    [string]$BenchPath = '',
    [string]$DiffPath = '',
    [string]$VoicePath = '',
    [string]$FinalOut = '',
    [string]$Ffmpeg = '',
    [string]$Ffprobe = '',
    [int]$Fps = 30,
    [double]$VoiceDelaySec = 0.0,
    [switch]$SkipRecord,
    [switch]$SkipMux,
    [switch]$SkipContactSheet
)

# record_blade.ps1 - records the 12-chapter Blood Task Manager handover video on blade.
# Runs ONLY on blade (2560x1440 native, 150% DPI). Windows PowerShell 5.1 compatible.
# Pure ASCII source, UTF-8 without BOM. Never flashes or moves windows on any other host.

$ErrorActionPreference = 'Stop'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:ExitCode = 0
$script:BackdropProc = $null
$script:OurProc = $null
$script:OurProcId = 0
$script:OurHwnd = [IntPtr]::Zero
$script:StockHwnd = [IntPtr]::Zero
$script:ClientX = 1296
$script:ClientY = 76
$script:Scale = 1.5
$script:BackdropStarted = $false
$script:SettingsBackedUp = $false

# ---------------------------------------------------------------------------
# Host, paths, and native helpers
# ---------------------------------------------------------------------------
$hostName = $env:COMPUTERNAME
if ([string]::IsNullOrWhiteSpace($hostName)) { $hostName = [System.Net.Dns]::GetHostName() }
if ($hostName -notmatch '(?i)blade') { throw ('record_blade.ps1 must run on blade only. Current host: ' + $hostName) }

Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public class VideoWin {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder sb, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RC r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RC r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref PT p);
  [DllImport("user32.dll")] public static extern bool ScreenToClient(IntPtr h, ref PT p);
  [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint msg, IntPtr wp, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
  [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
  [DllImport("gdi32.dll")] public static extern uint GetPixel(IntPtr dc, int x, int y);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out RC r, int s);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [StructLayout(LayoutKind.Sequential)] public struct RC { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct PT { public int X, Y; }

  public static IntPtr FindClass(string cls, uint pidFilter) {
    IntPtr r = IntPtr.Zero;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(128);
      GetClassNameW(h, sb, 128);
      if (sb.ToString() == cls) {
        uint p = 0; GetWindowThreadProcessId(h, out p);
        if (pidFilter == 0 || p == pidFilter) { r = h; return false; }
      }
      return true;
    }, IntPtr.Zero);
    return r;
  }
  public static int[] DwmRect(IntPtr h) {
    RC d; DwmGetWindowAttribute(h, 9, out d, Marshal.SizeOf(typeof(RC)));
    return new int[] { d.L, d.T, d.R, d.B };
  }
  public static int[] WinRect(IntPtr h) {
    RC w; GetWindowRect(h, out w);
    return new int[] { w.L, w.T, w.R, w.B };
  }
  public static int[] ClientOrigin(IntPtr h) {
    PT p = new PT(); p.X = 0; p.Y = 0; ClientToScreen(h, ref p);
    RC c; GetClientRect(h, out c);
    return new int[] { p.X, p.Y, c.R, c.B };
  }
  public static int Dpi(IntPtr h) { return (int)GetDpiForWindow(h); }
  public static bool MakeTopmost(IntPtr h) { return SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x0013); }
  public static bool SetPos(IntPtr h, int x, int y, int w, int hgt) { return SetWindowPos(h, IntPtr.Zero, x, y, w, hgt, 0x0004 | 0x0010 | 0x0020); }
  public static bool PostTab(IntPtr h, int tab, int sub) { return PostMessageW(h, 0x8000u + 42u, new IntPtr(tab), new IntPtr(sub)); }
  static IntPtr ClientLP(IntPtr h, int sx, int sy) {
    PT p = new PT(); p.X = sx; p.Y = sy; ScreenToClient(h, ref p);
    return new IntPtr(((p.Y & 0xFFFF) << 16) | (p.X & 0xFFFF));
  }
  public static void PostMove(IntPtr h, int sx, int sy) { PostMessageW(h, 0x0200u, IntPtr.Zero, ClientLP(h, sx, sy)); }
  public static void PostButton(IntPtr h, int sx, int sy, bool right, bool down) {
    uint msg = right ? (down ? 0x0204u : 0x0205u) : (down ? 0x0201u : 0x0202u);
    IntPtr wp = down ? new IntPtr(right ? 2 : 1) : IntPtr.Zero;
    PostMessageW(h, msg, wp, ClientLP(h, sx, sy));
  }
  public static void PostWheel(IntPtr h, int sx, int sy, int delta) {
    IntPtr wp = new IntPtr((delta & 0xFFFF) << 16);
    IntPtr lp = new IntPtr(((sy & 0xFFFF) << 16) | (sx & 0xFFFF));
    PostMessageW(h, 0x020Au, wp, lp);
  }
  public static uint ScreenPixel(int x, int y) {
    IntPtr dc = GetDC(IntPtr.Zero);
    if (dc == IntPtr.Zero) return 0;
    uint c = GetPixel(dc, x, y);
    ReleaseDC(IntPtr.Zero, dc);
    return c;
  }
  public static bool StockLooksDark(IntPtr h) {
    int[] d = DwmRect(h);
    if (d[2] - d[0] < 600 || d[3] - d[1] < 600) return false;
    IntPtr dc = GetDC(IntPtr.Zero);
    if (dc == IntPtr.Zero) return false;
    uint p1 = GetPixel(dc, d[0] + 140, d[1] + 20);
    uint p2 = GetPixel(dc, d[0] + 350, d[1] + 100);
    ReleaseDC(IntPtr.Zero, dc);
    int r1 = (int)(p1 & 0xFF);
    int r2 = (int)(p2 & 0xFF), g2 = (int)((p2 >> 8) & 0xFF), b2 = (int)((p2 >> 16) & 0xFF);
    if (r1 >= 70) return false;
    if (r2 < 19 || r2 > 34 || g2 < 19 || g2 > 34 || b2 < 19 || b2 > 34) return false;
    return true;
  }
}
"@
[VideoWin]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
[VideoWin]::SetThreadExecutionState([uint32]2147483651) | Out-Null

if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $PSScriptRoot 'out' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$OverlayDir = Join-Path $OutDir 'overlays'
$RawDir = Join-Path $OutDir 'raw'
$ClipDir = Join-Path $OutDir 'clips'
foreach ($d in @($OverlayDir, $RawDir, $ClipDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }
$script:LogPath = Join-Path $OutDir 'record.log'
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($FinalOut)) { $FinalOut = Join-Path $OutDir 'taskmgr-blood-handover-2560x1440.mp4' }
$StockExe = Join-Path $env:SystemRoot 'System32\Taskmgr.exe'
$CfgPath = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\TaskManager\settings.json'
$BackupDir = 'C:\tmp\tm-blade-golden'
$BackupPath = Join-Path $BackupDir 'settings.bak.json'
$DefaultSettingsPath = 'C:\tmp\tm-blade-ref\settings.default.json'
$BgScriptPath = Join-Path $OutDir 'studio_backdrop.ps1'
$script:ExePath = $Exe
$script:StockExe = $StockExe
$script:SettingsBasePath = ''
$script:SettingsBaseJson = ''

function Write-Log {
    param([string]$Message)
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff') + '  ' + $Message
    Write-Host $line
    try { [System.IO.File]::AppendAllText($script:LogPath, $line + [Environment]::NewLine, $script:Utf8NoBom) } catch {}
}
function ConvertTo-Arg {
    param([string]$A)
    if ($null -eq $A) { return '""' }
    if ($A -match '[\s"]') {
        $esc = $A -replace '"', '\"'
        return '"' + $esc + '"'
    }
    return $A
}
function Get-ExePath {
    param([string]$Name, [string]$Provided)
    if (-not [string]::IsNullOrWhiteSpace($Provided)) { return $Provided }
    $cmd = Get-Command ($Name + '.exe') -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { $cmd = Get-Command $Name -ErrorAction SilentlyContinue }
    if ($null -eq $cmd) { throw ($Name + ' was not found on PATH.') }
    return $cmd.Source
}
$script:Ffmpeg = Get-ExePath -Name 'ffmpeg' -Provided $Ffmpeg
$script:Ffprobe = Get-ExePath -Name 'ffprobe' -Provided $Ffprobe
if (-not (Test-Path -LiteralPath $Exe)) { throw ('Blood Task Manager executable not found: ' + $Exe) }
if (-not (Test-Path -LiteralPath $StockExe)) { throw ('Stock Task Manager executable not found: ' + $StockExe) }

# Total 77.0 s (clip 2 +1.0 s, clip 5 +1.0 s, clip 11 +1.0 s, clip 12 +3.0 s) so a ~75 s voiceover fits with tail room.
$Durations = @(6.0, 9.0, 6.0, 6.0, 8.0, 5.0, 5.0, 5.0, 6.0, 5.0, 6.0, 11.0)
$ClipKeys = @('race', 'processes', 'perf_mem', 'perf_cpu', 'perf_io_gpu', 'app_history', 'startup', 'users', 'details', 'services', 'settings_modal', 'scoreboard')
$StockTabByClip = @{ 2 = 0; 3 = 1; 4 = 1; 5 = 1; 6 = 2; 7 = 3; 8 = 4; 9 = 5; 10 = 6; 11 = 0 }
$OurTabByClip = @{ 2 = 0; 3 = 1; 4 = 1; 5 = 1; 6 = 2; 7 = 3; 8 = 4; 9 = 5; 10 = 6; 11 = 7 }
$OurSubByClip = @{ 2 = 0; 3 = 1; 4 = 0; 5 = 0; 6 = 0; 7 = 0; 8 = 0; 9 = 0; 10 = 0; 11 = 0 }

# ---------------------------------------------------------------------------
# Process / window lifecycle helpers
# ---------------------------------------------------------------------------
function Stop-ProcSafe {
    param([int]$ProcId)
    if ($ProcId -le 0) { return }
    try { Stop-Process -Id $ProcId -Force -ErrorAction SilentlyContinue } catch {}
    Start-Sleep -Milliseconds 30
    $still = $null
    try { $still = Get-Process -Id $ProcId -ErrorAction SilentlyContinue } catch { $still = $null }
    if ($null -ne $still) {
        try { & pwsh -NoProfile -c ("Stop-Process -Id {0} -Force -ErrorAction SilentlyContinue" -f $ProcId) 2>$null } catch {}
    }
}
function Stop-OurApp {
    if ($null -ne $script:OurProc) {
        try { if (-not $script:OurProc.HasExited) { Stop-ProcSafe ([int]$script:OurProc.Id) } } catch {}
        $script:OurProc = $null
    }
    $script:OurProcId = 0
    $script:OurHwnd = [IntPtr]::Zero
    foreach ($p in @(Get-Process -Name 'taskmgr-gui' -ErrorAction SilentlyContinue)) { Stop-ProcSafe ([int]$p.Id) }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 2000) {
        $left = @(Get-Process -Name 'taskmgr-gui' -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) { break }
        foreach ($p in $left) { Stop-ProcSafe ([int]$p.Id) }
        Start-Sleep -Milliseconds 60
    }
    Start-Sleep -Milliseconds 180
}
function Stop-Stock {
    # Never kill our own PID (or our app PID): PowerShell -Name Taskmgr is case-insensitive.
    $keep = @([int]$PID)
    if ($script:OurProcId -gt 0) { $keep += [int]$script:OurProcId }
    foreach ($tp in @(Get-Process -Name 'Taskmgr' -ErrorAction SilentlyContinue | Where-Object { $keep -notcontains $_.Id })) {
        # Give a freshly launched stock Taskmgr 1500 ms before terminating it.
        try {
            $ageMs = ((Get-Date) - $tp.StartTime).TotalMilliseconds
            if ($ageMs -ge 0.0 -and $ageMs -lt 1500.0) { Start-Sleep -Milliseconds ([int](1500.0 - $ageMs)) }
        } catch {}
        Stop-ProcSafe ([int]$tp.Id)
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 2500) {
        $left = @(Get-Process -Name 'Taskmgr' -ErrorAction SilentlyContinue | Where-Object { $keep -notcontains $_.Id })
        if ($left.Count -eq 0) { break }
        foreach ($p in $left) { Stop-ProcSafe ([int]$p.Id) }
        Start-Sleep -Milliseconds 60
    }
    $script:StockHwnd = [IntPtr]::Zero
    Start-Sleep -Milliseconds 260
}
function Set-OurEnv {
    param([int]$Tab, [int]$Sub)
    $env:TASKMGR_ALLOW_MULTI = '1'
    $env:TASKMGR_OPAQUE = '1'
    $env:TASKMGR_POS = '1296,76'
    $env:TASKMGR_SIZE = '1200x1304'
    $env:TASKMGR_NAV = '0'
    $env:TASKMGR_TAB = [string]$Tab
    $env:TASKMGR_SUB = [string]$Sub
}
function Clear-OurEnv {
    Remove-Item Env:TASKMGR_ALLOW_MULTI, Env:TASKMGR_OPAQUE, Env:TASKMGR_POS, Env:TASKMGR_SIZE, Env:TASKMGR_NAV, Env:TASKMGR_TAB, Env:TASKMGR_SUB -ErrorAction SilentlyContinue
}
function Write-StockSettings {
    param([int]$Tab)
    $j = $script:SettingsBaseJson | ConvertFrom-Json
    $j | Add-Member -NotePropertyName FullPosition -NotePropertyValue ([PSCustomObject]@{ Left = 71; Top = 76; Right = 1289; Bottom = 1389 }) -Force
    $j | Add-Member -NotePropertyName IsNavigationMenuOpened -NotePropertyValue $false -Force
    $j | Add-Member -NotePropertyName CurrentView -NotePropertyValue $Tab -Force
    $j | Add-Member -NotePropertyName DefaultStartPage -NotePropertyValue $Tab -Force
    $j | Add-Member -NotePropertyName DefaultPage -NotePropertyValue $Tab -Force
    $j | Add-Member -NotePropertyName StartupPage -NotePropertyValue $Tab -Force
    $j | Add-Member -NotePropertyName CurrentViewResource -NotePropertyValue '' -Force
    $json = $j | ConvertTo-Json -Depth 24 -Compress
    [System.IO.File]::WriteAllText($CfgPath, $json, $script:Utf8NoBom)
}
function Initialize-SettingsBackup {
    if (-not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null }
    if ((-not (Test-Path -LiteralPath $BackupPath)) -and (Test-Path -LiteralPath $CfgPath)) { Copy-Item -LiteralPath $CfgPath -Destination $BackupPath -Force }
    if (Test-Path -LiteralPath $DefaultSettingsPath) { $script:SettingsBasePath = $DefaultSettingsPath }
    elseif (Test-Path -LiteralPath $BackupPath) { $script:SettingsBasePath = $BackupPath }
    elseif (Test-Path -LiteralPath $CfgPath) {
        if (-not (Test-Path -LiteralPath $BackupPath)) { Copy-Item -LiteralPath $CfgPath -Destination $BackupPath -Force }
        $script:SettingsBasePath = $CfgPath
    } else { throw 'No Task Manager settings template found. Expected C:\tmp\tm-blade-ref\settings.default.json.' }
    $script:SettingsBaseJson = [System.IO.File]::ReadAllText($script:SettingsBasePath, $script:Utf8NoBom)
    $script:SettingsBackedUp = $true
    Write-Log ('settings backup ready: ' + $BackupPath + '  template=' + $script:SettingsBasePath)
}
function Restore-SettingsBackup {
    if ($script:SettingsBackedUp -and (Test-Path -LiteralPath $BackupPath)) {
        try {
            $parent = Split-Path -Parent $CfgPath
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Copy-Item -LiteralPath $BackupPath -Destination $CfgPath -Force
            Write-Log 'settings restored from backup'
        } catch { Write-Log ('WARN could not restore settings: ' + $_.Exception.Message) }
    }
}

function Start-Backdrop {
    if ($null -ne $script:BackdropProc -and -not $script:BackdropProc.HasExited) { return }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $BgScriptPath + '"'))
    $script:BackdropProc = Start-Process -FilePath $psExe -ArgumentList $argList -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 1300
    $script:BackdropProc.Refresh()
    if ($script:BackdropProc.HasExited) { throw 'Studio backdrop process exited unexpectedly.' }
    $script:BackdropStarted = $true
    Write-Log ('studio backdrop running, pid=' + $script:BackdropProc.Id)
}
function Stop-Backdrop {
    if ($null -ne $script:BackdropProc) {
        try { if (-not $script:BackdropProc.HasExited) { Stop-Process -Id $script:BackdropProc.Id -Force -ErrorAction SilentlyContinue } } catch {}
        $script:BackdropProc = $null
    }
    $script:BackdropStarted = $false
}
$BgScriptText = @'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class StudioBgWin {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
"@
[StudioBgWin]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
$f = New-Object System.Windows.Forms.Form
$f.Text = 'Studio Backdrop'
$f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$f.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$f.Bounds = New-Object System.Drawing.Rectangle(0, 0, 2560, 1440)
$f.BackColor = [System.Drawing.Color]::FromArgb(14, 14, 16)
$f.ShowInTaskbar = $false
$f.TopMost = $false
$f.add_Shown({ [StudioBgWin]::SetWindowPos($f.Handle, [IntPtr]1, 0, 0, 0, 0, 0x0013) | Out-Null })
[System.Windows.Forms.Application]::Run($f)
'@

function Start-StockForTab {
    param([int]$Tab)
    Stop-Stock
    Write-StockSettings -Tab $Tab
    Start-Sleep -Milliseconds 90
    Start-Process -FilePath $StockExe | Out-Null
    $h = [IntPtr]::Zero
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 10000) {
        $h = [VideoWin]::FindClass('TaskManagerWindow', 0)
        if ($h -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 40
    }
    if ($h -eq [IntPtr]::Zero) { throw ('Stock Task Manager window did not appear (tab ' + $Tab + ').') }
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $dark = $false
    while ($sw2.ElapsedMilliseconds -lt 12000) {
        if ([VideoWin]::StockLooksDark($h)) { $dark = $true; break }
        Start-Sleep -Milliseconds 40
    }
    if (-not $dark) { throw ('Stock Task Manager never reached a dark rendered frame (tab ' + $Tab + ').') }
    [VideoWin]::MakeTopmost($h) | Out-Null
    $settle = 1400
    switch ($Tab) {
        5 { $settle = 3800 }
        1 { $settle = 1800 }
        2 { $settle = 1800 }
        3 { $settle = 1800 }
        4 { $settle = 1500 }
        6 { $settle = 1800 }
    }
    Start-Sleep -Milliseconds $settle
    $r = [VideoWin]::DwmRect($h)
    if (($r[2] - $r[0]) -ne 1200 -or ($r[3] - $r[1]) -ne 1304) {
        Write-Log ('WARN stock DWM rect is {0},{1}..{2},{3} ({4}x{5})' -f $r[0], $r[1], $r[2], $r[3], ($r[2] - $r[0]), ($r[3] - $r[1]))
    }
    if (-not [VideoWin]::StockLooksDark($h)) { Write-Log ('WARN stock dark check failed after settle (tab ' + $Tab + ').') }
    $script:StockHwnd = $h
    Write-Log ('stock ready: tab=' + $Tab + ' hwnd=0x' + $h.ToInt64().ToString('X') + ' dwm=' + $r[0] + ',' + $r[1] + ' ' + ($r[2] - $r[0]) + 'x' + ($r[3] - $r[1]) + ' settle=' + $settle + 'ms')
    return $h
}
function Start-OurWindow {
    param([int]$Tab = 0, [int]$Sub = 0, [int]$SettleMs = 850)
    Stop-OurApp
    Set-OurEnv -Tab $Tab -Sub $Sub
    $p = Start-Process -FilePath $Exe -PassThru
    $script:OurProc = $p
    $script:OurProcId = [int]$p.Id
    $h = [IntPtr]::Zero
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 6000) {
        $h = [VideoWin]::FindClass('BloodUiWindowClass', [uint32]$p.Id)
        if ($h -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 25
    }
    if ($h -eq [IntPtr]::Zero) { throw 'Blood Task Manager window did not appear.' }
    $r = [VideoWin]::DwmRect($h)
    if ($r[0] -ne 1296 -or $r[1] -ne 76 -or ($r[2] - $r[0]) -ne 1200 -or ($r[3] - $r[1]) -ne 1304) {
        Write-Log ('INFO correcting our rect from {0},{1} {2}x{3}' -f $r[0], $r[1], ($r[2] - $r[0]), ($r[3] - $r[1]))
        [VideoWin]::SetPos($h, 1296, 76, 1200, 1304) | Out-Null
        Start-Sleep -Milliseconds 150
        $r = [VideoWin]::DwmRect($h)
    }
    [VideoWin]::MakeTopmost($h) | Out-Null
    Start-Sleep -Milliseconds $SettleMs
    $co = [VideoWin]::ClientOrigin($h)
    $script:ClientX = [int]$co[0]
    $script:ClientY = [int]$co[1]
    $dpi = [VideoWin]::Dpi($h)
    if ($dpi -le 0) { $dpi = 144 }
    $script:Scale = [double]$dpi / 96.0
    $script:OurHwnd = $h
    Write-Log ('ours ready: tab=' + $Tab + ' sub=' + $Sub + ' pid=' + $p.Id + ' hwnd=0x' + $h.ToInt64().ToString('X') + ' origin=' + $script:ClientX + ',' + $script:ClientY + ' dpi=' + $dpi + ' rect=' + $r[0] + ',' + $r[1] + ' ' + ($r[2] - $r[0]) + 'x' + ($r[3] - $r[1]))
    return $h
}
function Prepare-Both {
    param([int]$StockTab, [int]$OurTab, [int]$OurSub = 0)
    Stop-OurApp
    Stop-Stock
    Start-StockForTab -Tab $StockTab | Out-Null
    Start-OurWindow -Tab $OurTab -Sub $OurSub -SettleMs 850 | Out-Null
    Start-Sleep -Milliseconds 220
    [VideoWin]::SetCursorPos(4, 4) | Out-Null
}

# ---------------------------------------------------------------------------
# Our-window input helpers (via PostMessageW; stock Taskmgr is never touched)
# All logical coordinates are in the 800 x 869.33 pt layout at 150% DPI.
# ---------------------------------------------------------------------------
function SX { param([double]$LogicalX) return [int][math]::Round($script:ClientX + $LogicalX * $script:Scale) }
function SY { param([double]$LogicalY) return [int][math]::Round($script:ClientY + $LogicalY * $script:Scale) }
function Move-Client {
    param([double]$LX, [double]$LY)
    [VideoWin]::PostMove($script:OurHwnd, (SX $LX), (SY $LY))
}
function Click-Client {
    param([double]$LX, [double]$LY)
    $x = SX $LX; $y = SY $LY
    [VideoWin]::PostMove($script:OurHwnd, $x, $y)
    Start-Sleep -Milliseconds 55
    [VideoWin]::PostButton($script:OurHwnd, $x, $y, $false, $true)
    Start-Sleep -Milliseconds 65
    [VideoWin]::PostButton($script:OurHwnd, $x, $y, $false, $false)
    Start-Sleep -Milliseconds 90
}
function RClick-Client {
    param([double]$LX, [double]$LY)
    $x = SX $LX; $y = SY $LY
    [VideoWin]::PostMove($script:OurHwnd, $x, $y)
    Start-Sleep -Milliseconds 55
    [VideoWin]::PostButton($script:OurHwnd, $x, $y, $true, $true)
    Start-Sleep -Milliseconds 60
    [VideoWin]::PostButton($script:OurHwnd, $x, $y, $true, $false)
    Start-Sleep -Milliseconds 80
}
function Scroll-At {
    param([double]$LX, [double]$LY, [int]$Notches = 1, [int]$StepMs = 130)
    $x = SX $LX; $y = SY $LY
    $delta = if ($Notches -ge 0) { -120 } else { 120 }
    $n = [math]::Abs($Notches)
    [VideoWin]::PostMove($script:OurHwnd, $x, $y)
    Start-Sleep -Milliseconds 30
    for ($i = 0; $i -lt $n; $i++) {
        [VideoWin]::PostWheel($script:OurHwnd, $x, $y, $delta)
        Start-Sleep -Milliseconds $StepMs
    }
}
function Post-OurTab {
    param([int]$Tab, [int]$Sub = 0, [int]$WaitMs = 550)
    [VideoWin]::PostTab($script:OurHwnd, $Tab, $Sub) | Out-Null
    Write-Log ('ours tab -> ' + $Tab + '/' + $Sub)
    Start-Sleep -Milliseconds $WaitMs
}

# ---------------------------------------------------------------------------
# ffmpeg capture / probe helpers
# ---------------------------------------------------------------------------
function Invoke-Tool {
    param([string]$File, [string[]]$Arguments, [int]$TimeoutSec = 600)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-Arg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $false
    $psi.RedirectStandardOutput = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch {}
        throw ('Timeout running ' + $File)
    }
    if ($p.ExitCode -ne 0) { throw ('Command failed (exit ' + $p.ExitCode + '): ' + $File + ' ' + $psi.Arguments) }
}
function Start-Capture {
    param([string]$OutFile, [double]$DurationSec)
    if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force }
    $durStr = $DurationSec.ToString('0.000', $Inv)
    $ffArgs = @('-y', '-f', 'gdigrab', '-framerate', [string]$Fps, '-offset_x', '0', '-offset_y', '0', '-video_size', '2560x1440', '-draw_mouse', '0', '-i', 'desktop', '-t', $durStr, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '17', '-pix_fmt', 'yuv420p', '-nostats', '-loglevel', 'error', $OutFile)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Ffmpeg
    $psi.Arguments = (($ffArgs | ForEach-Object { ConvertTo-Arg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $false
    $psi.RedirectStandardOutput = $false
    $psi.WorkingDirectory = $OutDir
    return [System.Diagnostics.Process]::Start($psi)
}
function Get-VideoInfo {
    param([string]$Path)
    $ffpArgs = @('-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height,r_frame_rate,avg_frame_rate,nb_frames,duration,pix_fmt,codec_name:format=duration,size', '-of', 'json', $Path)
    $rawLines = & $script:Ffprobe @ffpArgs 2>$null
    $text = (@($rawLines) -join [Environment]::NewLine)
    if ([string]::IsNullOrWhiteSpace($text)) { throw ('ffprobe returned no data for ' + $Path) }
    $obj = $text | ConvertFrom-Json
    $st = @($obj.streams) | Select-Object -First 1
    $w = 0; $h = 0; $pix = ''; $codec = ''; $nb = 0; $dur = 0.0; $fps = 0.0
    if ($null -ne $st) {
        $w = [int]$st.width; $h = [int]$st.height
        if ($null -ne $st.pix_fmt) { $pix = [string]$st.pix_fmt }
        if ($null -ne $st.codec_name) { $codec = [string]$st.codec_name }
        if ($null -ne $st.nb_frames) { [void][int]::TryParse(([string]$st.nb_frames), [ref]$nb) }
        $rfr = [string]$st.r_frame_rate
        if ($rfr -match '^(\d+)/(\d+)$') { $a = [double]$Matches[1]; $b = [double]$Matches[2]; if ($b -gt 0) { $fps = $a / $b } }
        if ($null -ne $st.duration) {
            $d = 0.0
            if ([double]::TryParse(([string]$st.duration), [System.Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { $dur = $d }
        }
    }
    if ($dur -le 0.0 -and $null -ne $obj.format -and $null -ne $obj.format.duration) {
        $d = 0.0
        if ([double]::TryParse(([string]$obj.format.duration), [System.Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { $dur = $d }
    }
    $size = 0L
    if ($null -ne $obj.format -and $null -ne $obj.format.size) { [void][int64]::TryParse(([string]$obj.format.size), [ref]$size) }
    return [PSCustomObject]@{ Width = $w; Height = $h; Fps = $fps; Duration = $dur; Frames = $nb; PixFmt = $pix; Codec = $codec; SizeBytes = $size }
}
function Wait-Capture {
    param($Proc, [string]$OutFile, [double]$DurationSec)
    $timeoutMs = [int](($DurationSec + 25.0) * 1000)
    if (-not $Proc.WaitForExit($timeoutMs)) {
        try { $Proc.Kill() } catch {}
        throw ('ffmpeg capture timed out: ' + $OutFile)
    }
    if ($Proc.ExitCode -ne 0) { throw ('ffmpeg capture failed (exit ' + $Proc.ExitCode + '): ' + $OutFile) }
    if (-not (Test-Path -LiteralPath $OutFile)) { throw ('ffmpeg capture produced no file: ' + $OutFile) }
    $fi = Get-Item -LiteralPath $OutFile
    if ($fi.Length -lt 50000) { throw ('ffmpeg capture file is unexpectedly small: ' + $OutFile + ' (' + $fi.Length + ' bytes)') }
    $info = Get-VideoInfo -Path $OutFile
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Unexpected capture dimensions for ' + $OutFile + ': ' + $info.Width + 'x' + $info.Height) }
    Write-Log ('raw ' + (Split-Path $OutFile -Leaf) + ': ' + $fi.Length + ' bytes, ' + $info.Width + 'x' + $info.Height + ', ' + $info.Fps.ToString('0.00', $Inv) + ' fps, ' + $info.Duration.ToString('0.000', $Inv) + 's, ' + $info.Frames + ' frames')
    if ([math]::Abs($info.Duration - $DurationSec) -gt 0.6) { Write-Log ('WARN raw duration differs from target ' + $DurationSec + 's: ' + $info.Duration.ToString('0.000', $Inv) + 's') }
    return $info
}

# ---------------------------------------------------------------------------
# Scene timelines (started immediately after ffmpeg launches)
# ---------------------------------------------------------------------------
function Invoke-SceneTimeline {
    param([int]$N)
    switch ($N) {
        1 {
            Start-Sleep -Milliseconds 650
            Write-Log 'clip 01: launching stock Taskmgr.exe and taskmgr-gui.exe'
            Start-Process -FilePath $StockExe | Out-Null
            $p = Start-Process -FilePath $Exe -PassThru
            $script:OurProc = $p
            $script:OurProcId = [int]$p.Id
        }
        2 {
            Start-Sleep -Milliseconds 500
            Scroll-At -LX 180 -LY 420 -Notches 4 -StepMs 130
            Start-Sleep -Milliseconds 650
            # Memory header center: rail 50 + (233+1+119+1+71.67+1) + 71.67/2 = 512.5 pt;
            # header 102..155 (PROC_HDR_H 53) center 128.5 pt.
            Click-Client -LX 512.5 -LY 128.5
            Start-Sleep -Milliseconds 950
            # Name header center: rail 50 + 233/2 = 166.5 pt.
            Click-Client -LX 166.5 -LY 128.5
            Start-Sleep -Milliseconds 800
            # Processes row 2 center: list_top 52+49+53+2 = 156 + section 34 + 28*1.5 = 232 pt.
            RClick-Client -LX 165 -LY 232
            Start-Sleep -Milliseconds 1500
            Click-Client -LX 760 -LY 300
            Start-Sleep -Milliseconds 450
            Scroll-At -LX 180 -LY 420 -Notches 4 -StepMs 130
        }
        3 { Start-Sleep -Milliseconds 500 }
        4 { Start-Sleep -Milliseconds 500 }
        5 {
            Start-Sleep -Milliseconds 450
            Start-Sleep -Milliseconds 300
            Post-OurTab -Tab 1 -Sub 2 -WaitMs 1350
            Post-OurTab -Tab 1 -Sub 18 -WaitMs 1350
            Post-OurTab -Tab 1 -Sub 34 -WaitMs 1350
            Post-OurTab -Tab 1 -Sub 35 -WaitMs 1350
        }
        6 { Start-Sleep -Milliseconds 500 }
        7 {
            Start-Sleep -Milliseconds 450
            Start-Sleep -Milliseconds 500
            Scroll-At -LX 180 -LY 420 -Notches 2 -StepMs 150
            Start-Sleep -Milliseconds 900
            Scroll-At -LX 180 -LY 420 -Notches -2 -StepMs 150
        }
        8 {
            Start-Sleep -Milliseconds 450
            Start-Sleep -Milliseconds 800
            # Users row 0 (Lukem) chevron hot zone center: rail 50 + 8 + 20/2 = 68 pt;
            # rows start 52 + 49 + 1 + PROC_HDR_H 53 = 155 -> center 169 pt.
            Click-Client -LX 68 -LY 169
            Start-Sleep -Milliseconds 500
        }
        9 {
            Start-Sleep -Milliseconds 450
            Start-Sleep -Milliseconds 300
            Scroll-At -LX 180 -LY 420 -Notches 2 -StepMs 150
            Start-Sleep -Milliseconds 750
            Scroll-At -LX 180 -LY 420 -Notches -2 -StepMs 150
            Start-Sleep -Milliseconds 500
            # Details row 2 center: 52 + 49 + 1 + COMPACT_HDR_H 22 + 20*2.5 = 174 pt.
            RClick-Client -LX 165 -LY 174
            Start-Sleep -Milliseconds 1200
        }
        10 {
            Start-Sleep -Milliseconds 450
            Start-Sleep -Milliseconds 500
            Scroll-At -LX 180 -LY 420 -Notches 3 -StepMs 130
            Start-Sleep -Milliseconds 900
            Scroll-At -LX 180 -LY 420 -Notches -3 -StepMs 130
        }
        11 {
            Start-Sleep -Milliseconds 450
            Start-Sleep -Milliseconds 1700
            Post-OurTab -Tab 0 -Sub 0 -WaitMs 450
            # Run new task button in the 800 pt window (card 750 pt): right-aligned cluster spans ~400..516 pt, center ~458 pt;
            # command bar center y = 52 + 49/2 = 76.5 pt.
            Click-Client -LX 458 -LY 76.5
            Start-Sleep -Milliseconds 1200
        }
        default { Start-Sleep -Milliseconds 450 }
    }
}

# ---------------------------------------------------------------------------
# Compose / mux helpers
# ---------------------------------------------------------------------------
function Compose-LiveClip {
    param([int]$N, [double]$Dur)
    $raw = Join-Path $RawDir ('clip_{0:00}.mp4' -f $N)
    $ov = Join-Path $OverlayDir ('overlay_{0:00}.png' -f $N)
    $out = Join-Path $ClipDir ('clip_{0:00}.mp4' -f $N)
    if (-not (Test-Path -LiteralPath $raw)) { throw ('Missing raw clip: ' + $raw) }
    if (-not (Test-Path -LiteralPath $ov)) { throw ('Missing overlay PNG: ' + $ov) }
    $durStr = $Dur.ToString('0.000', $Inv)
    $filter = '[0:v][1:v]overlay=0:0:eof_action=repeat,tpad=stop_mode=clone:stop_duration=0.5,trim=duration=' + $durStr + ',setpts=PTS-STARTPTS,format=yuv420p[v]'
    $ffArgs = @('-y', '-nostats', '-loglevel', 'error', '-i', $raw, '-loop', '1', '-framerate', [string]$Fps, '-i', $ov, '-filter_complex', $filter, '-map', '[v]', '-an', '-r', [string]$Fps, '-t', $durStr, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '16', '-pix_fmt', 'yuv420p', '-video_track_timescale', '15360', '-movflags', '+faststart', $out)
    Invoke-Tool -File $script:Ffmpeg -Arguments $ffArgs -TimeoutSec 180
    $info = Get-VideoInfo -Path $out
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Composed clip has wrong size: ' + $out) }
    if ([math]::Abs($info.Duration - $Dur) -gt 0.12) { Write-Log ('WARN composed clip duration ' + $info.Duration.ToString('0.000', $Inv) + 's (target ' + $Dur + 's): ' + $out) }
    Write-Log ('composed clip {0:00}: {1}s, {2} frames, {3}x{4}, {5}' -f $N, $info.Duration.ToString('0.000', $Inv), $info.Frames, $info.Width, $info.Height, $info.PixFmt)
}
function Build-ScoreboardClip {
    param([double]$Dur)
    $scorePng = Join-Path $OutDir 'scoreboard.png'
    if (-not (Test-Path -LiteralPath $scorePng)) { throw ('Missing scoreboard PNG: ' + $scorePng) }
    $out = Join-Path $ClipDir 'clip_12.mp4'
    $durStr = $Dur.ToString('0.000', $Inv)
    $ffArgs = @('-y', '-nostats', '-loglevel', 'error', '-loop', '1', '-framerate', [string]$Fps, '-i', $scorePng, '-t', $durStr, '-an', '-r', [string]$Fps, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '16', '-pix_fmt', 'yuv420p', '-video_track_timescale', '15360', '-movflags', '+faststart', $out)
    Invoke-Tool -File $script:Ffmpeg -Arguments $ffArgs -TimeoutSec 180
    $info = Get-VideoInfo -Path $out
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Scoreboard clip has wrong size: ' + $out) }
    Write-Log ('scoreboard clip 12: ' + $info.Duration.ToString('0.000', $Inv) + 's, ' + $info.Frames + ' frames, ' + $info.Width + 'x' + $info.Height + ', ' + $info.PixFmt)
}
function Resolve-InputData {
    $b = $BenchPath
    $d = $DiffPath
    if ([string]::IsNullOrWhiteSpace($b)) {
        foreach ($c in @((Join-Path $ScriptDir 'bench.json'), 'C:\tmp\tm-blade-final\bench.json', (Join-Path $OutDir 'bench.json'), 'C:\tmp\tm-blade-bench.json', 'C:\tmp\bench.json', (Join-Path (Split-Path $ScriptDir -Parent) 'bench.json'))) {
            if (Test-Path -LiteralPath $c) { $b = $c; break }
        }
    }
    if ([string]::IsNullOrWhiteSpace($b) -or -not (Test-Path -LiteralPath $b)) {
        throw 'bench.json was not found. Put bench.json beside the video scripts or pass -BenchPath.'
    }
    if ([string]::IsNullOrWhiteSpace($d)) {
        foreach ($c in @((Join-Path $ScriptDir 'diff.json'), 'C:\tmp\tm-blade-final\diff.json', (Join-Path $OutDir 'diff.json'), 'C:\tmp\tm-blade-diff.json', 'C:\tmp\diff.json', 'C:\tmp\tm-blade-diff\diff.json', (Join-Path (Split-Path $ScriptDir -Parent) 'diff.json'))) {
            if (Test-Path -LiteralPath $c) { $d = $c; break }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($d) -and -not (Test-Path -LiteralPath $d)) {
        Write-Log ('WARN diff.json not found at: ' + $d + ' - scoreboard will show placeholder')
    }
    return [PSCustomObject]@{ Bench = $b; Diff = $d }
}

# ---------------------------------------------------------------------------
# Main recording workflow
# ---------------------------------------------------------------------------
try {
    Write-Log '=============================================================='
    Write-Log ('record_blade.ps1 start  host=' + $hostName + '  exe=' + $Exe + '  out=' + $OutDir)
    $dataPaths = Resolve-InputData
    $BenchPath = $dataPaths.Bench
    $DiffPath = $dataPaths.Diff
    Write-Log ('bench data: ' + $BenchPath)
    if (-not [string]::IsNullOrWhiteSpace($DiffPath) -and (Test-Path -LiteralPath $DiffPath)) { Write-Log ('diff data: ' + $DiffPath) }

    if (-not $SkipRecord) {
        Initialize-SettingsBackup
        [System.IO.File]::WriteAllText($BgScriptPath, $BgScriptText, $script:Utf8NoBom)
        Stop-OurApp
        Stop-Stock
        Start-Backdrop
        Start-Sleep -Milliseconds 300
        [VideoWin]::SetCursorPos(4, 4) | Out-Null
    }

    # 1. Studio overlays.
    $overlayScript = Join-Path $ScriptDir 'make_overlay.ps1'
    if (-not (Test-Path -LiteralPath $overlayScript)) { throw ('Missing make_overlay.ps1: ' + $overlayScript) }
    Write-Log 'rendering 12 studio overlays...'
    & $overlayScript -OutDir $OverlayDir | ForEach-Object { Write-Log ([string]$_) }
    for ($i = 1; $i -le 12; $i++) {
        $ovp = Join-Path $OverlayDir ('overlay_{0:00}.png' -f $i)
        if (-not (Test-Path -LiteralPath $ovp)) { throw ('Missing overlay after render: ' + $ovp) }
    }

    # 2. Benchmark and pixel-diff scoreboard.
    $scoreScript = Join-Path $ScriptDir 'make_scoreboard.ps1'
    if (-not (Test-Path -LiteralPath $scoreScript)) { throw ('Missing make_scoreboard.ps1: ' + $scoreScript) }
    $scorePng = Join-Path $OutDir 'scoreboard.png'
    Write-Log 'rendering benchmark + pixel-diff scoreboard...'
    $scoreArgs = @{ BenchPath = $BenchPath; OutPng = $scorePng }
    if (-not [string]::IsNullOrWhiteSpace($DiffPath) -and (Test-Path -LiteralPath $DiffPath)) { $scoreArgs['DiffPath'] = $DiffPath }
    & $scoreScript @scoreArgs | ForEach-Object { Write-Log ([string]$_) }
    if (-not (Test-Path -LiteralPath $scorePng)) { throw ('Missing scoreboard PNG: ' + $scorePng) }

    # 3. Live capture of clips 1..11.
    if (-not $SkipRecord) {
        for ($n = 1; $n -le 11; $n++) {
            $dur = [double]$Durations[$n - 1]
            Write-Log ('--- recording clip {0:00} ({1}) dur={2}s ---' -f $n, $ClipKeys[$n - 1], $dur)
            Start-Backdrop
            if ($n -eq 1) {
                Stop-OurApp
                Stop-Stock
                Write-StockSettings -Tab 0
                Set-OurEnv -Tab 0 -Sub 0
                Start-Sleep -Milliseconds 600
            } else {
                Prepare-Both -StockTab ([int]$StockTabByClip[$n]) -OurTab ([int]$OurTabByClip[$n]) -OurSub ([int]$OurSubByClip[$n])
            }
            $raw = Join-Path $RawDir ('clip_{0:00}.mp4' -f $n)
            $proc = Start-Capture -OutFile $raw -DurationSec $dur
            Invoke-SceneTimeline -N $n
            $info = Wait-Capture -Proc $proc -OutFile $raw -DurationSec $dur
            if ($n -eq 1) {
                $sh = [VideoWin]::FindClass('TaskManagerWindow', 0)
                $oh = [VideoWin]::FindClass('BloodUiWindowClass', 0)
                Write-Log ('clip 01 end check: stock=' + ($sh -ne [IntPtr]::Zero) + ' ours=' + ($oh -ne [IntPtr]::Zero) + ' stockDark=' + ($(if ($sh -ne [IntPtr]::Zero) { [VideoWin]::StockLooksDark($sh) } else { $false })))
            }
        }
        Stop-OurApp
        Stop-Stock
        Stop-Backdrop
        Start-Sleep -Milliseconds 250
    } else {
        Write-Log 'SkipRecord set: keeping existing raw clips.'
        for ($n = 1; $n -le 11; $n++) {
            $raw = Join-Path $RawDir ('clip_{0:00}.mp4' -f $n)
            if (-not (Test-Path -LiteralPath $raw)) { throw ('SkipRecord set but raw clip is missing: ' + $raw) }
        }
    }

    # 4. Compose overlays over clips 1..11, then build clip 12 from scoreboard.png.
    Write-Log 'composing clips with studio overlays...'
    for ($n = 1; $n -le 11; $n++) {
        Compose-LiveClip -N $n -Dur ([double]$Durations[$n - 1])
    }
    Build-ScoreboardClip -Dur ([double]$Durations[11])

    # 5. Validate all composed clips.
    $total = 0.0
    for ($n = 1; $n -le 12; $n++) {
        $cp = Join-Path $ClipDir ('clip_{0:00}.mp4' -f $n)
        if (-not (Test-Path -LiteralPath $cp)) { throw ('Missing composed clip: ' + $cp) }
        $ci = Get-VideoInfo -Path $cp
        if ($ci.Width -ne 2560 -or $ci.Height -ne 1440) { throw ('Clip has wrong size: ' + $cp) }
        $total += [double]$Durations[$n - 1]
    }
    $totalStr = $total.ToString('0.000', $Inv)
    Write-Log ('all 12 clips validated. total duration=' + $totalStr + 's')

    # 6. Final mux (concat demuxer + optional voiceover).
    if (-not $SkipMux) {
        $voiceOk = $false
        if (-not [string]::IsNullOrWhiteSpace($VoicePath)) {
            if (-not (Test-Path -LiteralPath $VoicePath)) { throw ('Voiceover file not found: ' + $VoicePath) }
            $voiceOk = $true
        }
        $concatPath = Join-Path $OutDir 'concat.txt'
        $sb = New-Object System.Text.StringBuilder
        for ($n = 1; $n -le 12; $n++) {
            $cp = (Join-Path $ClipDir ('clip_{0:00}.mp4' -f $n)).Replace('\', '/')
            [void]$sb.AppendLine("file '" + $cp + "'")
        }
        [System.IO.File]::WriteAllText($concatPath, $sb.ToString(), $script:Utf8NoBom)

        $fadeOutStart = [math]::Max(0.0, $total - 0.45).ToString('0.000', $Inv)
        $vfilter = '[0:v]fade=t=in:st=0:d=0.30,fade=t=out:st=' + $fadeOutStart + ':d=0.45,format=yuv420p[v]'
        if (Test-Path -LiteralPath $FinalOut) { Remove-Item -LiteralPath $FinalOut -Force }
        Write-Log ('muxing final video' + $(if ($voiceOk) { ' with voiceover: ' + $VoicePath } else { ' (no voiceover)' }))
        if ($voiceOk) {
            $delayMs = [int][math]::Round($VoiceDelaySec * 1000.0)
            $af = '[1:a]'
            if ($delayMs -gt 0) { $af += 'adelay=' + $delayMs + ':all=1,' }
            $audioFadeStart = [math]::Max(0.0, $total - 0.60).ToString('0.000', $Inv)
            $af += 'aresample=async=1:first_pts=0,apad,afade=t=out:st=' + $audioFadeStart + ':d=0.60[a]'
            $fc = $vfilter + ';' + $af
            $muxArgs = @('-y', '-nostats', '-loglevel', 'error', '-f', 'concat', '-safe', '0', '-i', $concatPath, '-i', $VoicePath, '-filter_complex', $fc, '-map', '[v]', '-map', '[a]', '-t', $totalStr, '-r', [string]$Fps, '-c:v', 'libx264', '-preset', 'medium', '-crf', '17', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '192k', '-ar', '48000', '-ac', '2', '-movflags', '+faststart', $FinalOut)
        } else {
            $muxArgs = @('-y', '-nostats', '-loglevel', 'error', '-f', 'concat', '-safe', '0', '-i', $concatPath, '-filter_complex', $vfilter, '-map', '[v]', '-an', '-t', $totalStr, '-r', [string]$Fps, '-c:v', 'libx264', '-preset', 'medium', '-crf', '17', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', $FinalOut)
        }
        Invoke-Tool -File $script:Ffmpeg -Arguments $muxArgs -TimeoutSec 600
        if (-not (Test-Path -LiteralPath $FinalOut)) { throw ('Final MP4 was not created: ' + $FinalOut) }
        $fi = Get-VideoInfo -Path $FinalOut
        $fSize = (Get-Item -LiteralPath $FinalOut).Length
        if ($fi.Width -ne 2560 -or $fi.Height -ne 1440) { throw ('Final MP4 has wrong size: ' + $fi.Width + 'x' + $fi.Height) }
        if ([math]::Abs($fi.Duration - $total) -gt 0.8) { Write-Log ('WARN final duration ' + $fi.Duration.ToString('0.000', $Inv) + 's differs from target ' + $totalStr + 's') }
        Write-Log ('FINAL: ' + $FinalOut + '  ' + $fSize + ' bytes  ' + $fi.Duration.ToString('0.000', $Inv) + 's  ' + $fi.Width + 'x' + $fi.Height + '  ' + $fi.Fps.ToString('0.00', $Inv) + ' fps  ' + $fi.PixFmt)

        if (-not $SkipContactSheet) {
            $contactScript = Join-Path $ScriptDir 'make_contact_sheet.ps1'
            if (Test-Path -LiteralPath $contactScript) {
                try {
                    $contactPng = Join-Path $OutDir 'contact_video.png'
                    & $contactScript -VideoPath $FinalOut -OutPng $contactPng | ForEach-Object { Write-Log ([string]$_) }
                    if (Test-Path -LiteralPath $contactPng) { Write-Log ('contact sheet ready: ' + $contactPng) }
                } catch {
                    Write-Log ('WARN contact sheet failed: ' + $_.Exception.Message)
                }
            } else {
                Write-Log ('WARN make_contact_sheet.ps1 not found: ' + $contactScript)
            }
        }
    } else {
        Write-Log 'SkipMux set: composed clips only; final mux and contact sheet skipped.'
    }

    Write-Log 'record_blade.ps1 completed successfully.'
} catch {
    $script:ExitCode = 1
    Write-Log ('ERROR: ' + $_.Exception.Message)
    Write-Log ('AT: ' + $_.ScriptStackTrace)
} finally {
    try { Stop-OurApp } catch {}
    try { Stop-Stock } catch {}
    try { Stop-Backdrop } catch {}
    try { Restore-SettingsBackup } catch {}
    try { Clear-OurEnv } catch {}
    try { [VideoWin]::SetThreadExecutionState([uint32]2147483648) | Out-Null } catch {}
    Write-Log ('record_blade.ps1 exit code=' + $script:ExitCode)
}
if ($script:ExitCode -ne 0) { exit $script:ExitCode }
