param(
    [string]$Exe = 'C:\blood-work\taskmgr-blood\taskmgr-gui.exe',
    [string]$OutDir = '',
    [string]$BenchPath = '',
    [string]$DiffPath = '',
    [string]$MockDiffPath = '',
    [string]$MockOursDir = 'C:\tmp\tm-blade-mockdiff',
    [string]$MockRefDir = 'C:\tmp\tm-blade-ref',
    [string]$MockFallbackDir = 'C:\tmp\tm-blade-final',
    [string]$VoicePath = '',
    [string]$FinalOut = '',
    [string]$Ffmpeg = '',
    [string]$Ffprobe = '',
    [int]$Fps = 30,
    [double]$VoiceDelaySec = 0.5,
    [switch]$SkipRecord,
    [switch]$SkipMux,
    [switch]$SkipContactSheet
)

# record_fast_blade.ps1 - records the fast, punchy 30.5 s Blood Task Manager handover
# video on blade (2560x1440 native, 150% DPI, 30 fps, 9 clips, instant sharp cuts).
#
#   01 race          3.5 s  cold-launch race (stock vs ours launched together)
#   02 processes     4.5 s  fast scroll, memory sort, Fluent context menu
#   03 perf_mem_cpu  4.0 s  both on Memory, then ours snaps to CPU via WM_APP+42
#   04 perf_io_gpu   3.0 s  4 whip-cuts: Disk 0, Wi-Fi, GPU 0, GPU 1 (RTX 3080 Ti)
#   05 app_startup   2.2 s  App history (1.1 s) + Startup apps (1.1 s)
#   06 users_details 2.6 s  Users expanded tree (1.2 s) + Details scroll (1.4 s)
#   07 services_modal 2.2 s Services (0.9 s) + Settings (0.6 s) + modal (0.7 s)
#   08 pixel_wipe    4.0 s  same-data 1:1 pixel-diff wipe (processes 2.0 s + memory 2.0 s)
#   09 scoreboard    4.5 s  benchmark + pixel-diff scoreboard
#
# Every sub-clip is recorded off-camera while stock Taskmgr.exe switches tabs, runs a
# dark-frame check and settles, so zero white flashes or half-loaded frames appear.
# Sub-clips are composed with their studio overlay, grouped clips are joined with the
# concat filter, and the final MP4 is assembled with the concat demuxer.
# -SkipRecord re-muxes the existing composed clips (e.g. to add or replace a voiceover).
# Windows PowerShell 5.1 compatible. Pure ASCII source, UTF-8 without BOM.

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

# Layout constants for PostMessageW coordinates (800 x 869.33 pt client layout at 150% DPI).
# Content base = TITLEBAR_H 52.0 + card seam 1.3333 + CMDBAR_H 48.6667 + cmdbar divider 1.3333 = 103.3333 pt.
$script:StartupSubH = 48.667  # Startup apps BIOS sub-row height (pt)
$script:CompactHdrH = 21.333  # Details compact header height (pt)
$script:CompactRowH = 19.333  # Details compact row height (pt)
$script:ProcSecH = 38.6667    # Processes section header height (pt)
$script:ProcRowH = 28.0       # Processes row height (pt)
$script:RunNewTaskX = 458.0   # Run new task button center x in the 800 pt window (pt)
$script:RunNewTaskY = 77.6667 # Command bar center y: TITLEBAR_H 52 + seam 1.3333 + CMDBAR_H 48.6667 / 2 (pt)
$script:ModalCenterX = 400.0  # Centered Create new task modal center x (pt)

# ---------------------------------------------------------------------------
# Host, paths, and native helpers
# ---------------------------------------------------------------------------
$hostName = $env:COMPUTERNAME
if ([string]::IsNullOrWhiteSpace($hostName)) { $hostName = [System.Net.Dns]::GetHostName() }
if ($hostName -notmatch '(?i)blade') { throw ('record_fast_blade.ps1 must run on blade only. Current host: ' + $hostName) }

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
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, int dx, int dy, int d, UIntPtr e);
  public static void RealClick(int x, int y) { SetCursorPos(x, y); System.Threading.Thread.Sleep(10); mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(12); mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero); }
  public static void RealWheel(int x, int y, int delta) { SetCursorPos(x, y); System.Threading.Thread.Sleep(6); mouse_event(0x0800, 0, 0, delta, UIntPtr.Zero); }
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
    if (r2 < 14 || r2 > 58 || g2 < 14 || g2 > 58 || b2 < 14 || b2 > 58) return false;
    return true;
  }
}
"@
[VideoWin]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null
[VideoWin]::SetThreadExecutionState([uint32]2147483651) | Out-Null

if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $PSScriptRoot 'out' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path
$OverlayDir = Join-Path $OutDir 'overlays_fast'
$RawDir = Join-Path $OutDir 'raw_fast'
$ClipDir = Join-Path $OutDir 'clips_fast'
foreach ($d in @($OverlayDir, $RawDir, $ClipDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null } }
$script:LogPath = Join-Path $OutDir 'record_fast.log'
$ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($FinalOut)) { $FinalOut = Join-Path $OutDir 'taskmgr-blood-fast-2560x1440.mp4' }
$StockExe = Join-Path $env:SystemRoot 'System32\Taskmgr.exe'
$CfgPath = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\TaskManager\settings.json'
$BackupDir = 'C:\tmp\tm-blade-golden'
$BackupPath = Join-Path $BackupDir 'settings.bak.json'
$DefaultSettingsPath = 'C:\tmp\tm-blade-ref\settings.default.json'
$BgScriptPath = Join-Path $OutDir 'fast_backdrop.ps1'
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
if (-not (Test-Path -LiteralPath $StockExe)) { throw ('Stock Task Manager executable not found: ' + $StockExe) }

# ---------------------------------------------------------------------------
# Fast storyboard: 9 clips / 30.5 s total, 16 contact-sheet tiles
# ---------------------------------------------------------------------------
$Durations = @(5.0, 4.5, 3.8, 3.2, 2.2, 2.6, 2.6, 3.6, 4.5)
$ClipNames = @(
    'clip_01_race.mp4',
    'clip_02_processes.mp4',
    'clip_03_perf_mem_cpu.mp4',
    'clip_04_perf_io_gpu.mp4',
    'clip_05_app_startup.mp4',
    'clip_06_users_details.mp4',
    'clip_07_services_modal.mp4',
    'clip_08_pixel_wipe.mp4',
    'clip_09_scoreboard.mp4'
)
$ClipCount = 9
$OverlayCount = 8

# Raw sub-clip jobs. StockTab / OurTab / OurSub are the pre-settled starting tabs.
# OurSub ids: 0=CPU, 1=Memory, 2=Disk 0, 18=Wi-Fi, 34=GPU 0 (Intel Iris Xe), 35=GPU 1 (RTX 3080 Ti).
# The settings sub-clip keeps stock on tab 0 (proven stock baseline) while ours shows tab 7.
$RawJobs = @(
    [PSCustomObject]@{ Id = '01';   Clip = 1; Dur = 4.0;  Kind = 'race';        StockTab = 0; OurTab = 0; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '02a';  Clip = 2; Dur = 1.5;  Kind = 'proc_name';   StockTab = 0; OurTab = 0; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '02b';  Clip = 2; Dur = 1.5;  Kind = 'proc_mem';    StockTab = 0; OurTab = 0; OurSub = 0;  Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '02c';  Clip = 2; Dur = 1.5;  Kind = 'proc_cpu';    StockTab = 0; OurTab = 0; OurSub = 0;  Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '03a';  Clip = 3; Dur = 1.9;  Kind = 'perf_mem';    StockTab = 1; OurTab = 1; OurSub = 1;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '03b';  Clip = 3; Dur = 1.9;  Kind = 'perf_cpu';    StockTab = 1; OurTab = 1; OurSub = 0;  Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '04a';  Clip = 4; Dur = 0.8;  Kind = 'perf_disk';   StockTab = 1; OurTab = 1; OurSub = 2;  Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '04b';  Clip = 4; Dur = 0.8;  Kind = 'perf_wifi';   StockTab = 1; OurTab = 1; OurSub = 18; Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '04c';  Clip = 4; Dur = 0.8;  Kind = 'perf_gpu0';   StockTab = 1; OurTab = 1; OurSub = 34; Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '04d';  Clip = 4; Dur = 0.8;  Kind = 'perf_gpu1';   StockTab = 1; OurTab = 1; OurSub = 35; Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '05a';  Clip = 5; Dur = 1.1;  Kind = 'app_history'; StockTab = 2; OurTab = 2; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '05b';  Clip = 5; Dur = 1.1;  Kind = 'startup';     StockTab = 3; OurTab = 3; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '06a1'; Clip = 6; Dur = 0.5;  Kind = 'users_col';   StockTab = 4; OurTab = 4; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '06a2'; Clip = 6; Dur = 0.7;  Kind = 'users_exp';   StockTab = 4; OurTab = 4; OurSub = 0;  Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '06b';  Clip = 6; Dur = 1.4;  Kind = 'details';     StockTab = 5; OurTab = 5; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '07a1'; Clip = 7; Dur = 0.45; Kind = 'svc_top';     StockTab = 6; OurTab = 6; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '07a2'; Clip = 7; Dur = 0.45; Kind = 'svc_scroll';  StockTab = 6; OurTab = 6; OurSub = 0;  Modal = $false; Reuse = $true  },
    [PSCustomObject]@{ Id = '07b';  Clip = 7; Dur = 0.85; Kind = 'settings';    StockTab = 0; OurTab = 7; OurSub = 0;  Modal = $false; Reuse = $false },
    [PSCustomObject]@{ Id = '07c';  Clip = 7; Dur = 0.85; Kind = 'modal';       StockTab = 0; OurTab = 0; OurSub = 0;  Modal = $true;  Reuse = $false }
)

# Contact-sheet tiles: 16 sub-clip spans [T0, T1] inside each clip; the sample time is the
# exact midpoint of every span, offset by the real clip start times (never hardcoded).
$TileDefs = @(
    [PSCustomObject]@{ Clip = 1; T0 = 0.0;  T1 = 5.0;  Label = 'Cold-launch race' },
    [PSCustomObject]@{ Clip = 2; T0 = 0.0;  T1 = 4.5;  Label = 'Processes - live' },
    [PSCustomObject]@{ Clip = 3; T0 = 0.0;  T1 = 3.8;  Label = 'Performance - Memory & CPU' },
    [PSCustomObject]@{ Clip = 4; T0 = 0.0;  T1 = 0.75; Label = 'Disk 0 - NVMe' },
    [PSCustomObject]@{ Clip = 4; T0 = 0.75; T1 = 1.5;  Label = 'Wi-Fi' },
    [PSCustomObject]@{ Clip = 4; T0 = 1.5;  T1 = 2.25; Label = 'GPU 0 - Intel Iris Xe' },
    [PSCustomObject]@{ Clip = 4; T0 = 2.25; T1 = 3.0;  Label = 'GPU 1 - RTX 3080 Ti' },
    [PSCustomObject]@{ Clip = 5; T0 = 0.0;  T1 = 1.1;  Label = 'App history' },
    [PSCustomObject]@{ Clip = 5; T0 = 1.1;  T1 = 2.2;  Label = 'Startup apps' },
    [PSCustomObject]@{ Clip = 6; T0 = 0.0;  T1 = 1.2;  Label = 'Users - expanded tree' },
    [PSCustomObject]@{ Clip = 6; T0 = 1.2;  T1 = 2.6;  Label = 'Details' },
    [PSCustomObject]@{ Clip = 7; T0 = 0.0;  T1 = 0.9;  Label = 'Services' },
    [PSCustomObject]@{ Clip = 7; T0 = 0.9;  T1 = 1.5;  Label = 'Settings - Fluent 2 cards' },
    [PSCustomObject]@{ Clip = 7; T0 = 1.5;  T1 = 2.2;  Label = 'Create new task modal' },
    [PSCustomObject]@{ Clip = 8; T0 = 0.0;  T1 = 3.6;  Label = 'Same-data 1:1 pixel wipe' },
    [PSCustomObject]@{ Clip = 9; T0 = 0.0;  T1 = 4.5;  Label = 'Scoreboard' }
)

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
    Remove-Item Env:TASKMGR_OPAQUE -ErrorAction SilentlyContinue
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
    if ($j.ListSettings -and $j.ListSettings.Lists) {
        foreach ($lst in $j.ListSettings.Lists) {
            if ([int]$lst.TabId -eq 3 -and $lst.Columns) {
                foreach ($col in $lst.Columns) { if ($col.ColElementId -eq 'TmColFriendlyName') { $col.SortDir = 1 } }
            }
        }
    }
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
    if ($script:BackdropStarted) { return }
    [VideoWin]::SetCursorPos(1280, 720) | Out-Null
    Start-Sleep -Milliseconds 150
    try { (New-Object -ComObject Shell.Application).MinimizeAll() } catch {}
    Start-Sleep -Milliseconds 400
    [VideoWin]::RealClick(1280, 720)
    [VideoWin]::SetCursorPos(2559, 0) | Out-Null
    Start-Sleep -Milliseconds 700
    $deskP = Join-Path $OutDir 'blade_desk_clean.png'
    try { & $script:Ffmpeg -y -nostats -loglevel error -f gdigrab -framerate 1 -offset_x 0 -offset_y 0 -video_size 2560x1440 -draw_mouse 0 -i desktop -frames:v 1 $deskP } catch {}
    Write-Log 'using real Razer Blade desktop wallpaper + taskbar (no fake backdrop)'
    $script:BackdropStarted = $true
    return
    if ($false) {
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $BgScriptPath + '"'))
    $script:BackdropProc = Start-Process -FilePath $psExe -ArgumentList $argList -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 1300
    $script:BackdropProc.Refresh()
    if ($script:BackdropProc.HasExited) { throw 'Studio backdrop process exited unexpectedly.' }
    $script:BackdropStarted = $true
    Write-Log ('studio backdrop running, pid=' + $script:BackdropProc.Id)
    }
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

function Get-StockSettleMs {
    param([int]$Tab)
    switch ($Tab) {
        5 { return 3800 }
        1 { return 1800 }
        2 { return 1800 }
        3 { return 1800 }
        4 { return 1500 }
        6 { return 1800 }
        default { return 1400 }
    }
}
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
    $settle = Get-StockSettleMs -Tab $Tab
    if ($settle -lt 1200) { $settle = 1200 }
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
    [VideoWin]::SetCursorPos(2559, 0) | Out-Null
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

$script:CuaProc = $null; $script:CuaSw = $null; $script:CuaSr = $null; $script:CuaId = 1; $script:StockPid = 0; $script:StockWid = 0L; $script:StockScale = 1.0; $script:StockOffX = 0; $script:StockOffY = 0
function Start-CuaMcp {
    if ($null -ne $script:CuaProc -and -not $script:CuaProc.HasExited) { return }
    $exe = 'C:\Users\Lukem\AppData\Local\Programs\Cua\cua-driver\bin\cua-driver.exe'
    if (-not (Test-Path -LiteralPath $exe)) { Write-Log 'WARN cua-driver not found; Stock clicks disabled'; return }
    $noBom = New-Object System.Text.UTF8Encoding($false)
    try { [Console]::InputEncoding = $noBom; [Console]::OutputEncoding = $noBom } catch {}
    $psi = New-Object System.Diagnostics.ProcessStartInfo $exe, 'mcp --socket \\.\pipe\cua-driver --text-only --cursor-reduced-motion on'
    $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
    $script:CuaProc = [System.Diagnostics.Process]::Start($psi)
    $script:CuaSw = $script:CuaProc.StandardInput.BaseStream
    $script:CuaSr = $script:CuaProc.StandardOutput
    $initRes = Invoke-CuaRpc -Method 'initialize' -Params @{ protocolVersion = '2024-11-05'; capabilities = @{}; clientInfo = @{ name = 'tm-rec'; version = '1.0' } } -TimeoutMs 4000
    if (-not $initRes) {
        # Drain stray BOM parse error if .NET 4.8 emitted one despite UTF8Encoding($false), then retry initialize
        $initRes = Invoke-CuaRpc -Method 'initialize' -Params @{ protocolVersion = '2024-11-05'; capabilities = @{}; clientInfo = @{ name = 'tm-rec'; version = '1.0' } } -TimeoutMs 4000
    }
    $nb = [System.Text.Encoding]::UTF8.GetBytes('{"jsonrpc":"2.0","method":"notifications/initialized"}' + "`n")
    $script:CuaSw.Write($nb, 0, $nb.Length); $script:CuaSw.Flush()
    $null = Invoke-CuaTool -Name 'set_agent_cursor_motion' -ToolArgs @{ timing = 'fixed'; glide_duration_ms = 1; dwell_after_click_ms = 0; idle_hide_ms = 1; effects = @{ glow = 'off'; ripple = 'off'; squish = 'off'; magnet = 'off'; trail = 'off' } } -TimeoutMs 1500
    Write-Log ('elevated cua-driver MCP client connected initOk=' + ($initRes -match '"protocolVersion"'))
}
function Stop-CuaMcp {
    if ($null -ne $script:CuaProc) {
        try { if (-not $script:CuaProc.HasExited) { $null = Invoke-CuaTool -Name 'end_session' -ToolArgs @{} -TimeoutMs 1500; $script:CuaProc.Kill() } } catch {}
        $script:CuaProc = $null; $script:CuaSw = $null; $script:CuaSr = $null
    }
}
function Invoke-CuaRpc {
    param([string]$Method, $Params, [int]$TimeoutMs = 4000)
    if ($null -eq $script:CuaSw) { return '' }
    $id = $script:CuaId++
    $req = (@{ jsonrpc = '2.0'; id = $id; method = $Method; params = $Params } | ConvertTo-Json -Depth 10 -Compress)
    try {
        $rb = [System.Text.Encoding]::UTF8.GetBytes($req + "`n"); $script:CuaSw.Write($rb, 0, $rb.Length); $script:CuaSw.Flush()
        for ($k = 0; $k -lt 12; $k++) {
            $t = $script:CuaSr.ReadLineAsync()
            if (-not $t.Wait($TimeoutMs)) { return '' }
            $ln = $t.Result
            if ($null -eq $ln) { return '' }
            if ($ln -match ('"id"\s*:\s*' + $id + '\b')) { return $ln }
        }
        return ''
    } catch { return '' }
}
function Invoke-CuaTool {
    param([string]$Name, $ToolArgs, [int]$TimeoutMs = 4000)
    return Invoke-CuaRpc -Method 'tools/call' -Params @{ name = $Name; arguments = $ToolArgs } -TimeoutMs $TimeoutMs
}
function Sync-CuaStockContext {
    Start-CuaMcp
    $script:StockPid = 0; $script:StockWid = 0L; $script:StockScale = 1.0; $script:StockOffX = 0; $script:StockOffY = 0
    if ($null -eq $script:CuaSw -or $script:StockHwnd -eq [IntPtr]::Zero) { return }
    $tp = (Get-Process Taskmgr -ErrorAction SilentlyContinue | Select-Object -First 1)
    if (-not $tp) { return }
    $script:StockPid = [int]$tp.Id
    $script:StockWid = [int64]$script:StockHwnd.ToInt64()
    try {
        $dr = [VideoWin]::DwmRect($script:StockHwnd); $wr = [VideoWin]::WinRect($script:StockHwnd)
        # cua-driver screenshot uses PrintWindow/DwmRect; compute exact delta against DwmRect
        $script:StockOffX = 0 # cua-driver screenshot (1198x1302) is already DwmRect-aligned
    } catch {}
    $ln = Invoke-CuaTool -Name 'get_window_state' -ToolArgs @{ pid = $script:StockPid; window_id = $script:StockWid; include_accessibility_tree = $false; screenshot_out_file = 'C:\tmp\cua_stock_tmp.png' } -TimeoutMs 4000
    if ($ln -match '"frame_scale"\s*:\s*([0-9.]+)') { $script:StockScale = [double]$Matches[1] }
    if ($ln -match '"screenshot_original_width"\s*:\s*([0-9]+)') {
        $ow = [int]$Matches[1]
        if ($ow -eq 1200) { $script:StockOffX = 0 }
    }
    Write-Log ('cua stock ctx: pid=' + $script:StockPid + ' scale=' + $script:StockScale + ' offX=' + $script:StockOffX)
}
function Click-Stock {
    param([double]$LX, [double]$LY)
    if ($script:StockPid -gt 0 -and $script:StockWid -ne 0L) {
        $px = [int][math]::Round(($LX * 1.5 + $script:StockOffX) * $script:StockScale)
        $py = [int][math]::Round(($LY * 1.5 + $script:StockOffY) * $script:StockScale)
        # Stock Taskmgr.exe (DirectUIHWND + DesktopWindowXamlSource) silently drops PostMessage; use elevated foreground SendInput.
        $ln = Invoke-CuaTool -Name 'click' -ToolArgs @{ pid = $script:StockPid; window_id = $script:StockWid; x = $px; y = $py; delivery_mode = 'foreground' } -TimeoutMs 2500
        $ok = ($ln -and $ln -notmatch '"isError"\s*:\s*true' -and $ln -notmatch '"error"\s*:')
        Write-Log ('cua click (' + $px + ',' + $py + ') ok=' + $ok)
        if (-not $ok -and $ln) { Write-Log ('WARN cua click err: ' + $ln.Substring(0, [math]::Min(180, $ln.Length))) }
    }
}
function Send-CuaToolAsync {
    param([string]$Name, $ToolArgs)
    if ($null -eq $script:CuaSw) { return 0 }
    $id = $script:CuaId++
    $req = (@{ jsonrpc = '2.0'; id = $id; method = 'tools/call'; params = @{ name = $Name; arguments = $ToolArgs } } | ConvertTo-Json -Depth 10 -Compress)
    try { $rb = [System.Text.Encoding]::UTF8.GetBytes($req + "`n"); $script:CuaSw.Write($rb, 0, $rb.Length); $script:CuaSw.Flush(); return $id } catch { return 0 }
}
function Wait-CuaReply {
    param([int]$Id, [int]$TimeoutMs = 2500)
    if ($Id -le 0 -or $null -eq $script:CuaSr) { return '' }
    try {
        for ($k = 0; $k -lt 12; $k++) {
            $t = $script:CuaSr.ReadLineAsync()
            if (-not $t.Wait($TimeoutMs)) { return '' }
            $ln = $t.Result
            if ($null -eq $ln) { return '' }
            if ($ln -match ('"id"\s*:\s*' + $Id + '\b')) { return $ln }
        }
    } catch {}
    return ''
}
function Click-Both {
    param([double]$LX, [double]$LY)
    $bx = SX $LX; $by = SY $LY
    $cid = 0
    if ($script:StockPid -gt 0 -and $script:StockWid -ne 0L) {
        $px = [int][math]::Round(($LX * 1.5 + $script:StockOffX) * $script:StockScale)
        $py = [int][math]::Round(($LY * 1.5 + $script:StockOffY) * $script:StockScale)
        $cid = Send-CuaToolAsync -Name 'click' -ToolArgs @{ pid = $script:StockPid; window_id = $script:StockWid; x = $px; y = $py; delivery_mode = 'foreground' }
        Start-Sleep -Milliseconds 80
    }
    [VideoWin]::PostMove($script:OurHwnd, $bx, $by)
    [VideoWin]::PostButton($script:OurHwnd, $bx, $by, $false, $true)
    Start-Sleep -Milliseconds 12
    [VideoWin]::PostButton($script:OurHwnd, $bx, $by, $false, $false)
    if ($cid -gt 0) {
        $ln = Wait-CuaReply -Id $cid -TimeoutMs 2500
        $ok = ($ln -and $ln -notmatch '"isError"\s*:\s*true' -and $ln -notmatch '"error"\s*:')
        Write-Log ('cua click sync (' + $px + ',' + $py + ') ok=' + $ok)
    }
    Start-Sleep -Milliseconds 15
}
function Scroll-Both {
    param([double]$LX, [double]$LY, [int]$Notches = 1, [int]$StepMs = 110)
    $delta = if ($Notches -ge 0) { -120 } else { 120 }
    $dir = if ($Notches -ge 0) { 'down' } else { 'up' }
    $n = [math]::Abs($Notches)
    $bx = SX $LX; $by = SY $LY
    [VideoWin]::PostMove($script:OurHwnd, $bx, $by)
    $cid = 0
    if ($script:StockPid -gt 0 -and $script:StockWid -ne 0L) {
        $cid = Send-CuaToolAsync -Name 'scroll' -ToolArgs @{ pid = $script:StockPid; window_id = $script:StockWid; direction = $dir; amount = $n; by = 'line'; delivery_mode = 'foreground' }
        Start-Sleep -Milliseconds 25
    }
    for ($i = 0; $i -lt $n; $i++) {
        [VideoWin]::PostWheel($script:OurHwnd, $bx, $by, $delta)
        Start-Sleep -Milliseconds $StepMs
    }
    if ($cid -gt 0) {
        $sln = Wait-CuaReply -Id $cid -TimeoutMs 1500
        $sok = ($sln -and $sln -notmatch '"isError"\s*:\s*true' -and $sln -notmatch '"error"\s*:')
        Write-Log ('cua scroll sync ' + $dir + 'x' + $n + ' ok=' + $sok)
    }
}
function Post-OurTab {
    param([int]$Tab, [int]$Sub = 0, [int]$WaitMs = 20)
    [VideoWin]::PostTab($script:OurHwnd, $Tab, $Sub) | Out-Null
    Write-Log ('ours tab -> ' + $Tab + '/' + $Sub + '  (t=' + $script:SceneClock.ElapsedMilliseconds + 'ms)')
    if ($WaitMs -gt 0) { Start-Sleep -Milliseconds $WaitMs }
}

# ---------------------------------------------------------------------------
# ffmpeg capture / probe helpers (stderr is never redirected: no pipe deadlock)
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
    $ffArgs = @('-y', '-f', 'gdigrab', '-framerate', [string]$Fps, '-offset_x', '0', '-offset_y', '0', '-video_size', '2560x1440', '-draw_mouse', '0', '-i', 'desktop', '-t', $durStr, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '17', '-pix_fmt', 'yuv420p', '-video_track_timescale', '15360', '-nostats', '-loglevel', 'error', $OutFile)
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
    $w = 0; $h = 0; $pix = ''; $codec = ''; $nb = 0; $dur = 0.0; $fpsV = 0.0
    if ($null -ne $st) {
        $w = [int]$st.width; $h = [int]$st.height
        if ($null -ne $st.pix_fmt) { $pix = [string]$st.pix_fmt }
        if ($null -ne $st.codec_name) { $codec = [string]$st.codec_name }
        if ($null -ne $st.nb_frames) { [void][int]::TryParse(([string]$st.nb_frames), [ref]$nb) }
        $rfr = [string]$st.r_frame_rate
        if ($rfr -match '^(\d+)/(\d+)$') { $a = [double]$Matches[1]; $b = [double]$Matches[2]; if ($b -gt 0) { $fpsV = $a / $b } }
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
    return [PSCustomObject]@{ Width = $w; Height = $h; Fps = $fpsV; Duration = $dur; Frames = $nb; PixFmt = $pix; Codec = $codec; SizeBytes = $size }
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
    if ($fi.Length -lt 20000) { throw ('ffmpeg capture file is unexpectedly small: ' + $OutFile + ' (' + $fi.Length + ' bytes)') }
    $info = Get-VideoInfo -Path $OutFile
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Unexpected capture dimensions for ' + $OutFile + ': ' + $info.Width + 'x' + $info.Height) }
    Write-Log ('raw ' + (Split-Path $OutFile -Leaf) + ': ' + $fi.Length + ' bytes, ' + $info.Width + 'x' + $info.Height + ', ' + $info.Fps.ToString('0.00', $Inv) + ' fps, ' + $info.Duration.ToString('0.000', $Inv) + 's, ' + $info.Frames + ' frames')
    if ([math]::Abs($info.Duration - $DurationSec) -gt 0.35) { Write-Log ('WARN raw duration differs from target ' + $DurationSec + 's: ' + $info.Duration.ToString('0.000', $Inv) + 's') }
    return $info
}

# ---------------------------------------------------------------------------
# Fast scene timelines (started immediately after ffmpeg launches; t = 0)
# ---------------------------------------------------------------------------
function Invoke-FastScene {
    param($Job)
    $script:SceneClock = [System.Diagnostics.Stopwatch]::StartNew()
    if ($Job.Kind -eq 'race') {
        Start-Sleep -Milliseconds 250
        Write-Log ('clip 01: launching stock Taskmgr.exe and taskmgr-gui.exe  (t=' + $script:SceneClock.ElapsedMilliseconds + 'ms)')
        Start-Process -FilePath $StockExe | Out-Null
        $p = Start-Process -FilePath $Exe -PassThru
        $script:OurProc = $p
        $script:OurProcId = [int]$p.Id
        Write-Log ('clip 01: launched ours pid=' + $p.Id + '  (t=' + $script:SceneClock.ElapsedMilliseconds + 'ms)')
    } else {
        Start-Sleep -Milliseconds 120
    }
    Write-Log ('scene ' + $Job.Id + ' (' + $Job.Kind + ') done, timeline=' + $script:SceneClock.ElapsedMilliseconds + 'ms')
}

# ---------------------------------------------------------------------------
# Composed-clip builders
# ---------------------------------------------------------------------------
function Get-RawPath {
    param($Job)
    return (Join-Path $RawDir ('raw_' + $Job.Id + '.mp4'))
}
function Get-ClipPath {
    param([int]$N)
    return (Join-Path $ClipDir $ClipNames[$N - 1])
}
function Compose-LiveGroup {
    # Composes one or more raw sub-clips (all sharing one studio overlay) into a single
    # exact-duration clip with instant, sharp cuts between sub-clips.
    param($Jobs, [string]$OutFile, [double]$Dur)
    $jobList = @($Jobs)
    $ovN = [int]$jobList[0].Clip
    $ov = Join-Path $OverlayDir ('overlay_{0:00}.png' -f $ovN)
    if (-not (Test-Path -LiteralPath $ov)) { throw ('Missing fast overlay PNG: ' + $ov) }
    $ffArgs = New-Object System.Collections.ArrayList
    foreach ($a in @('-y', '-nostats', '-loglevel', 'error')) { [void]$ffArgs.Add($a) }
    $parts = New-Object System.Collections.ArrayList
    $n = 0
    foreach ($j in $jobList) {
        $raw = Get-RawPath $j
        if (-not (Test-Path -LiteralPath $raw)) { throw ('Missing raw sub-clip: ' + $raw) }
        [void]$ffArgs.Add('-i'); [void]$ffArgs.Add($raw)
        [void]$ffArgs.Add('-loop'); [void]$ffArgs.Add('1'); [void]$ffArgs.Add('-framerate'); [void]$ffArgs.Add([string]$Fps); [void]$ffArgs.Add('-i'); [void]$ffArgs.Add($ov)
        $ia = 2 * $n; $ib = 2 * $n + 1
        $dStr = ([double]$j.Dur).ToString('0.000', $Inv)
        if ($j.Kind -eq 'users_col' -or $j.Kind -eq 'users_exp') {
            $boxes = @(@(200,304,285,58,''), @(1416,304,285,58,''))
        } elseif ($j.Kind -eq 'perf_wifi') {
            $boxes = @(@(262,564,196,32,''), @(1478,564,196,32,''), @(824,1160,240,30,''), @(824,1252,390,66,''), @(2016,1170,340,36,''), @(2016,1254,510,64,''))
        } elseif ($j.Kind -eq 'perf_mem' -or $j.Kind -eq 'perf_cpu' -or $j.Kind -eq 'perf_disk' -or $j.Kind -eq 'perf_gpu0' -or $j.Kind -eq 'perf_gpu1') {
            $boxes = @(@(262,564,196,32,''), @(1478,564,196,32,''))
        } elseif ($j.Kind -eq 'modal') {
            $boxes = @(,@(164,224,486,48,''))
        } else {
            $boxes = @()
        }
        $seg = ('[{0}:v]tpad=stop_mode=clone:stop_duration=0.5,trim=duration={1},setpts=PTS-STARTPTS,fps={2},format=yuv420p[base{3}]' -f $ia, $dStr, $Fps, $n)
        $cur = ('base' + $n); $bi = 0
        foreach ($bx in $boxes) {
            $nx = ('bl' + $n + '_' + $bi)
            $lr = [math]::Max(4, [math]::Min(20, [int][math]::Floor([math]::Min($bx[2], $bx[3]) / 2.6)))
            $cr = [math]::Max(2, [math]::Min(10, [int][math]::Floor($lr / 2.0)))
            $en = [string]$bx[4]
            $seg += ';[' + $cur + ']split=2[m' + $nx + '][c' + $nx + '];[c' + $nx + ']crop=' + $bx[2] + ':' + $bx[3] + ':' + $bx[0] + ':' + $bx[1] + ',boxblur=luma_radius=' + $lr + ':luma_power=4:chroma_radius=' + $cr + ':chroma_power=4[bb' + $nx + '];[m' + $nx + '][bb' + $nx + ']overlay=' + $bx[0] + ':' + $bx[1] + $en + '[' + $nx + ']'
            $cur = $nx; $bi++
        }
        $seg += ';[' + $cur + '][' + $ib + ':v]overlay=0:0:shortest=1:eof_action=repeat,format=yuv420p[v' + $n + ']'
        [void]$parts.Add($seg)
        $n++
    }
    if ($n -eq 1) {
        $vmap = '[v0]'
    } else {
        $ins = ''
        for ($k = 0; $k -lt $n; $k++) { $ins += ('[v' + $k + ']') }
        [void]$parts.Add(($ins + 'concat=n=' + $n + ':v=1:a=0[v]'))
        $vmap = '[v]'
    }
    $filter = ($parts.ToArray() -join ';')
    $durStr = $Dur.ToString('0.000', $Inv)
    foreach ($a in @('-filter_complex', $filter, '-map', $vmap, '-an', '-r', [string]$Fps, '-t', $durStr, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '16', '-pix_fmt', 'yuv420p', '-video_track_timescale', '15360', '-movflags', '+faststart', $OutFile)) { [void]$ffArgs.Add($a) }
    Invoke-Tool -File $script:Ffmpeg -Arguments $ffArgs.ToArray() -TimeoutSec 180
    $info = Get-VideoInfo -Path $OutFile
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Composed clip has wrong size: ' + $OutFile) }
    $expFrames = [int][math]::Round($Dur * $Fps)
    if ($info.Frames -gt 0 -and $info.Frames -ne $expFrames) { Write-Log ('WARN composed clip frames ' + $info.Frames + ' != expected ' + $expFrames + ': ' + $OutFile) }
    if ([math]::Abs($info.Duration - $Dur) -gt 0.06) { Write-Log ('WARN composed clip duration ' + $info.Duration.ToString('0.000', $Inv) + 's (target ' + $Dur + 's): ' + $OutFile) }
    Write-Log ('composed ' + (Split-Path $OutFile -Leaf) + ': ' + $info.Duration.ToString('0.000', $Inv) + 's, ' + $info.Frames + ' frames (expected ' + $expFrames + '), ' + $info.Width + 'x' + $info.Height + ', ' + $info.PixFmt)
}
function Write-SeamPng {
    # 14 x 1244 vertical glow bar (cyan-white core + soft halo) that rides the wipe seam.
    param([string]$Path)
    Add-Type -AssemblyName System.Drawing
    $sw = 14; $sh = 1244
    $bmp = New-Object System.Drawing.Bitmap($sw, $sh, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
        for ($y = 0; $y -lt $sh; $y++) {
            $edge = 1.0
            if ($y -lt 36) { $edge = 0.30 + 0.70 * ($y / 36.0) }
            elseif ($y -gt ($sh - 37)) { $edge = 0.30 + 0.70 * (($sh - 1 - $y) / 36.0) }
            for ($x = 0; $x -lt $sw; $x++) {
                $dist = [math]::Abs($x - ($sw - 1) / 2.0)
                $core = [math]::Max(0.0, 1.0 - $dist / 1.6)
                $halo = [math]::Max(0.0, 1.0 - $dist / (($sw - 1) / 2.0))
                $a = [math]::Min(255, [int]((255.0 * $core + 120.0 * $halo * $halo) * $edge))
                $a = [math]::Min(255, [int]((245.0 * $core + 28.0 * $halo * $halo) * $edge))
                $r = 250; $g = 250; $b = 250
                $bmp.SetPixel($x, $y, [System.Drawing.Color]::FromArgb($a, $r, $g, $b))
            }
        }
        $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally { $bmp.Dispose() }
}
function Resolve-MockPairs {
    # Returns the two same-data PNG pairs (stock reference vs our mocked-data still).
    $defs = @(
        [PSCustomObject]@{ Tag = 'processes'; Ref = '0_processes.png'; Cands = @('ours_mock_0_processes.png', 'mock_0_processes.png', 'ours_0_processes.png'); Fallback = 'ours_0_processes.png' },
        [PSCustomObject]@{ Tag = 'perf_mem';  Ref = '1_perf_mem.png';  Cands = @('ours_mock_1_perf_mem.png', 'mock_1_perf_mem.png', 'ours_1_perf_mem.png');  Fallback = 'ours_1_perf_mem.png' }
    )
    $pairs = New-Object System.Collections.ArrayList
    foreach ($d in $defs) {
        $refP = Join-Path $MockRefDir $d.Ref
        if (-not (Test-Path -LiteralPath $refP)) { throw ('Missing stock reference PNG: ' + $refP) }
        $oursP = ''
        foreach ($cn in $d.Cands) {
            $c = Join-Path $MockOursDir $cn
            if (Test-Path -LiteralPath $c) { $oursP = $c; break }
        }
        $isFallback = $false
        if ([string]::IsNullOrWhiteSpace($oursP) -and -not [string]::IsNullOrWhiteSpace($MockFallbackDir)) {
            $c = Join-Path $MockFallbackDir $d.Fallback
            if (Test-Path -LiteralPath $c) { $oursP = $c; $isFallback = $true }
        }
        if ([string]::IsNullOrWhiteSpace($oursP)) {
            throw ('Missing same-data mock PNG for ' + $d.Ref + '. Expected ' + (Join-Path $MockOursDir $d.Cands[0]) + ' (or pass -MockOursDir).')
        }
        if ($isFallback) { Write-Log ('WARN clip 08: same-data mock PNG for ' + $d.Ref + ' is missing from ' + $MockOursDir + ' - falling back to non-same-data still ' + $oursP) }
        [void]$pairs.Add([PSCustomObject]@{ Tag = $d.Tag; Ref = $refP; Ours = $oursP; Fallback = $isFallback })
    }
    return $pairs.ToArray()
}
function Build-WipeClip {
    # clip_08_pixel_wipe.mp4: two 2.0 s cases on #0E0E10 at 1660x1244 centered (x=450, y=136).
    # Each case: hold stock 0.4 s, animated xfade wipeleft 0.4..1.6 s (1.2 s), hold ours 0.4 s.
    # A cyan seam bar rides the exact wipe front; overlay_08.png supplies chrome + labels.
    param([double]$Dur = 4.0)
    $out = Get-ClipPath 8
    $ov = Join-Path $OverlayDir 'overlay_08.png'
    if (-not (Test-Path -LiteralPath $ov)) { throw ('Missing wipe overlay PNG: ' + $ov) }
    $pairs = Resolve-MockPairs
    foreach ($pr in $pairs) { Write-Log ('clip 08 pair ' + $pr.Tag + ': ' + $pr.Ref + '  vs  ' + $pr.Ours) }
    $seamPng = Join-Path $OutDir 'wipe_seam.png'
    Write-SeamPng -Path $seamPng
    $caseDur = $Dur / 2.0
    $caseDurStr = $caseDur.ToString('0.000', $Inv)
    $durStr = $Dur.ToString('0.000', $Inv)
    # xfade wipeleft reveals the second input from the right edge; the seam moves right -> left.
    # seam screen x(t) = 450 + 1660 * (1 - (t - 0.4) / 1.2), bar width 14 -> x - 7.
    $seamExpr = 'if(lt(t,0.4),-100,if(gt(t,1.6),-100,450+1660*(1-(t-0.4)/1.2)-7))'
    $f = New-Object System.Collections.ArrayList
    foreach ($k in @(0, 1)) {
        $tag = 's' + $k; $otag = 'o' + $k; $xtag = 'x' + $k
        [void]$f.Add('[' + (2 * $k) + ':v]scale=1660:1244:flags=lanczos,format=yuv420p,fps=' + $Fps + ',trim=duration=' + $caseDurStr + ',setpts=PTS-STARTPTS[' + $tag + ']')
        [void]$f.Add('[' + (2 * $k + 1) + ':v]scale=1660:1244:flags=lanczos,format=yuv420p,fps=' + $Fps + ',trim=duration=' + $caseDurStr + ',setpts=PTS-STARTPTS[' + $otag + ']')
        [void]$f.Add('[' + $tag + '][' + $otag + ']xfade=transition=wipeleft:duration=1.2:offset=0.4[' + $xtag + ']')
    }
    [void]$f.Add('color=c=0x0C0C0C:s=2560x1440:r=' + $Fps + ':d=' + $caseDurStr + '[bgA]')
    [void]$f.Add('color=c=0x0C0C0C:s=2560x1440:r=' + $Fps + ':d=' + $caseDurStr + '[bgB]')
    [void]$f.Add('[4:v]format=rgba,split=2[ovA][ovB]')
    [void]$f.Add('[5:v]format=rgba,split=2[seamA][seamB]')
    [void]$f.Add('[bgA][x0]overlay=x=450:y=136:shortest=1[c0a]')
    [void]$f.Add('[c0a][ovA]overlay=0:0:eof_action=repeat[c0b]')
    [void]$f.Add("[c0b][seamA]overlay=x='" + $seamExpr + "':y=136:eval=frame:shortest=1,format=yuv420p[v0]")
    [void]$f.Add('[bgB][x1]overlay=x=450:y=136:shortest=1[c1a]')
    [void]$f.Add('[c1a][ovB]overlay=0:0:eof_action=repeat[c1b]')
    [void]$f.Add("[c1b][seamB]overlay=x='" + $seamExpr + "':y=136:eval=frame:shortest=1,format=yuv420p[v1]")
    [void]$f.Add('[v0][v1]concat=n=2:v=1:a=0,format=yuv420p[v]')
    $filter = ($f.ToArray() -join ';')
    $ffArgs = @('-y', '-nostats', '-loglevel', 'error',
        '-loop', '1', '-framerate', [string]$Fps, '-t', $caseDurStr, '-i', $pairs[0].Ref,
        '-loop', '1', '-framerate', [string]$Fps, '-t', $caseDurStr, '-i', $pairs[0].Ours,
        '-loop', '1', '-framerate', [string]$Fps, '-t', $caseDurStr, '-i', $pairs[1].Ref,
        '-loop', '1', '-framerate', [string]$Fps, '-t', $caseDurStr, '-i', $pairs[1].Ours,
        '-loop', '1', '-framerate', [string]$Fps, '-t', $caseDurStr, '-i', $ov,
        '-loop', '1', '-framerate', [string]$Fps, '-t', $caseDurStr, '-i', $seamPng,
        '-filter_complex', $filter, '-map', '[v]', '-an', '-r', [string]$Fps, '-t', $durStr,
        '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '16', '-pix_fmt', 'yuv420p',
        '-video_track_timescale', '15360', '-movflags', '+faststart', $out)
    Invoke-Tool -File $script:Ffmpeg -Arguments $ffArgs -TimeoutSec 180
    $info = Get-VideoInfo -Path $out
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Wipe clip has wrong size: ' + $out) }
    $expFrames = [int][math]::Round($Dur * $Fps)
    if ($info.Frames -gt 0 -and $info.Frames -ne $expFrames) { Write-Log ('WARN wipe clip frames ' + $info.Frames + ' != expected ' + $expFrames + ': ' + $out) }
    if ([math]::Abs($info.Duration - $Dur) -gt 0.06) { Write-Log ('WARN wipe clip duration ' + $info.Duration.ToString('0.000', $Inv) + 's (target ' + $Dur + 's)') }
    Write-Log ('composed clip_08_pixel_wipe.mp4: ' + $info.Duration.ToString('0.000', $Inv) + 's, ' + $info.Frames + ' frames (expected ' + $expFrames + '), ' + $info.Width + 'x' + $info.Height + ', ' + $info.PixFmt)
}
function Build-ScoreboardClip {
    param([double]$Dur = 4.5)
    $scorePng = Join-Path $OutDir 'scoreboard.png'
    if (-not (Test-Path -LiteralPath $scorePng)) { throw ('Missing scoreboard PNG: ' + $scorePng) }
    $out = Get-ClipPath 9
    $durStr = $Dur.ToString('0.000', $Inv)
    $ffArgs = @('-y', '-nostats', '-loglevel', 'error', '-loop', '1', '-framerate', [string]$Fps, '-i', $scorePng, '-t', $durStr, '-an', '-r', [string]$Fps, '-c:v', 'libx264', '-preset', 'veryfast', '-crf', '16', '-pix_fmt', 'yuv420p', '-video_track_timescale', '15360', '-movflags', '+faststart', $out)
    Invoke-Tool -File $script:Ffmpeg -Arguments $ffArgs -TimeoutSec 180
    $info = Get-VideoInfo -Path $out
    if ($info.Width -ne 2560 -or $info.Height -ne 1440) { throw ('Scoreboard clip has wrong size: ' + $out) }
    $expFrames = [int][math]::Round($Dur * $Fps)
    if ($info.Frames -gt 0 -and $info.Frames -ne $expFrames) { Write-Log ('WARN scoreboard clip frames ' + $info.Frames + ' != expected ' + $expFrames) }
    Write-Log ('composed clip_09_scoreboard.mp4: ' + $info.Duration.ToString('0.000', $Inv) + 's, ' + $info.Frames + ' frames (expected ' + $expFrames + '), ' + $info.Width + 'x' + $info.Height + ', ' + $info.PixFmt)
}

# ---------------------------------------------------------------------------
# 4x4 contact sheet: exact midpoint of every sub-clip, labels from live durations
# ---------------------------------------------------------------------------
function Build-FastContactSheet {
    param([string]$VideoPath, [string]$OutPng)
    Add-Type -AssemblyName System.Drawing
    $Cols = 4; $Rows = 4; $ThumbW = 640; $ThumbH = 360
    $starts = @{}
    $acc = 0.0
    for ($i = 0; $i -lt $ClipCount; $i++) { $starts[$i + 1] = $acc; $acc += [double]$Durations[$i] }
    $vi = Get-VideoInfo -Path $VideoPath
    $dur = [double]$vi.Duration
    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('tm-fast-contact-' + $PID)
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $frames = New-Object System.Collections.ArrayList
    try {
        $ti = 0
        foreach ($td in $TileDefs) {
            $mid = [double]$starts[[int]$td.Clip] + ([double]$td.T0 + [double]$td.T1) / 2.0
            $t = $mid
            if ($t -gt ($dur - 0.05)) { $t = [math]::Max(0.0, $dur - 0.05) }
            $framePath = Join-Path $tmpDir ('frame_{0:00}.png' -f $ti)
            $tStr = $t.ToString('0.000', $Inv)
            $ffArgs = @('-y', '-nostats', '-loglevel', 'error', '-ss', $tStr, '-i', $VideoPath, '-frames:v', '1', '-an', '-vf', ('scale=' + $ThumbW + ':' + $ThumbH + ':flags=lanczos'), $framePath)
            Invoke-Tool -File $script:Ffmpeg -Arguments $ffArgs -TimeoutSec 60
            if (-not (Test-Path -LiteralPath $framePath)) { throw ('ffmpeg did not extract frame at ' + $tStr + 's') }
            [void]$frames.Add([PSCustomObject]@{ Index = $ti; Path = $framePath; Time = $t; Clip = [int]$td.Clip; Label = $td.Label })
            Write-Log ('contact tile {0:00}: t={1}s  clip {2:00}  {3}' -f ($ti + 1), $t.ToString('0.000', $Inv), ([int]$td.Clip), $td.Label)
            $ti++
        }
        $sheetW = $Cols * $ThumbW
        $sheetH = $Rows * $ThumbH
        $bmp = New-Object System.Drawing.Bitmap($sheetW, $sheetH, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::None
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $g.Clear([System.Drawing.Color]::FromArgb(14, 14, 16))

        $sf = [System.Drawing.StringFormat]::GenericTypographic.Clone()
        $sf.FormatFlags = $sf.FormatFlags -bor [System.Drawing.StringFormatFlags]::NoWrap
        $fc = New-Object System.Drawing.Text.InstalledFontCollection
        $have = @{}
        foreach ($ff in $fc.Families) { $have[$ff.Name] = $true }
        $famSemi = [System.Drawing.FontFamily]::GenericSansSerif.Name
        foreach ($nm in @('Segoe UI Variable Text Semibold', 'Segoe UI Semibold', 'Segoe UI', 'Arial')) { if ($have.ContainsKey($nm)) { $famSemi = $nm; break } }
        $fontNum = [System.Drawing.Font]::new($famSemi, [single]13.5, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
        $fontLbl = [System.Drawing.Font]::new($famSemi, [single]14.5, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)

        foreach ($f in $frames) {
            $col = $f.Index % $Cols
            $row = [int][math]::Floor($f.Index / $Cols)
            $tx = $col * $ThumbW
            $ty = $row * $ThumbH
            $img = [System.Drawing.Image]::FromFile($f.Path)
            try {
                $dst = New-Object System.Drawing.Rectangle($tx, $ty, $ThumbW, $ThumbH)
                $g.DrawImage($img, $dst, 0, 0, $img.Width, $img.Height, [System.Drawing.GraphicsUnit]::Pixel)
            } finally { $img.Dispose() }
            $bp = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(34, 39, 49), 1.0)
            $g.DrawRectangle($bp, $tx, $ty, $ThumbW - 1, $ThumbH - 1); $bp.Dispose()

            $numText = '{0:00}' -f $f.Clip
            $restText = ($f.Time.ToString('0.0', $Inv) + 's  ' + $f.Label)
            $mNum = $g.MeasureString($numText, $fontNum, [System.Drawing.PointF]::new(0.0, 0.0), $sf)
            $mRest = $g.MeasureString($restText, $fontLbl, [System.Drawing.PointF]::new(0.0, 0.0), $sf)
            $padL = 10.0; $padR = 13.0; $gap = 8.0
            $pillH = [single]30.0
            $pillW = [single]($padL + $mNum.Width + $gap + $mRest.Width + $padR)
            if ($pillW -gt ($ThumbW - 24.0)) {
                while ($restText.Length -gt 10 -and ($padL + $mNum.Width + $gap + $g.MeasureString(($restText + '...'), $fontLbl, [System.Drawing.PointF]::new(0.0, 0.0), $sf).Width + $padR) -gt ($ThumbW - 24.0)) {
                    $restText = $restText.Substring(0, $restText.Length - 1)
                }
                $restText = $restText.TrimEnd() + '...'
                $mRest = $g.MeasureString($restText, $fontLbl, [System.Drawing.PointF]::new(0.0, 0.0), $sf)
                $pillW = [single]($padL + $mNum.Width + $gap + $mRest.Width + $padR)
            }
            $px = [single]($tx + 12.0); $py = [single]($ty + 12.0)
            $pr = [single]($pillH / 2.0)
            $path = New-Object System.Drawing.Drawing2D.GraphicsPath
            $d = [single]($pr * 2.0)
            $path.AddArc($px, $py, $d, $d, 180.0, 90.0)
            $path.AddArc([single]($px + $pillW - $d), $py, $d, $d, 270.0, 90.0)
            $path.AddArc([single]($px + $pillW - $d), [single]($py + $pillH - $d), $d, $d, 0.0, 90.0)
            $path.AddArc($px, [single]($py + $pillH - $d), $d, $d, 90.0, 90.0)
            $path.CloseFigure()
            $pb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(232, 12, 14, 18))
            $g.FillPath($pb, $path); $pb.Dispose()
            $pp = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(205, 54, 64, 81), 1.0)
            $g.DrawPath($pp, $path); $pp.Dispose(); $path.Dispose()

            $nb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 124, 208, 255))
            $yNum = [single]($py + ($pillH - $mNum.Height) / 2.0)
            $xNum = [single]($px + $padL)
            $g.DrawString($numText, $fontNum, $nb, [System.Drawing.PointF]::new($xNum, $yNum), $sf); $nb.Dispose()
            $divX = [single]($xNum + $mNum.Width + $gap / 2.0)
            $db = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(180, 86, 98, 118))
            $g.FillEllipse($db, [single]($divX - 1.5), [single]($py + $pillH / 2.0 - 1.5), 3.0, 3.0); $db.Dispose()
            $tb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 244, 246, 250))
            $yRest = [single]($py + ($pillH - $mRest.Height) / 2.0)
            $xRest = [single]($xNum + $mNum.Width + $gap)
            $g.DrawString($restText, $fontLbl, $tb, [System.Drawing.PointF]::new($xRest, $yRest), $sf); $tb.Dispose()
        }
        $fontNum.Dispose(); $fontLbl.Dispose()
        $g.Dispose()
        $outDir = Split-Path -Parent $OutPng
        if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
        $bmp.Save($OutPng, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Log ('contact sheet: ' + $OutPng + '  (' + $sheetW + 'x' + $sheetH + ', ' + $Cols + 'x' + $Rows + ', ' + $frames.Count + ' tiles)')
    } finally {
        if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------------------
# Input data discovery
# ---------------------------------------------------------------------------
function Resolve-FastInputData {
    $b = $BenchPath
    $d = $DiffPath
    $m = $MockDiffPath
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
    if ([string]::IsNullOrWhiteSpace($m)) {
        foreach ($c in @((Join-Path $MockOursDir 'mock_diff.json'), (Join-Path $ScriptDir 'mock_diff.json'), 'C:\tmp\tm-blade-final\mock_diff.json', (Join-Path $OutDir 'mock_diff.json'))) {
            if (Test-Path -LiteralPath $c) { $m = $c; break }
        }
    }
    return [PSCustomObject]@{ Bench = $b; Diff = $d; Mock = $m }
}
function Read-MockMaeSidecar {
    param([string]$Path)
    $res = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $res }
    foreach ($line in [System.IO.File]::ReadAllLines($Path, $script:Utf8NoBom)) {
        $idx = $line.IndexOf('=')
        if ($idx -gt 0) { $res[$line.Substring(0, $idx).Trim()] = $line.Substring($idx + 1).Trim() }
    }
    return $res
}

# ---------------------------------------------------------------------------
# Main workflow
# ---------------------------------------------------------------------------
try {
    Write-Log '=============================================================='
    Write-Log ('record_fast_blade.ps1 start  host=' + $hostName + '  exe=' + $Exe + '  out=' + $OutDir)
    $dataPaths = Resolve-FastInputData
    $BenchPath = $dataPaths.Bench
    $DiffPath = $dataPaths.Diff
    $MockDiffPath = $dataPaths.Mock
    Write-Log ('bench data: ' + $BenchPath)
    if (-not [string]::IsNullOrWhiteSpace($DiffPath) -and (Test-Path -LiteralPath $DiffPath)) { Write-Log ('diff data: ' + $DiffPath) }
    if (-not [string]::IsNullOrWhiteSpace($MockDiffPath) -and (Test-Path -LiteralPath $MockDiffPath)) { Write-Log ('mock diff data: ' + $MockDiffPath) } else { Write-Log 'mock diff data: not found (same-data MAE will be computed from mock PNGs or shown as n/a)' }
    Write-Log ('mock ours dir: ' + $MockOursDir + '   mock ref dir: ' + $MockRefDir)

    if (-not $SkipRecord -and -not (Test-Path -LiteralPath $Exe)) { throw ('Blood Task Manager executable not found: ' + $Exe) }

    # Decide whether composed clips can be reused as-is (fast -SkipRecord re-mux).
    $needCompose = $true
    if ($SkipRecord) {
        $allThere = $true
        for ($n = 1; $n -le $ClipCount; $n++) {
            if (-not (Test-Path -LiteralPath (Get-ClipPath $n))) { $allThere = $false; break }
        }
        if ($allThere) {
            $needCompose = $false
            Write-Log 'SkipRecord: all 9 composed clips already exist - skipping overlay render, capture and composition (fast re-mux).'
        } else {
            Write-Log 'SkipRecord: some composed clips are missing - composing them from existing raw captures.'
        }
    }

    if (-not $SkipRecord) {
        Initialize-SettingsBackup
        [System.IO.File]::WriteAllText($BgScriptPath, $BgScriptText, $script:Utf8NoBom)
        Stop-OurApp
        Stop-Stock
        Start-Backdrop
        Start-Sleep -Milliseconds 300
        [VideoWin]::SetCursorPos(2559, 0) | Out-Null
    }

    if ($needCompose) {
        # 1. Fast studio overlays (7 live + 1 wipe chrome).
        $overlayScript = Join-Path $ScriptDir 'make_fast_overlay.ps1'
        if (-not (Test-Path -LiteralPath $overlayScript)) { throw ('Missing make_fast_overlay.ps1: ' + $overlayScript) }
        Write-Log ('rendering ' + $OverlayCount + ' fast studio overlays...')
        $ovArgs = @{ OutDir = $OverlayDir; MockOursDir = $MockOursDir; MockRefDir = $MockRefDir }
        if (-not [string]::IsNullOrWhiteSpace($BenchPath) -and (Test-Path -LiteralPath $BenchPath)) { $ovArgs['BenchPath'] = $BenchPath }
        if (-not [string]::IsNullOrWhiteSpace($MockDiffPath) -and (Test-Path -LiteralPath $MockDiffPath)) { $ovArgs['MockDiffPath'] = $MockDiffPath }
        & $overlayScript @ovArgs | ForEach-Object { Write-Log ([string]$_) }
        for ($i = 1; $i -le $OverlayCount; $i++) {
            $ovp = Join-Path $OverlayDir ('overlay_{0:00}.png' -f $i)
            if (-not (Test-Path -LiteralPath $ovp)) { throw ('Missing fast overlay after render: ' + $ovp) }
        }
        $maeInfo = Read-MockMaeSidecar -Path (Join-Path $OverlayDir 'mock_mae.txt')
        if ($maeInfo.ContainsKey('ok') -and $maeInfo['ok'] -eq '1') {
            Write-Log ('same-data pixel-diff MAE: mean=' + $maeInfo['mean'] + '  processes=' + $(if ($maeInfo.ContainsKey('proc')) { $maeInfo['proc'] } else { 'n/a' }) + '  perf_mem=' + $(if ($maeInfo.ContainsKey('mem')) { $maeInfo['mem'] } else { 'n/a' }) + '  (source: ' + $maeInfo['source'] + ')')
        } else {
            Write-Log 'same-data pixel-diff MAE: not available (mock_diff.json and mock PNG pairs not found)'
        }

        # 2. Scoreboard (bench + diff + same-data mock diff + verification badge).
        $scoreScript = Join-Path $ScriptDir 'make_scoreboard.ps1'
        if (-not (Test-Path -LiteralPath $scoreScript)) { throw ('Missing make_scoreboard.ps1: ' + $scoreScript) }
        $scorePng = Join-Path $OutDir 'scoreboard.png'
        Write-Log 'rendering benchmark + pixel-diff scoreboard...'
        $scoreArgs = @{ BenchPath = $BenchPath; OutPng = $scorePng; MockOursDir = $MockOursDir; MockRefDir = $MockRefDir; ProgressCount = $ClipCount; FooterRight = 'BLOOD TASK MANAGER  /  NATIVE  /  9 OF 9'; VerifyBadge = '89/89 E2E  |  28.5M Fuzz  |  0 GPU DLLs' }
        if (-not [string]::IsNullOrWhiteSpace($DiffPath) -and (Test-Path -LiteralPath $DiffPath)) { $scoreArgs['DiffPath'] = $DiffPath }
        if (-not [string]::IsNullOrWhiteSpace($MockDiffPath) -and (Test-Path -LiteralPath $MockDiffPath)) { $scoreArgs['MockDiffPath'] = $MockDiffPath }
        & $scoreScript @scoreArgs | ForEach-Object { Write-Log ([string]$_) }
        if (-not (Test-Path -LiteralPath $scorePng)) { throw ('Missing scoreboard PNG: ' + $scorePng) }

        # 3. Live capture of the raw sub-clips.
        if (-not $SkipRecord) {
            foreach ($job in $RawJobs) {
                $dur = [double]$job.Dur
                Write-Log ('--- recording raw ' + $job.Id + ' (' + $job.Kind + ') dur=' + $dur.ToString('0.00', $Inv) + 's ---')
                Start-Backdrop
                if ($job.Kind -eq 'race') {
                    Stop-OurApp
                    Stop-Stock
                    try { $wp = Start-Process -FilePath $Exe -PassThru; Start-Sleep -Milliseconds 900; if (-not $wp.HasExited) { Stop-Process -Id $wp.Id -Force } } catch {}
                    Stop-OurApp
                    Write-StockSettings -Tab 0
                    Set-OurEnv -Tab 0 -Sub 0
                    Start-Sleep -Milliseconds 600
                } else {
                    if ($job.Kind -eq 'settings') {
                        $bd = Join-Path $env:LOCALAPPDATA 'BloodTaskMgr'
                        New-Item -ItemType Directory -Force -Path $bd | Out-Null
                        Set-Content -Path (Join-Path $bd 'settings.json') -Value '{"min_on_use":1,"show_all_hist":1}' -Encoding ASCII -NoNewline
                    }
                    if (-not $job.Reuse) {
                        Prepare-Both -StockTab ([int]$job.StockTab) -OurTab ([int]$job.OurTab) -OurSub ([int]$job.OurSub)
                        Sync-CuaStockContext
                    }
                    switch ($job.Kind) {
                        'proc_name'   { Start-Sleep -Milliseconds 2200 }
                        'proc_mem'    { Click-Both -LX 513.7 -LY 129.0; Start-Sleep -Milliseconds 750 }
                        'proc_cpu'    { Click-Both -LX 441.0 -LY 129.0; Start-Sleep -Milliseconds 750 }
                        'perf_mem'    { Click-Stock -LX 154.0 -LY 141.7; Start-Sleep -Milliseconds 180; Click-Stock -LX 154.0 -LY 205.0; Start-Sleep -Milliseconds 1200 }
                        'perf_cpu'    { Click-Both -LX 154.0 -LY 141.7; Start-Sleep -Milliseconds 750 }
                        'perf_disk'   { Click-Both -LX 154.0 -LY 267.7; Start-Sleep -Milliseconds 750 }
                        'perf_wifi'   { Click-Both -LX 154.0 -LY 337.7; Start-Sleep -Milliseconds 750 }
                        'perf_gpu0'   { Click-Both -LX 154.0 -LY 407.7; Start-Sleep -Milliseconds 750 }
                        'perf_gpu1'   { Click-Both -LX 154.0 -LY 477.7; Start-Sleep -Milliseconds 750 }
                        'app_history' {
                            Click-Stock -LX 25.0 -LY 843.3; Start-Sleep -Milliseconds 450
                            Click-Stock -LX 180.0 -LY 781.3; Start-Sleep -Milliseconds 250
                            Click-Stock -LX 25.0 -LY 192.0; Start-Sleep -Milliseconds 1100
                        }
                        'startup'     { Start-Sleep -Milliseconds 900 }
                        'users_col'   { Start-Sleep -Milliseconds 900 }
                        'users_exp'   { Click-Both -LX 69.7 -LY 170.0; Start-Sleep -Milliseconds 750 }
                        'details'     { Start-Sleep -Milliseconds 950 }
                        'svc_top'     { Start-Sleep -Milliseconds 650 }
                        'svc_scroll'  { Scroll-Both -LX 180 -LY 420 -Notches 2 -StepMs 40; Start-Sleep -Milliseconds 750 }
                        'settings'    { Click-Stock -LX 25.0 -LY 843.3; Start-Sleep -Milliseconds 750 }
                        'modal'       { Start-Sleep -Milliseconds 1600 }
                    }
                }
                if ($job.Modal) {
                    # Open the centered Create new task modal off-camera so the 0.7 s sub-clip is settled.
                    Click-Stock -LX $script:RunNewTaskX -LY $script:RunNewTaskY
                    Start-Sleep -Milliseconds 350
                    Click-Client -LX $script:RunNewTaskX -LY $script:RunNewTaskY
                    Start-Sleep -Milliseconds 450
                    Move-Client -LX 400 -LY 210
                    Start-Sleep -Milliseconds 120
                    Write-Log ('modal opened off-camera via Run new task at (' + $script:RunNewTaskX + ', ' + $script:RunNewTaskY + ') pt')
                }
                [VideoWin]::SetCursorPos(2559, 0) | Out-Null
                Start-Sleep -Milliseconds 80
                $raw = Get-RawPath $job
                $proc = Start-Capture -OutFile $raw -DurationSec $dur
                Invoke-FastScene -Job $job
                $info = Wait-Capture -Proc $proc -OutFile $raw -DurationSec $dur
                if ($job.Kind -eq 'app_history') {
                    Click-Stock -LX 25.0 -LY 843.3; Start-Sleep -Milliseconds 350
                    Click-Stock -LX 180.0 -LY 781.3; Start-Sleep -Milliseconds 200
                }
                if ($job.Kind -eq 'settings') {
                    Remove-Item (Join-Path $env:LOCALAPPDATA 'BloodTaskMgr\settings.json') -Force -ErrorAction SilentlyContinue
                }
                if ($job.Kind -eq 'race') {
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
            foreach ($job in $RawJobs) {
                $raw = Get-RawPath $job
                if (-not (Test-Path -LiteralPath $raw)) { throw ('SkipRecord set but raw sub-clip is missing: ' + $raw) }
            }
            Write-Log 'SkipRecord set: reusing existing raw sub-clips.'
        }

        # 4. Compose live clips 1..7 (overlay over raw sub-clips, sharp cuts inside grouped clips).
        Write-Log 'composing fast clips 1..7 with studio overlays...'
        for ($n = 1; $n -le 7; $n++) {
            $jobs = @($RawJobs | Where-Object { $_.Clip -eq $n })
            if ($jobs.Count -eq 0) { throw ('No raw jobs defined for clip ' + $n) }
            if ($n -eq 1 -and (Test-Path -LiteralPath (Join-Path $ScriptDir 'make_race_clip.ps1'))) {
                $deskP = Join-Path $OutDir 'blade_desk_clean.png'
                $raw01 = Get-RawPath $jobs[0]
                & (Join-Path $ScriptDir 'make_race_clip.ps1') -DeskPng $deskP -RawRaceMp4 $raw01 -OutMp4 (Get-ClipPath 1) -TotalDur ([double]$Durations[0]) -LaunchDelaySec 0.25 -Fps $Fps -Ffmpeg $script:Ffmpeg | ForEach-Object { Write-Log ([string]$_) }
            } else {
                Compose-LiveGroup -Jobs $jobs -OutFile (Get-ClipPath $n) -Dur ([double]$Durations[$n - 1])
            }
        }
        # 5. Same-data 1:1 pixel-diff wipe (clip 8) and scoreboard (clip 9).
        Build-WipeClip -Dur ([double]$Durations[7])
        Build-ScoreboardClip -Dur ([double]$Durations[8])
    }

    # 6. Validate all composed clips and the exact total duration.
    $total = 0.0
    $totalFrames = 0
    for ($n = 1; $n -le $ClipCount; $n++) {
        $cp = Get-ClipPath $n
        if (-not (Test-Path -LiteralPath $cp)) { throw ('Missing composed clip: ' + $cp) }
        $ci = Get-VideoInfo -Path $cp
        if ($ci.Width -ne 2560 -or $ci.Height -ne 1440) { throw ('Clip has wrong size: ' + $cp) }
        $expF = [int][math]::Round([double]$Durations[$n - 1] * $Fps)
        if ($ci.Frames -gt 0 -and $ci.Frames -ne $expF) { Write-Log ('WARN clip ' + $ClipNames[$n - 1] + ' has ' + $ci.Frames + ' frames, expected ' + $expF) }
        $total += [double]$Durations[$n - 1]
        $totalFrames += $expF
    }
    $totalStr = $total.ToString('0.000', $Inv)
    Write-Log ('all ' + $ClipCount + ' clips validated. total duration=' + $totalStr + 's, expected frames=' + $totalFrames)

    # 7. Final mux (concat demuxer, instant cuts between clips, optional voiceover).
    if (-not $SkipMux) {
        $voiceOk = $false
        if (-not [string]::IsNullOrWhiteSpace($VoicePath)) {
            if (-not (Test-Path -LiteralPath $VoicePath)) { throw ('Voiceover file not found: ' + $VoicePath) }
            $voiceOk = $true
        }
        $concatPath = Join-Path $OutDir 'concat_fast.txt'
        $sb = New-Object System.Text.StringBuilder
        for ($n = 1; $n -le $ClipCount; $n++) {
            $cp = (Get-ClipPath $n).Replace('\', '/')
            [void]$sb.AppendLine("file '" + $cp + "'")
        }
        [System.IO.File]::WriteAllText($concatPath, $sb.ToString(), $script:Utf8NoBom)

        $fadeOutStart = [math]::Max(0.0, $total - 0.35).ToString('0.000', $Inv)
        # Instant sharp cuts between clips (no cross-fades); short fade-out on the final frames only.
        $vfilter = '[0:v]fade=t=out:st=' + $fadeOutStart + ':d=0.35,format=yuv420p[v]'
        if (Test-Path -LiteralPath $FinalOut) { Remove-Item -LiteralPath $FinalOut -Force }
        Write-Log ('muxing final video' + $(if ($voiceOk) { ' with voiceover: ' + $VoicePath + ' (delay ' + $VoiceDelaySec.ToString('0.00', $Inv) + 's)' } else { ' (no voiceover)' }))
        if ($voiceOk) {
            $delayMs = [int][math]::Round($VoiceDelaySec * 1000.0)
            $af = '[1:a]'
            if ($delayMs -gt 0) { $af += 'adelay=' + $delayMs + ':all=1,' }
            $audioFadeStart = [math]::Max(0.0, $total - 0.45).ToString('0.000', $Inv)
            $af += 'aresample=async=1:first_pts=0,apad,afade=t=out:st=' + $audioFadeStart + ':d=0.45[a]'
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
        if ([math]::Abs($fi.Duration - $total) -gt 0.2) { Write-Log ('WARN final duration ' + $fi.Duration.ToString('0.000', $Inv) + 's differs from target ' + $totalStr + 's') }
        if ($fi.Frames -gt 0 -and $fi.Frames -ne $totalFrames) { Write-Log ('WARN final frame count ' + $fi.Frames + ' differs from expected ' + $totalFrames) }
        Write-Log ('FINAL: ' + $FinalOut + '  ' + $fSize + ' bytes  ' + $fi.Duration.ToString('0.000', $Inv) + 's  ' + $fi.Width + 'x' + $fi.Height + '  ' + $fi.Fps.ToString('0.00', $Inv) + ' fps  ' + $fi.PixFmt + '  frames=' + $fi.Frames)

        if (-not $SkipContactSheet) {
            try {
                Build-FastContactSheet -VideoPath $FinalOut -OutPng (Join-Path $OutDir 'contact_fast.png')
            } catch {
                Write-Log ('WARN contact sheet failed: ' + $_.Exception.Message)
            }
        }
    } else {
        Write-Log 'SkipMux set: composed clips only; final mux and contact sheet skipped.'
    }

    Write-Log 'record_fast_blade.ps1 completed successfully.'
} catch {
    $script:ExitCode = 1
    Write-Log ('ERROR: ' + $_.Exception.Message)
    Write-Log ('AT: ' + $_.ScriptStackTrace)
} finally {
    try { Stop-OurApp } catch {}
    try { Stop-Stock } catch {}
    try { Stop-Backdrop } catch {}; try { Stop-CuaMcp } catch {}
    try { Restore-SettingsBackup } catch {}
    try { Clear-OurEnv } catch {}
    try { [VideoWin]::SetThreadExecutionState([uint32]2147483648) | Out-Null } catch {}
    Write-Log ('record_fast_blade.ps1 exit code=' + $script:ExitCode)
}
if ($script:ExitCode -ne 0) { exit $script:ExitCode }
