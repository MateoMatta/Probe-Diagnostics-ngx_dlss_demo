# Harness.Assert.SceneMip.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Scene jitter/mip/sampling shared checks and -SceneMipOnly. Original V2 lines 2245-2326 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($SceneJitterOnly -or $SceneMipOnly -or $SceneSamplingOnly) {
            Add-Type -AssemblyName System.Drawing
            Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
public static class SceneTextureDigest {
    public static string Read(string path) {
        using (var bitmap = new Bitmap(path))
        using (var hash = SHA256.Create())
        using (var swapped = SHA256.Create()) {
            var data = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height),
                ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try {
                var bgra = new byte[bitmap.Width * 4];
                var rgba = new byte[bgra.Length];
                for (int y = 0; y < bitmap.Height; ++y) {
                    Marshal.Copy(IntPtr.Add(data.Scan0, y * data.Stride), bgra, 0, bgra.Length);
                    for (int x = 0; x < bgra.Length; x += 4) {
                        rgba[x] = bgra[x + 2]; rgba[x + 1] = bgra[x + 1];
                        rgba[x + 2] = bgra[x]; rgba[x + 3] = bgra[x + 3];
                    }
                    hash.TransformBlock(rgba, 0, rgba.Length, rgba, 0);
                    swapped.TransformBlock(bgra, 0, bgra.Length, bgra, 0);
                }
                hash.TransformFinalBlock(new byte[0], 0, 0);
                swapped.TransformFinalBlock(new byte[0], 0, 0);
                return bitmap.Width + " " + bitmap.Height + " " +
                    BitConverter.ToString(hash.Hash).Replace("-", "").ToLowerInvariant() + " " +
                    BitConverter.ToString(swapped.Hash).Replace("-", "").ToLowerInvariant();
            } finally { bitmap.UnlockBits(data); }
        }
    }
}
'@
            $sourceFiles = @{ arch = 'sponza_arch_ddn.png'; bricks = 'spnza_bricks_a_ddn.png' }
            foreach ($name in @('arch', 'bricks')) {
                $event = if ($SceneMipOnly -or $SceneSamplingOnly) { 'scene_mip_base' } else { 'scene_texture_digest' }
                $digest = @($trace | Where-Object { $_ -match "\bframe=120 event=$event name=$name\b" })
                if ($digest.Count -ne 1 -or $digest[0] -notmatch '\bwidth=(\d+) height=(\d+) (?:mip=0|levels=11) rgba_sha256=([0-9a-f]{64})\b') {
                    throw "$($case.Name): missing source texture digest for $name"
                }
                $gpuWidth = [int]$Matches[1]; $gpuHeight = [int]$Matches[2]; $gpuDigest = $Matches[3]
                $file = Join-Path (Join-Path $MediaPath 'Sponza\textures') $sourceFiles[$name]
                $cpu = [SceneTextureDigest]::Read($file).Split(' ')
                if ([int]$cpu[0] -ne $gpuWidth -or [int]$cpu[1] -ne $gpuHeight -or
                    $cpu[2] -ne $gpuDigest -or $cpu[3] -eq $gpuDigest) {
                    throw "$($case.Name): source texture mismatch or ineffective channel-swap control for $name"
                }
                Write-Output "SCENE_SOURCE_TEXTURE name=$name size=${gpuWidth}x$gpuHeight mip=0 rgba_sha256=$gpuDigest channel_swap_rejected=1"
            }
        }
        if ($SceneMipOnly) {
            foreach ($name in @('arch', 'bricks')) {
                $levels = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_mip_result status=pass name=$name\b" })
                if ($levels.Count -ne 10) { throw "$($case.Name): missing mip levels for $name" }
                $totalChannels = 0L; $totalRejected = 0L; $maxError = 0; $chainMaxError = 0
                foreach ($level in 1..10) {
                    $line = @($levels | Where-Object { $_ -match "\blevel=$level\b" })
                    if ($line.Count -ne 1 -or $line[0] -notmatch '\bwidth=(\d+) height=(\d+) channels=(\d+) mismatches=0 max_error_quarters=(\d+) nearest_rejected=(\d+) chain_mismatches=0 chain_max_error=(\d+)\b') {
                        throw "$($case.Name): invalid mip $level for $name"
                    }
                    $width=[int]$Matches[1]; $height=[int]$Matches[2]; $channels=[long]$Matches[3]
                    $errorQuarters=[int]$Matches[4]; $rejected=[long]$Matches[5]; $chainError=[int]$Matches[6]
                    $expected = 1024 -shr $level
                    if ($width -ne $expected -or $height -ne $expected -or $channels -ne $width * $height * 4 -or $errorQuarters -gt 4 -or $chainError -gt $level) {
                        throw "$($case.Name): invalid mip dimensions or tolerance for $name level $level"
                    }
                    $totalChannels += $channels; $totalRejected += $rejected
                    $maxError = [math]::Max($maxError, $errorQuarters)
                    $chainMaxError = [math]::Max($chainMaxError, $chainError)
                }
                if ($totalRejected -lt 1000 -or
                    @($trace | Where-Object { $_ -match "\bframe=120 event=scene_mip_controls status=pass name=$name nearest_rejected=$totalRejected\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                    throw "$($case.Name): mip control or DLSS evaluation failed for $name"
                }
                Write-Output "SCENE_MIPS name=$name levels=10 channels=$totalChannels mismatches=0 max_error_quarters=$maxError nearest_rejected=$totalRejected chain_mismatches=0 chain_max_error=$chainMaxError"
            }
        }
