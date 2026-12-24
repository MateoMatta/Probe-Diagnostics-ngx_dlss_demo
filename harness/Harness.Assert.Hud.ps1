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
    $tagStatus = if ($tagLines.Count -ge 1) { (@($tagLines | ForEach-Object { if ($_ -match '\bstatus=(\w+)$') { $Matches[1] } else { 'malformed' } } | Select-Object -Unique) -join ',') } else { 'lines=0' }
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
    # E1.13 (C6): the size of every sample must agree too (it changes with a resize).
    $addonSize = @{}
    foreach ($line in @($addon | Where-Object { $_ -match '\bevent=addon_hud_check\b' })) { if ($line -match '\bframe=(\d+) size=(\d+x\d+) ') { $addonSize[$Matches[1]] = $Matches[2] } }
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
        if ($line -notmatch '\bsize=(\d+x\d+) ' -or $addonSize[$frame] -ne $Matches[1]) { throw "${caseName}: frame ${frame}: add-on HUD size $($addonSize[$frame]) differs from the demo's $($Matches[1])" }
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

# E1.13 (criterion C6, only with -AddonLifecycleOnly): no duplicated events, no leaked or repeated objects and HUD hand-off after every
# recreation, on top of the assertions the three cases already have. The handle counts of the evaluation summary are only reported: one
# before/after pair cannot separate a leak from driver growth.
function Assert-AddonLifecycle($trace, $addon, $lateDirectory, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $all = @($addon)
    $count = { param($lines, $pattern) @($lines | Where-Object { $_ -match $pattern }).Count }
    # No duplicated evaluate events: frames 1..N, once each, and N equals the observer's own counter.
    $frames = @($all | ForEach-Object { if ($_ -match '\bevent=addon_ngx_evaluate frame=(\d+) ') { [int]$Matches[1] } })
    for ($i = 0; $i -lt $frames.Count; ++$i) { if ($frames[$i] -ne $i + 1) { throw "${caseName}: addon_ngx_evaluate duplicated or missing: line $($i + 1) is frame $($frames[$i])" } }
    if ($frames.Count -eq 0 -or (& $count $all "\bevent=addon_ngx_observe_summary evaluates=$($frames.Count) missing=0 hook_installed=1\b") -ne 1) { throw "${caseName}: addon_ngx_observe_summary does not report the $($frames.Count) evaluate lines" }
    $bad = & $count $all '\bevent=addon_ngx_evaluate\b(?!.*\bstatus=ok\b)'
    if ($bad) { throw "${caseName}: $bad addon_ngx_evaluate line(s) without status=ok" }
    $traceEnd = @($trace | Where-Object { $_ -match '\bevent=trace_end\b' })
    if ($traceEnd.Count -ne 1 -or $traceEnd[0] -notmatch '\bframe=(\d+) ' -or [int]$Matches[1] -ne $frames.Count) { throw "${caseName}: $($frames.Count) evaluates do not match the demo's frame count: $($traceEnd -join ' | ')" }
    $created = & $count $all '\bevent=addon_upscale_eval_create result=ok\b'
    $expectedCreated = if ($caseName -eq 'resource-resize-dlss') { 3 } else { 1 }
    if ($created -ne $expectedCreated) { throw "${caseName}: features_created=$created, expected ${expectedCreated}: the feature was released while its device and swapchain were alive" }
    $released = (& $count $all '\bevent=addon_upscale_eval_recreate\b') + (& $count $all '\bevent=addon_upscale_release reason=destroy_swapchain features=1 ')
    if ($created -lt 1 -or $created -ne $released) { throw "${caseName}: features_created=$created differs from releases=$released" }
    $deviceEnd = @($all | Where-Object { $_ -match '\bevent=resource_lifetime_device_end\b' })
    # multi-swapchain also creates and destroys a second D3D11 device with its own swapchain; it must not touch the feature.
    $devices = 1
    if ($caseName -eq 'multi-swapchain') {
        $devices = 2
        if ((& $count $trace '\bevent=second_device_result status=pass$') -ne 1 -or (& $count $all '\bevent=init_device device=.* api=d3d11 ') -ne 2) { throw "${caseName}: the second D3D11 device was not created or not observed" }
    }
    if ($deviceEnd.Count -ne $devices -or @($deviceEnd | Where-Object { $_ -notmatch '\bremaining=0\b' }).Count) { throw "${caseName}: tracked resources did not close with the device: $($deviceEnd -join ' | ')" }
    # HUD textures: one tag per creation (the resize creates them twice more); every sample uses the textures of the latest tag, and
    # every tag has at least one sample.
    $tags = @(); $used = @{}
    foreach ($line in $trace) {
        if ($line -match '\bevent=hud_tag hudless=([0-9A-Fa-f]+) mask=([0-9A-Fa-f]+) .*\bsize=(\d+x\d+) status=(\w+)$') {
            if ($Matches[4] -ne 'tagged') { throw "${caseName}: hud_tag status=$($Matches[4]): $line" }
            $tags += [pscustomobject]@{ Hudless = $Matches[1]; Mask = $Matches[2]; Size = $Matches[3] }
        }
        elseif ($line -match '\bevent=hud_resources frame=(\d+) hudless=([0-9A-Fa-f]+) .*\bmask=([0-9A-Fa-f]+) .*\bsize=(\d+x\d+) ') {
            if (-not $tags.Count -or $tags[-1].Hudless -ne $Matches[2] -or $tags[-1].Mask -ne $Matches[3] -or $tags[-1].Size -ne $Matches[4]) { throw "${caseName}: HUD sample of frame $($Matches[1]) does not use the textures of the latest hud_tag: $line" }
            $used[$tags.Count - 1] = 1 + [int]$used[$tags.Count - 1]
        }
    }
    $expectedSizes = if ($caseName -eq 'resource-resize-dlss') { '640x360,800x450,640x360' } else { '640x360' }
    $sizes = @($tags | ForEach-Object { $_.Size }) -join ','
    if ($sizes -ne $expectedSizes) { throw "${caseName}: HUD textures were created with sizes $sizes, expected $expectedSizes" }
    for ($i = 0; $i -lt $tags.Count; ++$i) { if (-not $used[$i]) { throw "${caseName}: no HUD sample for the textures of size $($tags[$i].Size) (creation $($i + 1))" } }
    $sampleFrames = @($trace | ForEach-Object { if ($_ -match '\bevent=hud_resources frame=(\d+) ') { [int]$Matches[1] } })
    if (-not @($sampleFrames | Where-Object { $_ -gt 120 }).Count) { throw "${caseName}: no HUD sample after frame 120 (the lifecycle event of this case)" }
    $samplesPerSize = @(0..($tags.Count - 1) | ForEach-Object { "$($tags[$_].Size):$($used[$_])" }) -join ','
    $late = ''
    if ($caseName -eq 'late-addon-resource') {
        # The second copy of the add-on lives inside one rendered frame (load, two binds, unload): no present and no evaluate, so C1-C4
        # can only be initialised and closed there. Everything it may claim is asserted; nothing is claimed about observation.
        $lateLogs = @(Get-ChildItem -LiteralPath $lateDirectory -Filter 'OptiScaler-ReShade_*.log')
        if ($lateLogs.Count -ne 1) { throw "${caseName}: expected one late add-on log, got $($lateLogs.Count)" }
        $lateLog = @(Get-Content -LiteralPath $lateLogs[0].FullName)
        foreach ($once in @('\bevent=core_init config=1 state=1 hooks_installed=0 logger=1 ', '\bevent=core_init\b',
                '\bevent=core_shutdown hooks_installed=0 changed_prologues=0 changed_iat=0 logger_closed=1$', '\bevent=core_shutdown\b',
                '\bevent=addon_hud_observe mode=enabled ', '\bevent=addon_upscale_eval_mode mode=enabled ',
                '\bevent=addon_ngx_observe_summary evaluates=0 missing=0 ', '\bevent=addon_hud_observe_summary samples=0 ok=0 missing=0 errors=0$',
                '\bevent=addon_upscale_eval_summary evaluates=0 succeeded=0 failures=0 samples=0 control_done=0 features_created=0 releases=0 ',
                '\bevent=addon_detach presents=0 ')) {
            $seen = & $count $lateLog $once
            if ($seen -ne 1) { throw "${caseName}: late add-on log: expected exactly one line matching '$once', saw $seen" }
        }
        $never = & $count $lateLog '\bevent=(addon_ngx_evaluate|addon_ngx_params|addon_hud_resources|addon_hud_check|addon_upscale_eval_create|addon_upscale|addon_upscale_eval_error)\b'
        if ($never) { throw "${caseName}: late add-on log has $never observation or evaluation line(s) although it saw no present and no evaluate" }
        $late = ' late_addon=core_init:1,core_shutdown:1,presents:0,evaluates:0,hud_samples:0,features:0'
    }
    $handles = 'unavailable'
    foreach ($line in $all) { if ($line -match '\bevent=addon_upscale_eval_summary .* handles_before=(\d+) handles_after=(\d+) ') { $handles = "$($Matches[1])->$($Matches[2])" } }
    Write-Output "ADDON_LIFECYCLE case=$caseName evaluates=$($frames.Count) duplicates=0 features_created=$created releases=$released d3d11_devices=$devices hud_samples_per_creation=$samplesPerSize device_end_remaining=0 handles_reported_only=$handles$late status=pass"
}

# E1.10 (criterion K1). The add-on initialises only Config + State + the core logger when OPTISCALER_ADDON_CORE_INIT=1. "No hooks" is MEASURED by
# the add-on (API prologue hashes + module IAT, before vs after; hooks_installed = number of changed entries) and re-measured at shutdown.
# Checks: exactly one core_init line (no error variants) with config=1 state=1 hooks_installed=0 logger=1 and a non-trivial measurement
# (probes >= 10, iat_entries >= 10), exactly one core_shutdown with hooks_installed=0 logger_closed=1 after it, and the core log file
# (OptiScaler-Core_<pid>.log) present in the results folder, non-empty, with no error-level line.
function Assert-AddonCoreInit($addon, $caseDirectory, $caseName, $AllowedCoreErrorPattern = $null, [switch]$NoShutdown) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $initLines = @($addon | Where-Object { $_ -match '\bevent=core_init\b' })
    if ($initLines.Count -ne 1) { throw "${caseName}: expected exactly one core_init line, saw $($initLines.Count) (OPTISCALER_ADDON_CORE_INIT unset or init failed): $($initLines -join ' | ')" }
    if ($initLines[0] -notmatch '\bevent=core_init config=1 state=1 hooks_installed=0 logger=1 ini=([01]) probes=(\d+) iat_entries=(\d+) changed_prologues=0 changed_iat=0 core_log=(OptiScaler-Core_\d+\.log)$') {
        throw "${caseName}: core_init does not report config=1 state=1 hooks_installed=0 logger=1 (changed_prologues=0 changed_iat=0): $($initLines[0])"
    }
    $ini = $Matches[1]; $probes = [int]$Matches[2]; $iatEntries = [int]$Matches[3]; $coreLogName = $Matches[4]
    if ($probes -lt 10 -or $iatEntries -lt 10) { throw "${caseName}: core_init measurement is trivial (probes=$probes iat_entries=$iatEntries)" }
    $shutdown = @($addon | Where-Object { $_ -match '\bevent=core_shutdown\b' })
    if ($NoShutdown) { if ($shutdown.Count -ne 0) { throw "${caseName}: core_shutdown although the bridge was abandoned" } }
    elseif ($shutdown.Count -ne 1 -or $shutdown[0] -notmatch '\bevent=core_shutdown hooks_installed=0 changed_prologues=0 changed_iat=0 logger_closed=1$') {
        throw "${caseName}: expected exactly one core_shutdown with hooks_installed=0 logger_closed=1, saw $($shutdown.Count): $($shutdown -join ' | ')"
    }
    $initIndex = [array]::IndexOf(@($addon), $initLines[0]); $shutdownIndex = [array]::IndexOf(@($addon), $shutdown[0])
    if ($initIndex -lt 0 -or (-not $NoShutdown -and $shutdownIndex -le $initIndex)) { throw "${caseName}: core_shutdown does not come after core_init" }
    $coreLogs = @(Get-ChildItem -LiteralPath $caseDirectory -Filter 'OptiScaler-Core_*.log')
    if ($coreLogs.Count -ne 1 -or $coreLogs[0].Name -ne $coreLogName) { throw "${caseName}: expected the core log $coreLogName in the results, found $(@($coreLogs | ForEach-Object { $_.Name }) -join ',')" }
    if ($coreLogs[0].Length -le 0) { throw "${caseName}: core log $coreLogName is empty" }
    $coreText = @(Get-Content -LiteralPath $coreLogs[0].FullName)
    if (-not @($coreText | Where-Object { $_ -match 'OptiScaler core initialised inside the ReShade add-on' }).Count) { throw "${caseName}: core log has no initialisation line" }
    $coreErrors = @($coreText | Where-Object { $_ -match '^\[[0-9:.]+\] \[E\] ' })
    # E1.11a: the 0x0 negative control makes the core log its own error lines; only those (allowed pattern) are tolerated.
    if ($AllowedCoreErrorPattern) { $coreErrors = @($coreErrors | Where-Object { $_ -notmatch $AllowedCoreErrorPattern }) }
    if ($coreErrors.Count) { throw "${caseName}: core log has $($coreErrors.Count) error-level line(s); first: $($coreErrors[0])" }
    # E1.14b: the bridge installs no detour of its own; the core logs one "Hooking" line per detour it attaches.
    $coreHooks = @($coreText | Where-Object { $_ -match '\] [^ ]*Hooks::\S+ Hooking ' })
    if ("$AddonUpscaler".EndsWith('_12') -and $coreHooks.Count) { throw "${caseName}: core log shows $($coreHooks.Count) detour(s) in bridge mode; first: $($coreHooks[0])" }
    Write-Output "ADDON_CORE_INIT case=$caseName config=1 state=1 hooks_installed=0 probes=$probes iat_entries=$iatEntries ini=$ini core_log=$coreLogName core_log_bytes=$($coreLogs[0].Length) shutdown_hooks=0 status=pass"
}

# E1.11a (criterion K2, partial: create and release only, no evaluation). From the ReShade present callback the add-on runs 100 create/release
# cycles of a native FSR 2.2 DX11 feature through its own NVSDK_NGX_D3D11_* entry points (route D5) and one negative control (output 0x0).
# Checks: exactly one route line (init_result=1, hooks_before=0), exactly one negative-control line (result=error control=zero_output, no crash),
# exactly one result=ok line (backend=fsr22 cycles=100 hooks_installed=0 render=320x180 display=640x360) with handles_after == handles_before,
# no other addon_upscale_create / addon_upscale_cycle line (a failed cycle or an unexpected error would show up as one), order route < control < ok.
# E1.11c upscale-create handle rule, per object type (census lines). Evidence (runs of 2026-12-21, with and without feature creation):
# the NVIDIA D3D11 driver grows its worker threads at any time (start address in nvwgf2umx.dll), each with one Semaphore and one Timer,
# and Windows adds one IoCompletion and ends one non-driver thread around cycle 45. Each of the samples UpscaleCensusCheckCycles must
# equal the cycle UpscaleCensusBaseCycle per type, after subtracting the driver threads from Thread, Semaphore and Timer, except the
# named host exceptions. Only Thread handles are proven per handle (their start module); Semaphore and Timer are subtracted in
# lockstep with them. Returns the census facts; throws on a leak.
function Test-UpscaleHandleCensus($all, $after, $caseName) {
    $start = @($all | Where-Object { $_ -match '\bevent=addon_upscale_census_start\b' })
    if ($start.Count -ne 1 -or $start[0] -notmatch '\bevent=addon_upscale_census_start result=ok snapshots=50 handles_before=(\d+) handles_after=(\d+)$') { throw "${caseName}: expected one successful addon_upscale_census_start, saw $($start.Count): $($start -join ' | ')" }
    if ([int]$Matches[1] -ne [int]$Matches[2]) { throw "${caseName}: the census snapshot itself changes the handle count ($($Matches[1]) to $($Matches[2]) over 50 snapshots)" }
    $census = @{}; $badSum = @()
    foreach ($line in $all) {
        if ($line -notmatch '\bevent=addon_upscale_census cycle=(\d+) handles=(\d+) threads=\d+ modules=\d+ types=(\S+) thread_owners=(\S+)$') { continue }
        $cycle = [int]$Matches[1]; $total = [int]$Matches[2]; $typeText = $Matches[3]; $ownerText = $Matches[4]
        $types = @{}; $sum = 0
        foreach ($pair in $typeText -split ',') { if ($pair -notmatch '^(.+):(\d+)$') { throw "${caseName}: malformed census type '$pair'" }; $types[$Matches[1]] = [int]$Matches[2]; $sum += [int]$Matches[2] }
        if ($sum -ne $total) { $badSum += "cycle ${cycle}: types add up to $sum, not handles=$total" }
        $driver = 0
        foreach ($pair in $ownerText -split ',') { if ($pair -match '^(.+):(\d+)$' -and $script:UpscaleDriverModules -contains $Matches[1]) { $driver += [int]$Matches[2] } }
        if ($census.ContainsKey($cycle)) { throw "${caseName}: two census lines for cycle $cycle" }
        $census[$cycle] = [pscustomobject]@{ Total = $total; Types = $types; Driver = $driver }
    }
    if ($census.Count -ne 100 -or @(1..100 | Where-Object { -not $census.ContainsKey($_) }).Count) { throw "${caseName}: expected census lines for cycles 1..100, saw $($census.Count)" }
    $base = $census[$script:UpscaleCensusBaseCycle]
    $driverDelta = 0; $exceptions = @()
    foreach ($cycle in $script:UpscaleCensusCheckCycles) {
        $now = $census[$cycle]; $driverDelta = $now.Driver - $base.Driver; $exceptions = @(); $bad = @()
        foreach ($type in @(@($base.Types.Keys) + @($now.Types.Keys) | Sort-Object -Unique)) {
            $delta = [int]$now.Types[$type] - [int]$base.Types[$type]
            if ($script:UpscaleDriverTypes -contains $type) { $delta -= $driverDelta }
            if ($delta -eq 0) { continue }
            $range = $script:UpscaleHostExceptions[$type]
            if ("$AddonUpscaler".EndsWith('_12') -and $script:UpscaleBridgeHostExceptions[$type]) { $range = $script:UpscaleBridgeHostExceptions[$type] }
            # A File handle may only be missing when the add-on logged that it was the ShadowPlay log.
            if ($type -eq 'File' -and $range -and $delta -lt 0) {
                $named = @($all | Where-Object { $_ -match $script:UpscaleHostFilePattern -and [int]$Matches[1] -gt $script:UpscaleCensusBaseCycle -and [int]$Matches[1] -le $cycle })
                if ($named.Count -lt -$delta) { $range = $null }
            }
            if ($range -and $delta -ge $range[0] -and $delta -le $range[1]) { $exceptions += "${type}:$delta" }
            else { $bad += "${type}:$delta" }
        }
        if ($bad.Count) { throw "${caseName}: handle leak: cycle $cycle against cycle $($script:UpscaleCensusBaseCycle): $($bad -join ',') (driver threads $driverDelta already subtracted)" }
    }
    # Growth over time: the per-type check subtracts the driver threads, so it cannot see the add-on path making the driver start one
    # thread per cycle. Count the separate increases between consecutive samples after the base cycle.
    $growth = @{ 'driver threads' = { param($c) $c.Driver }; 'ALPC_Port' = { param($c) [int]$c.Types['ALPC_Port'] } }
    $stepCounts = @{}
    foreach ($name in $growth.Keys) {
        $read = $growth[$name]
        $steps = @(($script:UpscaleCensusBaseCycle + 1)..100 | Where-Object { (& $read $census[$_]) -gt (& $read $census[$_ - 1]) })
        if ($steps.Count -gt $script:UpscaleMaxGrowthSteps) { throw "${caseName}: handle leak: $name grew in $($steps.Count) separate steps after cycle $($script:UpscaleCensusBaseCycle) (cycles $($steps -join ',')); at most $($script:UpscaleMaxGrowthSteps) accepted" }
        $stepCounts[$name] = $steps.Count
    }
    # E1.13: the step count above cannot see how big a step is (one step of +100 driver threads passed). Cap the size of each
    # single-cycle increase of the driver threads inside the same window.
    $maxDriverStep = 0
    foreach ($cycle in ($script:UpscaleCensusBaseCycle + 1)..100) {
        $size = $census[$cycle].Driver - $census[$cycle - 1].Driver
        if ($size -gt $script:UpscaleMaxDriverStepThreads) { throw "${caseName}: handle leak: driver threads grew by $size in one step at cycle $cycle; at most $($script:UpscaleMaxDriverStepThreads) accepted" }
        $maxDriverStep = [math]::Max($maxDriverStep, $size)
    }
    $first, $middle, $last = $script:UpscaleCensusCheckCycles
    if ($census[$middle].Driver -gt $census[$first].Driver -and $census[$last].Driver -gt $census[$middle].Driver) { throw "${caseName}: handle leak: driver threads grew in both intervals $first->$middle and $middle->$last ($($census[$first].Driver), $($census[$middle].Driver), $($census[$last].Driver))" }
    if ($badSum.Count) { throw "${caseName}: census $($badSum[0])" }
    if ([math]::Abs($after - $census[100].Total) -gt $script:UpscaleHandleTransient) { throw "${caseName}: handles_after=$after is not within $($script:UpscaleHandleTransient) of the census total $($census[100].Total) at cycle 100" }
    $exceptionText = if ($exceptions.Count) { $exceptions -join ',' } else { 'none' }
    return [pscustomobject]@{ DriverDelta = $driverDelta; Exceptions = $exceptionText; DriverSteps = $stepCounts['driver threads']; DriverMaxStep = $maxDriverStep }
}

function Assert-AddonUpscaleCreate($addon, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $all = @($addon)
    $route = @($all | Where-Object { $_ -match '\bevent=addon_upscale_route\b' })
    $probeName = if ($AddonUpscaler) { $AddonUpscaler } else { 'fsr22' }
    $probeNgx = if ($probeName -like 'dlss*') { '1' } else { '0' }
    if ($route.Count -ne 1 -or $route[0] -notmatch "\bevent=addon_upscale_route route=ngx_in_process init=NVNGXDx11InputInit init_result=1 dlss_enabled=$probeNgx upscaler=$probeName overlay_menu=1 hooks_before=0 render=320x180 display=640x360 size_source=c1_constant$") {
        throw "${caseName}: expected exactly one valid addon_upscale_route line (init_result=1 hooks_before=0 fsr22 overlay_menu=1), saw $($route.Count): $($route -join ' | ')"
    }
    $creates = @($all | Where-Object { $_ -match '\bevent=addon_upscale_create\b' })
    $cycles = @($all | Where-Object { $_ -match '\bevent=addon_upscale_cycle\b' })
    if ($cycles.Count -ne 0) { throw "${caseName}: $($cycles.Count) addon_upscale_cycle error line(s); first: $($cycles[0])" }
    $control = @($creates | Where-Object { $_ -match '\bcontrol=zero_output\b' })
    # The NGX DLSS features refuse 0x0 themselves; the other backends accept it and the add-on rejects it. init_failed is no control.
    $controlReason = if ($AddonUpscaler -like 'dlss*') { 'feature_not_inited' } else { 'zero_output_size' }
    if ($control.Count -ne 1 -or $control[0] -notmatch "\bevent=addon_upscale_create result=error control=zero_output backend=$probeName out=0x0 reason=$controlReason create_result=-?\d+ core_feature_inited=[01]$") {
        throw "${caseName}: expected exactly one negative-control line (result=error control=zero_output out=0x0), saw $($control.Count): $($control -join ' | ')"
    }
    $main = @($creates | Where-Object { $_ -notmatch '\bcontrol=zero_output\b' })
    if ($main.Count -ne 1) { throw "${caseName}: expected exactly one main addon_upscale_create line, saw $($main.Count): $($main -join ' | ')" }
    if ($main[0] -notmatch "\bevent=addon_upscale_create result=ok backend=$probeName cycles=100 handles_before=(\d+) handles_after=(\d+) hooks_installed=0 route=ngx_in_process render=320x180 display=640x360 warmup_cycles=30 handles_init=(\d+) handles_cycle1=(\d+) hooks_before=0 private_kb_before=(\d+) private_kb_after=(\d+) elapsed_ms=(\d+)$") {
        throw "${caseName}: main line is not result=ok backend=fsr22 cycles=100 hooks_installed=0 render=320x180 display=640x360 warmup_cycles=30: $($main[0])"
    }
    $before = [int]$Matches[1]; $after = [int]$Matches[2]; $init = [int]$Matches[3]; $cycle1 = [int]$Matches[4]; $privBefore = [long]$Matches[5]; $privAfter = [long]$Matches[6]; $elapsed = [long]$Matches[7]
    if ($before -le 0 -or $after -le 0) { throw "${caseName}: handle counts are trivial (before=$before after=$after)" }
    # handles_before is the steady-state count after the one-time warm-up (cycles 1..30; growth was last seen between cycle 2 and cycle 20 in six earlier runs); the warm-up growth itself is reported, not hidden.
    $mode = if ($AddonUpscaleCreateControl) { 'control' } elseif ($AddonUpscaleCreateLeak) { 'leak' } else { 'normal' }
    $modeLine = @($all | Where-Object { $_ -match '\bevent=addon_upscale_census_mode\b' })
    if ($modeLine.Count -ne 1 -or $modeLine[0] -notmatch "\bevent=addon_upscale_census_mode mode=$mode$") { throw "${caseName}: expected addon_upscale_census_mode mode=$mode, saw $($modeLine -join ' | ')" }
    $leak = Test-UpscaleHandleCensus $all $after $caseName
    $addonArray = @($addon)
    $routeIndex = [array]::IndexOf($addonArray, $route[0]); $controlIndex = [array]::IndexOf($addonArray, $control[0]); $mainIndex = [array]::IndexOf($addonArray, $main[0])
    if ($routeIndex -lt 0 -or $controlIndex -le $routeIndex -or $mainIndex -le $controlIndex) { throw "${caseName}: addon_upscale lines are not ordered route < control < ok" }
    if ($AddonUpscaler) {
        # E1.14b: each of the 100 cycles brought the bridge up and tore it down, and the negative control once more.
        $released = @($all | Where-Object { $_ -match '\bevent=addon_upscale_bridge phase=release\b' })
        $bad = @($released | Where-Object { $_ -notmatch "\bidle=ok .* device_refs=(\d+) queue_refs=0$" -or [int]$Matches[1] -gt $script:UpscaleBridgeMaxDeviceRefs[$probeName] })
        if ($released.Count -ne 101 -or $bad.Count) { throw "${caseName}: expected 101 clean bridge teardowns, saw $($released.Count), $($bad.Count) not clean: $($bad | Select-Object -First 1)" }
        if (@($all | Where-Object { $_ -match '\bevent=addon_upscale_bridge phase=ready\b.* adapter_match=1 system_prologues_changed=0 vendor_exports=\d+ vendor_exports_patched=0$' }).Count -ne 1) { throw "${caseName}: expected one clean bridge ready line" }
    }
    Write-Output "ADDON_UPSCALE_CREATE case=$caseName backend=$probeName cycles=100 handles_before=$before handles_after=$after handles_init=$init handles_cycle1=$cycle1 mode=$mode excluded_driver=$($script:UpscaleDriverModules -join ',')($($script:UpscaleDriverTypes -join ',')) driver_threads_delta=$($leak.DriverDelta) driver_growth_steps=$($leak.DriverSteps) driver_max_step=$($leak.DriverMaxStep) host_exceptions=$($leak.Exceptions) warmup_cycles=30 hooks_installed=0 control_zero_output=error private_kb_before=$privBefore private_kb_after=$privAfter elapsed_ms=$elapsed status=pass"
}

# E1.11c upscale-create handle census rule (see Test-UpscaleHandleCensus).
$script:UpscaleCensusBaseCycle = 30            # no change other than the driver's and the host's was seen after cycle 14 (6 runs)
$script:UpscaleCensusCheckCycles = @(80, 90, 100)
$script:UpscaleDriverModules = @('nvwgf2umx.dll')
$script:UpscaleDriverTypes = @('Thread', 'Semaphore', 'Timer')
# type = @(lowest, highest) allowed difference; each was also seen with no feature created (control runs) or is a release by the host.
# E1.14b, decreases of one seen in the host, never growth: Event = a handle that exists at process start is closed about 26 s after
# the first cycle and a thread-pool Event/IoCompletion pair appears earlier or later than the base cycle 30 (runs 145422, 012626:
# cycle 43, cancels out; 193259, 194426, 194903 with the E1.14a add-on: cycle 29, leaves -1). File = NVIDIA ShadowPlay reopens
# C:\ProgramData\NVIDIA_Corporation\ShadowPlay\CaptureCore.log (census_file line, run 203707; -1 in run 201428).
$script:UpscaleHostExceptions = @{ 'IoCompletion' = @(0, 1); 'Thread' = @(-2, 0); 'ALPC_Port' = @(-8, 0); 'Event' = @(-1, 0); 'File' = @(-1, 0) }
$script:UpscaleHostFilePattern = '\bevent=addon_upscale_census_file cycle=(\d+) handle=0x[0-9A-F]+ target=\S*\\NVIDIA_Corporation\\ShadowPlay\\CaptureCore\.log$'
# E1.14b, bridge backends only: the D3D12 and NGX D3D12 thread pools shrink while the cycles run, so these types are lower at
# cycles 80 to 100 than at the base cycle 30 (runs 190955, 191604, 201428, 202038, 204501: down to -6 Event, -5 Thread, -1 Semaphore,
# -1 Timer). Only decreases are accepted; a growth smaller than the decrease of its type stays hidden.
$script:UpscaleBridgeHostExceptions = @{ 'Event' = @(-6, 0); 'Thread' = @(-5, 0); 'Semaphore' = @(-1, 0); 'Timer' = @(-1, 0) }
$script:UpscaleHandleTransient = 4
# Legitimate driver growth is a one-off step. All censuses of 2026-12-21 (including the runs with no feature): steps at cycles 1 to 6,
# 11, 15 and, inside the window 31..100, never more than one step per run (191955 cycle 68, 214017 cycle 79, 214633 cycle 40); ALPC_Port
# never increased there. Two steps are accepted as margin, and growth in both check intervals (80->90, 90->100) is a leak. A leak that grows at most
# twice in the window still passes (depends on the phase; always so from a period of about 35 cycles) if no step exceeds the size cap; so does an
# ALPC_Port leak that host releases cancel within the same sample.
$script:UpscaleMaxGrowthSteps = 2
# E1.13 size cap of one single-cycle increase of the driver threads inside the window. Evidence (all censuses of 2026-12-21, 19 runs, with and
# without a feature): inside the window the largest legitimate increase was +1 (191955 cycle 68, 214017 cycle 79, 214633 cycle 40); outside it
# (cycles 1..30) +1, +2, +4, +5 (213811 cycle 6) and one burst of +17 (run-20261221-191614 cycle 5, control with NO feature created: the driver
# starts a whole pool at once). Nothing shows that burst cannot happen after cycle 30, so the cap is that largest observation, with no further
# margin (16 above the largest in-window step). Known limit: a leak of up to 17 threads per step, in at most 2 steps, still passes.
$script:UpscaleMaxDriverStepThreads = 17

# E1.11b thresholds. All values are on the mapping x/(1+x) of the linear images (mean absolute difference per channel).
# bilinear_mad bounds are sanity bounds only: above the minimum the output is not the plain bilinear upscale within rounding, below the
# maximum it is not gross garbage. They do NOT tell FSR apart from other trivial upscales.
# Discrimination (upscale-eval only), calibrated on run-20261221-161313: on frames with input_stddev above ContrastStdDevMin, FSR is closer
# to the demo's DLSS output than every trivial upscale of the same render image (plain, jitter-compensated, anti-jitter bilinear, nearest)
# by at least DlssMargin, on at least ContrastMinFrames frames. It shows FSR differs from those four in the direction of DLSS; it is not a
# quality measurement and was calibrated only on this scene.
$script:UpscaleSampleFrames = @(120, 240, 480, 960, 1920)
$script:UpscaleMinSamples = 3
$script:UpscaleContrastStdDevMin = 0.03
$script:UpscaleContrastMinFrames = 3
$script:UpscaleControlExpectedMean = @(0.333333, 0.2, 0.428571)   # 0.5/1.5, 0.25/1.25, 0.75/1.75
# E1.14a: thresholds per backend (one table). Margin is the core criterion (dlss_mad against every trivial upscale) and is never below 1.0.
# Measured before setting (upscale-eval, 320x180 -> 640x360, 5 samples, 3 contrast frames):
#   fsr31 run-20261223-131534: bilinear_mad 0.000394..0.00158, dlss_mad 0.000227..0.001115, min_ratio 1.226, control std 0.000001, mean 0
#   dlss  run-20261223-131327, -131404..-131511 (presets J,K,L,M), -131903 (F): bilinear_mad 0.000462..0.001972, dlss_mad 0 (bit-identical
#         to the demo's own DLSS: the preset hint changed no pixel), min_ratio inf, control std 0.000092, mean 0.000139
# Both families fit the fsr22 limits, which are kept. dlssd (creation refused) and xess (needs an Intel GPU) were never measured.
$script:UpscaleThresholds = @{
    fsr22 = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    fsr31 = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    dlss  = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    dlssd = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    xess  = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    fsr21_12 = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    fsr22_12 = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    ffx_12   = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    xess_12  = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    dlss_12  = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
    dlssd_12 = @{ MadMin = 0.00015; MadMax = 0.02; Margin = 1.10; ControlStd = 0.005; ControlMean = 0.01 }
}
$script:UpscaleMinDistinctValues = 8
# E1.14b: references the D3D12 device may keep after the bridge teardown, per backend (measured, see the worker report).
$script:UpscaleBridgeMaxDeviceRefs = @{ fsr21_12 = 0; fsr22_12 = 0; ffx_12 = 0; xess_12 = 0; dlss_12 = 0; dlssd_12 = 0 }
$script:UpscaleFollowSampleAfter = 30
# E1.11c: state groups the sentinels must hold before a probed section (names of AddonD3D11State::Capture).
$script:UpscaleSentinelGroups = @('ia_layout', 'ia_vb', 'ia_ib', 'ia_topology', 'vs', 'ps', 'cs', 'cs_uav', 'so_target', 'rs_state', 'viewport',
    'scissor', 'om_rtv', 'om_dsv', 'om_uav', 'blend', 'depth_state', 'predication') +
    @(foreach ($stage in 'vs', 'hs', 'ds', 'gs', 'ps', 'cs') { foreach ($kind in 'srv', 'sampler', 'cb', 'cb_range') { "${stage}_$kind" } })
# E1.11c: a case without DLSS run with -AddonUpscaleActive: the evaluation is enabled but must not have done anything.
function Assert-AddonUpscaleIdle($addon, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $lines = @($addon | Where-Object { $_ -match '\bevent=addon_upscale' })
    $mode = @($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_mode mode=enabled ' })
    if ($mode.Count -ne 1) { throw "${caseName}: expected exactly one addon_upscale_eval_mode line, saw $($mode.Count) (OPTISCALER_ADDON_UPSCALE_EVAL unset?)" }
    $summary = @($lines | Where-Object { $_ -match '\bevent=addon_upscale_eval_summary evaluates=0 succeeded=0 failures=0 samples=0 control_done=0 features_created=0 releases=0 ' })
    $window = @($lines | Where-Object { $_ -match '\bevent=addon_upscale_window_summary windows=0 bind_targets=0$' })
    if ($summary.Count -ne 1 -or $window.Count -ne 1 -or $lines.Count -ne 3) { throw "${caseName}: the evaluation did not stay idle in a case without DLSS ($($lines.Count) addon_upscale lines, idle summary=$($summary.Count), idle window summary=$($window.Count))" }
    Write-Output "ADDON_UPSCALE_IDLE case=$caseName evaluates=0 windows=0 status=pass"
}

function Assert-AddonUpscaleEval($trace, $addon, $caseName) {
    $strict = $caseName -eq 'upscale-eval'
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $inv = [cultureinfo]::InvariantCulture
    $num = { param($t) [double]::Parse($t, $inv) }
    $all = @($addon)
    $backend = if ($AddonUpscaler) { $AddonUpscaler } else { 'fsr22' }
    $limits = $script:UpscaleThresholds[$backend]
    # DLSS / DLSSD live inside the host's NGX: the demo shuts NGX down before it destroys its swapchain, so they are released there.
    $bridge = $backend -like '*_12'
    $releaseExpected = if ($backend -match '^dlssd?(_12)?$') { 'host_ngx_shutdown' } else { 'destroy_swapchain' }
    $hookLines = @($all | Where-Object { $_ -match '\bevent=addon_ngx_shutdown_hook\b' })
    if ($releaseExpected -eq 'destroy_swapchain') {
        if ($hookLines.Count -ne 0) { throw "${caseName}: the NGX shutdown of the host is hooked for backend $backend" }
    }
    elseif ($hookLines.Count -ne 1 -or $hookLines[0] -notmatch '\bevent=addon_ngx_shutdown_hook status=installed module=\S+ shutdown=1 shutdown1=1 detour_result=0$') { throw "${caseName}: expected one installed addon_ngx_shutdown_hook, saw $($hookLines.Count): $($hookLines -join ' | ')" }
    $mode = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_mode mode=enabled env=OPTISCALER_ADDON_UPSCALE_EVAL ' })
    if ($mode.Count -ne 1) { throw "${caseName}: expected exactly one addon_upscale_eval_mode line, saw $($mode.Count) (OPTISCALER_ADDON_UPSCALE_EVAL unset?)" }
    $errors = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_error\b' })
    # E1.14a (D17, D18): dlssd on DX11 is refused once, before any NGX call. It does not upscale, so the case always fails here.
    if ($AddonUpscaler -eq 'dlssd' -and -not $AddonDlssdForce) {
        $blocked = @($errors | Where-Object { $_ -match '\bstage=inputs reason=dlssd_dx11_blocked frame=\d+$' })
        $touched = @($all | Where-Object { $_ -match '\bevent=addon_upscale_(eval_create|backend|dlssd_guides|release)\b' })
        if ($blocked.Count -ne 1 -or $errors.Count -ne 1 -or $touched.Count -ne 0) { throw "${caseName}: dlssd without -AddonDlssdForce: expected one dlssd_dx11_blocked refusal and no feature, saw $($blocked.Count) refusal(s), $($errors.Count) error line(s), $($touched.Count) feature line(s): $($errors -join ' | ')" }
        throw "${caseName}: dlssd is refused on DX11 (dlssd_dx11_blocked), nothing was upscaled: $($blocked[0])"
    }
    if ($errors.Count -ne 0) { throw "${caseName}: $($errors.Count) addon_upscale_eval_error line(s); first: $($errors[0])" }
    $demoFlags = @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_create_flags\b' } | ForEach-Object { if ($_ -match '\bflags=0x([0-9A-Fa-f]+) ') { [Convert]::ToInt32($Matches[1], 16) } } | Sort-Object -Unique)
    if ($demoFlags.Count -ne 1) { throw "${caseName}: expected one demo ngx_dx11_create_flags value, saw $($demoFlags.Count)" }
    $create = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_create\b' })
    if ($create.Count -lt 1) { throw "${caseName}: no addon_upscale_eval_create line" }
    $features = @()
    foreach ($line in $create) {
        if ($line -notmatch "\bevent=addon_upscale_eval_create result=ok frame=(\d+) backend=$backend route=ngx_in_process" + ' render=(\d+x\d+) output=(\d+x\d+) format=(10|28) create_flags=0x([0-9A-F]+) flags_source=eval_param_block hdr=([01]) depth_inverted=([01]) auto_exposure=([01]) low_res_mv=([01]) jittered_mv=([01]) exposure_texture=1 handles_before=(\d+)$') {
            throw "${caseName}: invalid addon_upscale_eval_create (result=ok backend=fsr22 flags from the parameter block): $line"
        }
        $features += [pscustomobject]@{ Frame = [int]$Matches[1]; Render = $Matches[2]; Output = $Matches[3]; Format = [int]$Matches[4]; Flags = [Convert]::ToInt32($Matches[5], 16); Effective = @([int]$Matches[6], [int]$Matches[7], [int]$Matches[8], [int]$Matches[9], [int]$Matches[10]) }
    }
    # E1.11c: the quality metrics exist only for format 10 (R16G16B16A16_FLOAT). Format 28 (R8G8B8A8_UNORM) is accepted only under
    # -AddonUpscaleActive and never in upscale-eval: everything else is asserted and the quality is declared not measured.
    $format = $features[0].Format
    if (@($features | Where-Object { $_.Format -ne $format }).Count) { throw "${caseName}: output format differs between creations" }
    if ($format -ne 10 -and ($strict -or -not $AddonUpscaleActive)) { throw "${caseName}: output format=$format, the quality metrics are mandatory here (format 10)" }
    $measured = $format -eq 10
    if ($features[0].Frame -ne 1) { throw "${caseName}: the first feature was created on frame $($features[0].Frame), expected 1" }
    $backendLines = @($all | Where-Object { $_ -match '\bevent=addon_upscale_backend\b' })
    $backendText = ''
    if (-not $AddonUpscaler) {
        # The harness asks for fsr22 (older logs, replayed, have no such line): every line must name it as the one that ran.
        if (-not $Replay -and -not $backendLines.Count) { throw "${caseName}: no addon_upscale_backend line although the harness requests fsr22" }
        $wrong = @($backendLines | Where-Object { $_ -notmatch ' requested=fsr22 actual=fsr22 .* result=ok$' })
        if ($wrong.Count) { throw "${caseName}: the backend that ran is not fsr22: $($wrong[0])" }
    }
    else {
        if ($backendLines.Count -ne $features.Count + 1) { throw "${caseName}: $($backendLines.Count) addon_upscale_backend line(s) for $($features.Count) creation(s) plus the control" }
        $presetExpected = switch ($AddonUpscaler) { 'dlss' { if ($AddonDlssPreset) { $AddonDlssPreset } else { 'default' } } 'dlss_12' { if ($AddonDlssPreset) { $AddonDlssPreset } else { 'default' } } 'dlssd' { 'default' } 'dlssd_12' { 'default' } default { 'none' } }
        $modulePattern = switch ($AddonUpscaler) {
            'xess' { '^libxess_dx11\.dll$' }
            'xess_12' { '^libxess\.dll$' }
            'ffx_12' { '^amd_fidelityfx_(upscaler|loader)_dx12\.dll$' }
            { $_ -eq 'dlss' -or $_ -eq 'dlss_12' } { '^(nvngx_dlss\.dll|[^+ ]+\.bin)(\+(nvngx_dlss\.dll|[^+ ]+\.bin))*$' }
            { $_ -eq 'dlssd' -or $_ -eq 'dlssd_12' } { '^(nvngx_dlssd\.dll|[^+ ]+\.bin)(\+(nvngx_dlssd\.dll|[^+ ]+\.bin))*$' }
            default { '^OptiScaler\.addon64$' }
        }
        $versionPattern = switch ($AddonUpscaler) { 'fsr21_12' { '^2\.1\.' } 'fsr22_12' { '^2\.2\.' } 'fsr22' { '^2\.2\.' } default { $null } }
        $backendVersion = $null
        foreach ($line in $backendLines) {
            if ($line -notmatch '\bevent=addon_upscale_backend frame=(\d+) requested=(\S+) actual=(\S+) version=(\d+\.\d+\.\d+) preset=(\S+) module=(\S+) result=(\S+)$') { throw "${caseName}: malformed addon_upscale_backend: $line" }
            $bl = @($Matches[0..7])
            if ($bl[2] -ne $AddonUpscaler -or $bl[3] -ne $AddonUpscaler -or $bl[7] -ne 'ok') { throw "${caseName}: backend requested=$($bl[2]) actual=$($bl[3]) result=$($bl[7]), expected $AddonUpscaler and ok" }
            if ($bl[4] -eq '0.0.0') { throw "${caseName}: backend version=0.0.0 (not read from the live backend)" }
            if ($versionPattern -and $bl[4] -notmatch $versionPattern) { throw "${caseName}: backend version=$($bl[4]) is not the family of $AddonUpscaler" }
            if ($backendVersion -and $bl[4] -ne $backendVersion) { throw "${caseName}: backend version differs between creations ($backendVersion and $($bl[4]))" }
            $backendVersion = $bl[4]
            if ($bl[5] -cne $presetExpected) { throw "${caseName}: backend preset=$($bl[5]), expected $presetExpected" }
            if ($bl[6] -notmatch $modulePattern) { throw "${caseName}: backend module=$($bl[6]) does not implement $AddonUpscaler" }
        }
        $backendText = " backend_version=$backendVersion preset=$presetExpected module=$($bl[6])"
    }
    # E1.14a (D14): DLSSD runs on the demo's real guides: one line per creation that reached a sampled frame, each guide readable,
    # not constant and finite, at least render sized, with the matrices.
    $guideLines = @($all | Where-Object { $_ -match '\bevent=addon_upscale_dlssd_guides\b' })
    if ($AddonUpscaler -ne 'dlssd' -and $AddonUpscaler -ne 'dlssd_12') {
        if ($guideLines.Count -ne 0) { throw "${caseName}: addon_upscale_dlssd_guides without the dlssd backend" }
    }
    else {
        if ($guideLines.Count -lt 1 -or $guideLines.Count -gt $features.Count) { throw "${caseName}: $($guideLines.Count) addon_upscale_dlssd_guides line(s) for $($features.Count) creation(s)" }
        foreach ($line in $guideLines) {
            if ($line -notmatch '\bevent=addon_upscale_dlssd_guides frame=\d+ diffuse=0x([0-9A-F]+) diffuse_size=(\d+)x(\d+) diffuse_format=\d+ diffuse_check=(\S+) specular=0x([0-9A-F]+) specular_size=(\d+)x(\d+) specular_format=\d+ specular_check=(\S+) normals=0x([0-9A-F]+) normals_size=(\d+)x(\d+) normals_format=\d+ normals_check=(\S+) roughness=packed matrices=([01])$') { throw "${caseName}: malformed addon_upscale_dlssd_guides: $line" }
            $g = @($Matches[0..13])
            $renderSize = @($features[0].Render -split 'x' | ForEach-Object { [int]$_ })
            foreach ($i in 0..2) {
                $name = @('diffuse', 'specular', 'normals')[$i]
                if ($g[1 + 4 * $i] -eq '0') { throw "${caseName}: dlssd guide $name is null" }
                if ($g[4 + 4 * $i] -cne 'ok') { throw "${caseName}: dlssd guide $name content check is $($g[4 + 4 * $i]), expected ok" }
                if ([int]$g[2 + 4 * $i] -lt $renderSize[0] -or [int]$g[3 + 4 * $i] -lt $renderSize[1]) { throw "${caseName}: dlssd guide $name is smaller than the render size $($features[0].Render)" }
            }
            if ($g[1] -eq $g[5] -or $g[1] -eq $g[9] -or $g[5] -eq $g[9]) { throw "${caseName}: two dlssd guides are the same texture: $line" }
            if ($g[13] -ne '1') { throw "${caseName}: dlssd matrices missing" }
        }
    }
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
    if ($created -ne $features.Count -or $releases -ne $features.Count -or $reason -ne $releaseExpected -or $controlDone -ne 1) { throw "${caseName}: summary features_created=$created releases=$releases release_reason=$reason control_done=$controlDone (expected $($features.Count), $($features.Count), $releaseExpected, 1)" }
    if ($hooks -ne 0) { throw "${caseName}: summary reports hooks_installed=$hooks" }
    if ($handlesBefore -le 0 -or $handlesAfter -le 0) { throw "${caseName}: handle counts are trivial (before=$handlesBefore after=$handlesAfter)" }
    $release = @($all | Where-Object { $_ -match '\bevent=addon_upscale_release\b' })
    if ($release.Count -ne 1 -or $release[0] -notmatch "\bevent=addon_upscale_release reason=$releaseExpected " + 'features=1 handles_after=\d+ hooks_installed=0 elapsed_ms=\d+$') { throw "${caseName}: expected exactly one addon_upscale_release at $releaseExpected with hooks_installed=0, saw $($release.Count): $($release -join ' | ')" }

    # E1.14b: ffx_12 lists what the DLL offers; the live version must be the listed one at the requested index.
    $ffxLines = @($all | Where-Object { $_ -match '\bevent=addon_upscale_ffx_versions\b' })
    $ffxText = ''
    if ($AddonUpscaler -ne 'ffx_12') {
        if ($ffxLines.Count -ne 0) { throw "${caseName}: addon_upscale_ffx_versions without the ffx_12 backend" }
    }
    else {
        if ($ffxLines.Count -ne 1 -or $ffxLines[0] -notmatch '\bevent=addon_upscale_ffx_versions count=(\d+) names=(\S+) requested_index=(-?\d+) used_index=(\d+)$') { throw "${caseName}: expected one addon_upscale_ffx_versions line, saw $($ffxLines.Count): $($ffxLines -join ' | ')" }
        $names = @($Matches[2] -split ',')
        $wanted = if ($AddonFfxVersion) { [int]$AddonFfxVersion } else { 0 }
        if ([int]$Matches[1] -ne $names.Count -or [int]$Matches[4] -ne $wanted -or $wanted -ge $names.Count) { throw "${caseName}: ffx version index $wanted not used (count=$($Matches[1]) used_index=$($Matches[4])): $($ffxLines[0])" }
        if ($names[$wanted] -notmatch [regex]::Escape($backendVersion)) { throw "${caseName}: live version $backendVersion is not the listed one at index $wanted ($($names[$wanted]))" }
        $ffxText = " ffx_versions=$($names -join ';') ffx_index=$wanted"
    }
    # E1.14b: the bridge reports its D3D12 objects once and its teardown once, before the add-on's release line: GPU idle, NGX on
    # D3D12 shut down when it was used, nothing patched, and no reference left on the queue or the device.
    $bridgeLines = @($all | Where-Object { $_ -match '\bevent=addon_upscale_bridge\b' })
    $bridgeText = ''
    if (-not $bridge) {
        if ($bridgeLines.Count -ne 0) { throw "${caseName}: $($bridgeLines.Count) addon_upscale_bridge line(s) for a native backend" }
    }
    else {
        if ($bridgeLines.Count -ne 2) { throw "${caseName}: expected one bridge ready and one bridge release line, saw $($bridgeLines.Count): $($bridgeLines -join ' | ')" }
        if ($bridgeLines[0] -notmatch '\bevent=addon_upscale_bridge phase=ready frame=1 api=d3d12 device=0x([0-9A-F]+) queue=0x([0-9A-F]+) adapter_match=1 system_prologues_changed=0 vendor_exports=(\d+) vendor_exports_patched=0$') { throw "${caseName}: bridge ready line is not adapter_match=1 with nothing patched: $($bridgeLines[0])" }
        $exports = [int]$Matches[3]
        if (($AddonUpscaler -eq 'xess_12' -or $AddonUpscaler -eq 'ffx_12') -and $exports -le 0) { throw "${caseName}: the vendor DLL exports were not measured" }
        $ngxExpected = if ($AddonUpscaler -like 'dlss*') { '1' } else { '0' }
        if ($bridgeLines[1] -notmatch "\bevent=addon_upscale_bridge phase=release idle=ok deferred=(\d+) ngx_d3d12_shutdown=$ngxExpected device_refs=(\d+) queue_refs=0$") { throw "${caseName}: bridge release line is not idle=ok ngx_d3d12_shutdown=$ngxExpected queue_refs=0: $($bridgeLines[1])" }
        $deviceRefs = [int]$Matches[2]
        if ($deviceRefs -gt $script:UpscaleBridgeMaxDeviceRefs[$AddonUpscaler]) { throw "${caseName}: the D3D12 device still has $deviceRefs references after the teardown (at most $($script:UpscaleBridgeMaxDeviceRefs[$AddonUpscaler]) for $AddonUpscaler)" }
        if ([array]::IndexOf($all, $bridgeLines[1]) -ge [array]::IndexOf($all, $release[0])) { throw "${caseName}: the bridge was torn down after the add-on release line" }
        $bridgeText = " bridge=d3d12 vendor_exports=$exports device_refs=$deviceRefs"
    }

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
    $metricLines = if ($measured) { $samples.Count } else { 0 }
    if ($trivial.Count -ne $metricLines -or $edge.Count -ne $metricLines) { throw "${caseName}: $($trivial.Count) addon_upscale_trivial and $($edge.Count) addon_upscale_edge lines, expected $metricLines for $($samples.Count) samples of format $format" }
    $contrastFrames = 0; $ratioMin = [double]::MaxValue; $previousOutput = $null; $previousFrame = 0
    $madMin = [double]::MaxValue; $madMax = 0.0; $dlssMin = [double]::MaxValue; $dlssMax = 0.0; $distinctMin = [long]::MaxValue
    for ($i = 0; $i -lt $samples.Count; ++$i) {
        $line = $samples[$i]
        if (-not $measured) {
            if ($line -notmatch '\bevent=addon_upscale result=(\w+) frame=(\d+) backend=(\w+) feature_success=([01]) reason=(\S+) output=(\d+x\d+) format=(\d+) render=(\d+x\d+) color=0x([0-9A-F]+) depth=0x([0-9A-F]+) mv=0x([0-9A-F]+) exposure=0x([0-9A-F]+) original_result=(-?\d+) jitter=(\S+) mv_scale=(\S+) reset=(\d) pre_exposure=([-0-9.]+) frame_time_ms=([-0-9.]+) quality=not_measured quality_reason=format_28 cleared_pixels=(\d+) distinct_values=(\d+) addon_output=0x([0-9A-F]+) game_output=0x([0-9A-F]+)$') {
                throw "${caseName}: malformed addon_upscale (quality not measured): $line"
            }
            $m = @($Matches[0..22]); $frame = [int]$m[2]
            if ($frame -ne $expectedFrames[$i]) { throw "${caseName}: addon_upscale sample frame $frame, expected $($expectedFrames[$i])" }
            if ($m[1] -ne 'ok' -or $m[3] -ne $backend -or $m[4] -ne '1' -or $m[5] -ne 'none') { throw "${caseName}: frame ${frame}: result=$($m[1]) backend=$($m[3]) feature_success=$($m[4]) reason=$($m[5])" }
            $current = @($features | Where-Object { $_.Frame -le $frame })[-1]
            if ($m[6] -ne $current.Output -or $m[7] -ne "$format" -or $m[8] -ne $current.Render) { throw "${caseName}: frame ${frame}: output=$($m[6]) format=$($m[7]) render=$($m[8]), expected $($current.Output), $format, $($current.Render)" }
            $observed = $evaluates[$frame]
            $used = @($m[9], $m[10], $m[11]); $seen = @($observed[0], $observed[2], $observed[3]); $names = @('color', 'depth', 'mv')
            for ($k = 0; $k -lt 3; ++$k) { if ($used[$k] -ne $seen[$k]) { throw "${caseName}: frame ${frame}: $($names[$k]) pointer 0x$($used[$k]) differs from addon_ngx_evaluate 0x$($seen[$k])" } }
            if ($m[12] -eq '0') { throw "${caseName}: frame ${frame}: no exposure texture" }
            if ($m[13] -ne '1') { throw "${caseName}: frame ${frame}: the demo's own evaluate returned $($m[13])" }
            $p = $params[$frame]
            if ($m[14] -ne $p[0] -or $m[15] -ne $p[1] -or $m[16] -ne $p[2]) { throw "${caseName}: frame ${frame}: jitter/mv_scale/reset $($m[14]) / $($m[15]) / $($m[16]) differ from addon_ngx_params $($p -join ' / ')" }
            # Written check: the output was cleared to a known colour before the evaluate.
            if ($m[19] -ne '0' -or [long]$m[20] -lt $script:UpscaleMinDistinctValues) { throw "${caseName}: frame ${frame}: cleared_pixels=$($m[19]) distinct_values=$($m[20]) (output not fully written; minimum $($script:UpscaleMinDistinctValues) distinct)" }
            $addonOutput = $m[21]; $gameOutput = $m[22]
            if ($gameOutput -ne $observed[1]) { throw "${caseName}: frame ${frame}: game_output 0x$gameOutput differs from addon_ngx_evaluate output 0x$($observed[1])" }
            if (@($observed) -contains $addonOutput) { throw "${caseName}: frame ${frame}: the add-on output 0x$addonOutput is one of the demo's resources" }
            if ($previousOutput -and $addonOutput -ne $previousOutput -and -not @($features | Where-Object { $_.Frame -gt $previousFrame -and $_.Frame -le $frame }).Count) { throw "${caseName}: frame ${frame}: the add-on output changed (0x$previousOutput to 0x$addonOutput) without a recreation" }
            $previousOutput = $addonOutput; $previousFrame = $frame
            $distinctMin = [math]::Min($distinctMin, [long]$m[20])
            continue
        }
        if ($line -notmatch '\bevent=addon_upscale result=(\w+) frame=(\d+) backend=(\w+) feature_success=([01]) reason=(\S+) output=(\d+x\d+) format=(\d+) render=(\d+x\d+) color=0x([0-9A-F]+) depth=0x([0-9A-F]+) mv=0x([0-9A-F]+) exposure=0x([0-9A-F]+) original_result=(-?\d+) jitter=(\S+) mv_scale=(\S+) reset=(\d) pre_exposure=([-0-9.]+) frame_time_ms=([-0-9.]+) bilinear_mad=([-0-9.]+) dlss_mad=([-0-9.]+) nonfinite=(\d+) nonblack=([01]) nonblack_pixels=(\d+) sentinel_pixels=(\d+) distinct_values=(\d+) input_stddev=([-0-9.]+)$') {
            throw "${caseName}: malformed addon_upscale: $line"
        }
        $m = @($Matches[0..26]); $frame = [int]$m[2]
        if ($frame -ne $expectedFrames[$i]) { throw "${caseName}: addon_upscale sample frame $frame, expected $($expectedFrames[$i])" }
        # (1) success and backend
        if ($m[1] -ne 'ok' -or $m[3] -ne $backend -or $m[4] -ne '1' -or $m[5] -ne 'none') { throw "${caseName}: frame ${frame}: result=$($m[1]) backend=$($m[3]) feature_success=$($m[4]) reason=$($m[5])" }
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
        if (-not ($mad -gt $limits.MadMin)) { throw "${caseName}: frame ${frame}: bilinear_mad=$($m[19]) is not above the minimum $($limits.MadMin) (plain bilinear upscale)" }
        if (-not ($mad -lt $limits.MadMax)) { throw "${caseName}: frame ${frame}: bilinear_mad=$($m[19]) is not below the maximum $($limits.MadMax) (garbage)" }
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
            if (-not ($best -ge $limits.Margin * $dlss)) { throw "${caseName}: frame ${frame}: dlss_mad=$($m[20]) is not closer to the demo's DLSS output than every trivial upscale by $($limits.Margin)x (closest trivial $($best.ToString($inv)))" }
            if ($dlss -gt 0) { $ratioMin = [math]::Min($ratioMin, $best / $dlss) }
            elseif (-not ($best -gt 0)) { throw "${caseName}: frame ${frame}: dlss_mad=0 and a trivial upscale is also identical to DLSS (nothing is discriminated)" }
        }
        if ($m[21] -ne '0' -or $m[24] -ne '0') { throw "${caseName}: frame ${frame}: nonfinite=$($m[21]) sentinel_pixels=$($m[24]) (output not fully written)" }
        # (5) auxiliary
        if ($m[22] -ne '1' -or [long]$m[25] -lt $script:UpscaleMinDistinctValues) { throw "${caseName}: frame ${frame}: nonblack=$($m[22]) distinct_values=$($m[25]) (minimum $($script:UpscaleMinDistinctValues))" }
        $madMin = [math]::Min($madMin, $mad); $madMax = [math]::Max($madMax, $mad); $dlssMin = [math]::Min($dlssMin, $dlss); $dlssMax = [math]::Max($dlssMax, $dlss); $distinctMin = [math]::Min($distinctMin, [long]$m[25])
    }

    if ($strict -and $contrastFrames -lt $script:UpscaleContrastMinFrames) { throw "${caseName}: only $contrastFrames sample frames with input_stddev above $($script:UpscaleContrastStdDevMin) (minimum $($script:UpscaleContrastMinFrames))" }

    # (4) constant-input control
    $control = @($all | Where-Object { $_ -match '\bevent=addon_upscale_control\b' })
    if ($control.Count -ne 1 -or $control[0] -notmatch "\bevent=addon_upscale_control result=ok frame=360 backend=$backend " + 'evaluates=16 succeeded=16 output=(\d+x\d+) input=[-0-9.,]+ expected_mean=([-0-9.]+),([-0-9.]+),([-0-9.]+) mean=([-0-9.]+),([-0-9.]+),([-0-9.]+) stddev=([-0-9.]+),([-0-9.]+),([-0-9.]+) nonfinite=0 sentinel_pixels=0 distinct_values=(\d+)$') {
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
    if (-not ($stdMax -lt $limits.ControlStd)) { throw "${caseName}: constant-input control std-dev $stdMax is not below $($limits.ControlStd)" }
    if (-not ($meanError -lt $limits.ControlMean)) { throw "${caseName}: constant-input control mean differs from the input colour by $meanError (tolerance $($limits.ControlMean))" }

    # E1.11c: every probed section (each creation, each sampled evaluate, the control, the release) reports the full context
    # fingerprint around it: nothing may differ, with or without the sentinels.
    $restore = if ($AddonUpscaleStateNoRestore) { 'skipped' } else { 'swap' }
    $sentinel = if ($AddonUpscaleStateSentinel) { '1' } else { '0' }
    $sentinelLines = @($all | Where-Object { $_ -match '\bevent=addon_upscale_sentinel\b' })
    if ($AddonUpscaleStateSentinel) {
        if ($sentinelLines.Count -ne 1 -or $sentinelLines[0] -notmatch '\bevent=addon_upscale_sentinel counter=7 resources=0x[0-9A-F]+(,0x[0-9A-F]+){5}$') { throw "${caseName}: expected one addon_upscale_sentinel line, saw $($sentinelLines.Count)" }
    }
    elseif ($sentinelLines.Count -ne 0) { throw "${caseName}: addon_upscale_sentinel logged without the sentinel mode" }
    $states = @($all | Where-Object { $_ -match '\bevent=addon_upscale_state\b' })
    $phases = @{ create = 0; evaluate = 0; control = 0; release = 0 }
    $counters = @{}
    foreach ($line in $states) {
        if ($line -notmatch '\bevent=addon_upscale_state phase=(create|evaluate|control|release) frame=(\d+) changed=(\S+) bound_before=(\S+) restore=(swap|skipped) sentinel=([01]) host_changed=(\S+) uav_counter=(\S+) threw=([01])$') {
            throw "${caseName}: malformed addon_upscale_state: $line"
        }
        $st = @($Matches[0..9])
        if ($st[3] -ne 'none') { throw "${caseName}: context state not restored after $($st[1]) on frame $($st[2]): changed=$($st[3]) uav_counter=$($st[8])" }
        if ($st[7] -ne 'none') { throw "${caseName}: the application's context state differs after $($st[1]) on frame $($st[2]): host_changed=$($st[7])" }
        if ($st[5] -ne $restore -or $st[6] -ne $sentinel -or $st[9] -ne '0') { throw "${caseName}: addon_upscale_state restore=$($st[5]) sentinel=$($st[6]) threw=$($st[9]), expected $restore, $sentinel, 0" }
        if ($AddonUpscaleStateSentinel) {
            $bound = @($st[4] -split ',')
            $missing = @($script:UpscaleSentinelGroups | Where-Object { $bound -notcontains $_ })
            if ($missing.Count) { throw "${caseName}: sentinels not bound before $($st[1]) on frame $($st[2]): missing $($missing -join ',')" }
            if ($st[8] -ne '7') { throw "${caseName}: hidden UAV counter of the sentinel is $($st[8]) after $($st[1]) on frame $($st[2]), expected 7" }
        }
        elseif ($st[8] -ne 'na') { throw "${caseName}: uav_counter=$($st[8]) without the sentinel mode" }
        $phases[$st[1]]++
    }
    if ($phases.create -ne $features.Count -or $phases.evaluate -ne $samples.Count -or $phases.control -ne 1 -or $phases.release -ne 1) { throw "${caseName}: addon_upscale_state lines create=$($phases.create) evaluate=$($phases.evaluate) control=$($phases.control) release=$($phases.release), expected $($features.Count), $($samples.Count), 1, 1" }
    # The add-on's own binds reach its own bind events (the context is ReShade's proxy): they are counted apart, inside the window.
    $windowBinds = @($all | Where-Object { $_ -match '\bevent=addon_upscale_window_bind\b' })
    $windowSummary = @($all | Where-Object { $_ -match '\bevent=addon_upscale_window_summary\b' })
    if ($windowSummary.Count -ne 1 -or $windowSummary[0] -notmatch '\bevent=addon_upscale_window_summary windows=(\d+) bind_targets=(\d+)$') { throw "${caseName}: expected one addon_upscale_window_summary, saw $($windowSummary.Count)" }
    $windows = [long]$Matches[1]; $windowCount = [long]$Matches[2]
    if ($windowCount -ne $windowBinds.Count -or $windowCount -lt 1 -or $windows -lt $total) { throw "${caseName}: window binds=$($windowBinds.Count) summary bind_targets=$windowCount windows=$windows evaluates=$total" }
    for ($k = 0; $k -lt $windowBinds.Count; ++$k) {
        if ($windowBinds[$k] -notmatch "\bevent=addon_upscale_window_bind index=$($k + 1) target_count=\d+ depth_view=0x[0-9A-F]+$") { throw "${caseName}: malformed or out of order addon_upscale_window_bind: $($windowBinds[$k])" }
    }
    $f = { param($v) ([double]$v).ToString('0.######', $inv) }
    $quality = if ($measured) { "quality=measured bilinear_mad=$(& $f $madMin)..$(& $f $madMax) dlss_mad=$(& $f $dlssMin)..$(& $f $dlssMax)" } else { "quality=not_measured quality_reason=format_$format written=checked" }
    Write-Output "ADDON_UPSCALE_EVAL case=$caseName backend=$backend sizes=$($addonSizes -join '/') features=$($features.Count) create_flags=0x$($flags.ToString('X')) evaluates=$total failures=0 samples=$($samples.Count) $ffxText$bridgeText $quality distinct_min=$distinctMin discrimination=$(if ($strict) { "contrast_frames=$contrastFrames,min_ratio=$(if ($ratioMin -eq [double]::MaxValue) { 'inf' } else { & $f $ratioMin }),margin=$($limits.Margin)" } else { 'not_applied' }) control_stddev_max=$(& $f $stdMax) control_mean_error=$(& $f $meanError) thresholds=mad($($limits.MadMin),$($limits.MadMax)),stddev<$($limits.ControlStd),mean<$($limits.ControlMean) handles_before=$handlesBefore handles_after=$handlesAfter hooks_installed=0 release=$releaseExpected state_probes=$($states.Count) state_changed=none restore=$restore sentinel=$sentinel window_binds=$windowCount$backendText status=pass"
}
