param(
    [string]$Exe = "$PSScriptRoot\taskmgr-gui.exe",
    [ValidateRange(1, 25)][int]$Runs = 5,
    [string]$Output = "$PSScriptRoot\build\bench.json"
)
$ErrorActionPreference = 'Stop'
$Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
$Exe = (Resolve-Path -LiteralPath $Exe).Path
if ([IO.Path]::GetFileName($Exe) -ne 'taskmgr-gui.exe') { throw 'Use taskmgr-gui.exe from sync_and_build.ps1 -PatchGui.' }
if (![Environment]::UserInteractive) { throw 'Run this on an unlocked Windows desktop.' }
if (Get-Process -Name taskmgr-gui -ErrorAction SilentlyContinue) { throw 'Close existing Blood Task Manager windows first.' }

if (!('TaskmgrFrameProbe' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
public static class TaskmgrFrameProbe {
    delegate bool EnumProc(IntPtr window, IntPtr arg);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr arg);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern int GetWindowThreadProcessId(IntPtr h, out int pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder name, int max);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref Point p);
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(Point p);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flag);
    [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
    public static IntPtr Find(int pid, string cls) {
        IntPtr target = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr ignored) {
            int owner;
            GetWindowThreadProcessId(h, out owner);
            if (owner != pid || !IsWindowVisible(h)) return true;
            var name = new StringBuilder(80);
            GetClassName(h, name, name.Capacity);
            if (name.ToString() != cls) return true;
            target = h;
            return false;
        }, IntPtr.Zero);
        return target;
    }
    // Probe only the command bar, above the rows. A blank initial surface,
    // the desktop behind it, and a timed-out launch are not a first paint.
    public static bool Painted(IntPtr h) {
        double scale = GetDpiForWindow(h) / 96.0;
        if (scale <= 0) return false;
        Point p = new Point((int)(8*scale), (int)(57*scale));
        if (!ClientToScreen(h, ref p)) return false;
        int w = (int)(420*scale), height = (int)(35*scale);
        for (int x = 0; x < w; x += w/4)
            if (GetAncestor(WindowFromPoint(new Point(p.X + x, p.Y + height/2)), 2) != h) return false;
        using (var b = new Bitmap(w, height)) {
            using (var g = Graphics.FromImage(b)) g.CopyFromScreen(p, Point.Empty, b.Size);
            int dark = 0, light = 0;
            for (int y = 0; y < height; y += 2) for (int x = 0; x < w; x += 2) {
                Color c = b.GetPixel(x, y);
                if (c.R < 90 && c.G < 90 && c.B < 90) dark++;
                if (c.R > 160 && c.G > 160 && c.B > 160) light++;
                if (dark >= 24 && light >= 24) return true;
            }
        }
        return false;
    }
}
'@
}

function Median([double[]]$Values) {
    [array]::Sort($Values)
    $mid = $Values.Length -shr 1
    if ($Values.Length % 2) { return $Values[$mid] }
    ($Values[$mid-1] + $Values[$mid]) / 2
}

function Measure-Steady($Process, $Path) {
    Start-Sleep -Seconds 3
    $Process.Refresh()
    $cpu = $Process.TotalProcessorTime
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Seconds 6
    $Process.Refresh()
    $elapsed = $clock.Elapsed.TotalSeconds
    $cpuMs = ($Process.TotalProcessorTime - $cpu).TotalMilliseconds
    $mem = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Property WorkingSetPrivate,IDProcess -Filter "IDProcess=$($Process.Id)"
    if ($mem.WorkingSetPrivate -le 0 -or $Process.HasExited) { throw 'Private working set unavailable or process exited.' }
    [ordered]@{
        cpu_ms_per_s = [math]::Round($cpuMs / $elapsed, 2)
        ws_mb = [math]::Round($Process.WorkingSet64 / 1MB, 2)
        priv_ws_mb = [math]::Round($mem.WorkingSetPrivate / 1MB, 2)
        commit_mb = [math]::Round($Process.PrivateMemorySize64 / 1MB, 2)
        threads = $Process.Threads.Count; handles = $Process.HandleCount
        exe_bytes = (Get-Item -LiteralPath $Path).Length
    }
}

# Use the process returned by Start, not a process name or an unrelated window.
$start = [Diagnostics.ProcessStartInfo]::new($Exe)
$start.UseShellExecute = $false
foreach ($key in 'MOCK_JSON','MOCK_ICONS','SCALE','TAB','SUB','SIZE','POS','NAV','KEEP_CONSOLE','OPAQUE') {
    $start.EnvironmentVariables.Remove("TASKMGR_$key")
}
$start.EnvironmentVariables['TASKMGR_ALLOW_MULTI'] = '1'
$start.EnvironmentVariables['TASKMGR_NO_PERSIST'] = '1'
$launch = [ordered]@{ hwnd_runs_ms = @(); painted_runs_ms = @() }
$previous = [TaskmgrFrameProbe]::SetThreadDpiAwarenessContext([IntPtr](-4))
try {
    for ($i = 1; $i -le $Runs; $i++) {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $p = [Diagnostics.Process]::Start($start)
        try {
            $window = [IntPtr]::Zero
            do {
                if ($p.HasExited) { throw "Exited before painting, code $($p.ExitCode)." }
                if ($clock.Elapsed.TotalSeconds -gt 10) {
                    if ($window -eq [IntPtr]::Zero) { throw 'No visible Blood UI window within 10 seconds.' }
                    throw 'Command bar not visible within 10 seconds. Keep the desktop unlocked and the app unobscured.'
                }
                if ($window -eq [IntPtr]::Zero) {
                    $window = [TaskmgrFrameProbe]::Find($p.Id, 'BloodUiWindowClass')
                    if ($window -ne [IntPtr]::Zero) { $shown = $clock.Elapsed.TotalMilliseconds }
                }
                if ($window -ne [IntPtr]::Zero -and [TaskmgrFrameProbe]::Painted($window)) { break }
                [Threading.Thread]::Sleep(2)
            } while ($true)
            $painted = $clock.Elapsed.TotalMilliseconds
            $launch.hwnd_runs_ms += [math]::Round($shown, 2)
            $launch.painted_runs_ms += [math]::Round($painted, 2)
            if ($i -eq $Runs) { $steady = Measure-Steady $p $Exe }
        } finally {
            try {
                if (!$p.HasExited) {
                    $p.Refresh()
                    if (!$p.CloseMainWindow() -or !$p.WaitForExit(8000)) {
                        throw 'The benchmark window did not close normally. Close it manually.'
                    }
                }
            } finally { $p.Dispose() }
        }
        if ($i -lt $Runs) { Start-Sleep -Milliseconds 250 }
    }
} finally { [void][TaskmgrFrameProbe]::SetThreadDpiAwarenessContext($previous) }
$launch.hwnd_median_ms = Median $launch.hwnd_runs_ms
$launch.painted_median_ms = Median $launch.painted_runs_ms
$os = Get-CimInstance Win32_OperatingSystem -Property BuildNumber,Caption,TotalVisibleMemorySize
$result = [ordered]@{
    measured_utc = [DateTime]::UtcNow.ToString('s') + 'Z'
    exe_sha256 = (Get-FileHash -LiteralPath $Exe -Algorithm SHA256).Hash.ToLowerInvariant()
    hardware = [ordered]@{
        cpu = (Get-CimInstance Win32_Processor -Property Name | Select-Object -First 1).Name.Trim()
        ram_gb = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
        os = $os.Caption; os_build = $os.BuildNumber
        gpu = (Get-CimInstance Win32_VideoController -Property Name).Name -join ' + '
    }
    method = 'Blood GUI with live counters; visible window and command-bar contrast. Last run: 3 s settling, 6 s CPU delta, memory in MiB.'
    launch = @{ ours = $launch }; steady = @{ ours = $steady }
}
New-Item -ItemType Directory -Path (Split-Path -Parent $Output) -Force | Out-Null
[IO.File]::WriteAllText($Output, ($result | ConvertTo-Json -Depth 5) + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
Write-Output "Saved $Output"