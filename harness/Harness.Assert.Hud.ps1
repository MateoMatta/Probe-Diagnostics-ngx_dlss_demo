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

# E1.9 (criterion C4, audit item A13). The add-on locates the HUD-less copy and the opacity mask by the SetPrivateData tag the demo
# puts on them, and repeats the change-in-HUD check from its own staging copies on the same sampled frames (30/60/90/120).
# A13 decision: the C++ PASS condition of the demo (TD_Hud.cpp, changed_in_hud > 0) stays a plain "the HUD changed something"; the
# real threshold lives HERE (V3): changed_in_hud >= 99 % of hud_pixels, for the demo's own line (Assert-HudResources, same rule) and for
# the add-on's addon_hud_check line below.
# Checks: one addon_hud_observe (enabled) and one summary (errors=0); every demo hud_resources sample has an addon_hud_resources with
# status=ok and the SAME hudless/mask pointers; an addon_hud_check with the same hud/opaque/translucent pixel counts, mask_invalid=0,
# changed_in_hud >= 99 % of hud_pixels and within 1 % of hud_pixels of the demo's changed_in_hud. Negative control (demo tag skipped):
# status=missing -> FAIL.
$script:AddonHudMinChangedPercent = 99
function Assert-AddonHudObserve($trace, $addon, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $demoSamples = @($trace | Where-Object { $_ -match '\bevent=hud_resources frame=\d+ ' })
    if ($demoSamples.Count -lt 3) { throw "${caseName}: expected >=3 demo hud_resources samples, got $($demoSamples.Count)" }
    $tagLines = @($trace | Where-Object { $_ -match '\bevent=hud_tag ' })
    $tagStatus = if ($tagLines.Count -eq 1 -and $tagLines[0] -match '\bstatus=(\w+)$') { $Matches[1] } else { "lines=$($tagLines.Count)" }
    $observe = @($addon | Where-Object { $_ -match '\bevent=addon_hud_observe mode=enabled env=OPTISCALER_ADDON_HUD_OBSERVE ' })
    if ($observe.Count -ne 1) { throw "${caseName}: expected exactly one addon_hud_observe mode=enabled line, saw $($observe.Count) (OPTISCALER_ADDON_HUD_OBSERVE unset?)" }
    $resLines = @($addon | Where-Object { $_ -match '\bevent=addon_hud_resources\b' })
    if ($resLines.Count -eq 0) { throw "${caseName}: add-on logged 0 addon_hud_resources events" }
    $addonRes = @{}
    foreach ($line in $resLines) {
        if ($line -notmatch '\bevent=addon_hud_resources frame=(\d+) hudless=0x([0-9A-Fa-f]+) mask=0x([0-9A-Fa-f]+) status=(ok|missing)$') { throw "${caseName}: malformed addon_hud_resources: $line" }
        if ($Matches[4] -ne 'ok') { throw "${caseName}: addon_hud_resources status=$($Matches[4]) on frame $($Matches[1]) (hudless=0x$($Matches[2]) mask=0x$($Matches[3])); demo hud_tag status=${tagStatus}: the add-on did not find the tagged HUD-less/mask textures" }
        if ($addonRes.ContainsKey($Matches[1])) { throw "${caseName}: duplicate addon_hud_resources on frame $($Matches[1])" }
        $addonRes[$Matches[1]] = @([Convert]::ToUInt64($Matches[2], 16), [Convert]::ToUInt64($Matches[3], 16))
    }
    $addonCheck = @{}
    foreach ($line in @($addon | Where-Object { $_ -match '\bevent=addon_hud_check\b' })) {
        if ($line -notmatch '\bevent=addon_hud_check frame=(\d+) size=\d+x\d+ hud_pixels=(\d+) opaque_pixels=(\d+) translucent_pixels=(\d+) mask_invalid=(\d+) changed_in_hud=(\d+) changed_pct=([0-9.]+) status=ok$') { throw "${caseName}: addon_hud_check failed or malformed: $line" }
        if ($addonCheck.ContainsKey($Matches[1])) { throw "${caseName}: duplicate addon_hud_check on frame $($Matches[1])" }
        $addonCheck[$Matches[1]] = @($Matches[0..7])
    }
    $sum = @($addon | Where-Object { $_ -match '\bevent=addon_hud_observe_summary samples=(\d+) ok=(\d+) missing=0 errors=0$' })
    if ($sum.Count -ne 1) { throw "${caseName}: expected exactly one addon_hud_observe_summary with missing=0 errors=0, saw $($sum.Count)" }
    $paired = 0; $minPercent = 100.0; $maxDelta = 0.0; $hudPixelsSeen = 0
    foreach ($line in $demoSamples) {
        if ($line -notmatch '\bevent=hud_resources frame=(\d+) hudless=([0-9A-Fa-f]+) .*\bmask=([0-9A-Fa-f]+) .*\bhud_pixels=(\d+) opaque_pixels=(\d+) translucent_pixels=(\d+) .*\bchanged_in_hud=(\d+) status=') { throw "${caseName}: malformed demo hud_resources: $line" }
        $frame = $Matches[1]; $demoPtr = @([Convert]::ToUInt64($Matches[2], 16), [Convert]::ToUInt64($Matches[3], 16))
        $demoHud = [long]$Matches[4]; $demoOpaque = [long]$Matches[5]; $demoTranslucent = [long]$Matches[6]; $demoChanged = [long]$Matches[7]
        if (-not $addonRes.ContainsKey($frame)) { throw "${caseName}: demo hud_resources on frame $frame has no addon_hud_resources" }
        if ($addonRes[$frame][0] -ne $demoPtr[0]) { throw "${caseName}: frame ${frame}: hudless pointer differs: demo 0x$($demoPtr[0].ToString('X')) addon 0x$($addonRes[$frame][0].ToString('X'))" }
        if ($addonRes[$frame][1] -ne $demoPtr[1]) { throw "${caseName}: frame ${frame}: mask pointer differs: demo 0x$($demoPtr[1].ToString('X')) addon 0x$($addonRes[$frame][1].ToString('X'))" }
        if (-not $addonCheck.ContainsKey($frame)) { throw "${caseName}: frame ${frame}: addon_hud_resources ok but no addon_hud_check" }
        $c = $addonCheck[$frame]
        $addonHud = [long]$c[2]; $addonChanged = [long]$c[6]
        if ($addonHud -ne $demoHud -or [long]$c[3] -ne $demoOpaque -or [long]$c[4] -ne $demoTranslucent) { throw "${caseName}: frame ${frame}: add-on mask pixels hud=$addonHud opaque=$($c[3]) translucent=$($c[4]) != demo hud=$demoHud opaque=$demoOpaque translucent=$demoTranslucent" }
        if ([long]$c[5] -ne 0) { throw "${caseName}: frame ${frame}: add-on mask_invalid=$($c[5])" }
        if ($addonChanged * 100 -lt $addonHud * $script:AddonHudMinChangedPercent) { throw "${caseName}: frame ${frame}: addon changed_in_hud=$addonChanged is below $($script:AddonHudMinChangedPercent) % of hud_pixels=$addonHud" }
        $delta = [math]::Abs($addonChanged - $demoChanged)
        if ($delta * 100 -gt $addonHud) { throw "${caseName}: frame ${frame}: addon changed_in_hud=$addonChanged inconsistent with demo changed_in_hud=$demoChanged (difference above 1 % of hud_pixels=$addonHud)" }
        $minPercent = [math]::Min($minPercent, 100.0 * $addonChanged / $addonHud)
        $maxDelta = [math]::Max($maxDelta, $delta)
        $hudPixelsSeen = $addonHud
        ++$paired
    }
    if ($resLines.Count -ne $demoSamples.Count -or $addonCheck.Count -ne $demoSamples.Count) { throw "${caseName}: add-on $($resLines.Count) addon_hud_resources / $($addonCheck.Count) addon_hud_check for $($demoSamples.Count) demo samples" }
    Write-Output ("ADDON_HUD_OBSERVE case=$caseName demo_samples=$($demoSamples.Count) paired=$paired pointers_equal=2/2 hud_pixels=$hudPixelsSeen addon_changed_min_pct=" + $minPercent.ToString('0.####', [cultureinfo]::InvariantCulture) + " max_changed_delta_vs_demo=$maxDelta threshold_pct=$($script:AddonHudMinChangedPercent) demo_tag=$tagStatus status=pass")
}

# E1.10 (criterion K1). The add-on initialises only Config + State + the core logger when OPTISCALER_ADDON_CORE_INIT=1. "No hooks" is MEASURED by
# the add-on (API prologue hashes + module IAT, before vs after; hooks_installed = number of changed entries) and re-measured at shutdown.
# Checks: exactly one core_init line (no error variants) with config=1 state=1 hooks_installed=0 logger=1 and a non-trivial measurement
# (probes >= 10, iat_entries >= 10), exactly one core_shutdown with hooks_installed=0 logger_closed=1 after it, and the core log file
# (OptiScaler-Core_<pid>.log) present in the results folder, non-empty, with no error-level line.
function Assert-AddonCoreInit($addon, $caseDirectory, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $initLines = @($addon | Where-Object { $_ -match '\bevent=core_init\b' })
    if ($initLines.Count -ne 1) { throw "${caseName}: expected exactly one core_init line, saw $($initLines.Count) (OPTISCALER_ADDON_CORE_INIT unset or init failed): $($initLines -join ' | ')" }
    if ($initLines[0] -notmatch '\bevent=core_init config=1 state=1 hooks_installed=0 logger=1 ini=([01]) probes=(\d+) iat_entries=(\d+) changed_prologues=0 changed_iat=0 core_log=(OptiScaler-Core_\d+\.log)$') {
        throw "${caseName}: core_init does not report config=1 state=1 hooks_installed=0 logger=1 (changed_prologues=0 changed_iat=0): $($initLines[0])"
    }
    $ini = $Matches[1]; $probes = [int]$Matches[2]; $iatEntries = [int]$Matches[3]; $coreLogName = $Matches[4]
    if ($probes -lt 10 -or $iatEntries -lt 10) { throw "${caseName}: core_init measurement is trivial (probes=$probes iat_entries=$iatEntries)" }
    $shutdown = @($addon | Where-Object { $_ -match '\bevent=core_shutdown\b' })
    if ($shutdown.Count -ne 1 -or $shutdown[0] -notmatch '\bevent=core_shutdown hooks_installed=0 changed_prologues=0 changed_iat=0 logger_closed=1$') {
        throw "${caseName}: expected exactly one core_shutdown with hooks_installed=0 logger_closed=1, saw $($shutdown.Count): $($shutdown -join ' | ')"
    }
    $initIndex = [array]::IndexOf(@($addon), $initLines[0]); $shutdownIndex = [array]::IndexOf(@($addon), $shutdown[0])
    if ($initIndex -lt 0 -or $shutdownIndex -le $initIndex) { throw "${caseName}: core_shutdown does not come after core_init" }
    $coreLogs = @(Get-ChildItem -LiteralPath $caseDirectory -Filter 'OptiScaler-Core_*.log')
    if ($coreLogs.Count -ne 1 -or $coreLogs[0].Name -ne $coreLogName) { throw "${caseName}: expected the core log $coreLogName in the results, found $(@($coreLogs | ForEach-Object { $_.Name }) -join ',')" }
    if ($coreLogs[0].Length -le 0) { throw "${caseName}: core log $coreLogName is empty" }
    $coreText = @(Get-Content -LiteralPath $coreLogs[0].FullName)
    if (-not @($coreText | Where-Object { $_ -match 'OptiScaler core initialised inside the ReShade add-on' }).Count) { throw "${caseName}: core log has no initialisation line" }
    $coreErrors = @($coreText | Where-Object { $_ -match '^\[[0-9:.]+\] \[E\] ' })
    if ($coreErrors.Count) { throw "${caseName}: core log has $($coreErrors.Count) error-level line(s); first: $($coreErrors[0])" }
    Write-Output "ADDON_CORE_INIT case=$caseName config=1 state=1 hooks_installed=0 probes=$probes iat_entries=$iatEntries ini=$ini core_log=$coreLogName core_log_bytes=$($coreLogs[0].Length) shutdown_hooks=0 status=pass"
}
