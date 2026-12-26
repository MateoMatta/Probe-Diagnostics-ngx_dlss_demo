# Harness.CompareLib.ps1 - runs one row of the upscaler comparison (E1.14f) and measures pictures. Dot-sourced by
# Harness.Compare.ps1 (-CompareOnly) and by the comparison script kept outside the repository. A row is drawn by the game
# (the bench's own dump of the moving frames) or is spatial (the scene bench held at the frame, copied from the screen).
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Collections.Generic;
public static class Cmp
{
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int x, y; }
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr w, out Rect r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr w, ref Point p);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr w, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    public static string Capture(IntPtr window, string path)
    {
        Rect r;
        if (!GetClientRect(window, out r) || r.right <= 0 || r.bottom <= 0) return "";
        var at = new Point();
        ClientToScreen(window, ref at);
        SetWindowPos(window, (IntPtr)(-1), 0, 0, 0, 0, 0x13);
        System.Threading.Thread.Sleep(100);
        using (var bitmap = new Bitmap(r.right, r.bottom, PixelFormat.Format32bppRgb))
        {
            using (var g = Graphics.FromImage(bitmap)) g.CopyFromScreen(at.x, at.y, 0, 0, bitmap.Size);
            SetWindowPos(window, (IntPtr)(-2), 0, 0, 0, 0, 0x13);
            bitmap.Save(path, ImageFormat.Png);
        }
        return r.right + "x" + r.bottom;
    }
    public static void Gzip(string source, string target)
    {
        using (var i = File.OpenRead(source))
        using (var o = File.Create(target))
        using (var z = new GZipStream(o, CompressionLevel.Fastest)) i.CopyTo(z);
    }
    public static byte[] Unzip(string path)
    {
        using (var i = File.OpenRead(path))
        using (var z = new GZipStream(i, CompressionMode.Decompress))
        using (var m = new MemoryStream()) { z.CopyTo(m); return m.ToArray(); }
    }
    // Pictures: 3 bytes per pixel, B G R, rows top to bottom.
    public static byte[] Load(string path, out int w, out int h)
    {
        using (var source = new Bitmap(path))
        {
            w = source.Width; h = source.Height;
            var data = source.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
            var pixels = new byte[w * h * 3];
            for (int y = 0; y < h; y++) Marshal.Copy(data.Scan0 + y * data.Stride, pixels, y * w * 3, w * 3);
            source.UnlockBits(data);
            return pixels;
        }
    }
    public static void Save(string path, byte[] p, int w, int h)
    {
        using (var bitmap = new Bitmap(w, h, PixelFormat.Format24bppRgb))
        {
            var data = bitmap.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
            for (int y = 0; y < h; y++) Marshal.Copy(p, y * w * 3, data.Scan0 + y * data.Stride, w * 3);
            bitmap.UnlockBits(data);
            bitmap.Save(path, ImageFormat.Png);
        }
    }
    // A dumped colour layer (4 bytes per pixel) to a picture; factor 2 = box filter in linear light.
    public static void FromRaw(string rawGz, int w, int h, bool bgra, int factor, string png)
    {
        var raw = Unzip(rawGz);
        if (raw.Length != w * h * 4) throw new InvalidDataException(rawGz + ": " + raw.Length + " bytes");
        var linear = new double[256];
        for (int i = 0; i < 256; i++) { double v = i / 255.0; linear[i] = v <= 0.04045 ? v / 12.92 : Math.Pow((v + 0.055) / 1.055, 2.4); }
        var back = new byte[65536];
        for (int i = 0; i < 65536; i++) { double v = i / 65535.0; double s = v <= 0.0031308 ? v * 12.92 : 1.055 * Math.Pow(v, 1 / 2.4) - 0.055; back[i] = (byte)Math.Round(s * 255); }
        int ow = w / factor, oh = h / factor;
        var o = new byte[ow * oh * 3];
        for (int y = 0; y < oh; y++)
            for (int x = 0; x < ow; x++)
                for (int c = 0; c < 3; c++)
                {
                    int channel = bgra ? c : 2 - c;
                    if (factor == 1) { o[(y * ow + x) * 3 + c] = raw[(y * w + x) * 4 + channel]; continue; }
                    double sum = 0;
                    for (int j = 0; j < factor; j++)
                        for (int i = 0; i < factor; i++) sum += linear[raw[((y * factor + j) * w + x * factor + i) * 4 + channel]];
                    o[(y * ow + x) * 3 + c] = back[(int)Math.Round(sum / (factor * factor) * 65535)];
                }
        Save(png, o, ow, oh);
    }
    // { MAD, PSNR, mean luma of the first picture } over the rows from skipTop down.
    public static double[] Difference(string a, string b, int skipTop)
    {
        int w, h, w2, h2; var p = Load(a, out w, out h); var q = Load(b, out w2, out h2);
        if (w != w2 || h != h2) throw new InvalidDataException("pictures of different sizes: " + a + " is " + w + "x" + h + ", " + b + " is " + w2 + "x" + h2);
        double sum = 0, square = 0, mean = 0; long n = 0;
        for (int i = skipTop * w * 3; i < p.Length; i++) { int d = p[i] - q[i]; sum += Math.Abs(d); square += d * d; mean += p[i]; n++; }
        double mse = square / n;
        return new double[] { sum / n, mse > 0 ? 10 * Math.Log10(65025 / mse) : 99, mean / n };
    }
    static float[] Luma(byte[] p)
    {
        var l = new float[p.Length / 3];
        for (int i = 0; i < l.Length; i++) l[i] = 0.114f * p[i * 3] + 0.587f * p[i * 3 + 1] + 0.299f * p[i * 3 + 2];
        return l;
    }
    // Sums of one row over consecutive frames, per region id (0..12): n, abs, square, edge, edge of the reference,
    // flicker sum, flicker n. Flicker = |error(t, x) - error(t-1, x + true motion)| of the luma.
    public const int Regions = 13, Fields = 7;
    // Rows left out of every row of every measure: overlays of other programs (frame rate bar) sit there on screen copies.
    public const int SkipTop = 48;
    public class Accumulator
    {
        // Rows measured: Top (included) to Bottom (excluded).
        public int Top = SkipTop, Bottom = int.MaxValue;
        public double[] S = new double[Regions * Fields];
        float[] previousError; byte[] previousRegion;
        public void Add(string picture, string reference, string regionGz, string motionGz)
        {
            int w, h, w2, h2; var p = Load(picture, out w, out h); var r = Load(reference, out w2, out h2);
            if (w != w2 || h != h2) throw new InvalidDataException(picture + " is " + w + "x" + h + ", reference " + w2 + "x" + h2);
            var region = Unzip(regionGz);
            var bytes = Unzip(motionGz);
            var mv = new float[bytes.Length / 4];
            Buffer.BlockCopy(bytes, 0, mv, 0, bytes.Length);
            if (region.Length != w * h || mv.Length != 2 * w * h) throw new InvalidDataException("layers of another size than the picture");
            var lp = Luma(p); var lr = Luma(r);
            var error = new float[w * h];
            for (int i = 0; i < error.Length; i++) error[i] = lp[i] - lr[i];
            for (int y = Top; y < Math.Min(h, Bottom); y++)
                for (int x = 0; x < w; x++)
                {
                    int i = y * w + x, k = region[i] * Fields;
                    for (int c = 0; c < 3; c++) { int d = p[i * 3 + c] - r[i * 3 + c]; S[k + 1] += Math.Abs(d); S[k + 2] += d * d; }
                    S[k] += 3;
                    int right = x + 1 < w ? i + 1 : i, down = y + 1 < h ? i + w : i;
                    S[k + 3] += Math.Abs(lp[right] - lp[i]) + Math.Abs(lp[down] - lp[i]);
                    S[k + 4] += Math.Abs(lr[right] - lr[i]) + Math.Abs(lr[down] - lr[i]);
                    if (previousError == null) continue;
                    float mx = mv[i * 2], my = mv[i * 2 + 1];
                    if (float.IsNaN(mx)) continue;
                    double sx = x + mx, sy = y + my;
                    if (sx < 0 || sy < 0 || sx > w - 1 || sy > h - 1) continue;
                    int x0 = (int)sx, y0 = (int)sy, x1 = Math.Min(w - 1, x0 + 1), y1 = Math.Min(h - 1, y0 + 1);
                    double fx = sx - x0, fy = sy - y0;
                    if (previousRegion[(int)(sy + 0.5) * w + (int)(sx + 0.5)] != region[i]) continue;
                    double before = (previousError[y0 * w + x0] * (1 - fx) + previousError[y0 * w + x1] * fx) * (1 - fy)
                                  + (previousError[y1 * w + x0] * (1 - fx) + previousError[y1 * w + x1] * fx) * fy;
                    S[k + 5] += Math.Abs(error[i] - before); S[k + 6] += 1;
                }
            previousError = error; previousRegion = region;
        }
        // { pixels, MAD, PSNR, edge ratio to the reference, flicker } of a set of regions.
        public double[] Get(int[] ids)
        {
            var t = new double[Fields];
            foreach (int id in ids) for (int f = 0; f < Fields; f++) t[f] += S[id * Fields + f];
            if (t[0] == 0) return new double[] { 0, double.NaN, double.NaN, double.NaN, double.NaN };
            double mse = t[2] / t[0];
            return new double[] { t[0] / 3, t[1] / t[0], mse > 0 ? 10 * Math.Log10(65025 / mse) : 99,
                                  t[4] > 0 ? t[3] / t[4] : double.NaN, t[6] > 0 ? t[5] / t[6] : double.NaN };
        }
    }
    // Where a region is densest: top left corner of the w x h window with most of its pixels.
    public static int[] Densest(string regionGz, int width, int height, int[] ids, int w, int h)
    {
        var region = Unzip(regionGz);
        var sum = new int[(width + 1) * (height + 1)];
        for (int y = 0; y < height; y++)
        {
            int line = 0;
            for (int x = 0; x < width; x++)
            {
                if (Array.IndexOf(ids, (int)region[y * width + x]) >= 0) line++;
                sum[(y + 1) * (width + 1) + x + 1] = sum[y * (width + 1) + x + 1] + line;
            }
        }
        int best = -1, bx = 0, by = 0;
        for (int y = 48; y + h <= height; y += 8)
            for (int x = 0; x + w <= width; x += 8)
            {
                int n = sum[(y + h) * (width + 1) + x + w] - sum[y * (width + 1) + x + w] - sum[(y + h) * (width + 1) + x] + sum[y * (width + 1) + x];
                if (n > best) { best = n; bx = x; by = y; }
            }
        return new int[] { bx, by, best };
    }
    // Labelled tiles at 100 %, "columns" across.
    public static void Sheet(string target, string title, string[] files, string[] labels, int x, int y, int w, int h, int columns)
    {
        int bar = 34, top = 24, gap = 4;
        int rows = (files.Length + columns - 1) / columns;
        using (var sheet = new Bitmap(columns * w + (columns - 1) * gap, top + rows * (h + bar) + (rows - 1) * gap, PixelFormat.Format24bppRgb))
        using (var g = Graphics.FromImage(sheet))
        using (var font = new Font("Segoe UI", 9))
        {
            g.Clear(Color.FromArgb(40, 40, 40));
            g.DrawString(title, font, Brushes.Yellow, 4, 3);
            for (int i = 0; i < files.Length; i++)
            {
                int cx = (i % columns) * (w + gap), cy = top + (i / columns) * (h + bar + gap);
                g.DrawString(labels[i], font, Brushes.White, new RectangleF(cx + 2, cy, w - 2, bar));
                using (var picture = new Bitmap(files[i]))
                    g.DrawImage(picture, new Rectangle(cx, cy + bar, w, h), new Rectangle(x, y, w, h), GraphicsUnit.Pixel);
            }
            sheet.Save(target, ImageFormat.Png);
        }
    }
}
'@
$null = [Cmp]::SetProcessDPIAware()

# The rows of the comparison. Aa = the demo's -aamode; Mode/Upscaler/Input = add-on variables; Spatial = no history, so the
# held scene is copied from the screen; Game = renders at the low size (the mode applies).
$CompareRows = [ordered]@{
    'ref'      = @{ Aa = 'none';     Size = '3840x2160'; Layers = 'colour_hud' }
    'native'   = @{ Aa = 'none';     Layers = 'colour_hud/region/mv_true' }
    'taa'      = @{ Aa = 'temporal' }
    'hold'     = @{ Aa = 'none';     Spatial = $true }
    'stretch'  = @{ Aa = 'none';     Spatial = $true; Game = $true }
    'nativesr' = @{ Aa = 'none';     Spatial = $true; Game = $true; Input = 'NativeSR' }
    'dlss'     = @{ Aa = 'dlss';     Game = $true; Mode = 'observe' }
    'fsr31'    = @{ Aa = 'dlss';     Game = $true; Mode = 'visible'; Upscaler = 'fsr31' }
    'xess_12'  = @{ Aa = 'dlss';     Game = $true; Mode = 'visible'; Upscaler = 'xess_12' }
}
$CompareSizes = @{ quality = '1280x720'; balanced = '1114x626'; performance = '960x540'; ultraperformance = '640x360' }

# One demo run. $exe: the demo inside a prepared app folder; $spec: Row, Quality, Tokens (bench), Frames (int[]; empty =
# a speed run without dump or hold), Fps, Seconds + PresentMon (speed run). Capture = "first-last" asks NativeSR for its own
# pictures of those scene frames (written to a temporary folder, kept as <directory>\capture\f<N>.raw.gz + png); ExitFrame = the demo leaves by itself at that scene frame (a run
# that only captures). Everything of the run ends up in $directory.
function Invoke-CompareRun([string]$exe, [string]$media, [hashtable]$spec, [string]$directory) {
    $row = $CompareRows[$spec.Row]
    $app = Split-Path -Parent $exe
    if (Test-Path -LiteralPath $directory) { throw "$directory exists already" }
    if (Get-Process -Name 'ngx_dlss_demo', 'PresentMon-*' -ErrorAction SilentlyContinue) { throw 'a demo or PresentMon is already running' }
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $frames = @($spec.Frames | Where-Object { $_ })
    $measure = -not $frames.Count -and -not $spec.ExitFrame
    $size = if ($row.Size) { $row.Size } elseif ($row.Game -and $row.Spatial) { $CompareSizes[$spec.Quality] } else { $null }
    $sr = 'style=borderless;ui=0'
    if ($size) { $sr += ";bb=$size" }
    $sr += ";quality=$($spec.Quality)"
    # Timing without tearing would hold every row but NativeSR (whose swapchain allows it) to twice the refresh rate.
    if ($measure -and -not $spec.NoTearing) { $sr += ';tearing' }
    $tokens = $spec.Tokens
    if ($spec.ExitFrame) { $tokens += ";exit=$($spec.ExitFrame)" }
    $fg = "fps=$(if ($spec.Fps) { $spec.Fps } else { 100 })"
    $temp = $null
    $captureTemp = if ($spec.Capture) { Join-Path ([IO.Path]::GetTempPath()) "capture-$PID-$([IO.Path]::GetRandomFileName())" }
    if (-not $measure -and -not $spec.ExitFrame -and -not $row.Spatial) {
        $temp = Join-Path ([IO.Path]::GetTempPath()) "compare-$PID-$([IO.Path]::GetRandomFileName())"
        $layers = if ($row.Layers) { $row.Layers } else { 'colour_hud' }
        $tokens += ";dump=$temp;frames=$($frames -join '/');exit=$(($frames | Measure-Object -Maximum).Maximum + 2);layers=$layers"
    }
    # Three early holds give the start banners (ReShade, the driver's overlay notice) time to leave the screen.
    if ($frames.Count -and $row.Spatial) { $fg += ",stops=$((@(5, 50, 80) + $frames) -join '/')" }
    # A capture run holds only early, for the same reason: ReShade's start banner is part of the picture otherwise.
    if ($spec.ExitFrame) { $fg += ',stops=5/50/80' }
    $mode = $row.Mode
    if ($measure -and $mode -eq 'observe') { $mode = 'off' }   # the observer reads resources back: not while timing
    $set = @{ OPTISCALER_ADDON_MODE = $mode; OPTISCALER_ADDON_UPSCALER = $row.Upscaler; OPTISCALER_ADDON_UPSCALER_INPUT = $row.Input
        OPTISCALER_ADDON_NATIVESR_FILTER = $null; OPTISCALER_ADDON_NATIVESR_SHARPNESS = $null; OPTISCALER_ADDON_NATIVESR_ASPECT = $null
        OPTISCALER_ADDON_NATIVESR_FILL = $null; OPTISCALER_ADDON_FG = $null;
        OPTISCALER_ADDON_NATIVESR_CAPTURE = $(if ($spec.Capture) { "$captureTemp|$($spec.Capture)" }); OPTISCALER_ADDON_TEST_INJECT = $null
        OPTISCALER_DEMO_TRACE = $null; OPTISCALER_DEMO_MENU_TEST = $null; OPTISCALER_DEMO_FRAME_PICTURE = $null
        OPTISCALER_DEMO_REFERENCE = $null; OPTISCALER_DEMO_DEBUG_LAYERS = $null; OPTISCALER_DEMO_SR_TEST = $sr
        OPTISCALER_DEMO_FG_TEST = $fg; OPTISCALER_DEMO_SCENE_BENCH = $tokens; DONUT_MEDIA_PATH = $media }
    $reshadeIni = Join-Path $app 'ReShade.ini'
    if (Test-Path -LiteralPath $reshadeIni) {
        $kept = @(); $inSection = $false
        foreach ($line in [IO.File]::ReadAllLines($reshadeIni)) {
            if ($line -match '^\[') { $inSection = $line -eq '[OPTISCALER_ADDON]' }
            if (-not $inSection) { $kept += $line }
        }
        [IO.File]::WriteAllLines($reshadeIni, [string[]]$kept)
    }
    $notes = New-Object System.Collections.Generic.List[string]
    $stdout = Join-Path $directory 'demo-stdout.txt'
    $launched = Get-Date
    $process = $null
    $previous = @{}
    try {
        foreach ($name in $set.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, $(if ($set[$name]) { $set[$name] } else { $null }), 'Process')
        }
        $process = Start-Process -FilePath $exe -WorkingDirectory $app -PassThru -RedirectStandardOutput $stdout `
            -ArgumentList "-d3d11 -width 1920 -height 1080 -aamode $($row.Aa)"
        $null = $process.Handle
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($process.MainWindowHandle -eq 0 -and -not $process.HasExited -and $watch.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 200; $process.Refresh() }
        if ($measure) {
            Start-Sleep -Seconds 4
            if ($spec.PresentMon) {
                $csv = Join-Path $directory 'presentmon.csv'
                $monitor = Start-Process $spec.PresentMon -Verb RunAs -WindowStyle Hidden -PassThru -ArgumentList `
                    "--process_id $($process.Id) --output_file `"$csv`" --timed $($spec.Seconds) --terminate_after_timed --stop_existing_session --no_console_stats"
                if (-not $monitor.WaitForExit(($spec.Seconds + 30) * 1000)) { $notes.Add('presentmon_timeout=1') }
            }
            $process.Refresh()
            if (-not $process.HasExited) { $null = $process.CloseMainWindow() }
        }
        elseif ($row.Spatial -and $frames.Count) {
            foreach ($frame in $frames) {
                $watch.Restart(); $seen = $false
                while (-not $seen -and -not $process.HasExited -and $watch.Elapsed.TotalSeconds -lt 40) {
                    Start-Sleep -Milliseconds 100; $process.Refresh()
                    $seen = [bool](Select-String -LiteralPath $stdout -Pattern "^sr_hold frame=$frame$" -Quiet)
                }
                if (-not $seen) { $notes.Add("hold_missing=$frame"); break }
                Start-Sleep -Milliseconds 900
                $process.Refresh()
                $shot = [Cmp]::Capture($process.MainWindowHandle, (Join-Path $directory "f$frame.png"))
                $held = @(Select-String -LiteralPath $stdout -Pattern '^sr_hold frame=(\d+)$')
                $notes.Add("shot frame=$frame size=$shot last_hold=$($held[-1].Matches[0].Groups[1].Value)")
            }
            if (-not $process.HasExited) { $null = $process.CloseMainWindow() }
        }
        if (-not $process.WaitForExit(90000)) { $notes.Add('timeout=1') }
    }
    finally {
        if ($process) {
            $process.Refresh()
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue; $null = $process.WaitForExit(15000) }
            foreach ($filter in @("OptiScaler-ReShade_$($process.Id)_*.log", "OptiScaler-Core_$($process.Id).log")) {
                Get-ChildItem -LiteralPath $app -Filter $filter | Where-Object { $_.LastWriteTime -ge $launched } |
                    ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $directory }
            }
            if (Test-Path -LiteralPath (Join-Path $app 'ReShade.log')) { Copy-Item -LiteralPath (Join-Path $app 'ReShade.log') -Destination $directory }
            if ($process.HasExited) { $notes.Add("exit=$($process.ExitCode)") }
        }
        foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process') }
        [IO.File]::WriteAllLines((Join-Path $directory 'meta.txt'), [string[]]$notes.ToArray())
        if ($temp -and (Test-Path -LiteralPath $temp)) {
            foreach ($file in Get-ChildItem -LiteralPath $temp -File) {
                if ($file.Extension -eq '.raw') { [Cmp]::Gzip($file.FullName, (Join-Path $directory "$($file.Name).gz")) }
                else { Copy-Item -LiteralPath $file.FullName -Destination $directory }
            }
            Remove-Item -LiteralPath $temp -Recurse -Force   # this run's own temporary folder, outside the evidence
        }
        if ($captureTemp -and (Test-Path -LiteralPath $captureTemp)) {
            $target = Join-Path $directory 'capture'
            New-Item -ItemType Directory -Path $target -Force | Out-Null
            $log = @(Get-ChildItem -LiteralPath $directory -Filter 'OptiScaler-ReShade_*.log' | ForEach-Object { [IO.File]::ReadAllLines($_.FullName) })
            foreach ($file in Get-ChildItem -LiteralPath $captureTemp -Filter 'f*.raw') {
                $gz = Join-Path $target "$($file.Name).gz"
                [Cmp]::Gzip($file.FullName, $gz)
                $line = @($log | Where-Object { $_ -match "phase=capture result=ok frame=$($file.BaseName.Substring(1)) " })
                if ($line.Count -and $line[0] -match 'width=(\d+) height=(\d+) format=(28|87)') {
                    [Cmp]::FromRaw($gz, [int]$Matches[1], [int]$Matches[2], ($Matches[3] -eq '87'), 1, (Join-Path $target "$($file.BaseName).png"))
                }
            }
            Remove-Item -LiteralPath $captureTemp -Recurse -Force   # this run's own temporary folder, outside the evidence
        }
    }
    # The dumped pictures as PNG; the reference is brought down to the output size.
    if ($frames.Count -and -not $row.Spatial) {
        foreach ($header in Get-ChildItem -LiteralPath $directory -Filter 'f*.json') {
            $text = [IO.File]::ReadAllText($header.FullName)
            $n = $header.BaseName
            $w = [int][regex]::Match($text, '"display_width": (\d+)').Groups[1].Value
            $h = [int][regex]::Match($text, '"display_height": (\d+)').Groups[1].Value
            $factor = if ($spec.Row -eq 'ref') { 2 } else { 1 }
            [Cmp]::FromRaw((Join-Path $directory "${n}_colour_hud.raw.gz"), $w, $h, ($text -match '"colour": "bgra'), $factor, (Join-Path $directory "$n.png"))
        }
    }
}

# What really ran in a row folder: the sizes the demo and the bench report, the backend the add-on reports.
function Get-CompareFacts([string]$directory) {
    $read = { param($filter) @(Get-ChildItem -LiteralPath $directory -Filter $filter | ForEach-Object { [IO.File]::ReadAllLines($_.FullName) }) }
    $stdout = & $read 'demo-stdout.txt'
    $addon = & $read 'OptiScaler-ReShade_*.log'
    $meta = & $read 'meta.txt'
    $sr = @($stdout | Where-Object { $_ -like 'sr_render *' } | Select-Object -Last 1)
    $header = @(Get-ChildItem -LiteralPath $directory -Filter 'f*.json' | Select-Object -Last 1)
    $dump = ''
    if ($header.Count) {
        $text = [IO.File]::ReadAllText($header[0].FullName)
        $dump = '{0}x{1}' -f [regex]::Match($text, '"width": (\d+)').Groups[1].Value, [regex]::Match($text, '"height": (\d+)').Groups[1].Value
    }
    $first = { param($lines, $pattern) $m = @($lines | ForEach-Object { if ($_ -match $pattern) { $Matches[1] } }); if ($m.Count) { ($m | Sort-Object -Unique) -join '+' } else { '' } }
    return @{
        Mode         = & $first $sr '^sr_render mode=(\S+)'
        Render       = & $first $sr ' render=(\d+x\d+)'
        Output       = & $first $sr ' output=(\d+x\d+)'
        DumpRender   = $dump
        Backend      = & $first $addon 'event=addon_upscale_backend .*? actual=(\S+ version=\S+) .*?result=ok'
        Evaluated    = & $first $addon 'event=addon_upscale_eval_summary (evaluates=\d+ succeeded=\d+ failures=\d+)'
        Created      = & $first $addon 'event=addon_upscale_eval_create result=ok .*?backend=(\S+ .*?render=\d+x\d+ output=\d+x\d+)'
        Observed     = & $first $addon 'event=addon_ngx_create .*? feature=1 render=(\d+x\d+) output='
        Errors       = @($addon | Where-Object { $_ -match 'result=error|status=error' }).Count
        NativeSR     = & $first $addon 'event=addon_nativesr phase=layout state=scaled game=(\d+x\d+ client=\d+x\d+ output=\d+x\d+)'
        CleanLog     = [bool](@($addon | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count)
        Exit         = & $first $meta '^exit=(-?\d+)'
    }
}

# Median figures of one speed run (the swapchain with most presents).
function Get-CompareSpeed([string]$directory) {
    $csv = Join-Path $directory 'presentmon.csv'
    if (-not (Test-Path -LiteralPath $csv)) { return $null }
    $all = @(Import-Csv -LiteralPath $csv)
    if ($all.Count -lt 100) { return $null }
    $time = 0.0
    foreach ($r in $all[0], $all[-1]) {
        if (-not [double]::TryParse([string]$r.TimeInMs, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$time)) {
            throw "presentmon.csv of $directory has no TimeInMs values (PresentMon columns changed or the file is cut)"
        }
    }
    $main = ($all | Group-Object SwapChainAddress | Sort-Object Count -Descending | Select-Object -First 1).Name
    $rows = @($all | Where-Object { $_.SwapChainAddress -eq $main })
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $median = { param($column)
        $v = @(foreach ($r in $rows) { $d = 0.0; if ([double]::TryParse($r.$column, [Globalization.NumberStyles]::Float, $invariant, [ref]$d)) { $d } }) | Sort-Object
        if ($v.Count) { @($v)[[int]($v.Count / 2)] } else { [double]::NaN } }
    $span = ([double]::Parse($rows[-1].TimeInMs, $invariant) - [double]::Parse($rows[0].TimeInMs, $invariant)) / 1000
    $shown = @($rows | Where-Object { $_.MsUntilDisplayed -ne 'NA' -and $_.MsUntilDisplayed }).Count
    return @{ Fps = ($rows.Count - 1) / $span; GpuMs = (& $median 'MsGPUBusy'); LatencyMs = (& $median 'MsUntilDisplayed')
        Shown = $shown / $rows.Count; Frames = $rows.Count
        Present = ($rows | Group-Object PresentMode | Sort-Object Count -Descending | Select-Object -First 1).Name
        Sync = ($rows | Group-Object SyncInterval | ForEach-Object { $_.Name }) -join '+'
        Tearing = ($rows | Group-Object AllowsTearing | Sort-Object Count -Descending | Select-Object -First 1).Name }
}
