# Harness.Assert.Hud.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Assert-Frame1Mv, Assert-HudResources. Original V2 lines 395-439 moved as-is (only $PSScriptRoot -> $DemoRoot).
# E1.3: frame-1 motion vectors straight from the G-buffer pass (before RenderMotionVectors / the clear). With identical previous
# and current camera the vectors must be ~0. Threshold 0.01 px: the fixed build measures a constant 0.001953 (= 2^-9, float/half
# rounding of the reprojection, identical in all 10 runs) while the garbage seen before the fix was >= 159.5. (First guess 0.001 was
# below that rounding floor and was raised after the AFTER runs, see E1.3 report.)
$script:Frame1MvMaxAbs = 0.01
function Assert-Frame1Mv($trace, $caseName) {
    $lines = @($trace | Where-Object { $_ -match '\bframe=1 event=mv_sanity stage=pre_clear\b' })
    if ($lines.Count -ne 1) { Write-Output "FRAME1_MV case=$caseName stage=pre_clear frame=1 lines=$($lines.Count) status=error"; throw "${caseName}: expected exactly one mv_sanity stage=pre_clear frame=1 line, found $($lines.Count)" }
    $line = $lines[0]
    if ($line -notmatch '\bnonfinite=(\d+) out_of_range=(\d+) max_abs=([0-9.eE+-]+) ') { Write-Output "FRAME1_MV case=$caseName malformed status=error"; throw "${caseName}: malformed pre_clear line: $line" }
    $nonfinite = [long]$Matches[1]; $outOfRange = [long]$Matches[2]; $maxAbs = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
    $post = @($trace | Where-Object { $_ -match '\bframe=1 event=mv_sanity stage=post_render_mv\b' })
    $postText = if ($post.Count -eq 1 -and $post[0] -match '\bnonfinite=(\d+) out_of_range=(\d+) max_abs=([0-9.eE+-]+) ') { " post_render_mv_nonfinite=$($Matches[1]) post_render_mv_out_of_range=$($Matches[2]) post_render_mv_max_abs=$($Matches[3])" } else { '' }
    $ok = ($nonfinite -eq 0 -and $outOfRange -eq 0 -and $maxAbs -le $script:Frame1MvMaxAbs)
    $status = if ($ok) { 'pass' } else { 'error' }
    Write-Output "FRAME1_MV case=$caseName stage=pre_clear frame=1 nonfinite=$nonfinite out_of_range=$outOfRange max_abs=$maxAbs threshold=$($script:Frame1MvMaxAbs)$postText status=$status"
    if (-not $ok) { throw "${caseName}: frame-1 pre_clear MV not clean (nonfinite=$nonfinite out_of_range=$outOfRange max_abs=$maxAbs, threshold $($script:Frame1MvMaxAbs))" }
}

# Asserts the demo's event=hud_resources samples (>=3, all pass, zero mismatches, HUD present, negative control changed_in_hud>0).
function Assert-HudResources($trace, $caseName) {
    $samples = @($trace | Where-Object { $_ -match '\bevent=hud_resources\b' })
    if ($samples.Count -lt 3) { throw "${caseName}: expected >=3 hud_resources samples, got $($samples.Count)" }
    $last = $null
    foreach ($line in $samples) {
        if ($line -notmatch '\bstatus=pass\b') { throw "${caseName}: hud_resources sample not passing: $line" }
        $v = @{}
        foreach ($key in @('hud_pixels', 'opaque_pixels', 'translucent_pixels', 'outside_mismatch', 'opaque_mismatch', 'translucent_mismatch', 'mask_invalid', 'changed_in_hud')) {
            if ($line -notmatch "\b$key=(\d+)\b") { throw "${caseName}: hud_resources missing ${key}: $line" }
            $v[$key] = [long]$Matches[1]
        }
        foreach ($zero in @('outside_mismatch', 'opaque_mismatch', 'translucent_mismatch', 'mask_invalid')) {
            if ($v[$zero] -ne 0) { throw "${caseName}: hud_resources $zero=$($v[$zero]): $line" }
        }
        foreach ($positive in @('hud_pixels', 'opaque_pixels', 'translucent_pixels', 'changed_in_hud')) {
            if ($v[$positive] -le 0) { throw "${caseName}: hud_resources $positive=$($v[$positive]): $line" }
        }
        # The two HUD elements must partition the HUD, and the HUD must change (almost) every pixel it covers.
        if ($v.opaque_pixels + $v.translucent_pixels -ne $v.hud_pixels) { throw "${caseName}: hud_resources opaque+translucent != hud_pixels: $line" }
        if ($v.changed_in_hud * 100 -lt $v.hud_pixels * 99) { throw "${caseName}: hud_resources negative control too weak (changed_in_hud < 99% of hud_pixels): $line" }
        $last = $v
    }
    Write-Output "HUD_RESOURCES case=$caseName samples=$($samples.Count) hud_pixels=$($last.hud_pixels) opaque=$($last.opaque_pixels) translucent=$($last.translucent_pixels) outside_mismatch=0 negative_control=changed_in_hud:$($last.changed_in_hud) status=pass"
}

