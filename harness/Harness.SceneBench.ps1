# Harness.SceneBench.ps1 - part of dx11-diagnostic-harness-V3.ps1, -SceneBenchOnly (E1.14f scene bench; runs and exits,
# opt-in only). The demo's scene bench (OPTISCALER_DEMO_SCENE_BENCH) with the add-on loaded and the D3D11 debug layers.
# Checks: B1 variable unset = same picture as the reference build (-SceneBenchReference, else UNVERIFIED), B2 two runs give
# equal bytes, B3 each effect alone shows up, B4 the true vectors explain the next frame (zero, sign-flipped and another
# frame's vectors do not), B5 fixed and dynamic lights, B6 what the game's motion buffer misses, B7 cut and fast turn,
# B8 HUD, B9 (every run) debug layers, exit code and clean logger_shutdown. Dumps are written to a temporary folder and kept
# gzipped in the case folder. No mouse, keyboard or focus needed. -ReplayDir reads saved case folders.
$allowed = @('SceneBenchOnly', 'SceneBenchCase', 'SceneBenchReference', 'Executable', 'MediaPath', 'OutputPath',
    'SecondsPerCase', 'ShaderPath', 'ContinueOnError', 'FastExit', 'DebugLayers', 'ReplayDir')
foreach ($boundName in $PSBoundParameters.Keys) {
    if ($allowed -notcontains $boundName) { throw "-SceneBenchOnly cannot be combined with -$boundName" }
}

# name -> tokens of the bench, dump frames, anti-aliasing. Every run writes the listed frames and the one before each.
$benchRuns = [ordered]@{
    'bench-unset'         = $null
    'bench-empty'         = @{ Tokens = ''; Frames = '30/40' }
    'bench-beam-regular'  = @{ Tokens = 'beam=regular'; Frames = '40' }
    'bench-beam-random'   = @{ Tokens = 'beam=random'; Frames = '40' }
    'bench-hud-text'      = @{ Tokens = 'hud=text'; Frames = '40' }
    'bench-hud-moving'    = @{ Tokens = 'hud=moving'; Frames = '40' }
    'bench-particles'     = @{ Tokens = 'particles'; Frames = '40' }
    'bench-fire'          = @{ Tokens = 'fire'; Frames = '40' }
    'bench-fire-light'    = @{ Tokens = 'fire=light'; Frames = '40' }
    'bench-lamp'          = @{ Tokens = 'lamp'; Frames = '40' }
    'bench-spot'          = @{ Tokens = 'spot'; Frames = '40' }
    'bench-shadow-beam'   = @{ Tokens = 'shadow=beam;speed=3'; Frames = '30' }
    'bench-shadow-light'  = @{ Tokens = 'shadow=light'; Frames = '40' }
    'bench-wall'          = @{ Tokens = 'wall'; Frames = '40' }
    'bench-cables'        = @{ Tokens = 'cables'; Frames = '40' }
    'bench-glass'         = @{ Tokens = 'glass'; Frames = '40' }
    'bench-pan'           = @{ Tokens = 'pan'; Frames = '30' }
    'bench-turn'          = @{ Tokens = 'turn'; Frames = '30' }
    'bench-pan-v'         = @{ Tokens = 'pan=v'; Frames = '30' }
    'bench-pan-d1'        = @{ Tokens = 'pan=d1'; Frames = '30' }
    'bench-pan-d2'        = @{ Tokens = 'pan=d2'; Frames = '30' }
    'bench-turn-v'        = @{ Tokens = 'turn=v'; Frames = '30' }
    'bench-turn-d1'       = @{ Tokens = 'turn=d1'; Frames = '30' }
    'bench-turn-d2'       = @{ Tokens = 'turn=d2'; Frames = '30' }
    'bench-cut'           = @{ Tokens = 'cut=40;beam=regular'; Frames = '40' }
    'bench-all'           = @{ Tokens = 'all'; Frames = '40/75' }
    'bench-all2'          = @{ Tokens = 'all'; Frames = '40/75' }
    'bench-move'          = @{ Tokens = 'beam=regular;beam=random;speed=5;particles;fire;glass;hud=moving'; Frames = '45/81' }
    'bench-camera'        = @{ Tokens = 'pan;cables;wall;beam=regular;speed=3'; Frames = '45/75' }
    'bench-light-fixed'   = @{ Tokens = 'lamp;spot;wall;light=fixed'; Frames = '40' }
    'bench-light-dynamic' = @{ Tokens = 'lamp;spot;wall;shadow=light'; Frames = '40' }
    'bench-hud'           = @{ Tokens = 'hud=text;hud=moving;pan'; Frames = '40' }
    'bench-taa'           = @{ Tokens = 'all'; Frames = '40'; Aa = 'temporal' }
    'bench-dlss'          = @{ Tokens = 'all'; Frames = '40'; Aa = 'dlss' }
    'bench-dlss-pan'      = @{ Tokens = 'pan=d1'; Frames = '30'; Aa = 'dlss' }
    'bench-shadow-off'    = @{ Tokens = 'beam=regular;shadow=off;speed=3'; Frames = '30' }
    'bench-light-lamp'    = @{ Tokens = 'lamp;light=dynamic'; Frames = '40' }
    'bench-light-spot'    = @{ Tokens = 'spot;light=dynamic'; Frames = '40' }
    'bench-light-wall'    = @{ Tokens = 'wall;light=dynamic'; Frames = '40' }
    'bench-resize'        = @{ Tokens = 'hud=text;resize=40'; Frames = '38/41/45' }
    'bench-bad-values'    = @{ Bad = @('cut=abc', 'exit=abc', 'frames=abc', 'frames=0', 'too-long', 'no-dump-folder') }
}
$benchCases = @($benchRuns.Keys)
$notSelected = 0
if ($SceneBenchCase) {
    $wanted = @($SceneBenchCase -split ',' | Where-Object { $_ })
    $unknown = @($wanted | Where-Object { $benchCases -notcontains $_ })
    if (-not $wanted.Count -or $unknown.Count) { throw "unknown or empty -SceneBenchCase: $($unknown -join ', ')" }
    $notSelected = $benchCases.Count - $wanted.Count
    $benchCases = @($benchCases | Where-Object { $wanted -contains $_ })
}

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
public sealed class BenchDump
{
    public int W, H, DW, DH;
    public float[] Depth, MvGame, MvTrue;
    public byte[] Region, Colour, ColourHud;
    static byte[] Unzip(string path, int length)
    {
        var data = new byte[length];
        using (var file = File.OpenRead(path))
        using (var zip = new GZipStream(file, CompressionMode.Decompress))
        {
            int at = 0, n;
            while (at < length && (n = zip.Read(data, at, length - at)) > 0) at += n;
            if (at != length || zip.ReadByte() != -1) throw new InvalidDataException(path + ": wrong size");
        }
        return data;
    }
    static float[] Floats(byte[] b) { var f = new float[b.Length / 4]; Buffer.BlockCopy(b, 0, f, 0, b.Length); return f; }
    public static BenchDump Load(string stem, int w, int h, int dw, int dh)
    {
        var d = new BenchDump { W = w, H = h, DW = dw, DH = dh };
        d.Depth = Floats(Unzip(stem + "_depth.raw.gz", w * h * 4));
        d.MvGame = Floats(Unzip(stem + "_mv_game.raw.gz", w * h * 8));
        d.MvTrue = Floats(Unzip(stem + "_mv_true.raw.gz", w * h * 8));
        d.Region = Unzip(stem + "_region.raw.gz", w * h);
        d.Colour = Unzip(stem + "_colour.raw.gz", dw * dh * 4);
        d.ColourHud = Unzip(stem + "_colour_hud.raw.gz", dw * dh * 4);
        return d;
    }
    public static void Gzip(string source, string target)
    {
        using (var input = File.OpenRead(source))
        using (var output = File.Create(target))
        using (var zip = new GZipStream(output, CompressionLevel.Fastest))
            input.CopyTo(zip);
    }
    public static int Count(BenchDump d, int region)
    {
        int n = 0;
        foreach (byte r in d.Region) if (r == region) n++;
        return n;
    }
    public static int Invalid(BenchDump d)
    {
        int n = 0;
        for (int i = 0; i < d.W * d.H; i++) if (float.IsNaN(d.MvTrue[i * 2])) n++;
        return n;
    }
    // Pixels of the presented picture that differ between two dumps by more than the threshold in some channel.
    public static int Changed(BenchDump a, BenchDump b, int threshold)
    {
        int n = 0;
        for (int i = 0; i < a.ColourHud.Length; i += 4)
            for (int c = 0; c < 3; c++)
                if (Math.Abs(a.ColourHud[i + c] - b.ColourHud[i + c]) > threshold) { n++; break; }
        return n;
    }
    // { pixels, mean absolute error } of frame N-1 warped onto frame N over the pixels of one region with a valid truth.
    // The vectors come from 'vectors' times 'sign' (1 truth, 0 none, -1 flipped, or another frame's dump).
    public static double[] Warp(BenchDump now, BenchDump before, BenchDump vectors, int region, float sign, bool hud)
    {
        var a = hud ? now.ColourHud : now.Colour;
        var b = hud ? before.ColourHud : before.Colour;
        // The pictures have the display size, the layers the render size (the same except under DLSS).
        int w = now.DW, h = now.DH; long n = 0; double sum = 0;
        double k = (double)now.DW / now.W;
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                int i = y * w + x;
                int r = Math.Min(now.H - 1, (int)(y / k)) * now.W + Math.Min(now.W - 1, (int)(x / k));
                if (now.Region[r] != region || float.IsNaN(now.MvTrue[r * 2])) continue;
                float mx = vectors.MvTrue[r * 2], my = vectors.MvTrue[r * 2 + 1];
                if (float.IsNaN(mx)) { mx = 0; my = 0; }
                mx *= (float)k; my *= (float)k;
                double sx = Math.Max(0, Math.Min(w - 1, x + mx * sign)), sy = Math.Max(0, Math.Min(h - 1, y + my * sign));
                int x0 = (int)sx, y0 = (int)sy, x1 = Math.Min(w - 1, x0 + 1), y1 = Math.Min(h - 1, y0 + 1);
                double fx = sx - x0, fy = sy - y0;
                for (int c = 0; c < 3; c++)
                {
                    double v = (b[(y0 * w + x0) * 4 + c] * (1 - fx) + b[(y0 * w + x1) * 4 + c] * fx) * (1 - fy)
                             + (b[(y1 * w + x0) * 4 + c] * (1 - fx) + b[(y1 * w + x1) * 4 + c] * fx) * fy;
                    sum += Math.Abs(a[i * 4 + c] - v);
                }
                n++;
            }
        return new double[] { n, n > 0 ? sum / (3.0 * n) : 0 };
    }
    // { pixels, mean x, mean y, mean |x|, mean |y| } of mv_true over one region (valid truth only).
    public static double[] Components(BenchDump d, int region)
    {
        long n = 0; double x = 0, y = 0, ax = 0, ay = 0;
        for (int i = 0; i < d.W * d.H; i++)
        {
            float mx = d.MvTrue[i * 2], my = d.MvTrue[i * 2 + 1];
            if (d.Region[i] != region || float.IsNaN(mx)) continue;
            x += mx; y += my; ax += Math.Abs(mx); ay += Math.Abs(my); n++;
        }
        return n > 0 ? new double[] { n, x / n, y / n, ax / n, ay / n } : new double[] { 0, 0, 0, 0, 0 };
    }
    // Share of invalid pixels in the outermost line of one side: 0 left, 1 right, 2 top, 3 bottom.
    public static double Border(BenchDump d, int side)
    {
        int length = side < 2 ? d.H : d.W, invalid = 0;
        for (int k = 0; k < length; k++)
        {
            int i = side == 0 ? k * d.W : side == 1 ? k * d.W + d.W - 1 : side == 2 ? k : (d.H - 1) * d.W + k;
            if (float.IsNaN(d.MvTrue[i * 2])) invalid++;
        }
        return (double)invalid / length;
    }
    // { sky pixels of the background, mean |game - true| over the rest }. The game writes no motion into the sky
    // (depth 1) without temporal AA or DLSS, so the sky is counted apart.
    public static double[] Solid(BenchDump d)
    {
        long n = 0, sky = 0; double difference = 0;
        for (int i = 0; i < d.W * d.H; i++)
        {
            if (d.Region[i] != 0 || float.IsNaN(d.MvTrue[i * 2])) continue;
            if (d.Depth[i] >= 1f) { sky++; continue; }
            double dx = d.MvGame[i * 2] - d.MvTrue[i * 2], dy = d.MvGame[i * 2 + 1] - d.MvTrue[i * 2 + 1];
            difference += Math.Sqrt(dx * dx + dy * dy);
            n++;
        }
        return new double[] { sky, n > 0 ? difference / n : 0 };
    }
    // Value minus the 5x5 mean, per channel: what is left is the texture, which only the right vector lines up; light that
    // changes smoothly between the frames drops out.
    static float[] HighPass(byte[] a, int w, int h)
    {
        var result = new float[w * h * 3];
        for (int c = 0; c < 3; c++)
        {
            var sum = new long[(w + 1) * (h + 1)];
            for (int y = 0; y < h; y++)
            {
                long row = 0;
                for (int x = 0; x < w; x++) { row += a[(y * w + x) * 4 + c]; sum[(y + 1) * (w + 1) + x + 1] = sum[y * (w + 1) + x + 1] + row; }
            }
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                {
                    int x0 = Math.Max(0, x - 2), x1 = Math.Min(w, x + 3), y0 = Math.Max(0, y - 2), y1 = Math.Min(h, y + 3);
                    long s = sum[y1 * (w + 1) + x1] - sum[y0 * (w + 1) + x1] - sum[y1 * (w + 1) + x0] + sum[y0 * (w + 1) + x0];
                    result[(y * w + x) * 3 + c] = a[(y * w + x) * 4 + c] - (float)s / ((x1 - x0) * (y1 - y0));
                }
        }
        return result;
    }
    static bool Interior(BenchDump d, int x, int y, int radius)
    {
        if (x < radius || y < radius || x >= d.W - radius || y >= d.H - radius) return false;
        byte r = d.Region[y * d.W + x];
        for (int dy = -radius; dy <= radius; dy++)
            for (int dx = -radius; dx <= radius; dx++)
                if (d.Region[(y + dy) * d.W + x + dx] != r) return false;
        return true;
    }
    // Is the truth a local minimum of the reprojection error? { pixels, mean |v|, error with the truth, truth shifted +1x,
    // -1x, +1y, -1y, scaled 0.75, 1.25 }. Pixels: inside the region by 'radius', moving at least 'moving' pixels.
    public static double[] Minimum(BenchDump now, BenchDump before, int region, int radius, double moving, bool hud)
    {
        var a = HighPass(hud ? now.ColourHud : now.Colour, now.W, now.H);
        var b = HighPass(hud ? before.ColourHud : before.Colour, now.W, now.H);
        int w = now.W, h = now.H; long n = 0; double length = 0;
        float[] scale = { 1, 1, 1, 1, 1, 0.75f, 1.25f }, addX = { 0, 1, -1, 0, 0, 0, 0 }, addY = { 0, 0, 0, 1, -1, 0, 0 };
        var sum = new double[7];
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++)
            {
                int i = y * w + x;
                float mx = now.MvTrue[i * 2], my = now.MvTrue[i * 2 + 1];
                if (now.Region[i] != region || float.IsNaN(mx) || mx * mx + my * my < moving * moving || !Interior(now, x, y, radius)) continue;
                n++; length += Math.Sqrt((double)mx * mx + (double)my * my);
                for (int k = 0; k < 7; k++)
                {
                    double sx = Math.Max(0, Math.Min(w - 1, x + mx * scale[k] + addX[k])), sy = Math.Max(0, Math.Min(h - 1, y + my * scale[k] + addY[k]));
                    int x0 = (int)sx, y0 = (int)sy, x1 = Math.Min(w - 1, x0 + 1), y1 = Math.Min(h - 1, y0 + 1);
                    double fx = sx - x0, fy = sy - y0;
                    for (int c = 0; c < 3; c++)
                    {
                        double v = (b[(y0 * w + x0) * 3 + c] * (1 - fx) + b[(y0 * w + x1) * 3 + c] * fx) * (1 - fy)
                                 + (b[(y1 * w + x0) * 3 + c] * (1 - fx) + b[(y1 * w + x1) * 3 + c] * fx) * fy;
                        sum[k] += Math.Abs(a[i * 3 + c] - v);
                    }
                }
            }
        var result = new double[10];
        result[0] = n; result[1] = n > 0 ? length / n : 0;
        for (int k = 0; k < 7; k++) result[2 + k] = n > 0 ? sum[k] / (3.0 * n) : 0;
        return result;
    }
    // A jittered run (TAA, DLSS) against the same scene without jitter: { pixels, share whose mv_true differs by more than
    // 0.05 reference pixels, mean difference } inside one region. Vectors are scaled to the reference's render size.
    public static double[] Against(BenchDump d, BenchDump reference, int region)
    {
        double k = (double)reference.W / d.W;
        int radius = d.W == reference.W ? 2 : 1;
        long n = 0, off = 0; double total = 0;
        for (int y = 0; y < d.H; y++)
            for (int x = 0; x < d.W; x++)
            {
                int i = y * d.W + x;
                if (d.Region[i] != region || float.IsNaN(d.MvTrue[i * 2]) || !Interior(d, x, y, radius)) continue;
                int rx = (int)((x + 0.5) * k), ry = (int)((y + 0.5) * k), j = ry * reference.W + rx;
                if (reference.Region[j] != region && !(region == 0 && reference.Region[j] == 12)) continue;
                if (float.IsNaN(reference.MvTrue[j * 2]) || (d.W != reference.W && !Interior(reference, rx, ry, 3))) continue;
                double difference = Math.Max(Math.Abs(d.MvTrue[i * 2] * k - reference.MvTrue[j * 2]), Math.Abs(d.MvTrue[i * 2 + 1] * k - reference.MvTrue[j * 2 + 1]));
                n++; total += difference; if (difference > 0.05) off++;
            }
        return new double[] { n, n > 0 ? (double)off / n : 0, n > 0 ? total / n : 0 };
    }
    // The HUD masks against the HUD pixels: { mask pixels, mask pixels the HUD did not change, changed pixels outside }.
    public static int[] Masks(BenchDump d)
    {
        int mask = 0, same = 0, outside = 0;
        for (int i = 0; i < d.W * d.H; i++)
        {
            int r = d.Region[i];
            bool changed = d.Colour[i * 4] != d.ColourHud[i * 4] || d.Colour[i * 4 + 1] != d.ColourHud[i * 4 + 1] || d.Colour[i * 4 + 2] != d.ColourHud[i * 4 + 2];
            if (r >= 9 && r <= 11) { mask++; if (!changed) same++; }
            else if (changed) outside++;
        }
        return new int[] { mask, same, outside };
    }
    // Moving-HUD pixels that say "I did not move" (vector 0) and show something else than in the previous frame.
    public static int Uncovered(BenchDump now, BenchDump before)
    {
        int n = 0;
        for (int i = 0; i < now.W * now.H; i++)
        {
            if (now.Region[i] != 11 || now.MvTrue[i * 2] != 0 || now.MvTrue[i * 2 + 1] != 0) continue;
            for (int c = 0; c < 3; c++)
                if (Math.Abs(now.ColourHud[i * 4 + c] - before.ColourHud[i * 4 + c]) > 40) { n++; break; }
        }
        return n;
    }
    // The sun shadow of the beam = where the picture differs from the run without it, away from the beam itself:
    // { pixels of it at frame N, pixels that enter or leave it between N-1 and N }.
    public static int[] Shadow(BenchDump now, BenchDump nowOff, BenchDump before, BenchDump beforeOff)
    {
        int n = 0, moved = 0;
        for (int i = 0; i < now.W * now.H; i++)
        {
            if (now.Region[i] == 1 || now.Region[i] == 3 || before.Region[i] == 1 || before.Region[i] == 3) continue;
            bool a = false, b = false;
            for (int c = 0; c < 3; c++)
            {
                if (Math.Abs(now.Colour[i * 4 + c] - nowOff.Colour[i * 4 + c]) > 8) a = true;
                if (Math.Abs(before.Colour[i * 4 + c] - beforeOff.Colour[i * 4 + c]) > 8) b = true;
            }
            if (a) n++;
            if (a != b) moved++;
        }
        return new int[] { n, moved };
    }
    // { pixels, mean |game - true| in pixels, mean |true| } over one region (valid truth only).
    public static double[] Vectors(BenchDump d, int region)
    {
        long n = 0; double difference = 0, length = 0;
        for (int i = 0; i < d.W * d.H; i++)
        {
            if (d.Region[i] != region || float.IsNaN(d.MvTrue[i * 2])) continue;
            double dx = d.MvGame[i * 2] - d.MvTrue[i * 2], dy = d.MvGame[i * 2 + 1] - d.MvTrue[i * 2 + 1];
            difference += Math.Sqrt(dx * dx + dy * dy);
            length += Math.Sqrt((double)d.MvTrue[i * 2] * d.MvTrue[i * 2] + (double)d.MvTrue[i * 2 + 1] * d.MvTrue[i * 2 + 1]);
            n++;
        }
        return new double[] { n, n > 0 ? difference / n : 0, n > 0 ? length / n : 0 };
    }
    // Largest |mv_true| over the valid pixels of one region.
    public static double Largest(BenchDump d, int region)
    {
        double most = 0;
        for (int i = 0; i < d.W * d.H; i++)
            if (d.Region[i] == region && !float.IsNaN(d.MvTrue[i * 2]))
                most = Math.Max(most, Math.Max(Math.Abs(d.MvTrue[i * 2]), Math.Abs(d.MvTrue[i * 2 + 1])));
        return most;
    }
    // Still surfaces (background, wall, lit area) with a valid truth of no motion: { pixels, those whose colour changed }.
    public static int[] Still(BenchDump now, BenchDump before)
    {
        int n = 0, changed = 0;
        for (int i = 0; i < now.W * now.H; i++)
        {
            int r = now.Region[i];
            if (r != 0 && r != 8 && r != 12) continue;
            if (float.IsNaN(now.MvTrue[i * 2]) || Math.Abs(now.MvTrue[i * 2]) > 0.01f || Math.Abs(now.MvTrue[i * 2 + 1]) > 0.01f) continue;
            n++;
            for (int c = 0; c < 3; c++)
                if (Math.Abs(now.Colour[i * 4 + c] - before.Colour[i * 4 + c]) > 3) { changed++; break; }
        }
        return new int[] { n, changed };
    }
    public static void Png(BenchDump d, string path, bool bgra)
    {
        using (var bitmap = new Bitmap(d.DW, d.DH, PixelFormat.Format32bppRgb))
        {
            var data = bitmap.LockBits(new Rectangle(0, 0, d.DW, d.DH), ImageLockMode.WriteOnly, PixelFormat.Format32bppRgb);
            var pixels = (byte[])d.ColourHud.Clone();
            if (!bgra)
                for (int i = 0; i < pixels.Length; i += 4) { byte r = pixels[i]; pixels[i] = pixels[i + 2]; pixels[i + 2] = r; }
            Marshal.Copy(pixels, 0, data.Scan0, pixels.Length);
            bitmap.UnlockBits(data);
            bitmap.Save(path, ImageFormat.Png);
        }
    }
}
'@

# Region ids of the dump (SceneBench.cpp).
$rg = @{ background = 0; beam_regular = 1; beam_random = 2; beam_edge = 3; particles = 4; fire = 5; glass = 6; cables = 7
    wall = 8; hud_opaque = 9; hud_translucent = 10; hud_moving = 11; light_changed = 12 }

# One demo run into $directory. Without $spec the bench variable stays unset and a picture of rendered frame 90 is saved.
function Invoke-BenchRun($spec, [string]$directory, [string]$exe) {
    $appDirectory = Split-Path -Parent $exe
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $temp = Join-Path ([IO.Path]::GetTempPath()) "scene-bench-$PID-$(Get-HarnessStamp)-$(Split-Path -Leaf $directory)"
    $tokens = $null; $picture = $null; $aa = 'none'
    if ($spec -and $spec.Raw) { $tokens = $spec.Raw }
    elseif ($spec) {
        $frames = @($spec.Frames -split '/' | ForEach-Object { [int]$_ })
        $tokens = "$($spec.Tokens);dump=$temp;frames=$($spec.Frames);exit=$(($frames | Measure-Object -Maximum).Maximum + 2)"
        if ($spec.Aa) { $aa = $spec.Aa }
    }
    else { $picture = (Join-Path $directory 'picture.png') + '@90' }
    $set = @{ OPTISCALER_ADDON_MODE = $null; OPTISCALER_ADDON_UPSCALER = $null; OPTISCALER_DEMO_TRACE = $null
        OPTISCALER_ADDON_UPSCALER_INPUT = $null; OPTISCALER_ADDON_FG = $null; OPTISCALER_ADDON_TEST_INJECT = $null
        OPTISCALER_DEMO_SR_TEST = $null; OPTISCALER_DEMO_FG_TEST = $null; OPTISCALER_DEMO_MENU_TEST = $null
        OPTISCALER_DEMO_SCENE_BENCH = $tokens; OPTISCALER_DEMO_FRAME_PICTURE = $picture
        DONUT_MEDIA_PATH = (Resolve-Path -LiteralPath $MediaPath).Path
        OPTISCALER_DEMO_DEBUG_LAYERS = (Join-Path $directory 'debug-layers.txt') }
    $process = $null
    try {
    foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $set[$name], 'Process') }
    $preArchive = Move-ReShadeLogToArchive $appDirectory 'pre' (Split-Path -Leaf $directory)
    if ($preArchive) { Write-Host "RESHADE_LOG_ARCHIVED phase=pre path=$preArchive" }
    $notes = New-Object System.Collections.Generic.List[string]
    $launched = Get-Date
    $process = Start-Process -FilePath $exe -WorkingDirectory $appDirectory -PassThru `
        -ArgumentList "-d3d11 -width 1280 -height 720 -aamode $aa" -RedirectStandardOutput (Join-Path $directory 'demo-stdout.txt')
        $null = $process.Handle
        if (-not $spec) {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while (-not (Test-Path -LiteralPath (Join-Path $directory 'picture.png')) -and -not $process.HasExited -and
                   $watch.Elapsed.TotalSeconds -lt 40) { Start-Sleep -Milliseconds 250 }
            Start-Sleep -Seconds 1
            $process.Refresh()
            if (-not $process.HasExited) { $null = $process.CloseMainWindow() }
        }
        if (-not $process.WaitForExit(90000)) { $notes.Add('timeout=1') }
    }
    finally {
        if ($process) {
        $process.Refresh()
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue; $null = $process.WaitForExit(15000) }
        foreach ($filter in @("OptiScaler-ReShade_$($process.Id)_*.log", "OptiScaler-Core_$($process.Id).log")) {
            Get-ChildItem -LiteralPath $appDirectory -Filter $filter | Where-Object { $_.LastWriteTime -ge $launched } |
                ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $directory }
        }
        }
        foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
        if ($process -and (Test-Path -LiteralPath (Join-Path $appDirectory 'ReShade.log'))) {
            Copy-Item -LiteralPath (Join-Path $appDirectory 'ReShade.log') -Destination $directory
            $null = Move-ReShadeLogToArchive $appDirectory 'post' (Split-Path -Leaf $directory)
        }
        if ($process -and $process.HasExited) { $notes.Add("exit=$($process.ExitCode)") }
        [IO.File]::WriteAllLines((Join-Path $directory 'bench-meta.txt'), [string[]]$notes.ToArray())
        if (Test-Path -LiteralPath $temp) {
            $dump = Join-Path $directory 'dump'
            New-Item -ItemType Directory -Path $dump -Force | Out-Null
            foreach ($file in Get-ChildItem -LiteralPath $temp -File) {
                if ($file.Extension -eq '.raw') { [BenchDump]::Gzip($file.FullName, (Join-Path $dump "$($file.Name).gz")) }
                else { Copy-Item -LiteralPath $file.FullName -Destination $dump }
            }
            Remove-Item -LiteralPath $temp -Recurse -Force   # outside the evidence folder
        }
    }
}

function Get-BenchHeader([string]$directory, [int]$frame) {
    $path = Join-Path $directory "dump\f$frame.json"
    if (-not (Test-Path -LiteralPath $path)) { throw "no dump header for frame $frame in $directory" }
    $text = [IO.File]::ReadAllText($path)
    $value = { param($key) [regex]::Match($text, "`"$key`": ([^,\r\n]+)").Groups[1].Value }
    return @{ W = [int](& $value 'width'); H = [int](& $value 'height'); DW = [int](& $value 'display_width')
        DH = [int](& $value 'display_height'); Frame = [int](& $value 'frame'); Cut = (& $value 'cut') -eq 'true'
        ViewProj = @([regex]::Match($text, '"view_projection": \[([^\]]+)\]').Groups[1].Value -split ',' | ForEach-Object { [double]::Parse($_.Trim(), [Globalization.CultureInfo]::InvariantCulture) })
        Bgra = $text -match '"colour": "bgra'; Jitter = [regex]::Match($text, '"jitter": \[([^\]]+)\]').Groups[1].Value }
}

$script:BenchCache = @{}
function Get-BenchDump([string]$directory, [int]$frame) {
    $key = "$directory|$frame"
    if (-not $script:BenchCache.ContainsKey($key)) {
        $h = Get-BenchHeader $directory $frame
        if ($h.Frame -ne $frame) { throw "the header of frame $frame in $directory names frame $($h.Frame)" }
        if ($script:BenchCache.Count -ge 8) { $script:BenchCache.Clear() }
        $script:BenchCache[$key] = [BenchDump]::Load((Join-Path $directory "dump\f$frame"), $h.W, $h.H, $h.DW, $h.DH)
    }
    return $script:BenchCache[$key]
}

# B9, one run folder: clean end, no debug layer error, add-on log closed cleanly.
function Assert-BenchHealth([string]$name, [string]$folder, [bool]$bench) {
    $meta = [IO.File]::ReadAllLines((Join-Path $folder 'bench-meta.txt')) -join ' '
    if ($meta -notmatch '\bexit=0\b' -or $meta -match 'timeout=1') { throw "${name}: the demo did not end with exit code 0 ($meta)" }
    $debug = Join-Path $folder 'debug-layers.txt'
    if (-not (Test-Path -LiteralPath $debug)) { throw "${name}: debug-layers.txt is missing" }
    $messages = [IO.File]::ReadAllLines($debug)
    if (-not @($messages | Where-Object { $_ -match '^finish\b' }).Count) { throw "${name}: debug-layers.txt has no finish line" }
    $errors = @($messages | Where-Object { $_ -match '^message .*severity=(ERROR|CORRUPTION)' })
    if ($errors.Count) { throw "${name}: $($errors.Count) debug layer error(s); first: $($errors[0])" }
    $logs = @(Get-ChildItem -LiteralPath $folder -Filter 'OptiScaler-ReShade_*.log')
    if ($logs.Count -ne 1) { throw "${name}: expected one add-on log, found $($logs.Count)" }
    $log = [IO.File]::ReadAllLines($logs[0].FullName)
    if (@($log | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count -ne 1) {
        throw "${name}: no clean logger_shutdown"
    }
    $out = [IO.File]::ReadAllLines((Join-Path $folder 'demo-stdout.txt'))
    if (-not $bench) {
        $lines = @(@($out) + @($log) | Where-Object { $_ -match 'bench_' })
        if ($lines.Count) { throw "${name}: bench line with the variable unset: $($lines[0])" }
    }
    elseif (@($out | Where-Object { $_ -match '^bench_on ' }).Count -ne 1 -or @($out | Where-Object { $_ -match '^bench_exit ' }).Count -ne 1 -or
            @($out | Where-Object { $_ -match '^bench_error' }).Count) {
        throw "${name}: the bench did not start and finish cleanly"
    }
}

function Assert-BenchCase([string]$name, [string]$directory, [string]$root) {
    $need = { param($condition, $text) if (-not $condition) { throw "${name}: $text" } }
    $note = { param($text) Write-Output "  $name $text" }
    if ($name -eq 'bench-unset') {
        $new = Join-Path $directory 'new'
        $reference = Join-Path $directory 'reference'
        Assert-BenchHealth "$name new" $new $false
        & $need (Test-Path -LiteralPath (Join-Path $new 'picture.png')) 'no picture of this build'
        if (-not (Test-Path -LiteralPath $reference)) { throw "${name}: UNVERIFIED, no -SceneBenchReference build" }
        Assert-BenchHealth "$name reference" $reference $false
        $a = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $new 'picture.png')).Hash
        $b = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $reference 'picture.png')).Hash
        & $note "B1 new=$($a.Substring(0,16)) reference=$($b.Substring(0,16)) bytes=$((Get-Item -LiteralPath (Join-Path $new 'picture.png')).Length)"
        & $need ($a -eq $b) 'B1 the picture differs from the reference build'
        & $need ((Get-Item -LiteralPath (Join-Path $new 'picture.png')).Length -gt 200000) 'B1 the picture is nearly empty'
        return
    }
    if ($name -eq 'bench-bad-values') {
        foreach ($bad in $benchRuns[$name].Bad) {
            $folder = Join-Path $directory $bad
            $meta = [IO.File]::ReadAllLines((Join-Path $folder 'bench-meta.txt')) -join ' '
            $said = @([IO.File]::ReadAllLines((Join-Path $folder 'demo-stdout.txt')) | Where-Object { $_ -match '^bench_error' })
            & $note "bad=$bad $meta bench_error_lines=$($said.Count)"
            & $need ($meta -match '\bexit=3\b' -and $said.Count -eq 1) "a bad value ($bad) did not end with bench_error and exit 3 ($meta)"
        }
        return
    }
    Assert-BenchHealth $name $directory $true
    $spec = $benchRuns[$name]
    $frames = @($spec.Frames -split '/' | ForEach-Object { [int]$_ })
    $n = $frames[0]
    $now = Get-BenchDump $directory $n
    $before = Get-BenchDump $directory ($n - 1)
    $header = Get-BenchHeader $directory $n
    # A replayed folder is evidence (and may be hard-linked): nothing is written into it.
    if (-not $Replay) { [BenchDump]::Png($now, (Join-Path $directory 'picture.png'), $header.Bgra) }
    $total = $now.W * $now.H
    $empty = Join-Path $root 'bench-empty'

    # B3: the effect alone covers its region and changes the picture against the empty bench (same frame).
    $alone = @{ 'bench-beam-regular' = @{ beam_regular = 4000 }; 'bench-beam-random' = @{ beam_random = 4000 }
        'bench-hud-text' = @{ hud_opaque = 10000; hud_translucent = 30000 }; 'bench-hud-moving' = @{ hud_moving = 3000 }
        'bench-particles' = @{ particles = 5000 }; 'bench-fire' = @{ fire = 1500 }; 'bench-fire-light' = @{ fire = 1500 }
        'bench-lamp' = @{}; 'bench-spot' = @{}; 'bench-shadow-beam' = @{ beam_regular = 4000 }; 'bench-shadow-light' = @{ light_changed = 20000 }
        'bench-wall' = @{ wall = 20000 }; 'bench-cables' = @{ cables = 3000 }; 'bench-glass' = @{ glass = 20000 }
        'bench-pan' = @{}; 'bench-turn' = @{} }
    if ($alone.ContainsKey($name)) {
        $emptyFrame = if ($n -eq 30) { 30 } else { 40 }
        $base = Get-BenchDump $empty $emptyFrame
        $changed = [BenchDump]::Changed($now, $base, 8)
        $counts = @($alone[$name].Keys | Sort-Object | ForEach-Object { "$_=$([BenchDump]::Count($now, $rg[$_]))" })
        & $note "B3 changed_pixels=$changed $($counts -join ' ')"
        & $need ($changed -ge 2000) "B3 the picture hardly differs from the empty bench ($changed pixels)"
        foreach ($region in $alone[$name].Keys) {
            & $need ([BenchDump]::Count($now, $rg[$region]) -ge $alone[$name][$region]) "B3 region $region is too small"
        }
    }
    switch ($name) {
        'bench-empty' {
            & $need ([BenchDump]::Count($now, 0) + [BenchDump]::Count($now, 12) -eq $total) 'the empty bench has other regions'
            & $need ([BenchDump]::Largest($now, 0) -lt 0.01) 'B5 the empty still scene has motion'
            & $need ([BenchDump]::Invalid($now) -lt $total / 100) 'the empty still scene has invalid pixels'
        }
        'bench-fire-light' {
            $lit = [BenchDump]::Changed($now, (Get-BenchDump (Join-Path $root 'bench-fire') 40), 8)
            & $note "B3 pixels changed by the fire's light=$lit"
            & $need ($lit -ge 5000) 'B3 the light of the fire changes nothing'
        }
        'bench-shadow-beam' {
            # The sun shadow of the moving beam, against the same run without it (SSAO is the same in both).
            $off = Join-Path $root 'bench-shadow-off'
            $s = [BenchDump]::Shadow($now, (Get-BenchDump $off $n), $before, (Get-BenchDump $off ($n - 1)))
            & $note "B3 shadow_pixels=$($s[0]) entering_or_leaving=$($s[1])"
            & $need ($s[0] -ge 1000) 'B3 the beam casts no visible sun shadow'
            & $need ($s[1] -ge 100) 'B3 the shadow of the beam does not move'
        }
        { $_ -in 'bench-light-lamp', 'bench-light-spot', 'bench-light-wall' } {
            $s = [BenchDump]::Still($now, $before)
            & $note "B5 alone: still_pixels=$($s[0]) changed=$($s[1])"
            & $need ($s[1] -ge 2000) "B5 this light does not change by itself ($($s[1]) still pixels)"
        }
        'bench-resize' {
            $first = Get-BenchDump $directory 41
            $later = Get-BenchDump $directory 45
            $m = [BenchDump]::Masks($later)
            & $note "resize: before=$($now.DW)x$($now.DH) after=$($later.DW)x$($later.DH) first_after_invalid=$([BenchDump]::Invalid($first)) mask=$($m[0]) unchanged_inside=$($m[1]) changed_outside=$($m[2])"
            & $need ($now.DW -eq 1280 -and $later.DW -eq 960 -and $later.DH -eq 540) 'the window did not change size between the dumps'
            & $need ($m[0] -gt 10000 -and $m[2] -eq 0 -and $m[1] -le $m[0] / 100) 'B8 the pictures after the resize do not line up with the HUD masks (stale)'
            & $need ([BenchDump]::Invalid($first) -eq $first.W * $first.H) 'the first frame of the new size has valid vectors'
        }
        'bench-all' {
            $second = Join-Path $root 'bench-all2'
            $files = @(Get-ChildItem -LiteralPath (Join-Path $directory 'dump') -Filter '*.raw.gz' | Sort-Object Name)
            & $need ($files.Count -eq 24) "expected 24 dump files, found $($files.Count)"
            $different = @()
            foreach ($f in $frames + @($frames | ForEach-Object { $_ - 1 })) {
                $a = Get-BenchDump $directory $f
                $b = Get-BenchDump $second $f
                foreach ($field in 'Colour', 'ColourHud', 'Depth', 'MvGame', 'MvTrue', 'Region') {
                    if (-not [Linq.Enumerable]::SequenceEqual([byte[]](ConvertTo-BenchBytes $a.$field), [byte[]](ConvertTo-BenchBytes $b.$field))) {
                        $different += "f$f.$field"
                    }
                }
            }
            & $note "B2 frames=$($spec.Frames) fields_compared=24 different=$($different.Count) $($different -join ' ')"
            & $need ($different.Count -eq 0) "B2 two runs differ: $($different -join ' ')"
            foreach ($region in $rg.Keys | Sort-Object) {
                & $need ([BenchDump]::Count($now, $rg[$region]) -ge 300) "region $region is missing from the scene with everything"
            }
        }
        { $_ -in 'bench-move', 'bench-camera' } {
            $other = Get-BenchDump $directory $frames[1]
            $regions = if ($name -eq 'bench-move') { 'beam_regular', 'beam_random', 'particles', 'fire', 'glass', 'hud_moving' }
                       else { 'background', 'beam_regular', 'cables', 'wall' }
            foreach ($frame in $frames) {
                $a = Get-BenchDump $directory $frame
                $b = Get-BenchDump $directory ($frame - 1)
                $wrong = Get-BenchDump $directory $(if ($frame -eq $frames[0]) { $frames[1] } else { $frames[0] })
                foreach ($region in $regions) {
                    $hud = $region -like 'hud*'
                    $id = $rg[$region]
                    $truth = [BenchDump]::Warp($a, $b, $a, $id, 1, $hud)
                    $zero = [BenchDump]::Warp($a, $b, $a, $id, 0, $hud)
                    $flip = [BenchDump]::Warp($a, $b, $a, $id, -1, $hud)
                    $mixed = [BenchDump]::Warp($a, $b, $wrong, $id, 1, $hud)
                    & $note ("B4 frame={0} region={1} pixels={2} error_true={3:F2} zero={4:F2} flipped={5:F2} other_frame={6:F2} mean_vector={7:F2}" -f
                        $frame, $region, $truth[0], $truth[1], $zero[1], $flip[1], $mixed[1], [BenchDump]::Vectors($a, $id)[2])
                    & $need ($truth[0] -ge 500) "B4 region $region has too few valid pixels at frame $frame"
                    & $need ($zero[1] -gt 1) "B4 region $region does not change at frame $frame, nothing to measure"
                    & $need ($truth[1] -lt 0.7 * $zero[1]) "B4 the true vectors do not explain region $region at frame $frame"
                    & $need ($truth[1] -lt 0.7 * $flip[1]) "B4 control: flipped vectors do as well on region $region at frame $frame"
                    & $need ($truth[1] -lt 0.8 * $mixed[1]) "B4 control: another frame's vectors do as well on region $region at frame $frame"
                }
            }
            # The truth must also be a local minimum: 0.85 of the error of each near miss at most (measured: worst 0.85, the random beam).
            foreach ($frame in $frames) {
                $a = Get-BenchDump $directory $frame
                $b = Get-BenchDump $directory ($frame - 1)
                foreach ($region in $regions) {
                    $radius, $moving = switch ($region) { 'cables' { 0, 0 } 'hud_moving' { 0, 0.5 } default { 2, 0 } }
                    $m = [BenchDump]::Minimum($a, $b, $rg[$region], $radius, $moving, ($region -like 'hud*'))
                    $scales = 0.25 * $m[1] -ge 0.5
                    $near = @(3, 4, 5, 6) + $(if ($scales) { @(7, 8) } else { @() })
                    $worst = ($near | ForEach-Object { if ($m[$_] -gt 0.2) { $m[2] / $m[$_] } else { 99 } } | Measure-Object -Maximum).Maximum
                    & $note ("B4 minimum frame={0} region={1} pixels={2} mean_vector={3:F2} truth={4:F2} +x={5:F2} -x={6:F2} +y={7:F2} -y={8:F2} x0.75={9:F2} x1.25={10:F2} worst_ratio={11:F2}{12}" -f
                        $frame, $region, $m[0], $m[1], $m[2], $m[3], $m[4], $m[5], $m[6], $m[7], $m[8], $worst, $(if ($scales) { '' } else { ' scales_skipped' }))
                    & $need ($m[0] -ge 500) "B4 minimum: too few pixels inside region $region at frame $frame"
                    & $need ($worst -le 0.85) "B4 the true vectors are no local minimum on region $region at frame $frame"
                }
            }
            if ($name -eq 'bench-move') {
                # B6: the game writes no motion for particles, fire and glass, and tells the truth about solid things.
                foreach ($region in 'particles', 'fire', 'glass') {
                    $v = [BenchDump]::Vectors($now, $rg[$region])
                    & $note ("B6 region={0} pixels={1} mean_game_minus_true={2:F2}px mean_true={3:F2}px" -f $region, $v[0], $v[1], $v[2])
                    & $need ($v[1] -gt 1) "B6 mv_game equals mv_true on $region"
                }
                foreach ($region in 'background', 'beam_regular', 'beam_random') {
                    $v = [BenchDump]::Vectors($now, $rg[$region])
                    & $note ("B6 region={0} mean_game_minus_true={1:F3}px" -f $region, $v[1])
                    & $need ($v[1] -lt 0.05) "B6 mv_game differs from mv_true on $region"
                }
                & $need ([BenchDump]::Largest($now, 0) -lt 0.01) 'B5 the still background has motion'
            }
        }
        'bench-light-fixed' {
            $s = [BenchDump]::Still($now, $before)
            & $note "B5 fixed: still_pixels=$($s[0]) changed=$($s[1])"
            & $need ($s[0] -gt $total / 2) 'B5 too few still pixels'
            & $need ($s[1] -lt 100) "B5 with fixed lights $($s[1]) still pixels changed"
        }
        'bench-light-dynamic' {
            $s = [BenchDump]::Still($now, $before)
            & $note "B5 dynamic: still_pixels=$($s[0]) changed=$($s[1]) largest_true_vector_there=$([BenchDump]::Largest($now, 12))"
            & $need ($s[1] -gt 20000) "B5 with dynamic lights only $($s[1]) still pixels changed"
            & $need ([BenchDump]::Count($now, 12) -gt 20000) 'B5 the changing area is not marked'
            foreach ($id in 0, 8, 12) { & $need ([BenchDump]::Largest($now, $id) -lt 0.01) "B5 mv_true is not 0 on region $id" }
        }
        'bench-cut' {
            $invalid = [BenchDump]::Invalid($now)
            $previous = [BenchDump]::Invalid($before)
            & $note "B7 cut: invalid_at_cut=$invalid of $total, frame_before=$previous header_cut=$($header.Cut)"
            & $need $header.Cut 'B7 the header does not mark the cut'
            & $need ($invalid -eq $total) 'B7 the frame of the cut is not invalid everywhere'
            $old = Get-BenchHeader $directory ($n - 1)
            $moved = (0..15 | ForEach-Object { [Math]::Abs($header.ViewProj[$_] - $old.ViewProj[$_]) } | Measure-Object -Maximum).Maximum
            $changed = [BenchDump]::Changed($now, $before, 8)
            & $note ("B7 cut: view_matrix_change={0:F2} changed_pixels={1}" -f $moved, $changed)
            & $need ($moved -gt 0.1 -and $changed -gt $total / 2) 'B7 nothing really changes across the cut'
            & $need ($previous -lt $total / 20) 'B7 the frame before the cut is invalid too'
        }
        'bench-turn' {
            $v = [BenchDump]::Vectors($now, 0)
            & $note ("B7 turn: background_pixels={0} mean_true={1:F1}px invalid={2}" -f $v[0], $v[2], [BenchDump]::Invalid($now))
            & $need ($v[0] -gt $total / 2 -and $v[2] -gt 15) 'B7 the turn does not move the background by more than 15 px'
        }
        'bench-pan' {
            $v = [BenchDump]::Vectors($now, 0)
            & $note ("pan: mean_true={0:F2}px game_minus_true={1:F3}px" -f $v[2], $v[1])
            & $need ($v[2] -gt 1 -and $v[1] -lt 0.1) 'the camera pan is not in both vector buffers'
        }
        'bench-hud' {
            $m = [BenchDump]::Masks($now)
            $uncovered = [BenchDump]::Uncovered($now, $before)
            & $note "B8 mask=$($m[0]) unchanged_inside=$($m[1]) changed_outside=$($m[2]) uncovered_called_still=$uncovered"
            & $need ($m[2] -eq 0 -and $m[1] -le $m[0] / 100) 'B8 the HUD masks do not line up with the HUD pixels'
            & $need ($uncovered -eq 0) "B8 $uncovered pixels uncovered by the health bar have vector 0 instead of invalid"
            foreach ($region in 'hud_opaque', 'hud_translucent') {
                $largest = [BenchDump]::Largest($now, $rg[$region])
                & $note "B8 region=$region pixels=$([BenchDump]::Count($now, $rg[$region])) largest_true_vector=$largest"
                & $need ([BenchDump]::Count($now, $rg[$region]) -gt 3000 -and $largest -eq 0) "B8 static HUD ($region) moves in mv_true"
            }
            $behind = [BenchDump]::Vectors($now, 0)
            $moving = [BenchDump]::Vectors($now, 11)
            $truth = [BenchDump]::Warp($now, $before, $now, 11, 1, $true)
            $zero = [BenchDump]::Warp($now, $before, $now, 11, 0, $true)
            & $note ("B8 background_mean_true={0:F2}px hud_moving_mean_true={1:F2}px hud_moving_game_minus_true={2:F2}px largest={3:F1}" -f
                $behind[2], $moving[2], $moving[1], [BenchDump]::Largest($now, 11))
            & $need ($behind[2] -gt 1) 'B8 nothing moves behind the HUD'
            & $need ([BenchDump]::Largest($now, 11) -ge 2 -and $moving[1] -gt 0.5) 'B8 the moving HUD has no vectors of its own'
            & $note ("B8 hud_moving warp error_true={0:F2} zero={1:F2} pixels={2}" -f $truth[1], $zero[1], $truth[0])
            & $need ($truth[1] -lt 0.7 * $zero[1]) 'B8 the vectors of the moving HUD do not explain it'
        }
        'bench-dlss-pan' {
            & $need ($now.W -lt $now.DW) 'DLSS did not render smaller'
            & $need ($header.Jitter -ne '0, 0') 'no jitter in this mode'
        }
        { $_ -in 'bench-taa', 'bench-dlss' } {
            # The same scene frame without jitter (bench-all) has the same truth, whatever this mode's sampling does.
            $plain = Get-BenchDump (Join-Path $root 'bench-all') $n
            foreach ($region in 'background', 'beam_regular', 'beam_random', 'particles', 'fire', 'glass', 'hud_opaque', 'hud_translucent') {
                $a = [BenchDump]::Against($now, $plain, $rg[$region])
                & $note ("B2 jitter region={0} pixels={1} share_off={2:P2} mean={3:F4}px" -f $region, $a[0], $a[1], $a[2])
                & $need ($a[0] -ge 100) "B2 jitter: too few pixels to compare in region $region"
                & $need ($a[1] -le 0.05) "B2 jitter: mv_true of region $region differs from the unjittered run"
            }
            $invalid = [BenchDump]::Invalid($now)
            & $note "size=$($now.W)x$($now.H) display=$($now.DW)x$($now.DH) jitter=$($header.Jitter) invalid=$invalid"
            & $need ($header.Jitter -ne '0, 0') 'no jitter in this mode'
            & $need ($invalid -lt $total / 5) 'too many invalid pixels'
            if ($name -eq 'bench-dlss') { & $need ($now.W -lt $now.DW) 'DLSS did not render smaller' }
            foreach ($region in 'beam_random', 'particles', 'fire', 'glass', 'hud_opaque') {
                & $need ([BenchDump]::Count($now, $rg[$region]) -ge 300) "region $region is missing"
            }
            $v = [BenchDump]::Vectors($now, 2)
            & $note ("beam_random game_minus_true={0:F3}px" -f $v[1])
            & $need ($v[1] -lt 0.1) 'mv_game and mv_true disagree on a solid moving mesh'
        }
    }
    # B10: the camera moves in the asked direction, the two vector buffers agree, the vectors explain the picture and the
    # border where new picture enters is invalid. At frame 30 the camera goes left (h), down (v), left and down (d1),
    # left and up (d2); mv points to the previous place, so x < 0 for "left" and y > 0 for "down".
    if ($name -match '^bench-(pan|turn)(-v|-d1|-d2)?$' -or $name -eq 'bench-dlss-pan') {
        if ($name -eq 'bench-dlss-pan') { $kind = 'pan'; $direction = 'd1' }
        else {
            $kind = $Matches[1]
            $direction = if ($Matches[2]) { $Matches[2].Substring(1) } else { 'h' }
        }
        $signX, $signY = switch ($direction) { 'h' { -1, 0 } 'v' { 0, 1 } 'd1' { -1, 1 } 'd2' { -1, -1 } }
        $least = if ($kind -eq 'pan') { 0.7 } else { 8 }
        $c = [BenchDump]::Components($now, 0)
        $v = [BenchDump]::Solid($now)
        & $note ("B10 {0} {1}: background_pixels={2} mean_x={3:F2} mean_y={4:F2} mean_abs_x={5:F2} mean_abs_y={6:F2} sky_pixels={7} game_minus_true_solid={8:F3}px" -f
            $kind, $direction, $c[0], $c[1], $c[2], $c[3], $c[4], $v[0], $v[1])
        & $need ($c[0] -gt $total / 2) 'B10 too few background pixels'
        if ($direction -eq 'h') { & $need ($c[3] -gt 3 * $c[4] -and $signX * $c[1] -gt $least) 'B10 the motion is not horizontal' }
        elseif ($direction -eq 'v') { & $need ($c[4] -gt 3 * $c[3] -and $signY * $c[2] -gt $least) 'B10 the motion is not vertical' }
        else {
            & $need ($signX * $c[1] -gt $least -and $signY * $c[2] -gt $least) "B10 the motion is not diagonal $direction"
            $ratio = [Math]::Abs($c[1] / $c[2])
            & $need ($ratio -gt 0.5 -and $ratio -lt 2) "B10 horizontal and vertical motion differ too much ($ratio)"
        }
        & $need ($v[1] -lt 0.1) 'B10 mv_game disagrees with mv_true'
        $truth = [BenchDump]::Warp($now, $before, $now, 0, 1, $false)
        $zero = [BenchDump]::Warp($now, $before, $now, 0, 0, $false)
        $flip = [BenchDump]::Warp($now, $before, $now, 0, -1, $false)
        & $note ("B10 reprojection error_true={0:F2} zero={1:F2} flipped={2:F2}" -f $truth[1], $zero[1], $flip[1])
        & $need ($truth[1] -lt 0.7 * $zero[1] -and $truth[1] -lt 0.7 * $flip[1]) 'B10 the vectors do not explain the background'
        $sides = @()
        if ($signX -lt 0) { $sides += 0 }
        if ($signY -gt 0) { $sides += 3 }
        if ($signY -lt 0) { $sides += 2 }
        foreach ($side in $sides) {
            $share = [BenchDump]::Border($now, $side)
            $opposite = [BenchDump]::Border($now, $side -bxor 1)
            $sideName = ('left', 'right', 'top', 'bottom')[$side]
            & $note ("B10 entering_border={0} invalid={1:P0} opposite_border_invalid={2:P0}" -f $sideName, $share, $opposite)
            & $need ($share -gt 0.9) "B10 the entering border ($sideName) is not invalid"
            & $need ($opposite -lt 0.5) "B10 the border opposite to $sideName is invalid too"
        }
    }
}

function ConvertTo-BenchBytes($array) {
    if ($array -is [byte[]]) { return , $array }
    $bytes = New-Object byte[] ($array.Length * 4)
    [Buffer]::BlockCopy($array, 0, $bytes, 0, $bytes.Length)
    return , $bytes
}

# Cases that read another case's folder.
$benchNeeds = @{ 'bench-fire-light' = 'bench-fire'; 'bench-all' = 'bench-all2'; 'bench-taa' = 'bench-all'
    'bench-dlss' = 'bench-all'; 'bench-shadow-beam' = 'bench-shadow-off' }
$exe = if ($Executable) { (Resolve-Path -LiteralPath $Executable).Path } else { $null }
$passed = 0; $unverified = 0
$failures = New-Object System.Collections.Generic.List[string]
if (-not $Replay) {
    $reference = $null
    if ($SceneBenchReference -and -not (Test-Path -LiteralPath $SceneBenchReference -PathType Leaf)) {
        Write-Output "REFERENCE_MISSING $SceneBenchReference"
    }
    elseif ($SceneBenchReference) {
        $reference = Join-Path (Split-Path -Parent $exe) 'ngx_dlss_demo_reference.exe'
        Copy-Item -LiteralPath $SceneBenchReference -Destination $reference -Force
    }
    $toRun = @($benchCases)
    foreach ($case in $benchCases) {
        if ($benchNeeds[$case]) { $toRun += $benchNeeds[$case] }
        if ($benchRuns[$case] -and $case -notin 'bench-empty', 'bench-all2') { $toRun += 'bench-empty' }
    }
    foreach ($case in @($benchRuns.Keys | Where-Object { $toRun -contains $_ })) {
        if (Get-Process -Name 'ngx_dlss_demo', 'ngx_dlss_demo_reference', 'PresentMon-*' -ErrorAction SilentlyContinue) {
            throw "${case}: a demo or PresentMon is already running"
        }
        $directory = Join-Path $output $case
        try {
            if ($case -eq 'bench-unset') {
                Invoke-BenchRun $null (Join-Path $directory 'new') $exe
                if ($reference) { Invoke-BenchRun $null (Join-Path $directory 'reference') $reference }
            }
            elseif ($case -eq 'bench-bad-values') {
                foreach ($bad in $benchRuns[$case].Bad) {
                    $tokens = switch ($bad) {
                        'too-long' { ('wall;' * 500) }
                        'no-dump-folder' { "dump=$exe\inside-a-file;frames=30;exit=40" }
                        'exit=abc' { 'exit=abc' }
                        default { "$bad;exit=40" }
                    }
                    Invoke-BenchRun @{ Raw = $tokens } (Join-Path $directory $bad) $exe
                }
            }
            else { Invoke-BenchRun $benchRuns[$case] $directory $exe }
        }
        catch { Write-Output "RUN_ERROR ${case}: $($_.Exception.Message)" }
    }
    # The reference build was copied next to the demo for B1 only.
    if ($reference -and (Test-Path -LiteralPath $reference)) { Remove-Item -LiteralPath $reference -Force }
}
$unverifiedCases = New-Object System.Collections.Generic.List[string]
foreach ($benchCase in $benchCases) {
    $directory = Join-Path $output $benchCase
    try {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw "${benchCase}: no case folder" }
        Assert-BenchCase $benchCase $directory $output
        Write-Output "PASS $benchCase"
        $passed++
    }
    catch {
        if ($_.Exception.Message -match 'UNVERIFIED') { $unverified++; $unverifiedCases.Add($benchCase); Write-Output "UNVERIFIED ${benchCase}: $($_.Exception.Message)" }
        else {
            $failures.Add($benchCase)
            Write-Output "HARNESS_FAILURE ${benchCase}: $($_.Exception.Message)"
            if (-not $ContinueOnError) { break }
        }
    }
}
if ($unverified) { Write-Output "UNVERIFIED_CASES $($unverifiedCases -join ' ')" }
Write-Output "HARNESS_SUMMARY passed=$passed failed=$($failures.Count) pass_log_only=0 unverified=$unverified not_selected=$notSelected"
$script:SceneBenchExitCode = if ($failures.Count) { 1 } else { 0 }
