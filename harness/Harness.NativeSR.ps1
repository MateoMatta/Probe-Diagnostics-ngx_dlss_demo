# Harness.NativeSR.ps1 - part of dx11-diagnostic-harness-V3.ps1, -AddonNativeSROnly (E1.14f1; runs and exits, opt-in only).
# NativeSR: a DX11 program without upscaler renders at its own size and the add-on shows it at window / monitor size.
# Needs the window on screen and uses the real mouse (the click cases take the foreground). Pictures are screen captures and
# the click positions are what the DEMO logs it received, both independent of the add-on log.
# Cases: nsr-off / nsr-game (N9: no hook, no wrapper), nsr-ref (native size picture) , nsr-easu / nsr-bicubic / nsr-bilinear
# (N1: borderless window larger than the back buffer), nsr-window (window larger than the back buffer: window untouched),
# nsr-w3 (exclusive fullscreen at a lower mode, N2 N3 N4), nsr-fill (N3, Fill the screen), nsr-createfs43 (created in
# fullscreen, 4:3, black bars), nsr-w3-nomouse / nsr-w3-norestore (negative controls: the check itself must fail),
# nsr-lifecycle (N5), nsr-resizes (N5, N7: 100 game resolution changes), nsr-black (negative control of the black check),
# nsr-inject (N8, one start per failing step), nsr-fg (frame generation asked: NativeSR refused), nsr-other (another window),
# nsr-blt / nsr-bgra / nsr-srgb (classic blt model and other formats: same colours, not held by the screen), nsr-aspect (W1 of
# another shape: filled, mouse exact), nsr-modes (ResizeBuffers(0,0) after a mode change, both orders), nsr-release (released by
# a second thread while the window's thread waits), nsr-second (a second window while the first stays subclassed), nsr-mt (the
# game's other thread uses the context), nsr-poll (another thread polls the cursor over 400 changes), nsr-alttab (real keys),
# nsr-redevice (another device on the window), nsr-altenter (Alt+Enter, with the association given back), nsr-dlss (the game's
# own upscaler and then without it), nsr-moving (camera and the two moving meshes, held at the same scene frames), nsr-hud
# (the same with the synthetic HUD: opaque, 50 %, thin lines and digits; its area measured apart, crops saved), nsr-wmsize
# (the game resizes with size 0 inside its own WM_SIZE), nsr-moved (the game moves or retargets the emulated window),
# nsr-noresize (the real swapchain cannot be resized), nsr-releasing (WM_SIZE while Release runs), nsr-otherchain (a second
# blt swapchain on the window, multisampled or before the old one goes), nsr-minfull, nsr-refused (Fill refused). -DebugLayers adds N10. -ReplayDir reads saved case folders.
$allowed = @('AddonNativeSROnly', 'AddonNativeSRCase', 'Executable', 'MediaPath', 'OutputPath', 'SecondsPerCase',
    'ShaderPath', 'ContinueOnError', 'FastExit', 'DebugLayers', 'ReplayDir')
foreach ($boundName in $PSBoundParameters.Keys) {
    if ($allowed -notcontains $boundName) { throw "-AddonNativeSROnly cannot be combined with -$boundName" }
}

$nsrCases = @('nsr-off', 'nsr-game', 'nsr-ref', 'nsr-easu', 'nsr-bicubic', 'nsr-bilinear', 'nsr-window', 'nsr-w3', 'nsr-fill',
    'nsr-createfs43', 'nsr-w3-nomouse', 'nsr-w3-norestore', 'nsr-lifecycle', 'nsr-resizes', 'nsr-black', 'nsr-inject', 'nsr-fg', 'nsr-other',
    'nsr-blt', 'nsr-bgra', 'nsr-srgb', 'nsr-aspect', 'nsr-modes', 'nsr-release', 'nsr-second', 'nsr-mt', 'nsr-poll', 'nsr-alttab',
    'nsr-redevice', 'nsr-altenter', 'nsr-dlss', 'nsr-moving', 'nsr-hud',
    'nsr-wmsize', 'nsr-moved', 'nsr-noresize', 'nsr-releasing', 'nsr-otherchain', 'nsr-minfull', 'nsr-refused')
$notSelected = 0
if ($AddonNativeSRCase) {
    $wanted = @($AddonNativeSRCase -split ',' | Where-Object { $_ })
    $unknown = @($wanted | Where-Object { $nsrCases -notcontains $_ })
    if (-not $wanted.Count -or $unknown.Count) { throw "unknown or empty -AddonNativeSRCase: $($unknown -join ', ')" }
    $notSelected = $nsrCases.Count - $wanted.Count
    $nsrCases = @($nsrCases | Where-Object { $wanted -contains $_ })
}
# Failing steps of N8 and what the add-on must do then.
$nsrInjects = [ordered]@{ query_d3d11 = 'failed'; hidden_window = 'failed'; hidden_swapchain = 'failed'; real_swapchain = 'failed'
    swapchain4 = 'failed'; wrapper = 'failed'; exception = 'failed'; context_state = 'resources'; shaders = 'resources'; present = 'failed_later' }

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class NsrHarness
{
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int x, y; }
    [StructLayout(LayoutKind.Sequential)] public struct LastInput { public uint size, time; }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr window);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window, IntPtr pid);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll")] static extern uint GetTickCount();
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LastInput info);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr window, ref Point point);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, int dx, int dy, int data, UIntPtr extra);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int cx, int cy, uint flags);
    static uint ours;
    static uint Last() { var info = new LastInput(); info.size = 8; GetLastInputInfo(ref info); return info.time; }
    // The user is at the machine when there was input in the last 3 s that was not this harness's own.
    public static bool UserActive() { uint last = Last(); return (ours == 0 || Math.Abs((long)last - ours) > 1500) && GetTickCount() - last < 3000; }
    public static bool Focus(IntPtr window)
    {
        if (GetForegroundWindow() == window) return true;
        if (UserActive()) return false;
        uint me = GetCurrentThreadId(), other = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero);
        AttachThreadInput(me, other, true); BringWindowToTop(window); SetForegroundWindow(window); AttachThreadInput(me, other, false);
        if (GetForegroundWindow() != window) { ShowWindow(window, 6); System.Threading.Thread.Sleep(300); ShowWindow(window, 9); }
        System.Threading.Thread.Sleep(200);
        return GetForegroundWindow() == window;
    }
    [DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
    // Real keys: modifier down, key, modifier up. Only with the expected window in front and the user idle.
    public static bool Chord(IntPtr window, byte modifier, byte key)
    {
        if (GetForegroundWindow() != window || UserActive()) return false;
        keybd_event(modifier, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60);
        keybd_event(key, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60);
        keybd_event(key, 0, 2, UIntPtr.Zero); System.Threading.Thread.Sleep(60);
        keybd_event(modifier, 0, 2, UIntPtr.Zero); System.Threading.Thread.Sleep(20);
        ours = Last(); System.Threading.Thread.Sleep(900);
        return true;
    }
    // As Difference, only inside (or only outside) a rectangle given in fractions of the picture.
    public static double[] Area(string first, string second, int skipTop, double x0, double y0, double x1, double y1, bool inside)
    {
        int w, h, w2, h2; var a = Pixels(first, out w, out h); var b = Pixels(second, out w2, out h2);
        if (w != w2 || h != h2) return new double[] { -1, -1 };
        double sum = 0, square = 0; long n = 0;
        for (int y = Math.Min(skipTop, h - 1); y < h; y++)
            for (int x = 0; x < w; x++)
            {
                if ((x >= x0 * w && x < x1 * w && y >= y0 * h && y < y1 * h) != inside) continue;
                for (int shift = 0; shift < 24; shift += 8)
                {
                    int d = ((a[y * w + x] >> shift) & 255) - ((b[y * w + x] >> shift) & 255);
                    sum += Math.Abs(d); square += d * d; n++;
                }
            }
        double mse = square / n;
        return new double[] { sum / n, mse > 0 ? 10 * Math.Log10(65025 / mse) : 99 };
    }
    public static void Crop(string source, string target, double x0, double y0, double x1, double y1)
    {
        using (var bitmap = new Bitmap(source))
        using (var part = bitmap.Clone(new Rectangle((int)(x0 * bitmap.Width), (int)(y0 * bitmap.Height),
            (int)((x1 - x0) * bitmap.Width), (int)((y1 - y0) * bitmap.Height)), bitmap.PixelFormat))
            part.Save(target, ImageFormat.Png);
    }
    public static double[] Colour(string path)
    {
        int w, h; var p = Pixels(path, out w, out h); double r = 0, g = 0, b = 0;
        foreach (int v in p) { r += (v >> 16) & 255; g += (v >> 8) & 255; b += v & 255; }
        return new double[] { r / p.Length, g / p.Length, b / p.Length };
    }
    public static bool Click(IntPtr window, int x, int y)
    {
        if (GetForegroundWindow() != window || UserActive()) return false;
        var at = new Point { x = x, y = y };
        ClientToScreen(window, ref at);
        SetCursorPos(at.x, at.y); mouse_event(1, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(200);
        mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(120); mouse_event(4, 0, 0, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(20); ours = Last(); System.Threading.Thread.Sleep(300);
        return true;
    }
    // What is on screen over the client area (the window is made topmost for the moment of the copy). Empty when minimised.
    public static string Capture(IntPtr window, string path)
    {
        Rect r;
        if (!GetClientRect(window, out r) || r.right <= 0 || r.bottom <= 0) return "";
        var at = new Point();
        ClientToScreen(window, ref at);
        SetWindowPos(window, (IntPtr)(-1), 0, 0, 0, 0, 0x13);
        System.Threading.Thread.Sleep(150);
        using (var bitmap = new Bitmap(r.right, r.bottom, PixelFormat.Format32bppRgb))
        {
            using (var g = Graphics.FromImage(bitmap)) g.CopyFromScreen(at.x, at.y, 0, 0, bitmap.Size);
            SetWindowPos(window, (IntPtr)(-2), 0, 0, 0, 0, 0x13);
            bitmap.Save(path, ImageFormat.Png);
        }
        return r.right + "x" + r.bottom;
    }
    static int[] Pixels(string path, out int width, out int height)
    {
        using (var bitmap = new Bitmap(path))
        {
            width = bitmap.Width; height = bitmap.Height;
            var data = bitmap.LockBits(new Rectangle(0, 0, width, height), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            var pixels = new int[width * height];
            Marshal.Copy(data.Scan0, pixels, 0, pixels.Length);
            bitmap.UnlockBits(data);
            return pixels;
        }
    }
    public static double BlackShare(string path)
    {
        int w, h; var p = Pixels(path, out w, out h); int black = 0;
        foreach (int v in p) if (((v >> 16) & 255) < 8 && ((v >> 8) & 255) < 8 && (v & 255) < 8) black++;
        return (double)black / p.Length;
    }
    // { mean absolute difference, PSNR } over all pixels below the first skipTop rows (desktop overlays draw up there);
    // { -1, -1 } when the sizes differ.
    public static double[] Difference(string first, string second, int skipTop)
    {
        int w, h, w2, h2; var a = Pixels(first, out w, out h); var b = Pixels(second, out w2, out h2);
        if (w != w2 || h != h2) return new double[] { -1, -1 };
        double sum = 0, square = 0; long n = 0;
        for (int i = w * Math.Min(skipTop, h - 1); i < a.Length; i++)
            for (int shift = 0; shift < 24; shift += 8)
            {
                int d = ((a[i] >> shift) & 255) - ((b[i] >> shift) & 255);
                sum += Math.Abs(d); square += d * d; n++;
            }
        double mse = square / n;
        return new double[] { sum / n, mse > 0 ? 10 * Math.Log10(65025 / mse) : 99 };
    }
}
'@
$null = [NsrHarness]::SetProcessDPIAware()
$nsrSkipTop = 220
$nsrStops = 240, 420, 600
$nsrHudBox = 0.04, 0.63, 0.71, 0.95

function Get-NsrMode {
    Add-Type -AssemblyName System.Windows.Forms
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    return "$($screen.Width)x$($screen.Height)"
}

# One demo run. $spec: Sr (OPTISCALER_DEMO_SR_TEST), Demo (OPTISCALER_DEMO_FG_TEST), Input, Fill, Filter, Inject, Fg, Width,
# Height; $steps is called with the process while it runs.
function Invoke-NsrRun([hashtable]$spec, [string]$directory, [scriptblock]$steps) {
    $appDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $Executable).Path
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $set = @{ OPTISCALER_ADDON_MODE = $null; OPTISCALER_ADDON_UPSCALER = $null; OPTISCALER_DEMO_TRACE = $null
        OPTISCALER_ADDON_UPSCALER_INPUT = $spec.Input; OPTISCALER_ADDON_NATIVESR_FILL = $spec.Fill
        OPTISCALER_ADDON_NATIVESR_FILTER = $spec.Filter; OPTISCALER_ADDON_NATIVESR_SHARPNESS = $null; OPTISCALER_ADDON_NATIVESR_ASPECT = $null
        OPTISCALER_ADDON_TEST_INJECT = $spec.Inject; OPTISCALER_ADDON_FG = $spec.Fg; OPTISCALER_DEMO_SR_TEST = $spec.Sr
        OPTISCALER_DEMO_FG_TEST = $spec.Demo; OPTISCALER_DEMO_MENU_TEST = $null; DONUT_MEDIA_PATH = (Resolve-Path -LiteralPath $MediaPath).Path
        OPTISCALER_DEMO_DEBUG_LAYERS = $(if ($DebugLayers) { Join-Path $directory 'debug-layers.txt' } else { $null }) }
    foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $(if ($set[$name]) { $set[$name] } else { $null }), 'Process') }
    $reshadeIni = Join-Path $appDirectory 'ReShade.ini'
    if (Test-Path -LiteralPath $reshadeIni) {
        $kept = @(); $inSection = $false
        foreach ($line in [IO.File]::ReadAllLines($reshadeIni)) {
            if ($line -match '^\[') { $inSection = $line -eq '[OPTISCALER_ADDON]' }
            if (-not $inSection) { $kept += $line }
        }
        [IO.File]::WriteAllLines($reshadeIni, [string[]]$kept)
    }
    $preArchive = Move-ReShadeLogToArchive $appDirectory 'pre' (Split-Path -Leaf $directory)
    if ($preArchive) { Write-Host "RESHADE_LOG_ARCHIVED phase=pre path=$preArchive" }
    $stdout = Join-Path $directory 'demo-stdout.txt'
    $width = if ($spec.Width) { $spec.Width } else { 1600 }
    $height = if ($spec.Height) { $spec.Height } else { 900 }
    $script:NsrNotes = New-Object System.Collections.Generic.List[string]
    $script:NsrNotes.Add("layers=$([int][bool]$DebugLayers) mode_before=$(Get-NsrMode)")
    $launched = Get-Date
    $process = Start-Process -FilePath (Join-Path $appDirectory (Split-Path -Leaf $Executable)) -WorkingDirectory $appDirectory `
        -ArgumentList "-d3d11 -width $width -height $height -aamode $(if ($spec.Aa) { $spec.Aa } else { 'none' }) $($spec.Args)" -PassThru -RedirectStandardOutput $stdout
    try {
        $null = $process.Handle
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($process.MainWindowHandle -eq 0 -and $watch.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 250; $process.Refresh() }
        Start-Sleep -Seconds 5
        $process.Refresh()
        if ($process.HasExited) { throw "early exit $($process.ExitCode)" }
        & $steps $process
        $process.Refresh()
        if ($process.HasExited) { throw "early exit $($process.ExitCode)" }
        $script:NsrNotes.Add("mode_running=$(Get-NsrMode)")
        if (-not $process.CloseMainWindow()) { throw 'could not request close' }
        if (-not $process.WaitForExit(30000)) { throw 'close timed out' }
    }
    finally {
        $process.Refresh()
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue; $null = $process.WaitForExit(15000) }
        foreach ($filter in @("OptiScaler-ReShade_$($process.Id)_*.log", "OptiScaler-Core_$($process.Id).log")) {
            Get-ChildItem -LiteralPath $appDirectory -Filter $filter | Where-Object { $_.LastWriteTime -ge $launched } | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $directory }
        }
        if (Test-Path -LiteralPath (Join-Path $appDirectory 'ReShade.log')) {
            Copy-Item -LiteralPath (Join-Path $appDirectory 'ReShade.log') -Destination $directory
            $null = Move-ReShadeLogToArchive $appDirectory 'post' (Split-Path -Leaf $directory)
        }
        foreach ($name in $set.Keys) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
        if ($process.HasExited) { $script:NsrNotes.Add("exit=$($process.ExitCode) mode_after=$(Get-NsrMode)") }
        [IO.File]::WriteAllLines((Join-Path $directory 'nsr-meta.txt'), [string[]]$script:NsrNotes.ToArray())
    }
}

function Save-NsrShot($process, [string]$directory, [string]$name) {
    $process.Refresh()
    $size = [NsrHarness]::Capture($process.MainWindowHandle, (Join-Path $directory "$name.png"))
    $script:NsrNotes.Add("shot $name size=$size")
}

# Nine clicks on the picture of a gw x gh game shown at dx,dy dw x dh inside the client area.
function Send-NsrClicks($process, [int]$gw, [int]$gh, [int]$dx, [int]$dy, [int]$dw, [int]$dh) {
    $process.Refresh()
    if (-not [NsrHarness]::Focus($process.MainWindowHandle)) { $script:NsrNotes.Add('focus=refused'); return }
    $script:NsrNotes.Add('focus=ok')
    foreach ($y in @(2, [int][Math]::Floor($gh / 2), ($gh - 3))) {
        foreach ($x in @(2, [int][Math]::Floor($gw / 2), ($gw - 3))) {
            $sent = [NsrHarness]::Click($process.MainWindowHandle, $dx + [int][Math]::Floor(($x + 0.5) * $dw / $gw), $dy + [int][Math]::Floor(($y + 0.5) * $dh / $gh))
            $script:NsrNotes.Add("click want=$x,$y sent=$([int]$sent)")
        }
    }
}

function Wait-NsrLine([string]$path, [string]$pattern, [int]$seconds) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $seconds) {
        if (Select-String -LiteralPath $path -Pattern $pattern -Quiet) { return $true }
        Start-Sleep -Milliseconds 200
    }
    $script:NsrNotes.Add("wait_timeout pattern=$pattern")
    return $false
}

function Invoke-NsrCase([string]$name, [string]$directory) {
    $borderless = 'style=borderless;bb=1280x720;ui=0'
    $still = { param($p) Start-Sleep 9; Save-NsrShot $p $directory 'picture' }
    switch ($name) {
        'nsr-off' { Invoke-NsrRun @{ Sr = $borderless } $directory $still }
        'nsr-game' { Invoke-NsrRun @{ Sr = $borderless; Input = 'Game' } $directory $still }
        'nsr-ref' { Invoke-NsrRun @{ Sr = 'style=borderless;ui=0' } $directory $still }
        { $_ -in 'nsr-easu', 'nsr-bicubic', 'nsr-bilinear' } {
            $filter = @{ 'nsr-easu' = $null; 'nsr-bicubic' = 'bicubic'; 'nsr-bilinear' = 'bilinear' }[$name]
            Invoke-NsrRun @{ Sr = $borderless; Input = 'NativeSR'; Filter = $filter } $directory $still
        }
        'nsr-window' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR' } $directory {
                param($p) Save-NsrShot $p $directory 'picture'; Send-NsrClicks $p 1280 720 0 0 1600 900
            }
        }
        { $_ -in 'nsr-w3', 'nsr-w3-nomouse', 'nsr-w3-norestore' } {
            $inject = @{ 'nsr-w3' = $null; 'nsr-w3-nomouse' = 'nsr_no_mouse'; 'nsr-w3-norestore' = 'nsr_no_restore' }[$name]
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Inject = $inject; Demo = 'fps=60,modefs@360,windowed@1500' } $directory {
                param($p)
                if (Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'fullscreen=1' 20) {
                    Start-Sleep 1; Save-NsrShot $p $directory 'picture'; Send-NsrClicks $p 1280 720 0 0 1920 1080
                }
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'action=windowed' 30
                Start-Sleep 1; Save-NsrShot $p $directory 'left'
            }
        }
        'nsr-fill' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Fill = '1'; Width = 1280; Height = 720 } $directory {
                param($p) Save-NsrShot $p $directory 'picture'; Send-NsrClicks $p 1280 720 0 0 1920 1080
            }
        }
        'nsr-createfs43' {
            Invoke-NsrRun @{ Sr = 'ui=0;bb=1024x768;create_fs'; Input = 'NativeSR'; Width = 1024; Height = 768 } $directory {
                param($p) Save-NsrShot $p $directory 'picture'; Send-NsrClicks $p 1024 768 240 0 1440 1080
            }
        }
        { $_ -in 'nsr-lifecycle', 'nsr-black' } {
            $inject = if ($name -eq 'nsr-black') { 'nsr_black' } else { $null }
            $demo = 'fps=60,strafe=1,modefs@420,windowed@660,modefs@900,windowed@1140,minimise@1380,recreate@1620,resize@1860,restoresize@2040'
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = $demo; Inject = $inject } $directory {
                param($p)
                $out = Join-Path $directory 'demo-stdout.txt'
                $events = @('action=fullscreen', 'action=windowed', 'action=restore ', 'action=recreate', 'action=resize ', 'action=restoresize')
                $i = 0
                foreach ($pattern in $events) {
                    $null = Wait-NsrLine $out $pattern 45
                    Start-Sleep -Milliseconds 1200
                    Save-NsrShot $p $directory "event$i-a"; Start-Sleep -Milliseconds 400; Save-NsrShot $p $directory "event$i-b"
                    $i++
                }
                # Another window in front and back (what alt-tab does to the demo).
                Add-Type -AssemblyName System.Windows.Forms
                if (-not [NsrHarness]::UserActive()) {
                    $form = New-Object System.Windows.Forms.Form
                    $form.Text = 'NativeSR harness'; $form.Show(); $null = [NsrHarness]::Focus($form.Handle)
                    [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 500
                    $form.Close(); $form.Dispose()
                    $p.Refresh(); $script:NsrNotes.Add("switched_back=$([int][NsrHarness]::Focus($p.MainWindowHandle))")
                }
                Start-Sleep 1; Save-NsrShot $p $directory "event6-a"; Start-Sleep -Milliseconds 400; Save-NsrShot $p $directory "event6-b"
            }
        }
        'nsr-resizes' {
            Invoke-NsrRun @{ Sr = 'style=borderless;bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,bbcycle=18' } $directory {
                param($p)
                $out = Join-Path $directory 'demo-stdout.txt'
                foreach ($n in 10, 40, 70, 100) {
                    $null = Wait-NsrLine $out "sr_cycle n=$n " 60
                    $p.Refresh()
                    $gpu = (Get-Counter "\GPU Process Memory(pid_$($p.Id)_*)\Dedicated Usage" -ErrorAction SilentlyContinue).CounterSamples | Measure-Object CookedValue -Sum
                    $script:NsrNotes.Add("memory change=$n private_mb=$([int]($p.PrivateMemorySize64 / 1MB)) gpu_mb=$([int]($gpu.Sum / 1MB)) handles=$($p.HandleCount)")
                }
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-inject' {
            foreach ($step in $nsrInjects.Keys) {
                $sub = Join-Path $directory $step
                Invoke-NsrRun @{ Sr = $borderless; Input = 'NativeSR'; Inject = "nsr_fail_$step" } $sub {
                    param($p) Save-NsrShot $p $sub 'picture'
                }
            }
        }
        'nsr-fg' { Invoke-NsrRun @{ Sr = $borderless; Input = 'NativeSR'; Fg = 'fsrfg' } $directory $still }
        { $_ -in 'nsr-blt', 'nsr-bgra', 'nsr-srgb' } {
            $extra = @{ 'nsr-blt' = 'swap=blt;buffers=1'; 'nsr-bgra' = 'format=bgra'; 'nsr-srgb' = 'swap=blt;buffers=2;format=srgb' }[$name]
            Invoke-NsrRun @{ Sr = "$borderless;$extra"; Input = 'NativeSR' } $directory $still
        }
        'nsr-aspect' {
            Invoke-NsrRun @{ Sr = 'bb=1024x768;ui=0'; Input = 'NativeSR' } $directory {
                param($p) Save-NsrShot $p $directory 'picture'; Send-NsrClicks $p 1024 768 0 0 1600 900
            }
        }
        'nsr-modes' {
            foreach ($order in 'modeA', 'modeB') {
                $sub = Join-Path $directory $order
                Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = "fps=60,$order@360" } $sub {
                    param($p)
                    $null = Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') 'sr_taken' 20
                    Start-Sleep 2; Save-NsrShot $p $sub 'picture'
                }
            }
        }
        'nsr-release' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Fill = '1'; Width = 1280; Height = 720; Demo = 'fps=60,release_thread@360' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'release_thread_recreate' 30
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-second' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,modefs@120,other_window@360' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'other_window_recreate' 30
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-mt' {
            Invoke-NsrRun @{ Sr = "$borderless;mt"; Input = 'NativeSR' } $directory {
                param($p) foreach ($n in 0..9) { Save-NsrShot $p $directory "frame$n" }; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-poll' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=200,poll,fscycle=3' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'sr_fscycle changes=400' 60
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-alttab' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,strafe=1,modefs@360' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'fullscreen=1' 20
                Start-Sleep 1
                $p.Refresh(); $demo = $p.MainWindowHandle
                Add-Type -AssemblyName System.Windows.Forms
                $form = New-Object System.Windows.Forms.Form
                $form.Text = 'NativeSR harness'
                try {
                    $form.Show(); $null = [NsrHarness]::Focus($form.Handle); [System.Windows.Forms.Application]::DoEvents()
                    $null = [NsrHarness]::Focus($demo); Start-Sleep -Milliseconds 500
                    $sent = [NsrHarness]::Chord($demo, 0x12, 0x09)
                    [System.Windows.Forms.Application]::DoEvents()
                    $front = [NsrHarness]::GetForegroundWindow()
                    $script:NsrNotes.Add("alttab_away sent=$([int]$sent) left=$([int]($front -ne $demo))")
                    Start-Sleep 1
                    $back = [NsrHarness]::Chord($front, 0x12, 0x09)
                    [System.Windows.Forms.Application]::DoEvents()
                    $script:NsrNotes.Add("alttab_back sent=$([int]$back) returned=$([int]([NsrHarness]::GetForegroundWindow() -eq $demo))")
                }
                finally { $form.Close(); $form.Dispose() }
                Start-Sleep 1; Save-NsrShot $p $directory 'picture'; Start-Sleep -Milliseconds 400; Save-NsrShot $p $directory 'later'
                Send-NsrClicks $p 1280 720 0 0 1920 1080
            }
        }
        'nsr-redevice' {
            Invoke-NsrRun @{ Sr = 'style=borderless;bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,strafe=1,redevice@240' } $directory {
                param($p)
                $out = Join-Path $directory 'demo-stdout.txt'
                $null = Wait-NsrLine $out 'sr_redevice showing=1' 30
                Save-NsrShot $p $directory 'other'
                $null = Wait-NsrLine $out 'action=redevice_back' 30
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'; Start-Sleep -Milliseconds 400; Save-NsrShot $p $directory 'later'
            }
        }
        'nsr-altenter' {
            foreach ($variant in 'off', 'offassoc', 'nsr', 'assoc') {
                $sub = Join-Path $directory $variant
                $demo = if ($variant -like '*assoc') { 'fps=60,assoc0@120' } else { 'fps=60' }
                Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = $(if ($variant -like 'off*') { $null } else { 'NativeSR' }); Demo = $demo } $sub {
                    param($p)
                    $p.Refresh()
                    $null = [NsrHarness]::Focus($p.MainWindowHandle)
                    foreach ($n in 1, 2) {
                        $sent = [NsrHarness]::Chord($p.MainWindowHandle, 0x12, 0x0D)
                        Start-Sleep 2; Save-NsrShot $p $sub "enter$n"
                        $script:NsrNotes.Add("altenter n=$n sent=$([int]$sent) state=$(@(Select-String -LiteralPath (Join-Path $sub 'demo-stdout.txt') -Pattern '^sr_state ')[-1].Line)")
                    }
                    Save-NsrShot $p $sub 'picture'
                }
            }
        }
        { $_ -in 'nsr-moving', 'nsr-hud' } {
            # ref = native size, off = Windows' stretch, objects = native size with the camera still (only the meshes move).
            $hud = $name -eq 'nsr-hud'
            foreach ($variant in $(if ($hud) { 'ref', 'off', 'nsr' } else { 'ref', 'off', 'nsr', 'objects' })) {
                $sub = Join-Path $directory $variant
                $sr = 'style=borderless;ui=0'
                if ($variant -in 'off', 'nsr') { $sr += ';bb=1280x720' }
                $arguments = if ($variant -eq 'objects') { '-diagnostic-objects' } else { '-diagnostic-camera -diagnostic-objects' }
                if ($hud) { $sr += ';hud=lines'; $arguments += ' -diagnostic-hud' }
                Invoke-NsrRun @{ Sr = $sr; Input = $(if ($variant -eq 'nsr') { 'NativeSR' } else { $null })
                    Args = $arguments; Demo = 'fps=60,strafe=0.01,stops=240/420/600' } $sub {
                    param($p)
                    foreach ($stop in $nsrStops) {
                        if (Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') "sr_hold frame=$stop$" 60) {
                            Start-Sleep -Milliseconds 1500; Save-NsrShot $p $sub "stop$stop"
                        }
                    }
                    Save-NsrShot $p $sub 'picture'
                }
            }
            if ($hud) {
                foreach ($variant in 'ref', 'off', 'nsr') {
                    $source = Join-Path $directory "$variant\stop420.png"
                    if (Test-Path -LiteralPath $source) { [NsrHarness]::Crop($source, (Join-Path $directory "crop-$variant.png"), $nsrHudBox[0], $nsrHudBox[1], $nsrHudBox[2], $nsrHudBox[3]) }
                }
            }
        }
        'nsr-wmsize' {
            foreach ($variant in 'full', 'fill') {
                $sub = Join-Path $directory $variant
                $spec = @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,wmresize,fullscreen@360' }
                if ($variant -eq 'fill') { $spec = @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,wmresize'; Fill = '1'; Width = 1280; Height = 720 } }
                Invoke-NsrRun $spec $sub {
                    param($p)
                    if ($variant -eq 'full') { $null = Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') 'fullscreen=1' 30 }
                    Start-Sleep 2; Save-NsrShot $p $sub 'picture'; Send-NsrClicks $p 1280 720 0 0 1920 1080
                }
            }
        }
        'nsr-moved' {
            foreach ($variant in 'move', 'retarget', 'same') {
                $sub = Join-Path $directory $variant
                $spec = @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,fullscreen@240,movewin@360' }
                if ($variant -eq 'retarget') { $spec = @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,wmresize,retarget@360'; Fill = '1'; Width = 1280; Height = 720 } }
                if ($variant -eq 'same') { $spec.Demo = 'fps=60,wmresize,fullscreen@240,retarget@320,retarget@380' }
                Invoke-NsrRun $spec $sub {
                    param($p)
                    $action = @{ move = 'action=movewin'; retarget = 'action=retarget'; same = 'sr_state frame=38' }[$variant]
                    if ($variant -eq 'same') { Start-Sleep 5 }
                    else { $null = Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') $action 30 }
                    Start-Sleep 2; Save-NsrShot $p $sub 'picture'
                    if ($variant -eq 'move') { Send-NsrClicks $p 1280 720 0 0 1920 1080 }
                    if ($variant -eq 'retarget') { Send-NsrClicks $p 960 540 0 0 1920 1080 }
                }
            }
        }
        'nsr-noresize' {
            foreach ($variant in 'inject', 'waitflag', 'later') {
                $sub = Join-Path $directory $variant
                $spec = @{ Sr = 'style=borderless;bb=1280x720;ui=0'; Input = 'NativeSR'; Args = '-diagnostic-camera'; Demo = 'fps=60,strafe=0.01'; Inject = 'nsr_fail_resize' }
                if ($variant -eq 'waitflag') { $spec.Inject = $null; $spec.Demo = 'fps=60,strafe=0.01,waitflag@240' }
                if ($variant -eq 'later') { $spec = @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Args = '-diagnostic-camera'; Demo = 'fps=60,strafe=0.01,resize@240,restoresize@780'; Width = 1600; Height = 900; Inject = 'nsr_fail_resize_later' } }
                Invoke-NsrRun $spec $sub {
                    param($p)
                    if ($variant -eq 'waitflag') { $null = Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') 'action=waitflag' 30 }
                    if ($variant -eq 'later') { $null = Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') 'action=resize ' 30 }
                    Start-Sleep 2; Save-NsrShot $p $sub 'picture'; Start-Sleep -Milliseconds 500; Save-NsrShot $p $sub 'later'
                    if ($variant -eq 'later') { $null = Wait-NsrLine (Join-Path $sub 'demo-stdout.txt') 'action=restoresize ' 30; Start-Sleep 2 }
                }
            }
        }
        'nsr-releasing' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Fill = '1'; Width = 1280; Height = 720; Demo = 'fps=60,wmresize,release@360' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'action=release_recreate' 30
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-otherchain' {
            foreach ($variant in 'msaa4-off', 'msaa4-nsr', 'overlap-off', 'overlap-nsr') {
                $sub = Join-Path $directory $variant
                $action, $input = $variant -split '-'
                Invoke-NsrRun @{ Sr = 'style=borderless;bb=1280x720;ui=0;swap=blt'; Input = $(if ($input -eq 'nsr') { 'NativeSR' } else { $null }); Demo = "fps=60,$action@240" } $sub {
                    param($p)
                    $out = Join-Path $sub 'demo-stdout.txt'
                    if (Wait-NsrLine $out "action=$action " 30) { Start-Sleep -Milliseconds 1500; Save-NsrShot $p $sub 'other' }
                    $null = Wait-NsrLine $out 'action=other_back' 30
                    Start-Sleep 2; Save-NsrShot $p $sub 'picture'
                }
            }
        }
        'nsr-minfull' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,minfull@300' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'sr_minfull' 30
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-refused' {
            Invoke-NsrRun @{ Sr = 'bb=1280x720;ui=0'; Input = 'NativeSR'; Fill = '1'; Width = 1280; Height = 720; Inject = 'nsr_fail_enter'; Demo = 'fps=60' } $directory {
                param($p) Start-Sleep 5; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-dlss' {
            Invoke-NsrRun @{ Sr = 'style=borderless;bb=1280x720;ui=0'; Input = 'NativeSR'; Aa = 'dlss'; Demo = 'fps=60,aaoff@600' } $directory {
                param($p)
                Save-NsrShot $p $directory 'with'
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'sr_aaoff' 30
                Start-Sleep 4; Save-NsrShot $p $directory 'picture'
            }
        }
        'nsr-other' {
            Invoke-NsrRun @{ Sr = 'style=borderless;bb=1280x720;ui=0'; Input = 'NativeSR'; Demo = 'fps=60,restrict@360' } $directory {
                param($p)
                $null = Wait-NsrLine (Join-Path $directory 'demo-stdout.txt') 'action=restrict' 30
                Start-Sleep 2; Save-NsrShot $p $directory 'picture'
            }
        }
    }
}

function Assert-NsrCase([string]$name, [string]$directory, [string]$root) {
    $need = { param($condition, $text) if (-not $condition) { throw "${name}: $text" } }
    $read = {
        param($folder)
        $logs = @(Get-ChildItem -LiteralPath $folder -Filter 'OptiScaler-ReShade_*.log')
        & $need ($logs.Count -eq 1) "expected one add-on log in $folder, found $($logs.Count)"
        $data = @{ Log = [IO.File]::ReadAllLines($logs[0].FullName); Meta = [IO.File]::ReadAllLines((Join-Path $folder 'nsr-meta.txt'))
            Out = [IO.File]::ReadAllLines((Join-Path $folder 'demo-stdout.txt')); Folder = $folder }
        $data.Nsr = @($data.Log | Where-Object { $_ -match 'event=addon_nativesr ' })
        & $need (@($data.Log | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count -eq 1) "no clean logger_shutdown in $folder"
        & $need (($data.Meta -join ' ') -match '\bexit=0\b') "the demo did not end with exit code 0 in $folder"
        $modes = @([regex]::Matches(($data.Meta -join ' '), 'mode_(before|running|after)=(\d+x\d+)') | ForEach-Object { $_.Groups[2].Value } | Sort-Object -Unique)
        & $need ($modes.Count -eq 1) "the monitor mode changed: $($modes -join ' ')"
        $debug = Join-Path $folder 'debug-layers.txt'
        if ($DebugLayers -or ($data.Meta -join ' ') -match '\blayers=1\b') { & $need (Test-Path -LiteralPath $debug) 'debug-layers.txt is missing' }
        if (Test-Path -LiteralPath $debug) {
            $errors = @([IO.File]::ReadAllLines($debug) | Where-Object { $_ -match '^message .*severity=(ERROR|CORRUPTION)' -and -not ($folder -match 'msaa4-' -and $_ -match ' id=365 ') })
            & $need ($errors.Count -eq 0) "$($errors.Count) debug layer error(s); first: $($errors[0])"
        }
        return $data
    }
    $count = { param($data, $pattern) @($data.Nsr | Where-Object { $_ -match $pattern }).Count }
    $shot = { param($file) $path = Join-Path $directory "$file.png"; & $need (Test-Path -LiteralPath $path) "no capture $file.png"; $path }
    $alive = { param($data) & $need (([NsrHarness]::BlackShare((Join-Path $data.Folder 'picture.png'))) -lt 0.5) 'the picture is black' }
    $summary = {
        param($data, $pattern)
        & $need ((& $count $data "phase=summary $pattern") -eq 1) "summary is not '$pattern': $(@($data.Nsr -match 'phase=summary')[0])"
    }
    # What the game itself saw when the mouse was pressed against what was aimed at (+-1 pixel).
    $clicks = {
        param($data)
        & $need (($data.Meta -join ' ') -match 'focus=ok' -and @($data.Meta -match '^click .* sent=1$').Count -eq 9) 'UNVERIFIED the nine clicks could not be sent (no foreground)'
        $want = @($data.Meta | Where-Object { $_ -match '^click want=(\d+),(\d+)' } | ForEach-Object { $null = $_ -match '^click want=(\d+),(\d+)'; , @([int]$Matches[1], [int]$Matches[2]) })
        $got = @($data.Out | Where-Object { $_ -match '^sr_click ' })
        & $need ($got.Count -eq 9) "the game saw $($got.Count) of 9 clicks"
        for ($i = 0; $i -lt 9; $i++) {
            & $need ($got[$i] -match 'pixel_msg=(\d+),(\d+) pixel_poll=(\d+),(\d+)') 'unreadable sr_click line'
            $off = @(($Matches[1] - $want[$i][0]), ($Matches[2] - $want[$i][1]), ($Matches[3] - $want[$i][0]), ($Matches[4] - $want[$i][1])) | ForEach-Object { [Math]::Abs($_) } | Measure-Object -Maximum
            & $need ($off.Maximum -le 1) "click $($i + 1) landed $($off.Maximum) pixels off: $($got[$i])"
        }
        $others = @($data.Out | Where-Object { $_ -match '^sr_click_other ' })
        & $need ($others.Count -eq 9) "the game asked GetCursorInfo / GetMessagePos $($others.Count) of 9 times"
        for ($i = 0; $i -lt 9; $i++) {
            & $need ($others[$i] -match 'pixel_info=(-?\d+),(-?\d+) pixel_msgpos=(-?\d+),(-?\d+)') 'unreadable sr_click_other line'
            $off = @(($Matches[1] - $want[$i][0]), ($Matches[2] - $want[$i][1]), ($Matches[3] - $want[$i][0]), ($Matches[4] - $want[$i][1])) | ForEach-Object { [Math]::Abs($_) } | Measure-Object -Maximum
            & $need ($off.Maximum -le 1) "click $($i + 1) read by another call landed $($off.Maximum) pixels off: $($others[$i])"
        }
    }
    # The window as the game sees it before the emulation and after leaving it.
    $restored = {
        param($data)
        $states = @($data.Out | Where-Object { $_ -match '^sr_state ' })
        & $need ($states.Count -ge 3) 'not enough sr_state lines'
        $shape = { param($line) $null = $line -match '(window=\S+ style=\S+)'; $Matches[1] }
        $inside = @($states -match 'fullscreen=1')
        & $need ($inside.Count -ge 1) 'the game never saw itself fullscreen'
        & $need ($states[-1] -match 'windowed=1 fullscreen=0') 'the game did not leave fullscreen'
        $first = 0
        while ($states[$first] -notmatch 'fullscreen=1') { $first++ }
        & $need ($first -ge 1) 'no state from before fullscreen'
        $before = & $shape $states[$first - 1]
        & $need ((& $shape $states[-1]) -eq $before) "the window was not given back: $before then $(& $shape $states[-1])"
        & $need ((& $count $data 'phase=emulate state=off .*restored=1') -ge 1) 'no restored=1'
    }
    $scaled = {
        param($data, $game, $output, $dest)
        & $need ((& $count $data "phase=layout state=scaled game=$game client=\S+ output=$output .*dest=$dest ") -ge 1) "no scaled layout $game -> $output at $dest"
    }
    $silent = {
        param($data)
        & $need ((& $count $data 'phase=(hook|created|layout|emulate|skip|failed)') -eq 0) "NativeSR acted: $(@($data.Nsr)[-1])"
        & $alive $data
    }
    switch ($name) {
        { $_ -in 'nsr-off', 'nsr-game' } { $d = & $read $directory; & $silent $d }
        'nsr-ref' { $d = & $read $directory; & $silent $d }
        { $_ -in 'nsr-easu', 'nsr-bicubic', 'nsr-bilinear' } {
            $d = & $read $directory
            $filter = @{ 'nsr-easu' = 'easu'; 'nsr-bicubic' = 'bicubic'; 'nsr-bilinear' = 'bilinear' }[$name]
            & $scaled $d '1280x720' '1920x1080' '0,0,1920,1080'
            & $need ((& $count $d "phase=layout state=scaled .*filter=$filter ") -ge 1) "filter $filter did not run"
            & $need ((& $count $d 'phase=emulate') -eq 0) 'the window was taken over although it already was larger than the back buffer'
            & $summary $d 'presents=\d+ scaled=[1-9]\d* plain=0 failures=0 wrapper_alive=0'
            $picture = & $shot 'picture'
            $reference = Join-Path $root 'nsr-ref\picture.png'
            $stretch = Join-Path $root 'nsr-off\picture.png'
            & $need ((Test-Path -LiteralPath $reference) -and (Test-Path -LiteralPath $stretch)) 'UNVERIFIED needs the nsr-ref and nsr-off pictures'
            $own = [NsrHarness]::Difference($reference, $picture, $nsrSkipTop)
            $plain = [NsrHarness]::Difference($reference, $stretch, $nsrSkipTop)
            Write-Host ("NSR_IMAGE case={0} mad={1:N3} psnr={2:N2} stretch_mad={3:N3} stretch_psnr={4:N2}" -f $name, $own[0], $own[1], $plain[0], $plain[1])
            & $need ($own[0] -ge 0 -and $plain[0] -ge 0) 'picture sizes differ: the output is not the size of the window'
            & $need ($own[1] -gt 24) "the picture does not look like the reference (psnr $($own[1]))"
            if ($name -ne 'nsr-bilinear') { & $need ($own[1] -gt $plain[1]) "not closer to the native picture than the plain stretch (psnr $($own[1]) against $($plain[1]))" }
        }
        'nsr-window' {
            $d = & $read $directory
            & $scaled $d '1280x720' '1600x900' '0,0,1600,900'
            & $need ((& $count $d 'phase=emulate') -eq 0) 'the window was touched'
            # W1: the mouse is not converted; the game maps its window onto its picture by itself.
            & $clicks $d
            & $alive $d
        }
        { $_ -in 'nsr-w3', 'nsr-w3-nomouse', 'nsr-w3-norestore' } {
            $d = & $read $directory
            & $scaled $d '1280x720' '1920x1080' '0,0,1920,1080'
            & $need (@($d.Out -match '^sr_state .*fullscreen=1 desc=1280x720 client=1280x720 ').Count -ge 1) 'the game did not see its own mode'
            if ($name -eq 'nsr-w3') { & $clicks $d; & $restored $d; & $alive $d }
            else {
                $check = if ($name -eq 'nsr-w3-nomouse') { $clicks } else { $restored }
                $failed = $null
                try { & $check $d } catch { $failed = $_.Exception.Message }
                & $need ($failed -and $failed -notmatch 'UNVERIFIED') "the check did not catch the provoked failure: $failed"
                Write-Host "NSR_PROVOKED case=$name caught=$failed"
            }
        }
        'nsr-fill' {
            $d = & $read $directory
            & $scaled $d '1280x720' '1920x1080' '0,0,1920,1080'
            & $need ((& $count $d 'phase=emulate state=on') -eq 1 -and (& $count $d 'phase=emulate state=off .*restored=1') -eq 1) 'not filled and given back once'
            & $clicks $d; & $alive $d
        }
        'nsr-createfs43' {
            $d = & $read $directory
            & $scaled $d '1024x768' '1920x1080' '240,0,1680,1080'
            & $clicks $d; & $alive $d
        }
        { $_ -in 'nsr-lifecycle', 'nsr-black' } {
            $d = & $read $directory
            $problems = @()
            for ($i = 0; $i -le 6; $i++) {
                $a = Join-Path $directory "event$i-a.png"; $b = Join-Path $directory "event$i-b.png"
                if (-not (Test-Path -LiteralPath $a) -or -not (Test-Path -LiteralPath $b)) { $problems += "event$i missing"; continue }
                $black = [NsrHarness]::BlackShare($a)
                $moved = [NsrHarness]::Difference($a, $b, $nsrSkipTop)[0]
                if ($black -ge 0.5) { $problems += ('event{0} black {1:N2}' -f $i, $black) }
                elseif ($moved -lt 0.05) { $problems += "event$i stale" }
            }
            if ($name -eq 'nsr-black') {
                & $need (@($problems -match 'black').Count -ge 1) "the check did not see the provoked black picture: $($problems -join '; ')"
                Write-Host "NSR_PROVOKED case=$name caught=$($problems -join '; ')"
                return
            }
            & $need ($problems.Count -eq 0) ($problems -join '; ')
            foreach ($action in 'fullscreen', 'windowed', 'minimise', 'recreate', 'resize', 'restoresize') {
                & $need (@($d.Out -match "action=$action result=0x00000000").Count -ge 1) "demo action $action did not happen"
            }
            & $need ((& $count $d 'phase=created') -ge 2) 'the recreated swapchain was not wrapped again'
            & $need ((& $count $d 'phase=emulate state=on') -eq 2 -and (& $count $d 'phase=emulate state=off .*restored=1') -eq 2) 'fullscreen was not entered and left twice'
            & $summary $d 'presents=\d+ scaled=\d+ plain=\d+ failures=0 wrapper_alive=0'
        }
        'nsr-resizes' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_cycle n=100 ').Count -eq 1) 'fewer than 100 size changes'
            & $need ((& $count $d 'phase=game_resize width') -ge 100) "the add-on saw $(& $count $d 'phase=game_resize width') size changes"
            & $need ((& $count $d 'phase=layout state=scaled') -ge 100) 'not scaled after every change'
            & $summary $d 'presents=\d+ scaled=[1-9]\d* plain=\d+ failures=0 wrapper_alive=0'
            & $alive $d
            $memory = @($d.Meta | Where-Object { $_ -match '^memory change=' } | ForEach-Object {
                    $null = $_ -match 'private_mb=(\d+) gpu_mb=(\d+) handles=(\d+)'
                    , @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) })
            & $need ($memory.Count -eq 4) 'memory samples missing'
            $text = ($d.Meta -match '^memory ') -join '; '
            Write-Host "NSR_MEMORY $text"
            # Growth from change 40 to change 100 (the first changes fill caches).
            & $need (($memory[3][0] - $memory[1][0]) -lt 40 -and ($memory[3][1] - $memory[1][1]) -lt 40 -and ($memory[3][2] - $memory[1][2]) -lt 40) "memory or handles grow: $text"
        }
        'nsr-inject' {
            foreach ($step in $nsrInjects.Keys) {
                $d = & $read (Join-Path $directory $step)
                if ($nsrInjects[$step] -ne 'failed_later') {
                    $expected = if ($step -eq 'exception') { 'phase=failed ' } elseif ($nsrInjects[$step] -eq 'resources') { 'phase=failed step=resources ' } else { "phase=failed step=$step " }
                    & $need ((& $count $d $expected) -ge 1) "${step}: no '$expected' line"
                    & $need ((& $count $d 'phase=(created|layout)') -eq 0) "${step}: a wrapper was made anyway"
                }
                else {
                    & $need ((& $count $d 'phase=(failed_later|fallback)') -ge 1) "${step}: the failure was not logged"
                    & $need ((& $count $d 'phase=failed_later') -eq 1) "${step}: not logged exactly once"
                    & $need ((& $count $d 'phase=summary .* plain=[1-9]') -eq 1) "${step}: no plain stretch afterwards"
                }
                & $alive $d
            }
        }
        'nsr-fg' {
            $d = & $read $directory
            & $need ((& $count $d 'phase=config input=NativeSR result=refused reason=frame_generation_requested') -eq 1) 'not refused'
            & $need ((& $count $d 'phase=(hook|created)') -eq 0) 'NativeSR hooked together with frame generation'
            & $alive $d
        }
        { $_ -in 'nsr-blt', 'nsr-bgra', 'nsr-srgb' } {
            $d = & $read $directory
            $format = @{ 'nsr-blt' = 28; 'nsr-bgra' = 87; 'nsr-srgb' = 29 }[$name]
            & $need ((& $count $d "phase=created .*format=$format .*tearing=1") -eq 1) "not wrapped with format $format and tearing: $(@($d.Nsr -match 'phase=created')[0])"
            & $scaled $d '1280x720' '1920x1080' '0,0,1920,1080'
            & $summary $d 'presents=\d+ scaled=[1-9]\d* plain=0 failures=0 wrapper_alive=0'
            $reference = Join-Path $root 'nsr-ref\picture.png'
            & $need (Test-Path -LiteralPath $reference) 'UNVERIFIED needs the nsr-ref picture'
            $own = [NsrHarness]::Difference($reference, (& $shot 'picture'), $nsrSkipTop)
            $a = [NsrHarness]::Colour($reference); $b = [NsrHarness]::Colour((& $shot 'picture'))
            Write-Host ("NSR_IMAGE case={0} mad={1:N3} psnr={2:N2} rgb={3:N1},{4:N1},{5:N1} reference={6:N1},{7:N1},{8:N1}" -f $name, $own[0], $own[1], $b[0], $b[1], $b[2], $a[0], $a[1], $a[2])
            & $need ($own[1] -gt 24) "not the colours of the native picture (psnr $($own[1]))"
            foreach ($i in 0..2) { & $need ([Math]::Abs($a[$i] - $b[$i]) -lt 4) "channel $i differs: $($b[$i]) against $($a[$i])" }
        }
        'nsr-aspect' {
            $d = & $read $directory
            & $scaled $d '1024x768' '1600x900' '0,0,1600,900'
            & $need ((& $count $d 'phase=emulate') -eq 0) 'the window was touched'
            & $clicks $d; & $alive $d
        }
        'nsr-modes' {
            foreach ($order in 'modeA', 'modeB') {
                $d = & $read (Join-Path $directory $order)
                & $need (@($d.Out -match '^sr_taken size=960x540$').Count -eq 1) "${order}: the game got $(@($d.Out -match '^sr_taken')[0]) after asking for 960x540"
                & $scaled $d '960x540' '1920x1080' '0,0,1920,1080'
                & $alive $d
            }
        }
        'nsr-release' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_release_thread result=ok .*references_left=0').Count -eq 1) "release: $(@($d.Out -match '^sr_release_thread')[0])"
            & $need ((& $count $d 'phase=emulate state=off restored=0 reason=window_thread_busy later=1') -ge 1) 'the busy window thread was not noticed'
            $first = @($d.Nsr -match 'phase=emulate state=')
            & $need ($first.Count -ge 3 -and $first[2] -match 'state=off .*restored=1') 'the window was not given back when its thread took messages again'
            & $alive $d
        }
        'nsr-second' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_first_window reached=1$').Count -eq 1) "the first window's messages do not reach its procedure: $(@($d.Out -match '^sr_first_window')[0])"
            & $need ((& $count $d 'phase=emulate state=refused reason=other_window_subclassed') -ge 1) 'the second window was not refused'
            & $alive $d
        }
        'nsr-mt' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_mt protected=1').Count -eq 1) 'the other thread did not run'
            foreach ($n in 0..9) { & $need (([NsrHarness]::BlackShare((& $shot "frame$n"))) -lt 0.5) "capture $n is black" }
            & $summary $d 'presents=\d+ scaled=[1-9]\d* plain=0 failures=0 wrapper_alive=0'
        }
        'nsr-poll' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_fscycle changes=400').Count -eq 1) 'fewer than 400 changes'
            & $need ((& $count $d 'phase=emulate state=on') -ge 200) 'not emulated 200 times'
            & $summary $d 'presents=\d+ scaled=\d+ plain=\d+ failures=0 wrapper_alive=0'
            & $alive $d
        }
        'nsr-alttab' {
            $d = & $read $directory
            & $need (($d.Meta -join ' ') -match 'alttab_away sent=1 left=1' -and ($d.Meta -join ' ') -match 'alttab_back sent=1 returned=1') "UNVERIFIED Alt+Tab did not leave and return: $(@($d.Meta -match '^alttab') -join '; ')"
            & $alive $d
            & $need (([NsrHarness]::Difference((& $shot 'picture'), (& $shot 'later'), $nsrSkipTop)[0]) -ge 0.05) 'the picture is stale after returning'
            & $clicks $d
        }
        'nsr-redevice' {
            $d = & $read $directory
            $other = [NsrHarness]::Colour((& $shot 'other'))
            & $need ($other[1] -gt 100 -and $other[0] -lt 60 -and $other[2] -lt 90) "the other device's picture is not on screen: $($other -join ',')"
            & $need (@($d.Out -match 'action=redevice_back result=0x00000000').Count -eq 1) 'the game did not get its swapchain back'
            & $alive $d
            & $need (([NsrHarness]::Difference((& $shot 'picture'), (& $shot 'later'), $nsrSkipTop)[0]) -ge 0.05) 'the picture is stale afterwards'
            & $summary $d 'presents=\d+ scaled=\d+ plain=\d+ failures=0 wrapper_alive=0'
        }
        'nsr-altenter' {
            $plain = [IO.File]::ReadAllLines((Join-Path $directory 'offassoc\nsr-meta.txt'))
            Write-Host "NSR_ALTENTER offassoc (add-on without NativeSR, for comparison) $(@($plain -match '^(altenter|exit)') -join ' | ')"
            foreach ($variant in 'off', 'nsr', 'assoc') {
                $d = & $read (Join-Path $directory $variant)
                Write-Host "NSR_ALTENTER $variant $(@($d.Meta -match '^altenter') -join ' | ')"
                & $need (@($d.Meta -match '^altenter n=\d sent=1').Count -eq 2) "UNVERIFIED ${variant}: the keys could not be sent"
                & $alive $d
                if ($variant -ne 'off') { & $need ((& $count $d 'phase=(failed|failed_later) ') -eq 0) "${variant}: a failure was logged" }
                if ($variant -eq 'assoc') { & $need ((& $count $d 'phase=exclusive_undone hr=0x00000000') -ge 1) 'the real swapchain was left exclusive' }
            }
        }
        { $_ -in 'nsr-moving', 'nsr-hud' } {
            $hud = $name -eq 'nsr-hud'
            $runs = @{}
            foreach ($variant in $(if ($hud) { 'ref', 'off', 'nsr' } else { 'ref', 'off', 'nsr', 'objects' })) {
                $runs[$variant] = & $read (Join-Path $directory $variant)
                & $need (@($runs[$variant].Out -match '^sr_hold ').Count -eq 3) "${variant}: the scene was not held three times"
                foreach ($stop in $nsrStops) { $null = & $shot "$variant\stop$stop" }
            }
            & $scaled $runs['nsr'] '1280x720' '1920x1080' '0,0,1920,1080'
            & $summary $runs['nsr'] 'presents=\d+ scaled=[1-9]\d* plain=0 failures=0 wrapper_alive=0'
            $file = { param($a) Join-Path $directory "$a.png" }
            $area = { param($a, $b, $inside) [NsrHarness]::Area((& $file $a), (& $file $b), $nsrSkipTop, $nsrHudBox[0], $nsrHudBox[1], $nsrHudBox[2], $nsrHudBox[3], $inside) }
            foreach ($i in 0..2) {
                $stop = $nsrStops[$i]; $other = $nsrStops[($i + 1) % 3]
                if ($hud) {
                    $own = & $area "ref\stop$stop" "nsr\stop$stop" $true; $plain = & $area "ref\stop$stop" "off\stop$stop" $true
                    $ownRest = & $area "ref\stop$stop" "nsr\stop$stop" $false; $plainRest = & $area "ref\stop$stop" "off\stop$stop" $false
                    Write-Host ("NSR_HUD stop={0} hud_mad={1:N3} hud_psnr={2:N2} hud_stretch_psnr={3:N2} rest_mad={4:N3} rest_psnr={5:N2} rest_stretch_psnr={6:N2}" -f $stop, $own[0], $own[1], $plain[1], $ownRest[0], $ownRest[1], $plainRest[1])
                    & $need ($own[1] -gt 18 -and $ownRest[1] -gt 24) "stop ${stop}: HUD psnr $($own[1]), rest $($ownRest[1])"
                }
                else {
                    $moved = [NsrHarness]::Difference((& $file "objects\stop$stop"), (& $file "objects\stop$other"), $nsrSkipTop)[0]
                    $own = [NsrHarness]::Difference((& $file "ref\stop$stop"), (& $file "nsr\stop$stop"), $nsrSkipTop)
                    $plain = [NsrHarness]::Difference((& $file "ref\stop$stop"), (& $file "off\stop$stop"), $nsrSkipTop)
                    $old = [NsrHarness]::Difference((& $file "ref\stop$other"), (& $file "nsr\stop$stop"), $nsrSkipTop)
                    Write-Host ("NSR_MOVING stop={0} mad={1:N3} psnr={2:N2} stretch_mad={3:N3} stretch_psnr={4:N2} other_frame_psnr={5:N2} objects_alone_mad={6:N3}" -f $stop, $own[0], $own[1], $plain[0], $plain[1], $old[1], $moved)
                    & $need ($moved -gt 0.3) "the objects did not move between $stop and $other (mad $moved)"
                    & $need ($own[1] -gt 24 -and $own[1] -gt $plain[1]) "stop ${stop}: psnr $($own[1]) against $($plain[1]) of the plain stretch"
                    & $need ($own[1] -gt $old[1] + 3) "stop ${stop}: not told apart from another frame ($($own[1]) against $($old[1]))"
                }
            }
        }
        'nsr-wmsize' {
            foreach ($variant in 'full', 'fill') {
                $d = & $read (Join-Path $directory $variant)
                $sizes = @($d.Out -match '^sr_wmsize size=')
                & $need ($sizes.Count -ge 1) "${variant}: the game did not resize from WM_SIZE"
                & $need (@($sizes | Where-Object { $_ -notmatch 'size=1280x720 result=0x00000000' }).Count -eq 0) "${variant}: the game's buffers became $($sizes -join ' | ')"
                & $scaled $d '1280x720' '1920x1080' '0,0,1920,1080'
                & $clicks $d
                & $need (([NsrHarness]::BlackShare((Join-Path $d.Folder 'picture.png'))) -lt 0.5) "${variant}: black"
            }
        }
        'nsr-moved' {
            foreach ($variant in 'move', 'retarget', 'same') {
                $d = & $read (Join-Path $directory $variant)
                & $need (($d.Meta -join ' ') -match 'shot picture size=1920x1080') "${variant}: the window no longer covers the monitor: $(@($d.Meta -match '^shot picture')[0])"
                & $alive $d
                if ($variant -eq 'move') { & $scaled $d '1280x720' '1920x1080' '0,0,1920,1080'; & $clicks $d }
                if ($variant -eq 'retarget') {
                    & $need (@($d.Out -match '^sr_wmsize size=960x540 result=0x00000000').Count -ge 1) "the game did not get its new size: $(@($d.Out -match '^sr_wmsize') -join ' | ')"
                    & $scaled $d '960x540' '1920x1080' '0,0,1920,1080'; & $clicks $d
                }
                if ($variant -eq 'same') {
                    $sizes = @($d.Out -match '^sr_wmsize size=')
                    Write-Host "NSR_SAME wm_size=$($sizes.Count)"
                    & $need ($sizes.Count -eq 2) "a ResizeTarget to the size it already has sent WM_SIZE: $($sizes.Count) messages"
                }
            }
        }
        'nsr-noresize' {
            foreach ($variant in 'inject', 'waitflag', 'later') {
                $d = & $read (Join-Path $directory $variant)
                & $alive $d
                $moved = [NsrHarness]::Difference((Join-Path $d.Folder 'picture.png'), (Join-Path $d.Folder 'later.png'), $nsrSkipTop)[0]
                Write-Host "NSR_NORESIZE $variant moved=$moved failed_lines=$(& $count $d 'phase=failed_later') summary=$(@($d.Nsr -match 'phase=summary')[0] -replace '.*phase=summary ')"
                & $need ($moved -ge 0.05) "${variant}: the picture is stale (moved $moved)"
                if ($variant -eq 'inject') {
                    & $need ((& $count $d 'phase=failed_later step=resize ') -eq 1) 'the failure was not logged once'
                    & $summary $d 'presents=\d+ scaled=0 plain=[1-9]\d* failures=[12] wrapper_alive=0'
                }
                elseif ($variant -eq 'later') {
                    & $need ((& $count $d 'phase=failed_later step=resize ') -eq 1) 'the failure was not logged once'
                    & $need (([NsrHarness]::BlackShare((Join-Path $d.Folder 'picture.png'))) -lt 0.3) 'later: black'
                    # Back at a size the real swapchain already has: the chosen filter returns.
                    & $need (@($d.Nsr -match 'phase=layout ')[-1] -match 'client=1600x900 output=1600x900 .*filter=easu') 'later: the filter did not come back with the old size'
                    & $summary $d 'presents=\d+ scaled=[1-9]\d* plain=\d+ failures=1 wrapper_alive=0'
                }
                else {
                    & $need (@($d.Out -match 'action=waitflag result=0x00000000').Count -eq 1) 'demo action did not happen'
                    & $summary $d 'presents=\d+ scaled=[1-9]\d* plain=0 failures=0 wrapper_alive=0'
                }
            }
        }
        'nsr-releasing' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_release left=0').Count -eq 1) 'the release did not end'
            & $need (@($d.Out -match 'action=release_recreate result=0x00000000').Count -eq 1) 'no new swapchain'
            & $need (@($d.Out -match '^sr_wmsize_releasing').Count -eq 0) 'WM_SIZE reached the game while Release was running'
            & $alive $d
        }
        'nsr-otherchain' {
            foreach ($variant in 'msaa4-off', 'msaa4-nsr', 'overlap-off', 'overlap-nsr') {
                $d = & $read (Join-Path $directory $variant)
                $colour = [NsrHarness]::Colour((& $shot "$variant\other"))
                $green = $colour[1] -gt 100 -and $colour[0] -lt 60
                $result = @($d.Out -match '^fg_test action=(msaa4|overlap) result=')[0] -replace '.*result='
                $line = @($d.Nsr -match 'phase=(fallback|skip)') | ForEach-Object { $_ -replace '.*event=addon_nativesr ' }
                Write-Host "NSR_OTHERCHAIN $variant create=$result shown=$([int]$green) log=$($line -join ' / ')"
                if ($variant -like '*-off') { & $need $green "${variant}: the control shows nothing" }
                elseif (-not $green) { & $need (($line -join ' ') -match 'result=blt_may_not_show') "${variant}: nothing shown and no reason logged" }
                & $alive $d
            }
            # Error 365 with a multisampled swapchain on the window also without the add-on: never more than in that control.
            $topology = { param($v) @(Get-Content -LiteralPath (Join-Path $directory "$v\debug-layers.txt") -ErrorAction SilentlyContinue | Where-Object { $_ -match ' id=365 ' }).Count }
            & $need ((& $topology 'msaa4-nsr') -le (& $topology 'msaa4-off')) "msaa4: more debug layer errors with NativeSR than without: $(& $topology 'msaa4-nsr') / $(& $topology 'msaa4-off')"
        }
        'nsr-minfull' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_minfull iconic=0 before=(\S+) after=\1$').Count -eq 1) "the window did not come back: $(@($d.Out -match '^sr_minfull')[0])"
            & $alive $d
        }
        'nsr-refused' {
            $d = & $read $directory
            & $need ((& $count $d 'phase=emulate state=refused') -eq 1) "$(& $count $d 'phase=emulate state=refused') refusal lines"
            & $alive $d
        }
        'nsr-dlss' {
            $d = & $read $directory
            & $need (@($d.Out -match '^sr_aaoff').Count -eq 1) 'the game did not switch its upscaler off'
            $states = @($d.Nsr | Where-Object { $_ -match 'phase=layout state=(\w+)' } | ForEach-Object { $null = $_ -match 'phase=layout state=(\w+)'; $Matches[1] })
            Write-Host "NSR_DLSS states=$($states -join ',')"
            & $need ($states -contains 'game_upscaler') "NativeSR did not yield: $($states -join ',')"
            & $need ($states[-1] -eq 'scaled') "no scaling again after DLSS stopped: $($states -join ',')"
            & $need (([NsrHarness]::BlackShare((& $shot 'with'))) -lt 0.5) 'black with DLSS'
            & $alive $d
        }
        'nsr-other' {
            $d = & $read $directory
            & $need (@($d.Out -match 'action=restrict result=0x00000000').Count -ge 1) 'demo action did not happen'
            & $need ((& $count $d 'phase=skip reason=restricted_output ') -eq 1) "expected the other window to be skipped with a reason: $(@($d.Nsr -match 'phase=skip') -join ' | ')"
            & $alive $d
        }
    }
}

$passed = 0
$unverified = 0
$failures = New-Object System.Collections.Generic.List[string]
foreach ($nsrCase in $nsrCases) {
    $directory = Join-Path $output $nsrCase
    try {
        if (-not $Replay) {
            if (Get-Process -Name 'ngx_dlss_demo', 'ngx_dlss_demo_av', 'PresentMon-*' -ErrorAction SilentlyContinue) { throw "${nsrCase}: a demo or PresentMon is already running" }
            Invoke-NsrCase $nsrCase $directory
        }
        elseif (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw "${nsrCase}: no case folder in the replay (leave it out with -AddonNativeSRCase)" }
        Assert-NsrCase $nsrCase $directory $output
        Write-Output "PASS $nsrCase"
        $passed++
    }
    catch {
        if ($_.Exception.Message -match 'UNVERIFIED') { $unverified++; Write-Output "UNVERIFIED ${nsrCase}: $($_.Exception.Message)" }
        else {
            $failures.Add($nsrCase)
            Write-Output "HARNESS_FAILURE ${nsrCase}: $($_.Exception.Message)"
            if (-not $ContinueOnError) { break }
        }
    }
}
Write-Output "HARNESS_SUMMARY passed=$passed failed=$($failures.Count) pass_log_only=0 unverified=$unverified not_selected=$notSelected"
$script:NativeSRExitCode = if ($failures.Count) { 1 } else { 0 }
