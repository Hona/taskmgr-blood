param(
    [Parameter(Mandatory = $true)][string]$DeskPng,
    [Parameter(Mandatory = $true)][string]$RawRaceMp4,
    [Parameter(Mandatory = $true)][string]$OutMp4,
    [string]$FontDir = '',
    [double]$TotalDur = 5.0,
    [double]$LaunchDelaySec = 0.25,
    [int]$Fps = 30,
    [string]$Ffmpeg = 'ffmpeg'
)

# make_race_clip.ps1 - 2560x1440 pure-monochrome cold-launch intro + synchronized real boot.
# 0.00..1.50 s: real desktop + taskbar, two Task Manager shortcut icons, two Windows 11
#               cursors gliding along a human minimum-jerk curve (10u^3 - 15u^4 + 6u^5),
#               hovering, and double-clicking together at t=1.50 s (click 1 @ 1.30 s, click 2 @ 1.50 s).
# 1.50..5.00 s: real captured raw_01.mp4 boot aligned to the exact Start-Process launch frame,
#               with live monochrome millisecond counters in the top bar that freeze on first paint.
# Pure ASCII source, Windows PowerShell 5.1 compatible.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
if ([string]::IsNullOrWhiteSpace($FontDir)) { $FontDir = Join-Path $PSScriptRoot 'fonts' }

$tmpFrames = Join-Path (Split-Path -Parent $OutMp4) 'race_raw_frames'
if (Test-Path -LiteralPath $tmpFrames) { Remove-Item -Recurse -Force -LiteralPath $tmpFrames }
New-Item -ItemType Directory -Force -Path $tmpFrames | Out-Null

# Extract raw_01.mp4 frames as fast BMPs (or PNGs) for exact frame-aligned compositing
$ffEx = Start-Process -FilePath $Ffmpeg -ArgumentList @('-y','-nostats','-loglevel','error','-i',$RawRaceMp4,(Join-Path $tmpFrames 'r_%04d.png')) -WindowStyle Hidden -PassThru
$ffEx.WaitForExit()
if ($ffEx.ExitCode -ne 0) { throw 'ffmpeg failed extracting raw_01 frames' }

$Dot = [string][char]0x00B7

if (-not ('RaceClipBuilder' -as [type])) {
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.IO;
using System.Drawing;
using System.Drawing.Text;
using System.Drawing.Imaging;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Diagnostics;

public static class RaceClipBuilder {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern uint ExtractIconEx(string lpszFile, int nIconIndex, IntPtr[] phiconLarge, IntPtr[] phiconSmall, uint nIcons);
    [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);

    static Bitmap LoadTaskmgrIcon() {
        try {
            var lg = new IntPtr[1];
            if (ExtractIconEx(@"C:\Windows\System32\Taskmgr.exe", 0, lg, null, 1) > 0 && lg[0] != IntPtr.Zero) {
                try {
                    using (var ic = Icon.FromHandle(lg[0])) {
                        var b = new Bitmap(64, 64, PixelFormat.Format32bppArgb);
                        b.SetResolution(96, 96);
                        using (var g = Graphics.FromImage(b)) {
                            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                            g.SmoothingMode = SmoothingMode.AntiAlias;
                            g.Clear(Color.Transparent);
                            g.DrawIcon(ic, new Rectangle(0, 0, 64, 64));
                        }
                        return b;
                    }
                } finally { DestroyIcon(lg[0]); }
            }
        } catch {}
        var fb = new Bitmap(64, 64, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(fb)) {
            g.Clear(Color.FromArgb(255, 250, 250, 250));
        }
        return fb;
    }

    static FontFamily PickFamily(PrivateFontCollection pfc, string needle, string exact, string fallback) {
        if (exact != null) foreach (var ff in pfc.Families) if (ff.Name.Equals(exact, StringComparison.OrdinalIgnoreCase)) return ff;
        if (needle != null) foreach (var ff in pfc.Families) if (ff.Name.IndexOf(needle, StringComparison.OrdinalIgnoreCase) >= 0) return ff;
        return new FontFamily(fallback);
    }

    static int PanelBrightDiffCount(Bitmap frame, Bitmap baseBmp, int x0, int y0, int w, int h) {
        int cnt = 0;
        var bd1 = frame.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        var bd2 = baseBmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        try {
            byte[] b1 = new byte[bd1.Stride * h];
            byte[] b2 = new byte[bd2.Stride * h];
            Marshal.Copy(bd1.Scan0, b1, 0, b1.Length);
            Marshal.Copy(bd2.Scan0, b2, 0, b2.Length);
            for (int y = 90; y < h - 30; y += 6) {
                int r1 = y * bd1.Stride, r2 = y * bd2.Stride;
                for (int x = 30; x < w - 30; x += 6) {
                    int q = x * 3;
                    int m = Math.Max(b1[r1+q], Math.Max(b1[r1+q+1], b1[r1+q+2]));
                    if (m > 110 && m < 252) {
                        int d = Math.Abs(b1[r1+q]-b2[r2+q]) + Math.Abs(b1[r1+q+1]-b2[r2+q+1]) + Math.Abs(b1[r1+q+2]-b2[r2+q+2]);
                        if (d > 60) cnt++;
                    }
                }
            }
        } finally {
            frame.UnlockBits(bd1);
            baseBmp.UnlockBits(bd2);
        }
        return cnt;
    }

    static float PanelDiffFromBase(Bitmap frame, Bitmap baseBmp, int x0, int y0, int w, int h) {
        long sum = 0; int n = 0;
        var bd1 = frame.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        var bd2 = baseBmp.LockBits(new Rectangle(x0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        try {
            byte[] b1 = new byte[bd1.Stride * h];
            byte[] b2 = new byte[bd2.Stride * h];
            Marshal.Copy(bd1.Scan0, b1, 0, b1.Length);
            Marshal.Copy(bd2.Scan0, b2, 0, b2.Length);
            for (int y = 20; y < h - 20; y += 12) {
                int r1 = y * bd1.Stride, r2 = y * bd2.Stride;
                for (int x = 20; x < w - 20; x += 12) {
                    int q = x * 3;
                    int d = Math.Abs(b1[r1+q] - b2[r2+q]) + Math.Abs(b1[r1+q+1] - b2[r2+q+1]) + Math.Abs(b1[r1+q+2] - b2[r2+q+2]);
                    sum += d; n++;
                }
            }
        } finally {
            frame.UnlockBits(bd1);
            baseBmp.UnlockBits(bd2);
        }
        return n > 0 ? (float)(sum / (3.0 * n)) : 0f;
    }

    static GraphicsPath RoundRect(float x, float y, float w, float h, float r) {
        var p = new GraphicsPath();
        float d = r * 2f;
        p.AddArc(x, y, d, d, 180, 90);
        p.AddArc(x + w - d, y, d, d, 270, 90);
        p.AddArc(x + w - d, y + h - d, d, d, 0, 90);
        p.AddArc(x, y + h - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    static void DrawCursor(Graphics g, float x, float y, float scale, float alpha) {
        if (alpha <= 0.01f) return;
        int a = Math.Min(255, Math.Max(0, (int)(alpha * 255f)));
        int ashd = Math.Min(110, Math.Max(0, (int)(alpha * 95f)));
        // Crisp Windows 11 arrow cursor polygon (tip at 0,0)
        PointF[] pts = new PointF[] {
            new PointF(0f, 0f),
            new PointF(0f, 27f),
            new PointF(6.2f, 21.4f),
            new PointF(10.6f, 30.8f),
            new PointF(14.8f, 28.8f),
            new PointF(10.4f, 19.5f),
            new PointF(18.6f, 19.5f)
        };
        PointF[] spts = new PointF[pts.Length];
        PointF[] shpts = new PointF[pts.Length];
        for (int i = 0; i < pts.Length; i++) {
            spts[i] = new PointF(x + pts[i].X * scale, y + pts[i].Y * scale);
            shpts[i] = new PointF(spts[i].X + 2.0f, spts[i].Y + 3.0f);
        }
        using (var bSh = new SolidBrush(Color.FromArgb(ashd, 0, 0, 0)))
        using (var bFill = new SolidBrush(Color.FromArgb(a, 250, 250, 250)))
        using (var pOut = new Pen(Color.FromArgb(a, 14, 14, 14), 2.0f)) {
            pOut.LineJoin = LineJoin.Round;
            g.FillPolygon(bSh, shpts);
            g.FillPolygon(bFill, spts);
            g.DrawPolygon(pOut, spts);
        }
    }

    static void DrawDesktopIcon(Graphics g, Bitmap icon, Font fLbl, float cx, float cy, float hover, float press, StringFormat sf) {
        if (hover > 0.01f) {
            int ha = (int)(hover * 34f);
            int ba = (int)(hover * 58f);
            using (var gp = RoundRect(cx - 58f, cy - 52f, 116f, 116f, 8f))
            using (var bh = new SolidBrush(Color.FromArgb(ha, 255, 255, 255)))
            using (var ph = new Pen(Color.FromArgb(ba, 255, 255, 255), 1.2f)) {
                g.FillPath(bh, gp);
                g.DrawPath(ph, gp);
            }
        }
        float sc = 1.0f - press * 0.08f;
        float isz = 64f * sc;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.DrawImage(icon, cx - isz * 0.5f, cy - 36f + (64f - isz) * 0.5f, isz, isz);
        string lbl = "Task Manager";
        SizeF sz = g.MeasureString(lbl, fLbl, 1000, sf);
        float lx = cx - sz.Width * 0.5f;
        float ly = cy + 36f;
        using (var bSh = new SolidBrush(Color.FromArgb(200, 0, 0, 0)))
        using (var bTx = new SolidBrush(Color.FromArgb(250, 250, 250))) {
            g.DrawString(lbl, fLbl, bSh, lx + 1f, ly + 2f, sf);
            g.DrawString(lbl, fLbl, bTx, lx, ly, sf);
        }
    }

    static void DrawRipple(Graphics g, float cx, float cy, float progress, float maxR, int peakAlpha) {
        if (progress <= 0f || progress >= 1f) return;
        float ease = 1f - (1f - progress) * (1f - progress) * (1f - progress);
        float r = 10f + ease * maxR;
        int a = Math.Max(0, (int)(peakAlpha * (1f - ease)));
        if (a <= 0) return;
        using (var p = new Pen(Color.FromArgb(a, 250, 250, 250), 2.2f)) {
            g.DrawEllipse(p, cx - r, cy - r, r * 2f, r * 2f);
        }
    }

    static float DrawTracked(Graphics g, string text, Font font, Brush brush, float x, float y, float trackPx, StringFormat sf) {
        float cx = x;
        for (int i = 0; i < text.Length; i++) {
            string ch = text.Substring(i, 1);
            g.DrawString(ch, font, brush, cx, y, sf);
            cx += g.MeasureString(ch, font, 10000, sf).Width + (i < text.Length - 1 ? trackPx : 0f);
        }
        return cx - x;
    }

    static float MeasureTracked(Graphics g, string text, Font font, float trackPx, StringFormat sf) {
        float w = 0f;
        for (int i = 0; i < text.Length; i++) {
            w += g.MeasureString(text.Substring(i, 1), font, 10000, sf).Width + (i < text.Length - 1 ? trackPx : 0f);
        }
        return w;
    }

    public static string Build(string deskPng, string rawFramesDir, string outMp4, string fontDir, string dot, double totalDur, double launchDelaySec, int fps, string ffmpegExe) {
        const int W = 2560, H = 1440;
        const int SX = 80, BX = 1296, TY = 76, WW = 1200, WH = 1304;
        string[] rawFiles = Directory.GetFiles(rawFramesDir, "r_*.png");
        Array.Sort(rawFiles, StringComparer.Ordinal);
        if (rawFiles.Length < 15) throw new Exception("Too few raw race frames: " + rawFiles.Length);

        using (var pfc = new PrivateFontCollection())
        using (var desk = new Bitmap(deskPng))
        using (var baseRaw = new Bitmap(rawFiles[0]))
        using (var icon = LoadTaskmgrIcon()) {
            desk.SetResolution(96, 96);
            baseRaw.SetResolution(96, 96);
            if (!string.IsNullOrEmpty(fontDir)) {
                foreach (var fn in new string[] { "Inter-Regular.ttf", "Inter-Medium.ttf", "Inter-SemiBold.ttf" }) {
                    string p = Path.Combine(fontDir, fn);
                    if (File.Exists(p)) pfc.AddFontFile(p);
                }
            }
            FontFamily ffReg = PickFamily(pfc, null, "Inter", "Segoe UI");
            FontFamily ffMed = PickFamily(pfc, "Medium", null, "Segoe UI");
            FontFamily ffSemi = PickFamily(pfc, "SemiBold", null, "Segoe UI");

            int fLaunch = Math.Max(0, Math.Min(rawFiles.Length - 1, (int)Math.Round(launchDelaySec * fps)));
            // Auto-detect first frame where each window actually appears & stays visible (diff > 5.0 vs baseRaw)
            int fBlood = rawFiles.Length - 1, fStock = rawFiles.Length - 1;
            for (int i = fLaunch; i < rawFiles.Length; i++) {
                using (var rf = new Bitmap(rawFiles[i])) {
                    if (fBlood == rawFiles.Length - 1 && PanelBrightDiffCount(rf, baseRaw, BX, TY, WW, WH) >= 80) {
                        // Confirm next frame also visible (prevents any stray 1-frame flash!)
                        if (i + 1 >= rawFiles.Length) fBlood = i;
                        else using (var rf2 = new Bitmap(rawFiles[i + 1])) if (PanelDiffFromBase(rf2, baseRaw, BX, TY, WW, WH) > 5.0f) fBlood = i;
                    }
                    if (fStock == rawFiles.Length - 1 && PanelDiffFromBase(rf, baseRaw, SX, TY, WW, WH) > 5.0f) {
                        if (i + 1 >= rawFiles.Length) fStock = i;
                        else using (var rf2 = new Bitmap(rawFiles[i + 1])) if (PanelDiffFromBase(rf2, baseRaw, SX, TY, WW, WH) > 5.0f) fStock = i;
                    }
                }
                if (fBlood < rawFiles.Length - 1 && fStock < rawFiles.Length - 1) break;
            }
            // Clamp if Blood appeared slightly before fLaunch due to gdigrab startup offset
            if (fBlood < fLaunch) fLaunch = Math.Max(0, fBlood - 3);
            int bloodMs = Math.Max(33, (int)Math.Round((fBlood - fLaunch) * 1000.0 / fps));
            int stockMs = Math.Max(bloodMs + 33, (int)Math.Round((fStock - fLaunch) * 1000.0 / fps));

            int totalFrames = (int)Math.Round(totalDur * fps);
            const int F_MOVE_START = 6;
            const int F_MOVE_END = 35;
            const int F_CLICK1 = 39;
            const int F_CLICK2 = 45; // t = 1.50 s -> launch!

            float lIconX = SX + WW * 0.5f, lIconY = TY + WH * 0.46f;
            float rIconX = BX + WW * 0.5f, rIconY = TY + WH * 0.46f;

            string rawBgr = Path.Combine(rawFramesDir, "race_stream.bgr");
            var stdin = new FileStream(rawBgr, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20);

            var sf = (StringFormat)StringFormat.GenericTypographic.Clone();
            sf.FormatFlags |= StringFormatFlags.NoWrap | StringFormatFlags.MeasureTrailingSpaces;

            byte[] frameBuf = new byte[W * H * 3];
            using (var canvas = new Bitmap(W, H, PixelFormat.Format24bppRgb))
            using (var g = Graphics.FromImage(canvas))
            using (var fLbl = new Font(ffReg, 20f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fSide = new Font(ffReg, 24f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fSideB = new Font(ffMed, 24f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fMid = new Font(ffMed, 26f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var fHint = new Font(ffReg, 22f, FontStyle.Regular, GraphicsUnit.Pixel))
            using (var bWhite = new SolidBrush(Color.FromArgb(250, 250, 250)))
            using (var bMuted = new SolidBrush(Color.FromArgb(182, 182, 182)))
            using (var bLight = new SolidBrush(Color.FromArgb(215, 215, 215))) {
                canvas.SetResolution(96, 96);
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
                g.PixelOffsetMode = PixelOffsetMode.HighQuality;

                for (int f = 0; f < totalFrames; f++) {
                    g.DrawImage(desk, 0, 0, W, H);

                    // Subtle human minimum-jerk cursor trajectory (same relative vector on both sides)
                    float dx, dy;
                    if (f <= F_MOVE_START) { dx = -210f; dy = 240f; }
                    else if (f >= F_MOVE_END) { dx = 4f; dy = -8f; }
                    else {
                        float u = (float)(f - F_MOVE_START) / (float)(F_MOVE_END - F_MOVE_START);
                        float s = u * u * u * (10f - 15f * u + 6f * u * u);
                        float arc = (float)Math.Sin(Math.PI * u) * 38f;
                        dx = -210f + (4f - (-210f)) * s + arc;
                        dy = 240f + (-8f - 240f) * s - arc * 0.25f;
                    }
                    float hover = (f < 32) ? 0f : (f >= 36 ? 1f : (f - 32f) / 4f);
                    float press = 0f;
                    if (f >= F_CLICK1 && f <= F_CLICK1 + 2) press = 1f - Math.Abs(f - (F_CLICK1 + 1)) * 0.5f;
                    if (f >= F_CLICK2 && f <= F_CLICK2 + 2) press = 1.2f - Math.Abs(f - (F_CLICK2 + 1)) * 0.6f;

                    bool postClick = (f >= F_CLICK2);
                    int fRaw = fLaunch + (f - F_CLICK2);
                    if (fRaw >= rawFiles.Length) fRaw = rawFiles.Length - 1;
                    bool showBlood = postClick && (fRaw >= fBlood);
                    bool showStock = postClick && (fRaw >= fStock);

                    Bitmap rawBmp = (showBlood || showStock) ? new Bitmap(rawFiles[fRaw]) : null;
                    try {
                        if (rawBmp != null) rawBmp.SetResolution(96, 96);
                        // Left (Windows 11)
                        if (showStock) {
                            using (var clip = RoundRect(SX, TY, WW, WH, 10f)) {
                                g.SetClip(clip);
                                g.DrawImage(rawBmp, new Rectangle(SX, TY, WW, WH), new Rectangle(SX, TY, WW, WH), GraphicsUnit.Pixel);
                                g.ResetClip();
                            }
                        } else {
                            DrawDesktopIcon(g, icon, fLbl, lIconX, lIconY, hover, press, sf);
                            DrawRipple(g, lIconX + dx, lIconY + dy, (f - F_CLICK1) / 10f, 44f, 150);
                            DrawRipple(g, lIconX + dx, lIconY + dy, (f - F_CLICK2) / 14f, 68f, 220);
                            DrawCursor(g, lIconX + dx, lIconY + dy, 1.35f, 1.0f);
                        }
                        // Right (Blood)
                        if (showBlood) {
                            using (var clip = RoundRect(BX, TY, WW, WH, 10f)) {
                                g.SetClip(clip);
                                g.DrawImage(rawBmp, new Rectangle(BX, TY, WW, WH), new Rectangle(BX, TY, WW, WH), GraphicsUnit.Pixel);
                                g.ResetClip();
                            }
                        } else {
                            DrawDesktopIcon(g, icon, fLbl, rIconX, rIconY, hover, press, sf);
                            DrawRipple(g, rIconX + dx, rIconY + dy, (f - F_CLICK1) / 10f, 44f, 150);
                            DrawRipple(g, rIconX + dx, rIconY + dy, (f - F_CLICK2) / 14f, 68f, 220);
                            DrawCursor(g, rIconX + dx, rIconY + dy, 1.35f, 1.0f);
                        }
                    } finally {
                        if (rawBmp != null) rawBmp.Dispose();
                    }

                    // Subtle top scrim for pure monochrome Inter header
                    using (var scrim = new LinearGradientBrush(new Point(0, 0), new Point(0, 88), Color.FromArgb(205, 10, 10, 10), Color.FromArgb(0, 10, 10, 10))) {
                        g.FillRectangle(scrim, 0, 0, W, 88);
                    }
                    float sideY = (TY - 24f * 1.15f) * 0.5f;
                    float midY = (TY - 26f * 1.15f) * 0.5f;

                    // Left label + live timer
                    float lw = DrawTracked(g, "Windows 11", fSide, bMuted, SX, sideY, -0.3f, sf);
                    if (postClick) {
                        int curMs = (int)Math.Round((f - F_CLICK2) * 1000.0 / fps);
                        int dispMs = showStock ? stockMs : curMs;
                        string ts = "  " + dot + "  " + dispMs + " ms";
                        DrawTracked(g, ts, showStock ? fSideB : fSide, showStock ? bLight : bMuted, SX + lw, sideY, -0.2f, sf);
                    }

                    // Right label + live timer
                    if (postClick) {
                        int curMs = (int)Math.Round((f - F_CLICK2) * 1000.0 / fps);
                        int dispMs = showBlood ? bloodMs : curMs;
                        string ts = dispMs + " ms  " + dot + "  ";
                        float bw = MeasureTracked(g, "Blood", fSideB, -0.3f, sf);
                        float tw = MeasureTracked(g, ts, fSideB, -0.2f, sf);
                        DrawTracked(g, ts, fSideB, bWhite, BX + WW - bw - tw, sideY, -0.2f, sf);
                        DrawTracked(g, "Blood", fSideB, bWhite, BX + WW - bw, sideY, -0.3f, sf);
                    } else {
                        float bw = MeasureTracked(g, "Blood", fSideB, -0.3f, sf);
                        DrawTracked(g, "Blood", fSideB, bWhite, BX + WW - bw, sideY, -0.3f, sf);
                    }

                    // Center title
                    string mid = "Cold launch";
                    float mw = MeasureTracked(g, mid, fMid, -0.5f, sf);
                    DrawTracked(g, mid, fMid, bWhite, (W - mw) * 0.5f, midY, -0.5f, sf);

                    // Quiet preamble hint fading out smoothly on launch
                    if (f < F_CLICK2 + 10) {
                        float ha = (f < F_CLICK2) ? 1.0f : (1.0f - (f - F_CLICK2) / 10f);
                        if (f < 8) ha = f / 8f;
                        int a = Math.Max(0, Math.Min(200, (int)(ha * 200f)));
                        string hint = "Double-clicking both at the same time";
                        float hw = MeasureTracked(g, hint, fHint, -0.3f, sf);
                        using (var bsc = new LinearGradientBrush(new Point(0, H - 78), new Point(0, H), Color.FromArgb(0, 10, 10, 10), Color.FromArgb((int)(ha * 160f), 10, 10, 10))) {
                            g.FillRectangle(bsc, 0, H - 78, W, 78);
                        }
                        using (var bh = new SolidBrush(Color.FromArgb(a, 225, 225, 225))) {
                            DrawTracked(g, hint, fHint, bh, (W - hw) * 0.5f, H - 46f, -0.3f, sf);
                        }
                    }

                    var bd = canvas.LockBits(new Rectangle(0, 0, W, H), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                    Marshal.Copy(bd.Scan0, frameBuf, 0, frameBuf.Length);
                    canvas.UnlockBits(bd);
                    stdin.Write(frameBuf, 0, frameBuf.Length);
                }
            }
            stdin.Flush();
            stdin.Dispose();
            var psi = new ProcessStartInfo();
            psi.FileName = ffmpegExe;
            psi.Arguments = string.Format(
                "-y -nostats -loglevel error -f rawvideo -pix_fmt bgr24 -s {0}x{1} -r {2} -i \"{3}\" -an -c:v libx264 -preset veryfast -crf 16 -pix_fmt yuv420p -video_track_timescale 15360 -movflags +faststart \"{4}\"",
                W, H, fps, rawBgr, outMp4
            );
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            var ff = Process.Start(psi);
            ff.WaitForExit();
            try { File.Delete(rawBgr); } catch {}
            if (ff.ExitCode != 0) throw new Exception("ffmpeg encode failed for race clip");
            return string.Format("RACE_CLIP_OK frames={0} fLaunch={1} fBlood={2}({3}ms) fStock={4}({5}ms)", totalFrames, fLaunch, fBlood, bloodMs, fStock, stockMs);
        }
    }
}
"@
}

$msg = [RaceClipBuilder]::Build($DeskPng, $tmpFrames, $OutMp4, $FontDir, $Dot, $TotalDur, $LaunchDelaySec, $Fps, $Ffmpeg)
Remove-Item -Recurse -Force -LiteralPath $tmpFrames -ErrorAction SilentlyContinue
Write-Output $msg