# mock_diff_blade.ps1 - same-data pixel-diff suite: real Windows 11 Taskmgr.exe REF
# vs Blood replica (taskmgr-gui.exe) driven by the exact same mock snapshot.
#
# For each case:
#   1. kills leftover taskmgr-gui processes
#   2. starts the dark bg.ps1 backdrop behind (HWND_BOTTOM)
#   3. launches taskmgr-gui.exe with TASKMGR_MOCK_JSON / TASKMGR_MOCK_ICONS and
#      TASKMGR_POS / TASKMGR_SIZE / TASKMGR_TAB / TASKMGR_SUB / TASKMGR_NAV
#   4. clicks a neutral titlebar pixel to activate warm live Mica, parks the cursor
#      on the mock's hover row (or off-window), waits, captures ours_mock_<name>.png
#   5. computes full-window + per-region metrics, top-10 connected diff boxes,
#      saves diff_mock_<name>.png (REF | OURS | 4x|dRGB|) and 1:1 stacked
#      zoom_mock_<name>.png, and writes mock_diff.json
#
# Windows PowerShell 5.1 compatible, pure ASCII. No GUI is needed for -WhatIf style
# checks; this script does launch taskmgr-gui.exe when run.
#
# Usage:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File mock_diff_blade.ps1 `
#       -Exe "C:\blood-work\taskmgr-blood\taskmgr-gui.exe" `
#       -RefDir "C:\tmp\tm-blade-ref" -MockDir "C:\tmp\tm-blade-mocks" `
#       -OutDir "C:\tmp\tm-blade-mockdiff" [-Only "0_processes,1_perf_mem"]

param(
    [string]$Exe = "C:\blood-work\taskmgr-blood\taskmgr-gui.exe",
    [string]$RefDir = "C:\tmp\tm-blade-ref",
    [string]$MockDir = "C:\tmp\tm-blade-mocks",
    [string]$OutDir = "C:\tmp\tm-blade-mockdiff",
    [string]$Only = ""
)

$ErrorActionPreference = "Stop"
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

$cs = @"
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

public class MockDiffNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr v);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint f);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
    public delegate bool EP(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EP p, IntPtr l);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);

    public static IntPtr FindPid(uint pid) {
        IntPtr r = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            uint p2 = 0; GetWindowThreadProcessId(h, out p2);
            if (p2 == pid && IsWindowVisible(h)) { r = h; return false; }
            return true;
        }, IntPtr.Zero);
        return r;
    }
    public static void Click(int x, int y) {
        SetCursorPos(x, y);
        System.Threading.Thread.Sleep(70);
        mouse_event(2, 0, 0, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(45);
        mouse_event(4, 0, 0, 0, UIntPtr.Zero);
    }
    public static void MoveTo(int x, int y) {
        SetCursorPos(x, y);
        mouse_event(1, 1, 1, 0, UIntPtr.Zero);
    }
    public static void Grab(int x, int y, int w, int h, string path) {
        using (Bitmap b = new Bitmap(w, h, PixelFormat.Format24bppRgb))
        using (Graphics g = Graphics.FromImage(b)) {
            g.CopyFromScreen(x, y, 0, 0, b.Size);
            b.Save(path, ImageFormat.Png);
        }
    }
}

public class DiffBox {
    public int X, Y, W, H, Area;
    public double MeanD;
    public string RefHex, OurHex;
}

public class DiffMetrics {
    public int W, H;
    public double Mae, ChromeMae;
    public double Exact0, Within2, Within4, Within8;
    public string[] RegionNames;
    public double[] RegionMae;
    public double[] RegionExact;
    public DiffBox[] Boxes;
    public int BestX, BestY, BestW, BestH;
}

public class MockDiffEngine {
    static int[] LoadRgb(string path, out int w, out int h) {
        using (Bitmap b = new Bitmap(path)) {
            w = b.Width; h = b.Height;
            int[] px = new int[w * h];
            BitmapData bd = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            Marshal.Copy(bd.Scan0, px, 0, w * h);
            b.UnlockBits(bd);
            for (int i = 0; i < px.Length; i++) px[i] = px[i] & 0xFFFFFF;
            return px;
        }
    }
    static void SavePng(string path, int w, int h, int[] rgb) {
        int[] argb = new int[w * h];
        for (int i = 0; i < argb.Length; i++) argb[i] = unchecked((int)0xFF000000) | (rgb[i] & 0xFFFFFF);
        using (Bitmap b = new Bitmap(w, h, PixelFormat.Format32bppArgb)) {
            BitmapData bd = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
            Marshal.Copy(argb, 0, bd.Scan0, w * h);
            b.UnlockBits(bd);
            b.Save(path, ImageFormat.Png);
        }
    }
    static string Hex(int c) { return String.Format("#{0:X6}", c & 0xFFFFFF); }

    public static DiffMetrics Compare(string refPath, string ourPath, string diffPath, string zoomPath,
                                      string[] rNames, int[] rX, int[] rY, int[] rW, int[] rH,
                                      int chromeTop, int chromeLeft, int zoomH) {
        int w1, h1, w2, h2;
        int[] a = LoadRgb(refPath, out w1, out h1);
        int[] b = LoadRgb(ourPath, out w2, out h2);
        int w = Math.Min(w1, w2), h = Math.Min(h1, h2);
        DiffMetrics m = new DiffMetrics();
        m.W = w; m.H = h;
        byte[] grid = new byte[w * h];
        double sumAll = 0, sumChrome = 0; long cntChrome = 0;
        long c0 = 0, c2 = 0, c4 = 0, c8 = 0;
        int[] diffImg = new int[w * h];
        for (int y = 0; y < h; y++) {
            for (int x = 0; x < w; x++) {
                int i = y * w + x;
                int ca = a[y * w1 + x], cb = b[y * w2 + x];
                int dr = Math.Abs(((ca >> 16) & 255) - ((cb >> 16) & 255));
                int dg = Math.Abs(((ca >> 8) & 255) - ((cb >> 8) & 255));
                int db = Math.Abs((ca & 255) - (cb & 255));
                int dm = Math.Max(dr, Math.Max(dg, db));
                double d = (dr + dg + db) / 3.0;
                sumAll += d;
                bool chrome = (y < chromeTop) || (x < chromeLeft) || (x < 2) || (y < 2) || (x >= w - 2) || (y >= h - 2);
                if (chrome) { sumChrome += d; cntChrome++; }
                if (dm == 0) c0++;
                if (dm <= 2) c2++;
                if (dm <= 4) c4++;
                if (dm <= 8) c8++;
                if (dm > 16) grid[i] = 1;
                int rd = Math.Min(255, dr * 4), rg = Math.Min(255, dg * 4), rb = Math.Min(255, db * 4);
                diffImg[i] = (rd << 16) | (rg << 8) | rb;
            }
        }
        double n = (double)w * (double)h;
        m.Mae = sumAll / n;
        m.ChromeMae = cntChrome > 0 ? sumChrome / (double)cntChrome : 0.0;
        m.Exact0 = 100.0 * c0 / n; m.Within2 = 100.0 * c2 / n; m.Within4 = 100.0 * c4 / n; m.Within8 = 100.0 * c8 / n;

        // Per-region metrics (rectangles are merged by name; clipped to image bounds)
        List<string> regNames = new List<string>();
        List<double> regSum = new List<double>();
        List<double> regCnt = new List<double>();
        List<double> regExact = new List<double>();
        for (int k = 0; k < rNames.Length; k++) {
            int idx = regNames.IndexOf(rNames[k]);
            if (idx < 0) { regNames.Add(rNames[k]); regSum.Add(0); regCnt.Add(0); regExact.Add(0); idx = regNames.Count - 1; }
            int x0 = Math.Max(0, rX[k]), y0 = Math.Max(0, rY[k]);
            int x1 = Math.Min(w, rX[k] + rW[k]), y1 = Math.Min(h, rY[k] + rH[k]);
            double s = 0, cnt = 0, ex = 0;
            for (int y = y0; y < y1; y++) {
                int row = y * w;
                for (int x = x0; x < x1; x++) {
                    int i = row + x;
                    int ca = a[y * w1 + x], cb = b[y * w2 + x];
                    int dr = Math.Abs(((ca >> 16) & 255) - ((cb >> 16) & 255));
                    int dg = Math.Abs(((ca >> 8) & 255) - ((cb >> 8) & 255));
                    int db = Math.Abs((ca & 255) - (cb & 255));
                    s += (dr + dg + db) / 3.0;
                    if (Math.Max(dr, Math.Max(dg, db)) == 0) ex += 1.0;
                    cnt += 1.0;
                }
            }
            regSum[idx] = regSum[idx] + s; regCnt[idx] = regCnt[idx] + cnt; regExact[idx] = regExact[idx] + ex;
        }
        m.RegionNames = regNames.ToArray();
        m.RegionMae = new double[regNames.Count];
        m.RegionExact = new double[regNames.Count];
        for (int k = 0; k < regNames.Count; k++) {
            m.RegionMae[k] = regCnt[k] > 0 ? regSum[k] / regCnt[k] : 0.0;
            m.RegionExact[k] = regCnt[k] > 0 ? 100.0 * regExact[k] / regCnt[k] : 0.0;
        }

        // Connected components of pixels with max|delta| > 16 (8-connected, min area 12 px)
        byte[] vis = new byte[w * h];
        int[] stack = new int[w * h];
        List<DiffBox> boxes = new List<DiffBox>();
        for (int i = 0; i < grid.Length; i++) {
            if (grid[i] == 0 || vis[i] != 0) continue;
            int sp = 0; stack[sp++] = i; vis[i] = 1;
            int minx = w, miny = h, maxx = -1, maxy = -1, area = 0, bestI = i, bestD = -1;
            double sumD = 0;
            while (sp > 0) {
                int cur = stack[--sp];
                int cy = cur / w, cx = cur - cy * w;
                if (cx < minx) minx = cx; if (cx > maxx) maxx = cx;
                if (cy < miny) miny = cy; if (cy > maxy) maxy = cy;
                area++;
                int ca = a[cy * w1 + cx], cb = b[cy * w2 + cx];
                int dr = Math.Abs(((ca >> 16) & 255) - ((cb >> 16) & 255));
                int dg = Math.Abs(((ca >> 8) & 255) - ((cb >> 8) & 255));
                int db = Math.Abs((ca & 255) - (cb & 255));
                int dm = Math.Max(dr, Math.Max(dg, db));
                sumD += (dr + dg + db) / 3.0;
                if (dm > bestD) { bestD = dm; bestI = cur; }
                for (int oy = -1; oy <= 1; oy++) for (int ox = -1; ox <= 1; ox++) {
                    if (ox == 0 && oy == 0) continue;
                    int nx = cx + ox, ny = cy + oy;
                    if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
                    int ni = ny * w + nx;
                    if (grid[ni] != 0 && vis[ni] == 0) { vis[ni] = 1; stack[sp++] = ni; }
                }
            }
            if (area < 12) continue;
            DiffBox bx = new DiffBox();
            bx.X = minx; bx.Y = miny; bx.W = maxx - minx + 1; bx.H = maxy - miny + 1; bx.Area = area;
            bx.MeanD = sumD / (double)area;
            int by = bestI / w, bxp = bestI - by * w;
            bx.RefHex = Hex(a[by * w1 + bxp]); bx.OurHex = Hex(b[by * w2 + bxp]);
            boxes.Add(bx);
        }
        boxes.Sort(delegate(DiffBox p, DiffBox q) {
            double sp = p.Area * p.MeanD, sq = q.Area * q.MeanD;
            if (sq > sp) return 1; if (sq < sp) return -1; return 0;
        });
        int nb = Math.Min(10, boxes.Count);
        m.Boxes = new DiffBox[nb];
        for (int k = 0; k < nb; k++) m.Boxes[k] = boxes[k];
        if (nb > 0) { m.BestX = boxes[0].X; m.BestY = boxes[0].Y; m.BestW = boxes[0].W; m.BestH = boxes[0].H; }
        else { m.BestX = 0; m.BestY = 0; m.BestW = 0; m.BestH = 0; }

        // 3-way diff: REF | OURS | 4x|dRGB|
        int[] three = new int[w * 3 * h];
        for (int y = 0; y < h; y++) {
            int ro = y * w * 3;
            for (int x = 0; x < w; x++) {
                int i = y * w + x;
                three[ro + x] = a[y * w1 + x];
                three[ro + w + x] = b[y * w2 + x];
                three[ro + 2 * w + x] = diffImg[i];
            }
        }
        SavePng(diffPath, w * 3, h, three);

        // 1:1 unscaled stacked crop: REF / OURS / 4x diff centered on top diff region
        int cropH = Math.Min(zoomH, h);
        int zy0 = 0;
        if (nb > 0) {
            int cy = m.BestY + m.BestH / 2;
            zy0 = cy - cropH / 2;
            if (zy0 < 0) zy0 = 0;
            if (zy0 > h - cropH) zy0 = h - cropH;
            if (m.BestY < 460 && (m.BestY + m.BestH) < 460) zy0 = 0;
        }
        int[] zoom = new int[w * (cropH * 3)];
        for (int yy = 0; yy < cropH; yy++) {
            int sy = zy0 + yy;
            int roZ = yy * w;
            int roM = (cropH + yy) * w;
            int roD = (2 * cropH + yy) * w;
            for (int x = 0; x < w; x++) {
                zoom[roZ + x] = a[sy * w1 + x];
                zoom[roM + x] = b[sy * w2 + x];
                zoom[roD + x] = diffImg[sy * w + x];
            }
        }
        SavePng(zoomPath, w, cropH * 3, zoom);
        return m;
    }
}
"@

Add-Type -TypeDefinition $cs -ReferencedAssemblies System.Drawing
[MockDiffNative]::SetProcessDpiAwarenessContext([IntPtr](-4)) | Out-Null

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$Ref = $RefDir
if (-not (Test-Path (Join-Path $Ref "0_processes.png"))) {
    $alt = Join-Path $RefDir "tm-blade-ref"
    if (Test-Path (Join-Path $alt "0_processes.png")) { $Ref = $alt }
}
if (-not (Test-Path (Join-Path $Ref "0_processes.png"))) {
    throw ("REF PNGs not found under " + $RefDir + " (looked in RefDir and RefDir\tm-blade-ref)")
}
if (-not (Test-Path $MockDir)) { throw ("Mock dir not found: " + $MockDir + " (run extract_exact_mocks.ps1 first)") }
if (-not (Test-Path $Exe)) { throw ("Replica exe not found: " + $Exe) }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

function Find-BgScript {
    $cands = New-List
    try { [void]$cands.Add((Join-Path (Split-Path ([System.IO.Path]::GetFullPath($RefDir)) -Parent) "tm-blade-golden\bg.ps1")) } catch { }
    [void]$cands.Add("C:\tmp\tm-blade-golden\bg.ps1")
    try { [void]$cands.Add((Join-Path $Ref "bg.ps1")) } catch { }
    try { [void]$cands.Add((Join-Path (Split-Path ([System.IO.Path]::GetFullPath($MockDir)) -Parent) "tm-blade-golden\bg.ps1")) } catch { }
    try { [void]$cands.Add((Join-Path $env:TEMP "opencode\tm-blade-golden\tm-blade-golden\bg.ps1")) } catch { }
    try { [void]$cands.Add((Join-Path $env:TEMP "opencode\tm-blade-golden\bg.ps1")) } catch { }
    try { [void]$cands.Add((Join-Path $env:TEMP "opencode\blade_assets\bg.ps1")) } catch { }
    [void]$cands.Add("C:\Users\Lukem\AppData\Local\Temp\opencode\tm-blade-golden\tm-blade-golden\bg.ps1")
    foreach ($c in $cands) { if ($c -ne "" -and (Test-Path $c)) { return $c } }
    return ""
}

function New-List { return ,(New-Object System.Collections.ArrayList) }

function Stop-Leftovers {
    Get-Process -Name "taskmgr-gui" -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    try { & taskkill.exe /F /IM taskmgr-gui.exe 2>$null | Out-Null } catch { }
    $left = @(Get-Process -Name "taskmgr-gui" -ErrorAction SilentlyContinue)
    if ($left.Count -gt 0) {
        try {
            & pwsh -NoProfile -Command "Get-Process -Name taskmgr-gui -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue" 2>$null | Out-Null
        } catch { }
    }
}

# Region rectangles (window-local physical pixels at 1.5x DPI) for each case
function Add-Region {
    param($names, $xs, $ys, $ws, $hs, [string]$n, [int]$x, [int]$y, [int]$w, [int]$h)
    [void]$names.Add($n); [void]$xs.Add($x); [void]$ys.Add($y); [void]$ws.Add($w); [void]$hs.Add($h)
}

function Get-CaseSetup([string]$name) {
    $sbs = ($name -eq "sbs_0_processes")
    $px = 109; $py = 30; $pw = 1804; $ph = 1352; $tab = 0; $sub = 0; $nav = 1
    if ($sbs) { $px = 89; $py = 40; $pw = 1224; $ph = 1322; $tab = 0; $sub = 0; $nav = 0 }
    if ($name -eq "1_perf_mem") { $tab = 1; $sub = 1 }
    if ($name -eq "2_app_history") { $tab = 2 }
    if ($name -eq "3_startup") { $tab = 3 }
    if ($name -eq "4_users") { $tab = 4 }
    if ($name -eq "5_details") { $tab = 5 }
    if ($name -eq "6_services") { $tab = 6 }
    return @{ px = $px; py = $py; pw = $pw; ph = $ph; tab = $tab; sub = $sub; nav = $nav }
}

function Get-CaseRegions([string]$name, [int]$W, [int]$H, [int]$tab) {
    $sbs = ($name -eq "sbs_0_processes")
    $px = 364; if ($sbs) { $px = 76 }
    $pw = $W - $px - 2
    $names = New-List; $xs = New-List; $ys = New-List; $ws = New-List; $hs = New-List
    # outer border (4 edges, merged as one region)
    Add-Region $names $xs $ys $ws $hs "outer_border" 0 0 $W 2
    Add-Region $names $xs $ys $ws $hs "outer_border" 0 ($H - 2) $W 2
    Add-Region $names $xs $ys $ws $hs "outer_border" 0 0 2 $H
    Add-Region $names $xs $ys $ws $hs "outer_border" ($W - 2) 0 2 $H
    Add-Region $names $xs $ys $ws $hs "titlebar" 0 0 $W 78
    if ($sbs) { Add-Region $names $xs $ys $ws $hs "search_box" 376 12 428 56 }
    else { Add-Region $names $xs $ys $ws $hs "search_box" 576 12 602 56 }
    Add-Region $names $xs $ys $ws $hs "caption_btns" ($W - 190) 0 190 54
    Add-Region $names $xs $ys $ws $hs "nav_rail" 0 78 $px ($H - 78)
    if ($sbs) { Add-Region $names $xs $ys $ws $hs "nav_pill" 6 142 62 66 }
    else { Add-Region $names $xs $ys $ws $hs "nav_pill" 6 142 352 66 }
    Add-Region $names $xs $ys $ws $hs "cmd_bar" $px 80 $pw 72
    $hdr = 80; $rowsTop = 234
    if ($tab -eq 1) { $hdr = 3; $rowsTop = 156 }
    elseif ($tab -eq 2) { $hdr = 145; $rowsTop = 300 }
    elseif ($tab -eq 3) { $hdr = 129; $rowsTop = 284 }
    elseif ($tab -eq 4) { $hdr = 80; $rowsTop = 234 }
    elseif ($tab -eq 5) { $hdr = 34; $rowsTop = 187 }
    elseif ($tab -eq 6) { $hdr = 37; $rowsTop = 190 }
    Add-Region $names $xs $ys $ws $hs "col_headers" $px 153 $pw $hdr
    Add-Region $names $xs $ys $ws $hs "body" $px $rowsTop $pw ($H - 3 - $rowsTop)
    if ($tab -ne 1) { Add-Region $names $xs $ys $ws $hs "scrollbar" ($W - 24) $rowsTop 18 ($H - 3 - $rowsTop) }
    if ($name -eq "1_perf_mem") {
        Add-Region $names $xs $ys $ws $hs "perf_sidebar" 368 156 314 ($H - 159)
        Add-Region $names $xs $ys $ws $hs "graph_box" 720 264 1047 646
        Add-Region $names $xs $ys $ws $hs "comp_bar" 719 971 1048 80
        Add-Region $names $xs $ys $ws $hs "kpi_specs" 700 1050 1090 ($H - 1053)
    }
    return @{ names = $names; xs = $xs; ys = $ys; ws = $ws; hs = $hs }
}

$caseNames = @("0_processes", "1_perf_mem", "2_app_history", "3_startup", "4_users", "5_details", "6_services", "sbs_0_processes")
if ($Only -ne "") {
    $want = @()
    foreach ($t in ($Only -split ',')) { $t2 = $t.Trim(); if ($t2 -ne "") { $want += $t2 } }
    $caseNames = @($caseNames | Where-Object { $want -contains $_ })
    if ($caseNames.Count -eq 0) { throw ("-Only filter matched no cases: " + $Only) }
}

$bgPath = Find-BgScript
$pwshExe = "pwsh"
$pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
if ($null -eq $pwshCmd) { $pwshExe = "powershell.exe" }

$bg = $null
$results = New-List
$summaryLines = New-List

try {
    Stop-Leftovers
    if ($bgPath -ne "") {
        try {
            $bg = Start-Process -FilePath $pwshExe -ArgumentList @("-NoProfile", "-WindowStyle", "Hidden", "-File", $bgPath) -PassThru
            for ($k = 0; $k -lt 80; $k++) {
                $bh = [MockDiffNative]::FindPid([uint32]$bg.Id)
                if ($bh -ne [IntPtr]::Zero) {
                    [MockDiffNative]::SetWindowPos($bh, [IntPtr]1, 0, 0, 0, 0, 0x0013) | Out-Null
                    break
                }
                Start-Sleep -Milliseconds 40
            }
            Start-Sleep -Milliseconds 350
        } catch {
            Write-Output ("WARN: failed to start bg.ps1: " + $_.Exception.Message)
        }
    } else {
        Write-Output "WARN: bg.ps1 not found - continuing without the dark backdrop"
    }

    foreach ($name in $caseNames) {
        $mockJson = Join-Path $MockDir ("mock_" + $name + ".json")
        $mockIcons = Join-Path $MockDir ("icons_" + $name)
        $refPng = Join-Path $Ref ($name + ".png")
        if (-not (Test-Path $mockJson)) { Write-Output ("SKIP " + $name + " (missing " + $mockJson + ")"); continue }
        if (-not (Test-Path $refPng)) { Write-Output ("SKIP " + $name + " (missing " + $refPng + ")"); continue }
        $meta = $null
        try {
            $meta = [System.IO.File]::ReadAllText($mockJson, [System.Text.Encoding]::ASCII) | ConvertFrom-Json
        } catch {
            Write-Output ("SKIP " + $name + " (bad mock json: " + $_.Exception.Message + ")"); continue
        }
        $setup = Get-CaseSetup $name
        $px = $setup.px; $py = $setup.py; $pw = $setup.pw; $ph = $setup.ph

        Stop-Leftovers
        Start-Sleep -Milliseconds 60

        $env:TASKMGR_ALLOW_MULTI = "1"
        $env:TASKMGR_NO_PERSIST = "1"
        $env:TASKMGR_MOCK_JSON = $mockJson
        $env:TASKMGR_MOCK_ICONS = $mockIcons
        $env:TASKMGR_POS = ([string]$px + "," + [string]$py)
        $env:TASKMGR_SIZE = ([string]$pw + "x" + [string]$ph)
        $env:TASKMGR_TAB = [string]$setup.tab
        $env:TASKMGR_SUB = [string]$setup.sub
        $env:TASKMGR_NAV = [string]$setup.nav

        $proc = $null
        $ok = $false
        try {
            $proc = Start-Process -FilePath $Exe -PassThru
            $hw = [IntPtr]::Zero
            for ($k = 0; $k -lt 250; $k++) {
                $hw = [MockDiffNative]::FindPid([uint32]$proc.Id)
                if ($hw -ne [IntPtr]::Zero) { break }
                Start-Sleep -Milliseconds 20
            }
            if ($hw -eq [IntPtr]::Zero) {
                Write-Output ("FAIL " + $name + ": window did not become visible")
            } else {
                [MockDiffNative]::ShowWindow($hw, 5) | Out-Null
                [MockDiffNative]::SetWindowPos($hw, [IntPtr](-1), $px, $py, $pw, $ph, 0x0040) | Out-Null
                Start-Sleep -Milliseconds 90
                [MockDiffNative]::SetForegroundWindow($hw) | Out-Null
                # click neutral titlebar pixel so Windows activates warm live Mica (#241F1B)
                [MockDiffNative]::Click(($px + 280), ($py + 20))
                Start-Sleep -Milliseconds 120
                [MockDiffNative]::SetForegroundWindow($hw) | Out-Null
                # ensure topmost again after activation click
                [MockDiffNative]::SetWindowPos($hw, [IntPtr](-1), $px, $py, $pw, $ph, 0x0040) | Out-Null

                $hx = -100; $hy = -100
                if ($meta.PSObject.Properties.Name -contains "hover_x") { $hx = [int]$meta.hover_x }
                if ($meta.PSObject.Properties.Name -contains "hover_y") { $hy = [int]$meta.hover_y }
                if ($hx -ge 0 -and $hy -ge 0) {
                    [MockDiffNative]::MoveTo([int]($px + $hx * 1.5), [int]($py + $hy * 1.5))
                } else {
                    [MockDiffNative]::MoveTo(0, 0)
                }
                Start-Sleep -Milliseconds 750

                $oursPath = Join-Path $OutDir ("ours_mock_" + $name + ".png")
                [MockDiffNative]::Grab($px, $py, $pw, $ph, $oursPath)
                Start-Sleep -Milliseconds 40

                $reg = Get-CaseRegions $name $pw $ph $setup.tab
                $diffPath = Join-Path $OutDir ("diff_mock_" + $name + ".png")
                $zoomPath = Join-Path $OutDir ("zoom_mock_" + $name + ".png")
                $chromeTop = 234
                if ($setup.tab -eq 1) { $chromeTop = 156 }
                elseif ($setup.tab -eq 2) { $chromeTop = 300 }
                elseif ($setup.tab -eq 3) { $chromeTop = 284 }
                elseif ($setup.tab -eq 5) { $chromeTop = 187 }
                elseif ($setup.tab -eq 6) { $chromeTop = 190 }
                $panelX = 364
                if ($name -eq "sbs_0_processes") { $panelX = 76 }
                $res = [MockDiffEngine]::Compare($refPng, $oursPath, $diffPath, $zoomPath,
                    [string[]]$reg.names, [int[]]$reg.xs, [int[]]$reg.ys, [int[]]$reg.ws, [int[]]$reg.hs,
                    $chromeTop, $panelX, 460)

                Write-Output ("=== MOCK DIFF " + $name + "  " + $pw + "x" + $ph)
                Write-Output ("  full   MAE={0,6:F2}  chromeMAE={1,6:F2}  exact0={2,5:F1}%  within2={3,5:F1}%  within4={4,5:F1}%  within8={5,5:F1}%" -f $res.Mae, $res.ChromeMae, $res.Exact0, $res.Within2, $res.Within4, $res.Within8)
                $regOut = [ordered]@{}
                for ($ri = 0; $ri -lt $res.RegionNames.Length; $ri++) {
                    $rn = $res.RegionNames[$ri]
                    Write-Output ("  {0,-14} MAE={1,6:F2}  exact0={2,5:F1}%" -f $rn, $res.RegionMae[$ri], $res.RegionExact[$ri])
                    $regOut[$rn] = [ordered]@{ mae = [Math]::Round($res.RegionMae[$ri], 3); exact0_pct = [Math]::Round($res.RegionExact[$ri], 2) }
                }
                $boxesOut = New-List
                Write-Output "  top diffs (max|d|>16, area>=12, sorted by area*meanD):"
                for ($bi = 0; $bi -lt $res.Boxes.Length; $bi++) {
                    $bx = $res.Boxes[$bi]
                    Write-Output ("    {0,2}) x={1,4} y={2,4} {3,3}x{4,3} area={5,5} meanD={6,5:F1}  {7}->{8}" -f ($bi + 1), $bx.X, $bx.Y, $bx.W, $bx.H, $bx.Area, $bx.MeanD, $bx.RefHex, $bx.OurHex)
                    [void]$boxesOut.Add([ordered]@{ x = $bx.X; y = $bx.Y; w = $bx.W; h = $bx.H; area = $bx.Area; mean_delta = [Math]::Round($bx.MeanD, 2); ref = $bx.RefHex; our = $bx.OurHex })
                }
                if ($res.Boxes.Length -eq 0) { Write-Output "    (none)" }
                [void]$summaryLines.Add(("DIFF {0,-16} MAE={1,7:F2}  chromeMAE={2,6:F2}  exact0={3,5:F1}%  within2={4,5:F1}%  within4={5,5:F1}%  within8={6,5:F1}%  boxes={7}" -f $name, $res.Mae, $res.ChromeMae, $res.Exact0, $res.Within2, $res.Within4, $res.Within8, $res.Boxes.Length))
                [void]$results.Add([ordered]@{
                    name = $name; width = $pw; height = $ph; tab = $setup.tab; sub = $setup.sub; nav = $setup.nav;
                    mae = [Math]::Round($res.Mae, 4); chrome_mae = [Math]::Round($res.ChromeMae, 4);
                    exact0_pct = [Math]::Round($res.Exact0, 3); within2_pct = [Math]::Round($res.Within2, 3);
                    within4_pct = [Math]::Round($res.Within4, 3); within8_pct = [Math]::Round($res.Within8, 3);
                    regions = $regOut; top_diffs = $boxesOut;
                    ours = $oursPath; diff = $diffPath; zoom = $zoomPath
                })
                $ok = $true
            }
        } catch {
            Write-Output ("FAIL " + $name + ": " + $_.Exception.Message)
        } finally {
            if ($proc -ne $null) { try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { } }
            Start-Sleep -Milliseconds 60
        }
        if (-not $ok) {
            [void]$results.Add([ordered]@{ name = $name; width = $pw; height = $ph; tab = $setup.tab; sub = $setup.sub; nav = $setup.nav; error = "capture_failed" })
            [void]$summaryLines.Add(("DIFF {0,-16} FAILED" -f $name))
        }
    }
} finally {
    if ($bg -ne $null) { try { if (-not $bg.HasExited) { Stop-Process -Id $bg.Id -Force -ErrorAction SilentlyContinue } } catch { } }
    Get-Process -Name "taskmgr-gui" -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
    Remove-Item Env:TASKMGR_ALLOW_MULTI, Env:TASKMGR_NO_PERSIST, Env:TASKMGR_MOCK_JSON, Env:TASKMGR_MOCK_ICONS, Env:TASKMGR_POS, Env:TASKMGR_SIZE, Env:TASKMGR_TAB, Env:TASKMGR_SUB, Env:TASKMGR_NAV -ErrorAction SilentlyContinue
}

$jsonOut = [ordered]@{
    generated = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss");
    exe = $Exe; ref_dir = $Ref; mock_dir = $MockDir;
    cases = $results
}
$jsonPath = Join-Path $OutDir "mock_diff.json"
[System.IO.File]::WriteAllText($jsonPath, ($jsonOut | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

Write-Output ""
Write-Output "==== SAME-DATA MOCK DIFF SUMMARY (REF vs OURS, identical mock snapshot) ===="
foreach ($ln in $summaryLines) { Write-Output $ln }
Write-Output ("mock_diff.json -> " + $jsonPath)