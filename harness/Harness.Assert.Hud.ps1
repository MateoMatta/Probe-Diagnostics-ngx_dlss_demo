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
function Assert-AddonCoreInit($addon, $caseDirectory, $caseName, $AllowedCoreErrorPattern = $null) {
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
    # E1.11a: the 0x0 negative control makes the core log its own error lines; only those (allowed pattern) are tolerated.
    if ($AllowedCoreErrorPattern) { $coreErrors = @($coreErrors | Where-Object { $_ -notmatch $AllowedCoreErrorPattern }) }
    if ($coreErrors.Count) { throw "${caseName}: core log has $($coreErrors.Count) error-level line(s); first: $($coreErrors[0])" }
    Write-Output "ADDON_CORE_INIT case=$caseName config=1 state=1 hooks_installed=0 probes=$probes iat_entries=$iatEntries ini=$ini core_log=$coreLogName core_log_bytes=$($coreLogs[0].Length) shutdown_hooks=0 status=pass"
}

# E1.11a (criterion K2, partial: create and release only, no evaluation). From the ReShade present callback the add-on runs 100 create/release
# cycles of a native FSR 2.2 DX11 feature through its own NVSDK_NGX_D3D11_* entry points (route D5) and one negative control (output 0x0).
# Checks: exactly one route line (init_result=1, hooks_before=0), exactly one negative-control line (result=error control=zero_output, no crash),
# exactly one result=ok line (backend=fsr22 cycles=100 hooks_installed=0 render=320x180 display=640x360) with handles_after == handles_before,
# no other addon_upscale_create / addon_upscale_cycle line (a failed cycle or an unexpected error would show up as one), order route < control < ok.
function Assert-AddonUpscaleCreate($addon, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $all = @($addon)
    $route = @($all | Where-Object { $_ -match '\bevent=addon_upscale_route\b' })
    if ($route.Count -ne 1 -or $route[0] -notmatch '\bevent=addon_upscale_route route=ngx_in_process init=NVNGXDx11InputInit init_result=1 dlss_enabled=0 upscaler=fsr22 overlay_menu=1 hooks_before=0 render=320x180 display=640x360 size_source=c1_constant$') {
        throw "${caseName}: expected exactly one valid addon_upscale_route line (init_result=1 hooks_before=0 fsr22 overlay_menu=1), saw $($route.Count): $($route -join ' | ')"
    }
    $creates = @($all | Where-Object { $_ -match '\bevent=addon_upscale_create\b' })
    $cycles = @($all | Where-Object { $_ -match '\bevent=addon_upscale_cycle\b' })
    if ($cycles.Count -ne 0) { throw "${caseName}: $($cycles.Count) addon_upscale_cycle error line(s); first: $($cycles[0])" }
    $control = @($creates | Where-Object { $_ -match '\bcontrol=zero_output\b' })
    if ($control.Count -ne 1 -or $control[0] -notmatch '\bevent=addon_upscale_create result=error control=zero_output backend=fsr22 out=0x0 reason=zero_output_size create_result=-?\d+ core_feature_inited=[01]$') {
        throw "${caseName}: expected exactly one negative-control line (result=error control=zero_output out=0x0), saw $($control.Count): $($control -join ' | ')"
    }
    $main = @($creates | Where-Object { $_ -notmatch '\bcontrol=zero_output\b' })
    if ($main.Count -ne 1) { throw "${caseName}: expected exactly one main addon_upscale_create line, saw $($main.Count): $($main -join ' | ')" }
    if ($main[0] -notmatch '\bevent=addon_upscale_create result=ok backend=fsr22 cycles=100 handles_before=(\d+) handles_after=(\d+) hooks_installed=0 route=ngx_in_process render=320x180 display=640x360 warmup_cycles=30 handles_init=(\d+) handles_cycle1=(\d+) hooks_before=0 private_kb_before=(\d+) private_kb_after=(\d+) elapsed_ms=(\d+)$') {
        throw "${caseName}: main line is not result=ok backend=fsr22 cycles=100 hooks_installed=0 render=320x180 display=640x360 warmup_cycles=30: $($main[0])"
    }
    $before = [int]$Matches[1]; $after = [int]$Matches[2]; $init = [int]$Matches[3]; $cycle1 = [int]$Matches[4]; $privBefore = [long]$Matches[5]; $privAfter = [long]$Matches[6]; $elapsed = [long]$Matches[7]
    if ($before -le 0 -or $after -le 0) { throw "${caseName}: handle counts are trivial (before=$before after=$after)" }
    # handles_before is the steady-state count after the one-time warm-up (cycles 1..30; growth was last seen between cycle 2 and cycle 20 in six earlier runs); the warm-up growth itself is reported, not hidden.
    if ($after -ne $before) { throw "${caseName}: handles_after=$after differs from handles_before=$before over the create/release cycles 30..100 (handles_init=$init handles_cycle1=$cycle1)" }
    # The series (cycles 1,2,5,10,20..100) must be flat after the warm-up (a host thread may hold a transient handle: tolerance 4 on single samples, not on the endpoints).
    $series = @($all | Where-Object { $_ -match '\bevent=addon_upscale_handles cycle=(\d+) handles=(\d+)$' } | ForEach-Object { [void]($_ -match 'cycle=(\d+) handles=(\d+)$'); [pscustomobject]@{ Cycle = [int]$Matches[1]; Handles = [int]$Matches[2] } })
    if ($series.Count -lt 12) { throw "${caseName}: expected the handle series (cycles 1,2,5,10..100), saw $($series.Count) samples" }
    foreach ($sample in @($series | Where-Object { $_.Cycle -ge 30 })) {
        if ([math]::Abs($sample.Handles - $before) -gt 4) { throw "${caseName}: handle count at cycle $($sample.Cycle) is $($sample.Handles), steady-state baseline is $before (tolerance 4 per sample)" }
    }
    $addonArray = @($addon)
    $routeIndex = [array]::IndexOf($addonArray, $route[0]); $controlIndex = [array]::IndexOf($addonArray, $control[0]); $mainIndex = [array]::IndexOf($addonArray, $main[0])
    if ($routeIndex -lt 0 -or $controlIndex -le $routeIndex -or $mainIndex -le $controlIndex) { throw "${caseName}: addon_upscale lines are not ordered route < control < ok" }
    Write-Output "ADDON_UPSCALE_CREATE case=$caseName backend=fsr22 cycles=100 handles_before=$before handles_after=$after handles_init=$init handles_cycle1=$cycle1 warmup_cycles=30 hooks_installed=0 control_zero_output=error private_kb_before=$privBefore private_kb_after=$privAfter elapsed_ms=$elapsed status=pass"
}

# E1.11b thresholds. All values are on the mapping x/(1+x) of the linear images (mean absolute difference per channel).
# bilinear_mad bounds are sanity bounds only: above the minimum the output is not the plain bilinear upscale within rounding, below the
# maximum it is not gross garbage. They do NOT tell FSR apart from other trivial upscales.
# Discrimination (upscale-eval only), calibrated on run-20261221-161313: on frames with input_stddev above ContrastStdDevMin, FSR is closer
# to the demo's DLSS output than every trivial upscale of the same render image (plain, jitter-compensated, anti-jitter bilinear, nearest)
# by at least DlssMargin, on at least ContrastMinFrames frames. It shows FSR differs from those four in the direction of DLSS; it is not a
# quality measurement and was calibrated only on this scene.
$script:UpscaleSampleFrames = @(120, 240, 480, 960, 1920)
$script:UpscaleMinSamples = 3
$script:UpscaleBilinearMadMin = 0.00015
$script:UpscaleBilinearMadMax = 0.02
$script:UpscaleContrastStdDevMin = 0.03
$script:UpscaleDlssMargin = 1.10
$script:UpscaleContrastMinFrames = 3
$script:UpscaleControlStdDevMax = 0.005
$script:UpscaleControlExpectedMean = @(0.333333, 0.2, 0.428571)   # 0.5/1.5, 0.25/1.25, 0.75/1.75
$script:UpscaleControlMeanTolerance = 0.01
$script:UpscaleMinDistinctValues = 8
$script:UpscaleFollowSampleAfter = 30
function Assert-AddonUpscaleEval($trace, $addon, $caseName) {
    $strict = $caseName -eq 'upscale-eval'
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $inv = [cultureinfo]::InvariantCulture
    $num = { param($t) [double]::Parse($t, $inv) }
    $all = @($addon)
    $mode = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_mode mode=enabled env=OPTISCALER_ADDON_UPSCALE_EVAL ' })
    if ($mode.Count -ne 1) { throw "${caseName}: expected exactly one addon_upscale_eval_mode line, saw $($mode.Count) (OPTISCALER_ADDON_UPSCALE_EVAL unset?)" }
    $errors = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_error\b' })
    if ($errors.Count -ne 0) { throw "${caseName}: $($errors.Count) addon_upscale_eval_error line(s); first: $($errors[0])" }
    $demoFlags = @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_create_flags\b' } | ForEach-Object { if ($_ -match '\bflags=0x([0-9A-Fa-f]+) ') { [Convert]::ToInt32($Matches[1], 16) } } | Sort-Object -Unique)
    if ($demoFlags.Count -ne 1) { throw "${caseName}: expected one demo ngx_dx11_create_flags value, saw $($demoFlags.Count)" }
    $create = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_create\b' })
    if ($create.Count -lt 1) { throw "${caseName}: no addon_upscale_eval_create line" }
    $features = @()
    foreach ($line in $create) {
        if ($line -notmatch '\bevent=addon_upscale_eval_create result=ok frame=(\d+) backend=fsr22 route=ngx_in_process render=(\d+x\d+) output=(\d+x\d+) format=10 create_flags=0x([0-9A-F]+) flags_source=eval_param_block hdr=([01]) depth_inverted=([01]) auto_exposure=([01]) low_res_mv=([01]) jittered_mv=([01]) exposure_texture=1 handles_before=(\d+)$') {
            throw "${caseName}: invalid addon_upscale_eval_create (result=ok backend=fsr22 flags from the parameter block): $line"
        }
        $features += [pscustomobject]@{ Frame = [int]$Matches[1]; Render = $Matches[2]; Output = $Matches[3]; Flags = [Convert]::ToInt32($Matches[4], 16); Effective = @([int]$Matches[5], [int]$Matches[6], [int]$Matches[7], [int]$Matches[8], [int]$Matches[9]) }
    }
    if ($features[0].Frame -ne 1) { throw "${caseName}: the first feature was created on frame $($features[0].Frame), expected 1" }
    $recreate = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_recreate\b' })
    if ($recreate.Count -ne ($features.Count - 1)) { throw "${caseName}: $($recreate.Count) addon_upscale_eval_recreate lines for $($features.Count) creations" }
    for ($k = 0; $k -lt $recreate.Count; ++$k) {
        if ($recreate[$k] -notmatch '\bevent=addon_upscale_eval_recreate frame=(\d+) reason=(size|create_flags) old_render=(\S+) old_output=(\S+) old_flags=0x([0-9A-F]+) new_render=(\S+) new_output=(\S+) new_flags=0x([0-9A-F]+)$') { throw "${caseName}: malformed addon_upscale_eval_recreate: $($recreate[$k])" }
        $old = $features[$k]; $new = $features[$k + 1]
        if ([int]$Matches[1] -ne $new.Frame -or $Matches[3] -ne $old.Render -or $Matches[4] -ne $old.Output -or $Matches[6] -ne $new.Render -or $Matches[7] -ne $new.Output) { throw "${caseName}: addon_upscale_eval_recreate does not match the creations around it: $($recreate[$k])" }
    }
    if ($strict) {
        if ($features.Count -ne 1 -or $features[0].Render -ne '320x180' -or $features[0].Output -ne '640x360') { throw "${caseName}: expected exactly one feature render=320x180 output=640x360, saw $(@($features | ForEach-Object { "$($_.Render)>$($_.Output)@$($_.Frame)" }) -join ', ')" }
    }
    # The add-on features must follow the demo: same sequence of (render, output) sizes as the demo's own frame lines.
    $demoSizes = @()
    foreach ($line in $trace) {
        if ($line -match '\bevent=frame mode=DLSS .* render=(\d+x\d+) display=(\d+x\d+) ') {
            $size = "$($Matches[1])>$($Matches[2])"
            if ($demoSizes.Count -eq 0 -or $demoSizes[$demoSizes.Count - 1] -ne $size) { $demoSizes += $size }
        }
    }
    $addonSizes = @()
    foreach ($feature in $features) {
        $size = "$($feature.Render)>$($feature.Output)"
        if ($addonSizes.Count -eq 0 -or $addonSizes[$addonSizes.Count - 1] -ne $size) { $addonSizes += $size }
    }
    if ($demoSizes.Count -eq 0 -or ($demoSizes -join ',') -ne ($addonSizes -join ',')) { throw "${caseName}: add-on feature sizes $($addonSizes -join ',') differ from the demo's $($demoSizes -join ',')" }
    if ($caseName -like 'resource-resize*' -and ($features.Count -lt 3 -or $addonSizes[0] -eq $addonSizes[1] -or $addonSizes[$addonSizes.Count - 1] -ne $addonSizes[0])) { throw "${caseName}: the add-on feature did not follow the resize and back: $($addonSizes -join ',')" }
    $flags = $features[0].Flags
    if (@($features | Where-Object { $_.Flags -ne $flags }).Count) { throw "${caseName}: create flags differ between creations" }
    if ($flags -ne $demoFlags[0]) { throw "${caseName}: add-on create_flags=0x$($flags.ToString('X')) differ from the demo's 0x$($demoFlags[0].ToString('X'))" }
    # NGX bits: IsHDR=1, MVLowRes=2, MVJittered=4, DepthInverted=8, AutoExposure=64; the feature must report the same effective flags.
    $effective = $features[0].Effective
    $expected = @(1, 8, 64, 2, 4 | ForEach-Object { if ($flags -band $_) { 1 } else { 0 } })
    if (($effective -join ',') -ne ($expected -join ',')) { throw "${caseName}: effective feature flags hdr,depth_inverted,auto_exposure,low_res_mv,jittered_mv=$($effective -join ',') differ from the create flags ($($expected -join ','))" }

    $evaluates = @{}; $params = @{}
    foreach ($line in @($all | Where-Object { $_ -match '\bevent=addon_ngx_evaluate\b' })) { if ($line -match '\bframe=(\d+) present=\d+ color=0x([0-9A-F]+) output=0x([0-9A-F]+) depth=0x([0-9A-F]+) mv=0x([0-9A-F]+) ') { $evaluates[[int]$Matches[1]] = @($Matches[2], $Matches[3], $Matches[4], $Matches[5]) } }
    foreach ($line in @($all | Where-Object { $_ -match '\bevent=addon_ngx_params\b' })) { if ($line -match '\bframe=(\d+) .*\bjitter=(\S+) mv_scale=(\S+) reset=(-?\d+) ') { $params[[int]$Matches[1]] = @($Matches[2], $Matches[3], $Matches[4]) } }

    $summary = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_summary\b' })
    if ($summary.Count -ne 1 -or $summary[0] -notmatch '\bevent=addon_upscale_eval_summary evaluates=(\d+) succeeded=(\d+) failures=(\d+) samples=(\d+) control_done=(\d+) features_created=(\d+) releases=(\d+) release_reason=(\S+) handles_before=(\d+) handles_after=(\d+) hooks_installed=(\d+)$') {
        throw "${caseName}: expected exactly one addon_upscale_eval_summary, saw $($summary.Count): $($summary -join ' | ')"
    }
    $total = [int]$Matches[1]; $succeeded = [int]$Matches[2]; $failures = [int]$Matches[3]; $sampleCount = [int]$Matches[4]
    $controlDone = [int]$Matches[5]; $created = [int]$Matches[6]; $releases = [int]$Matches[7]; $reason = $Matches[8]
    $handlesBefore = [int]$Matches[9]; $handlesAfter = [int]$Matches[10]; $hooks = [int]$Matches[11]
    if ($total -ne $evaluates.Count -or $succeeded -ne $total -or $failures -ne 0) { throw "${caseName}: summary evaluates=$total succeeded=$succeeded failures=$failures for $($evaluates.Count) addon_ngx_evaluate lines" }
    if ($created -ne $features.Count -or $releases -ne $features.Count -or $reason -ne 'destroy_swapchain' -or $controlDone -ne 1) { throw "${caseName}: summary features_created=$created releases=$releases release_reason=$reason control_done=$controlDone (expected $($features.Count), $($features.Count), destroy_swapchain, 1)" }
    if ($hooks -ne 0) { throw "${caseName}: summary reports hooks_installed=$hooks" }
    if ($handlesBefore -le 0 -or $handlesAfter -le 0) { throw "${caseName}: handle counts are trivial (before=$handlesBefore after=$handlesAfter)" }
    $release = @($all | Where-Object { $_ -match '\bevent=addon_upscale_release\b' })
    if ($release.Count -ne 1 -or $release[0] -notmatch '\bevent=addon_upscale_release reason=destroy_swapchain features=1 handles_after=\d+ hooks_installed=0 elapsed_ms=\d+$') { throw "${caseName}: expected exactly one addon_upscale_release at destroy_swapchain with hooks_installed=0, saw $($release.Count): $($release -join ' | ')" }

    $samples = @($all | Where-Object { $_ -match '\bevent=addon_upscale result=' })
    $followFrames = @()
    for ($k = 1; $k -lt $features.Count; ++$k) {
        $follow = $features[$k].Frame + $script:UpscaleFollowSampleAfter
        if ($follow -le $total -and ($k + 1 -ge $features.Count -or $follow -lt $features[$k + 1].Frame)) { $followFrames += $follow }
    }
    $expectedFrames = @(@($script:UpscaleSampleFrames | Where-Object { $_ -le $total }) + $followFrames | Sort-Object -Unique)
    if ($expectedFrames.Count -lt $script:UpscaleMinSamples) { throw "${caseName}: only $total evaluates: fewer than $($script:UpscaleMinSamples) sample frames were reached" }
    if ($samples.Count -ne $expectedFrames.Count -or $sampleCount -ne $samples.Count) { throw "${caseName}: $($samples.Count) addon_upscale samples (summary $sampleCount) for expected frames $($expectedFrames -join ',')" }
    $trivial = @($all | Where-Object { $_ -match '\bevent=addon_upscale_trivial\b' })
    $edge = @($all | Where-Object { $_ -match '\bevent=addon_upscale_edge\b' })
    if ($trivial.Count -ne $samples.Count -or $edge.Count -ne $samples.Count) { throw "${caseName}: $($trivial.Count) addon_upscale_trivial and $($edge.Count) addon_upscale_edge lines for $($samples.Count) samples" }
    $contrastFrames = 0; $ratioMin = [double]::MaxValue; $previousOutput = $null; $previousFrame = 0
    $madMin = [double]::MaxValue; $madMax = 0.0; $dlssMin = [double]::MaxValue; $dlssMax = 0.0; $distinctMin = [long]::MaxValue
    for ($i = 0; $i -lt $samples.Count; ++$i) {
        $line = $samples[$i]
        if ($line -notmatch '\bevent=addon_upscale result=(\w+) frame=(\d+) backend=(\w+) feature_success=([01]) reason=(\S+) output=(\d+x\d+) format=(\d+) render=(\d+x\d+) color=0x([0-9A-F]+) depth=0x([0-9A-F]+) mv=0x([0-9A-F]+) exposure=0x([0-9A-F]+) original_result=(-?\d+) jitter=(\S+) mv_scale=(\S+) reset=(\d) pre_exposure=([-0-9.]+) frame_time_ms=([-0-9.]+) bilinear_mad=([-0-9.]+) dlss_mad=([-0-9.]+) nonfinite=(\d+) nonblack=([01]) nonblack_pixels=(\d+) sentinel_pixels=(\d+) distinct_values=(\d+) input_stddev=([-0-9.]+)$') {
            throw "${caseName}: malformed addon_upscale: $line"
        }
        $m = @($Matches[0..26]); $frame = [int]$m[2]
        if ($frame -ne $expectedFrames[$i]) { throw "${caseName}: addon_upscale sample frame $frame, expected $($expectedFrames[$i])" }
        # (1) success and backend
        if ($m[1] -ne 'ok' -or $m[3] -ne 'fsr22' -or $m[4] -ne '1' -or $m[5] -ne 'none') { throw "${caseName}: frame ${frame}: result=$($m[1]) backend=$($m[3]) feature_success=$($m[4]) reason=$($m[5])" }
        # (2) output size
        $current = @($features | Where-Object { $_.Frame -le $frame })[-1]
        if ($m[6] -ne $current.Output -or $m[7] -ne '10' -or $m[8] -ne $current.Render) { throw "${caseName}: frame ${frame}: output=$($m[6]) format=$($m[7]) render=$($m[8]), expected $($current.Output), 10, $($current.Render)" }
        $observed = $evaluates[$frame]
        $used = @($m[9], $m[10], $m[11]); $seen = @($observed[0], $observed[2], $observed[3]); $names = @('color', 'depth', 'mv')
        for ($k = 0; $k -lt 3; ++$k) { if ($used[$k] -ne $seen[$k]) { throw "${caseName}: frame ${frame}: $($names[$k]) pointer 0x$($used[$k]) differs from addon_ngx_evaluate 0x$($seen[$k])" } }
        if ($m[12] -eq '0') { throw "${caseName}: frame ${frame}: no exposure texture" }
        if ($m[13] -ne '1') { throw "${caseName}: frame ${frame}: the demo's own evaluate returned $($m[13])" }
        $p = $params[$frame]
        if ($m[14] -ne $p[0] -or $m[15] -ne $p[1] -or $m[16] -ne $p[2]) { throw "${caseName}: frame ${frame}: jitter/mv_scale/reset $($m[14]) / $($m[15]) / $($m[16]) differ from addon_ngx_params $($p -join ' / ')" }
        # (3) bounded difference vs bilinear
        $mad = & $num $m[19]; $dlss = & $num $m[20]
        if (-not ($mad -gt $script:UpscaleBilinearMadMin)) { throw "${caseName}: frame ${frame}: bilinear_mad=$($m[19]) is not above the minimum $($script:UpscaleBilinearMadMin) (plain bilinear upscale)" }
        if (-not ($mad -lt $script:UpscaleBilinearMadMax)) { throw "${caseName}: frame ${frame}: bilinear_mad=$($m[19]) is not below the maximum $($script:UpscaleBilinearMadMax) (garbage)" }
        if (-not ($dlss -ge 0)) { throw "${caseName}: frame ${frame}: dlss_mad=$($m[20]) (the demo's output was not measured)" }
        if ($trivial[$i] -notmatch '\bevent=addon_upscale_trivial frame=(\d+) addon_output=0x([0-9A-F]+) game_output=0x([0-9A-F]+) bilinear_dlss_mad=([0-9.]+) jitter_bilinear_mad=([0-9.]+) jitter_dlss_mad=([0-9.]+) antijitter_bilinear_mad=([0-9.]+) antijitter_dlss_mad=([0-9.]+) nearest_bilinear_mad=([0-9.]+) nearest_dlss_mad=([0-9.]+)$' -or [int]$Matches[1] -ne $frame) { throw "${caseName}: frame ${frame}: missing or malformed addon_upscale_trivial: $($trivial[$i])" }
        $addonOutput = $Matches[2]; $gameOutput = $Matches[3]
        $controls = @((& $num $Matches[4]), (& $num $Matches[6]), (& $num $Matches[8]), (& $num $Matches[10]))
        if ($edge[$i] -notmatch "\bevent=addon_upscale_edge frame=$frame edge_pixels=\d+ fsr_dlss_mad=[-0-9.]+ bilinear_dlss_mad=[-0-9.]+ jitter_dlss_mad=[-0-9.]+ antijitter_dlss_mad=[-0-9.]+ nearest_dlss_mad=[-0-9.]+$") { throw "${caseName}: frame ${frame}: missing or malformed addon_upscale_edge: $($edge[$i])" }
        # The output is the add-on's own texture: none of the demo's four resources, and the same one until the feature is recreated.
        if ($gameOutput -ne $observed[1]) { throw "${caseName}: frame ${frame}: game_output 0x$gameOutput differs from addon_ngx_evaluate output 0x$($observed[1])" }
        if (@($observed) -contains $addonOutput) { throw "${caseName}: frame ${frame}: the add-on output 0x$addonOutput is one of the demo's resources" }
        if ($previousOutput -and $addonOutput -ne $previousOutput -and -not @($features | Where-Object { $_.Frame -gt $previousFrame -and $_.Frame -le $frame }).Count) { throw "${caseName}: frame ${frame}: the add-on output changed (0x$previousOutput to 0x$addonOutput) without a recreation" }
        $previousOutput = $addonOutput; $previousFrame = $frame
        if ($strict -and (& $num $m[26]) -gt $script:UpscaleContrastStdDevMin) {
            ++$contrastFrames
            $best = ($controls | Measure-Object -Minimum).Minimum
            if (-not ($best -ge $script:UpscaleDlssMargin * $dlss)) { throw "${caseName}: frame ${frame}: dlss_mad=$($m[20]) is not closer to the demo's DLSS output than every trivial upscale by $($script:UpscaleDlssMargin)x (closest trivial $($best.ToString($inv)))" }
            if ($dlss -gt 0) { $ratioMin = [math]::Min($ratioMin, $best / $dlss) }
        }
        if ($m[21] -ne '0' -or $m[24] -ne '0') { throw "${caseName}: frame ${frame}: nonfinite=$($m[21]) sentinel_pixels=$($m[24]) (output not fully written)" }
        # (5) auxiliary
        if ($m[22] -ne '1' -or [long]$m[25] -lt $script:UpscaleMinDistinctValues) { throw "${caseName}: frame ${frame}: nonblack=$($m[22]) distinct_values=$($m[25]) (minimum $($script:UpscaleMinDistinctValues))" }
        $madMin = [math]::Min($madMin, $mad); $madMax = [math]::Max($madMax, $mad); $dlssMin = [math]::Min($dlssMin, $dlss); $dlssMax = [math]::Max($dlssMax, $dlss); $distinctMin = [math]::Min($distinctMin, [long]$m[25])
    }

    if ($strict -and $contrastFrames -lt $script:UpscaleContrastMinFrames) { throw "${caseName}: only $contrastFrames sample frames with input_stddev above $($script:UpscaleContrastStdDevMin) (minimum $($script:UpscaleContrastMinFrames))" }

    # (4) constant-input control
    $control = @($all | Where-Object { $_ -match '\bevent=addon_upscale_control\b' })
    if ($control.Count -ne 1 -or $control[0] -notmatch '\bevent=addon_upscale_control result=ok frame=360 backend=fsr22 evaluates=16 succeeded=16 output=(\d+x\d+) input=[-0-9.,]+ expected_mean=([-0-9.]+),([-0-9.]+),([-0-9.]+) mean=([-0-9.]+),([-0-9.]+),([-0-9.]+) stddev=([-0-9.]+),([-0-9.]+),([-0-9.]+) nonfinite=0 sentinel_pixels=0 distinct_values=(\d+)$') {
        throw "${caseName}: expected exactly one successful addon_upscale_control (16/16, 640x360, nonfinite=0, fully written), saw $($control.Count): $($control -join ' | ')"
    }
    $c = @($Matches[0..11])
    $controlOutput = @($features | Where-Object { $_.Frame -le 360 })[-1].Output
    if ($c[1] -ne $controlOutput) { throw "${caseName}: constant-input control output=$($c[1]), expected $controlOutput" }
    $stdMax = 0.0; $meanError = 0.0
    for ($k = 0; $k -lt 3; ++$k) {
        $stdMax = [math]::Max($stdMax, (& $num $c[8 + $k]))
        $meanError = [math]::Max($meanError, [math]::Abs((& $num $c[5 + $k]) - $script:UpscaleControlExpectedMean[$k]))
    }
    if (-not ($stdMax -lt $script:UpscaleControlStdDevMax)) { throw "${caseName}: constant-input control std-dev $stdMax is not below $($script:UpscaleControlStdDevMax)" }
    if (-not ($meanError -lt $script:UpscaleControlMeanTolerance)) { throw "${caseName}: constant-input control mean differs from the input colour by $meanError (tolerance $($script:UpscaleControlMeanTolerance))" }

    $states = @($all | Where-Object { $_ -match '\bevent=addon_upscale_state phase=(create|evaluate) frame=\d+ changed=\S+ bound_before=\S+ restore=none$' })
    if ($states.Count -ne ($features.Count + $samples.Count)) { throw "${caseName}: expected $($features.Count + $samples.Count) addon_upscale_state lines, saw $($states.Count)" }
    $changed = @($states | ForEach-Object { if ($_ -match ' changed=(\S+) ') { $Matches[1] } } | Sort-Object -Unique)
    $f = { param($v) ([double]$v).ToString('0.######', $inv) }
    Write-Output "ADDON_UPSCALE_EVAL case=$caseName backend=fsr22 sizes=$($addonSizes -join '/') features=$($features.Count) create_flags=0x$($flags.ToString('X')) evaluates=$total failures=0 samples=$($samples.Count) bilinear_mad=$(& $f $madMin)..$(& $f $madMax) dlss_mad=$(& $f $dlssMin)..$(& $f $dlssMax) distinct_min=$distinctMin discrimination=$(if ($strict) { "contrast_frames=$contrastFrames,min_ratio=$(& $f $ratioMin),margin=$($script:UpscaleDlssMargin)" } else { 'not_applied' }) control_stddev_max=$(& $f $stdMax) control_mean_error=$(& $f $meanError) thresholds=mad($($script:UpscaleBilinearMadMin),$($script:UpscaleBilinearMadMax)),stddev<$($script:UpscaleControlStdDevMax),mean<$($script:UpscaleControlMeanTolerance) handles_before=$handlesBefore handles_after=$handlesAfter hooks_installed=0 release=destroy_swapchain state_changed=$($changed -join '/') status=pass"
}
