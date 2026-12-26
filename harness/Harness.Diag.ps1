# Harness.Diag.ps1 - part of dx11-diagnostic-harness-V3.ps1, -DiagOnly (E1.14f diagnostic round; runs and exits, opt-in only).
# Case 'writes': every effect of the scene bench alone against the same scene without it (frame 40, still camera and one
# sideways pan, 1920x1080, no anti-aliasing): on the effect's pixels, is depth written, is a motion vector written and is it
# right (against mv_true), how much does the colour change. Lights and shadows have no region of their own: their pixels are
# those whose colour differs from the baseline by more than 3 of 255. Case 'capture': NativeSR's own pictures
# (OPTISCALER_ADDON_NATIVESR_CAPTURE) against the screen copy of the same held frames (rows 48 down), a moving run against
# the same, and nothing captured without the variable. -ReplayDir reads saved case folders. 'capture' needs the screen.
$allowed = @('DiagOnly', 'DiagCase', 'Executable', 'MediaPath', 'OutputPath', 'SecondsPerCase', 'ShaderPath',
    'ContinueOnError', 'FastExit', 'ReplayDir')
foreach ($boundName in $PSBoundParameters.Keys) {
    if ($allowed -notcontains $boundName) { throw "-DiagOnly cannot be combined with -$boundName" }
}
. (Join-Path $HarnessParts 'Harness.CompareLib.ps1')

$diagCases = 'writes', 'capture'
$notSelected = 0
if ($DiagCase) {
    $wanted = @($DiagCase -split ',' | Where-Object { $_ })
    $unknown = @($wanted | Where-Object { $diagCases -notcontains $_ })
    if (-not $wanted.Count -or $unknown.Count) { throw "unknown or empty -DiagCase: $($unknown -join ', ')" }
    $notSelected = $diagCases.Count - $wanted.Count
    $diagCases = @($diagCases | Where-Object { $wanted -contains $_ })
}

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.IO;
using System.IO.Compression;
public static class DiagWrites
{
    static byte[] Unzip(string path)
    {
        using (var i = File.OpenRead(path))
        using (var z = new GZipStream(i, CompressionMode.Decompress))
        using (var m = new MemoryStream()) { z.CopyTo(m); return m.ToArray(); }
    }
    static float[] Floats(string path) { var b = Unzip(path); var f = new float[b.Length / 4]; Buffer.BlockCopy(b, 0, f, 0, b.Length); return f; }
    // Folders of the run with the effect and of the run without it. region < 0: the pixels whose colour differs by more
    // than 3 (HUD and 'skip' regions apart). hud: the colour as presented, else before the HUD.
    // { pixels, share with other depth, share with other mv_game, pixels with a valid truth, mean |mv_true|,
    //   mean |mv_game - mv_true|, share of those off by more than 0.5 px, mean colour change, share changed by more than 3,
    //   share of sky }
    public static double[] Measure(string with, string without, int region, int[] skip, bool hud)
    {
        var depth = Floats(with + "\\f40_depth.raw.gz"); var depth0 = Floats(without + "\\f40_depth.raw.gz");
        var game = Floats(with + "\\f40_mv_game.raw.gz"); var game0 = Floats(without + "\\f40_mv_game.raw.gz");
        var truth = Floats(with + "\\f40_mv_true.raw.gz");
        var map = Unzip(with + "\\f40_region.raw.gz");
        var name = hud ? "\\f40_colour_hud.raw.gz" : "\\f40_colour.raw.gz";
        var colour = Unzip(with + name); var colour0 = Unzip(without + name);
        int n = map.Length;
        if (depth.Length != n || depth0.Length != n || game.Length != 2 * n || game0.Length != 2 * n || truth.Length != 2 * n ||
            colour.Length != 4 * n || colour0.Length != 4 * n)
            throw new InvalidDataException("layers of different sizes in " + with);
        long pixels = 0, z = 0, moved = 0, valid = 0, off = 0, changed = 0, sky = 0;
        double length = 0, error = 0, sum = 0;
        for (int i = 0; i < n; i++)
        {
            int difference = 0; double mean = 0;
            for (int c = 0; c < 3; c++) { int d = Math.Abs(colour[i * 4 + c] - colour0[i * 4 + c]); difference = Math.Max(difference, d); mean += d; }
            if (region >= 0) { if (map[i] != region) continue; }
            else if (difference <= 3 || (map[i] >= 9 && map[i] <= 11) || Array.IndexOf(skip, (int)map[i]) >= 0) continue;
            pixels++; sum += mean / 3; if (difference > 3) changed++;
            if (depth[i] >= 1f) sky++;
            if (Math.Abs(depth[i] - depth0[i]) > 1e-6f) z++;
            if (Math.Abs(game[i * 2] - game0[i * 2]) > 0.01f || Math.Abs(game[i * 2 + 1] - game0[i * 2 + 1]) > 0.01f) moved++;
            float tx = truth[i * 2], ty = truth[i * 2 + 1];
            if (float.IsNaN(tx)) continue;
            valid++;
            double dx = game[i * 2] - tx, dy = game[i * 2 + 1] - ty, e = Math.Sqrt(dx * dx + dy * dy);
            length += Math.Sqrt((double)tx * tx + (double)ty * ty); error += e; if (e > 0.5) off++;
        }
        double p = Math.Max(1, pixels), v = Math.Max(1, valid);
        return new double[] { pixels, z / p, moved / p, valid, length / v, error / v, off / v, sum / p, changed / p, sky / p };
    }
}
'@

# name, bench tokens, tokens of the baseline, region id (-1 = colour difference), regions left out, HUD colour, what the
# game writes: 'geometry' (depth and motion), 'none' (neither)
$diagEffects = @(
    @{ Name = 'beam'; Tokens = 'beam=regular;speed=3'; Base = ''; Region = 1; Writes = 'geometry' }
    @{ Name = 'cables'; Tokens = 'cables'; Base = ''; Region = 7; Writes = 'geometry' }
    @{ Name = 'wall'; Tokens = 'wall'; Base = ''; Region = 8; Writes = 'geometry' }
    @{ Name = 'particles'; Tokens = 'particles'; Base = ''; Region = 4; Writes = 'none' }
    @{ Name = 'fire'; Tokens = 'fire'; Base = ''; Region = 5; Writes = 'none' }
    @{ Name = 'glass'; Tokens = 'glass'; Base = ''; Region = 6; Writes = 'none' }
    @{ Name = 'fire-light'; Tokens = 'fire=light'; Base = 'fire'; Region = -1; Skip = , 5; Writes = 'none' }
    @{ Name = 'lamp-fixed'; Tokens = 'lamp;light=fixed'; Base = ''; Region = -1; Writes = 'none' }
    @{ Name = 'lamp-dynamic'; Tokens = 'lamp;light=dynamic'; Base = ''; Region = -1; Writes = 'none' }
    @{ Name = 'spot-fixed'; Tokens = 'spot;light=fixed'; Base = ''; Region = -1; Writes = 'none' }
    @{ Name = 'spot-dynamic'; Tokens = 'spot;light=dynamic'; Base = ''; Region = -1; Writes = 'none' }
    @{ Name = 'shadow-beam'; Tokens = 'beam=regular;speed=3'; Base = 'beam=regular;shadow=off;speed=3'; Region = -1; Skip = 1, 2, 3; Writes = 'none' }
    @{ Name = 'shadow-light'; Tokens = 'shadow=light;light=dynamic'; Base = ''; Region = -1; Writes = 'none' }
    @{ Name = 'hud-opaque'; Tokens = 'hud=text'; Base = ''; Region = 9; Hud = $true; Writes = 'none' }
    @{ Name = 'hud-translucent'; Tokens = 'hud=text'; Base = ''; Region = 10; Hud = $true; Writes = 'none' }
    @{ Name = 'hud-moving'; Tokens = 'hud=moving'; Base = ''; Region = 11; Hud = $true; Writes = 'none' }
)
$CompareRows['bench'] = @{ Aa = 'none'; Layers = 'colour/colour_hud/depth/mv_game/mv_true/region' }
$diagMotions = 'still', 'pan'

function Get-DiagRunName([string]$tokens, [string]$motion) {
    $name = if ($tokens) { $tokens -replace '[=;]', '-' } else { 'empty' }
    return "$name.$motion"
}

function Assert-DiagWrites([string]$directory) {
    $need = { param($condition, $message) if (-not $condition) { throw "writes: $message" } }
    $runs = @{}
    foreach ($effect in $diagEffects) { foreach ($motion in $diagMotions) { foreach ($tokens in $effect.Tokens, $effect.Base) { $runs[(Get-DiagRunName $tokens $motion)] = 1 } } }
    foreach ($name in $runs.Keys) {
        $folder = Join-Path $directory $name
        & $need (Test-Path -LiteralPath $folder -PathType Container) "no folder for run $name"
        $f = Get-CompareFacts $folder
        & $need ($f.Exit -eq '0') "$name exit=$($f.Exit)"
        & $need $f.CleanLog "$name add-on log did not close cleanly"
        & $need ($f.DumpRender -eq '1920x1080') "$name render size: the dump holds '$($f.DumpRender)'"
    }
    $rows = foreach ($effect in $diagEffects) {
        foreach ($motion in $diagMotions) {
            $skip = [int[]]@($effect.Skip | Where-Object { $null -ne $_ })
            $v = [DiagWrites]::Measure((Join-Path $directory (Get-DiagRunName $effect.Tokens $motion)),
                (Join-Path $directory (Get-DiagRunName $effect.Base $motion)), $effect.Region, $skip, [bool]$effect.Hud)
            $row = [pscustomobject]@{ effect = $effect.Name; camera = $motion; pixels = [long]$v[0]; depth_written = [math]::Round($v[1], 4)
                motion_written = [math]::Round($v[2], 4); valid = [long]$v[3]; true_px = [math]::Round($v[4], 3); error_px = [math]::Round($v[5], 3)
                wrong_share = [math]::Round($v[6], 4); colour_change = [math]::Round($v[7], 2); changed_share = [math]::Round($v[8], 4); sky = [math]::Round($v[9], 4) }
            Write-Host ("DIAG writes effect={0} camera={1} pixels={2} depth_written={3:N3} motion_written={4:N3} true_px={5:N2} error_px={6:N2} wrong={7:N3} colour={8:N1} changed={9:N3} sky={10:N3}" -f `
                $row.effect, $row.camera, $row.pixels, $row.depth_written, $row.motion_written, $row.true_px, $row.error_px, $row.wrong_share, $row.colour_change, $row.changed_share, $row.sky)
            $row
        }
    }
    # A replay reads saved evidence: it writes nothing there.
    if (-not $Replay) { $rows | Export-Csv (Join-Path $directory 'writes.csv') -NoTypeInformation }
    foreach ($row in $rows) {
        $effect = $diagEffects | Where-Object { $_.Name -eq $row.effect }
        $at = "$($row.effect) ($($row.camera))"
        & $need ($row.pixels -ge 100) "$at has $($row.pixels) pixels: the effect does not show"
        & $need ($row.changed_share -gt 0.5) "$at changes the colour of only $($row.changed_share) of its pixels"
        # A verdict on the vectors needs a truth on the pixels: nearly all of a surface; particles born in this frame have none.
        $moves = $row.effect -in 'particles', 'fire' -and $row.camera -eq 'still'
        if ($effect.Writes -ne 'none' -or $moves) {
            $least = if ($moves) { 0.85 } else { 0.99 }
            & $need ($row.valid -ge $least * $row.pixels) "$at has a true motion vector on only $($row.valid) of its $($row.pixels) pixels"
        }
        if ($effect.Writes -eq 'none') {
            & $need ($row.depth_written -lt 0.001) "$at writes depth on $($row.depth_written) of its pixels"
            & $need ($row.motion_written -lt 0.001) "$at writes motion on $($row.motion_written) of its pixels"
        }
        else {
            # Cables, wall and beam against the empty scene: their own depth; motion differs only when it or the camera moves.
            & $need ($row.depth_written -gt 0.9) "$at writes depth on only $($row.depth_written) of its pixels"
            & $need ($row.wrong_share -lt 0.05) "$at motion vectors are wrong on $($row.wrong_share) of its pixels"
            if ($row.camera -eq 'pan' -or $row.effect -eq 'beam') { & $need ($row.motion_written -gt 0.9) "$at writes motion on only $($row.motion_written) of its pixels" }
        }
    }
    foreach ($name in 'particles', 'fire') {
        $row = $rows | Where-Object { $_.effect -eq $name -and $_.camera -eq 'still' }
        & $need ($row.wrong_share -gt 0.5) "$name (still): the game's zero motion is right on $(1 - $row.wrong_share) of its pixels, so the effect does not move"
    }
}

function Assert-DiagCapture([string]$directory) {
    $need = { param($condition, $message) if (-not $condition) { throw "capture: $message" } }
    $frames = 113..120
    foreach ($name in 'held', 'moving', 'off') {
        $folder = Join-Path $directory $name
        & $need (Test-Path -LiteralPath $folder -PathType Container) "no folder for run $name"
        $f = Get-CompareFacts $folder
        & $need ($f.Exit -eq '0') "$name exit=$($f.Exit)"
        & $need $f.CleanLog "$name add-on log did not close cleanly"
        & $need ($f.NativeSR -eq '1280x720 client=1920x1080 output=1920x1080') "$name did not scale: '$($f.NativeSR)'"
        $lines = @(Get-ChildItem -LiteralPath $folder -Filter 'OptiScaler-ReShade_*.log' | ForEach-Object { [IO.File]::ReadAllLines($_.FullName) } |
                Where-Object { $_ -match 'event=addon_nativesr phase=capture' })
        $files = @(if (Test-Path -LiteralPath (Join-Path $folder 'capture')) { Get-ChildItem -LiteralPath (Join-Path $folder 'capture') -Filter '*.png' })
        if ($name -eq 'off') {
            & $need ($lines.Count -eq 0 -and $files.Count -eq 0) "captured without the variable (log lines=$($lines.Count), pictures=$($files.Count))"
            continue
        }
        & $need ([bool]($lines -match 'phase=capture_config result=on first=113 last=120$')) "$name capture was not switched on"
        $done = @($lines | ForEach-Object { if ($_ -match 'phase=capture result=ok frame=(\d+) tagged=1 present=(\d+) state=scaled width=1920 height=1080') { [pscustomobject]@{ Frame = [int]$Matches[1]; Present = [int]$Matches[2] } } })
        & $need (($done.Frame -join ',') -eq ($frames -join ',')) "$name captured frames '$($done.Frame -join ',')', wanted 113..120 tagged by the bench"
        foreach ($n in $frames) { & $need (Test-Path -LiteralPath (Join-Path $folder "capture\f$n.png")) "$name has no picture of frame $n" }
        if ($name -eq 'moving') {
            foreach ($i in 1..7) { & $need ($done[$i].Present -eq $done[$i - 1].Present + 1) "moving frames are not consecutive presents ($($done[$i - 1].Present) then $($done[$i].Present))" }
        }
    }
    foreach ($n in $frames) {
        $other = if ($n -eq 120) { 119 } else { $n + 1 }
        $screen = Join-Path $directory "held\f$n.png"
        & $need (Test-Path -LiteralPath $screen) "no screen copy of frame $n"
        $without = [Cmp]::Difference($screen, (Join-Path $directory "off\f$n.png"), 48)[0]
        & $need ($without -lt 0.5) "capturing changed the picture of frame $n (mad=$without)"
        foreach ($name in 'held', 'moving') {
            $same = [Cmp]::Difference((Join-Path $directory "$name\capture\f$n.png"), $screen, 48)[0]
            $next = [Cmp]::Difference((Join-Path $directory "$name\capture\f$n.png"), (Join-Path $directory "held\f$other.png"), 48)[0]
            Write-Host ("DIAG capture run={0} frame={1} mad_screen={2:N4} mad_screen_frame{3}={4:N3}" -f $name, $n, $same, $other, $next)
            & $need ($same -lt 0.5 -and $next -gt 3) "wrong frame: $name capture of frame $n against the screen copy of frame $n mad=$same, of frame $other mad=$next"
        }
    }
}

$passed = 0; $failed = 0
foreach ($case in $diagCases) {
    $directory = Join-Path $output $case
    try {
        if (-not $Replay) {
            $exe = (Resolve-Path -LiteralPath $Executable).Path
            $media = (Resolve-Path -LiteralPath $MediaPath).Path
            if ($case -eq 'writes') {
                foreach ($motion in $diagMotions) {
                    foreach ($tokens in @($diagEffects | ForEach-Object { $_.Tokens; $_.Base } | Select-Object -Unique)) {
                        $all = (@($tokens, $(if ($motion -eq 'pan') { 'pan=h' })) | Where-Object { $_ }) -join ';'
                        # A baseline with nothing still needs the bench on: 'speed=1' changes nothing by itself.
                        if (-not $all) { $all = 'speed=1' }
                        Invoke-CompareRun $exe $media @{ Row = 'bench'; Quality = 'quality'; Tokens = $all; Frames = , 40; Fps = 100 } (Join-Path $directory (Get-DiagRunName $tokens $motion))
                    }
                }
            }
            else {
                $spec = @{ Row = 'nativesr'; Quality = 'quality'; Tokens = 'all;pan=h'; Fps = 100 }
                Invoke-CompareRun $exe $media ($spec + @{ Frames = 113..120; Capture = '113-120' }) (Join-Path $directory 'held')
                Invoke-CompareRun $exe $media ($spec + @{ Frames = 113..120 }) (Join-Path $directory 'off')
                Invoke-CompareRun $exe $media ($spec + @{ ExitFrame = 123; Capture = '113-120' }) (Join-Path $directory 'moving')
            }
        }
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw "${case}: no case folder" }
        if ($case -eq 'writes') { Assert-DiagWrites $directory } else { Assert-DiagCapture $directory }
        Write-Output "PASS $case"
        $passed++
    }
    catch {
        $failed++
        Write-Output "HARNESS_FAILURE ${case}: $($_.Exception.Message)"
        if (-not $ContinueOnError) { break }
    }
}
Write-Output "HARNESS_SUMMARY passed=$passed failed=$failed pass_log_only=0 unverified=0 not_selected=$notSelected"
$script:DiagExitCode = if ($failed) { 1 } else { 0 }
