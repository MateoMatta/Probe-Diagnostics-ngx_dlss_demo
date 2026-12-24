# Harness.Assert.Visible.ps1 - part of dx11-diagnostic-harness-V3.ps1 (dot-sourced in the entry script scope).
# Content: E1.14e1, case 'visible' (-AddonVisibleOnly). The add-on logs, on evaluates 120/240/480/960/1920, the FNV-1a 64 of the
# application's DLSS output before and after its copy and of its own output (event=addon_upscale_visible); the demo logs the hash
# of the DLSS output it consumes right after the evaluate (event=demo_dlss_output).

function Assert-AddonVisible($trace, $addon, $caseName) {
    if ($null -eq $addon) { throw "${caseName}: no add-on log" }
    $all = @($addon)
    $mode = if ($AddonVisibleEnvMode) { $AddonVisibleEnvMode } else { $AddonVisibleMode }
    $injects = @($AddonVisibleInject -split ',' | Where-Object { $_ })
    $source = if ($AddonVisibleConfig -and -not $AddonVisibleEnvMode) { 'config' } else { 'environment' }
    $backend = if ($AddonUpscaler) { $AddonUpscaler } else { 'fsr31' } # nothing configured: the add-on's default
    $demoMode = $AddonVisibleDemo
    # A session started from the settings never logs window binds; with no LogLevel in OptiScaler.ini it also keeps the
    # per-draw lines out of the add-on log and everything below a warning out of the core log.
    if ($AddonVisibleConfig -and -not $AddonVisibleEnvMode) {
        $binds = @($all | Where-Object { $_ -match '\bevent=addon_upscale_window_bind\b' })
        if ($binds.Count) { throw "${caseName}: user mode: $($binds.Count) window bind line(s) logged" }
    }
    if ($AddonVisibleQuietLog) {
        $perDraw = @($all | Where-Object { $_ -match '\bevent=(bind_target|bind_targets|init_resource|destroy_resource|init_resource_view|destroy_resource_view)\b' })
        if ($perDraw.Count) { throw "${caseName}: quiet log: $($perDraw.Count) per-draw line(s) in the add-on log" }
        $chatter = @(Get-ChildItem -LiteralPath $caseDirectory -Filter 'OptiScaler-Core_*.log' | ForEach-Object { [IO.File]::ReadAllLines($_.FullName) } | Where-Object { $_ -match '^\[[0-9:.]+\] \[[TDI]\] ' })
        if ($chatter.Count) { throw "${caseName}: quiet log: $($chatter.Count) core log line(s) below warning" }
    }
    $output = @($all | Where-Object { $_ -match '\bevent=addon_upscale_output\b' })
    $demo = @{}
    foreach ($line in @($trace | Where-Object { $_ -match '\bevent=demo_dlss_output\b' })) {
        if ($line -notmatch '\bevent=demo_dlss_output frame=(\d+) hash=([0-9A-F]{16}) width=\d+ height=\d+ format=\d+ status=ok$') { throw "${caseName}: malformed demo_dlss_output: $line" }
        $demo[[int]$Matches[1]] = $Matches[2]
    }
    if ($demo.Count -lt 2) { throw "${caseName}: the demo hashed only $($demo.Count) DLSS outputs (need frames 120 and 240)" }
    $visible = @($all | Where-Object { $_ -match '\bevent=addon_upscale_visible\b' })
    $idle = @($all | Where-Object { $_ -match '\bevent=addon_upscale_idle\b' })
    $creates = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_create\b' })
    $refusedHost = @($all | Where-Object { $_ -match '\bevent=addon_upscale_host_feature\b' })
    $takeovers = @($all | Where-Object { $_ -match '\bevent=addon_upscale_host_takeover\b' })
    $errors = @($all | Where-Object { $_ -match '\bevent=addon_upscale_eval_error\b' })
    if ($AddonVisibleConfig -and $mode -eq 'off' -and -not $AddonVisibleEnvMode) {
        if ($output.Count + $visible.Count + $idle.Count + $creates.Count + $errors.Count -ne 0) { throw "${caseName}: Mode=off in the settings: the add-on did something" }
        Write-Output "ADDON_VISIBLE case=$caseName mode=off source=config image=original reason=ini_off demo_hashes=$($demo.Count)"
        return
    }
    $modeCycle = $injects -contains 'mode_cycle'
    $startMode = if ($modeCycle) { 'off' } else { $mode }
    if (-not $output.Count -or $output[0] -notmatch "\bevent=addon_upscale_output mode=$startMode source=$source backend=$backend$" -or (-not $modeCycle -and $output.Count -ne 1) -or ($modeCycle -and $output.Count -ne 3)) {
        throw "${caseName}: expected one addon_upscale_output mode=$startMode source=$source backend=$backend$(if ($modeCycle) { ' and two panel switches' }), saw $($output.Count): $($output -join ' | ')"
    }
    # Without the creation the flags still come from the evaluate block, unless the demo evaluates with a separate one.
    $noCreation = $injects -contains 'no_creation'
    if ($noCreation -and ($AddonVisibleSeparateParams -or @('render_vary', 'optimal_query', 'optimal_query_other', 'output_subrect') -notcontains $demoMode)) {
        if ($visible.Count -ne 0 -or $creates.Count -ne 0 -or $errors.Count -ne 0) { throw "${caseName}: create_flags_missing: expected no feature and no copy, saw $($visible.Count) visible, $($creates.Count) create, $($errors.Count) error line(s)" }
        if ($refusedHost.Count -ne 1 -or $refusedHost[0] -notmatch ' action=original_image reason=create_flags_missing frame=1$') {
            throw "${caseName}: expected one addon_upscale_host_feature reason=create_flags_missing, saw $($refusedHost.Count): $($refusedHost -join ' | ')"
        }
        Write-Output "ADDON_VISIBLE case=$caseName mode=$mode image=original reason=create_flags_missing demo_hashes=$($demo.Count)"
        return
    }
    $offAll = $mode -eq 'off' -and -not $modeCycle
    # optimal_query: from evaluate 200 OutWidth/OutHeight of the block hold the render size. The creation's size must be kept; with
    # no known creation the block cannot be trusted and the application's image stays.
    $unknownSize = @('optimal_query', 'optimal_query_other') -contains $demoMode -and $noCreation
    # A pause of the application (menu, inventory: no evaluate for a while, or a second feature taking over) is normal: INFO lines
    # only, no error left in the status, and the image comes back.
    $pauses = @($all | Where-Object { $_ -match '\bevent=addon_upscale_pause\b' })
    if ($demoMode -eq 'eval_pause') {
        if ($pauses.Count -ne 2 -or $pauses[0] -notmatch ' level=INFO state=paused idle_ms=(\d+) presents=\d+$' -or [int]$Matches[1] -lt 500 -or
            $pauses[1] -notmatch ' level=INFO state=resumed idle_ms=(\d+) last_error=none$' -or [int]$Matches[1] -lt 1400) { throw "${caseName}: eval_pause: expected one paused and one resumed INFO line, saw $($pauses.Count): $($pauses -join ' | ')" }
    }
    elseif ($pauses.Count) { throw "${caseName}: unexpected pause: $($pauses[0])" }
    # eval_pause_released: the application gave its feature back (DLSS turned off), so nothing is paused; it creates one again later.
    if ($demoMode -eq 'eval_pause_released') {
        $given = @($all | Where-Object { $_ -match '\bevent=addon_ngx_(create|release) handle_id=' })
        if ($given.Count -lt 3 -or $given[0] -notmatch 'addon_ngx_create' -or $given[1] -notmatch 'addon_ngx_release' -or $given[2] -notmatch 'addon_ngx_create') { throw "${caseName}: eval_pause_released: the feature was not released and created again: $($given -join ' | ')" }
    }
    $second = @(@($refusedHost | Where-Object { $_ -match ' reason=secondary_host_feature ' }) + $takeovers)
    if (@($second | Where-Object { $_ -notmatch ' level=INFO ' }).Count) { throw "${caseName}: a second feature of the application is not logged as INFO: $($second -join ' | ')" }
    if (@($takeovers | Where-Object { $_ -notmatch ' last_error=none ' }).Count) { throw "${caseName}: a takeover left an error in the status: $($takeovers[0])" }
    if ($demoMode -eq 'second_alternate') {
        if ($refusedHost.Count -ne 1 -or $refusedHost[0] -notmatch ' reason=secondary_host_feature frame=\d+$') { throw "${caseName}: expected one secondary_host_feature line, saw $($refusedHost.Count): $($refusedHost -join ' | ')" }
    }
    elseif ($demoMode -eq 'second_feature') {
        if ($takeovers.Count -ne 1) { throw "${caseName}: the second feature did not take over (takeovers=$($takeovers.Count)): $($refusedHost -join ' | ')" }
    }
    elseif ($demoMode -eq 'deferred_context') {
        if ($refusedHost.Count -ne 1 -or $refusedHost[0] -notmatch ' reason=deferred_context frame=\d+$') { throw "${caseName}: expected one deferred_context line, saw $($refusedHost.Count): $($refusedHost -join ' | ')" }
    }
    elseif ($unknownSize) {
        if ($refusedHost.Count -ne 1 -or $refusedHost[0] -notmatch ' action=original_image reason=output_size_unknown frame=200$') { throw "${caseName}: expected one output_size_unknown line on frame 200, saw $($refusedHost.Count): $($refusedHost -join ' | ')" }
    }
    elseif ($refusedHost.Count -ne 0) { throw "${caseName}: the application's feature was refused: $($refusedHost[0])" }
    if ($demoMode -ne 'second_feature' -and $takeovers.Count -ne 0) { throw "${caseName}: unexpected takeover: $($takeovers[0])" }
    $flagsSource = if ($AddonVisibleSeparateParams) { 'host_create' } else { 'eval_param_block' }
    $okCreates = @($creates | Where-Object { $_ -match "\bresult=ok frame=\d+ backend=$backend .* flags_source=$flagsSource " })
    $createsWanted = 1
    if ($offAll) { $createsWanted = 0 }
    elseif ($AddonVisibleResize -or ($demoMode -eq 'flags_change' -and $injects -notcontains 'create_fail_once')) { $createsWanted = 2 }
    # The application shuts NGX down once: the feature is created again. An exposure texture on alternate frames adds AutoExposure
    # once; a growing render size without a creation size recreates a few times at most.
    elseif ($demoMode -eq 'shutdown_thread' -or $demoMode -eq 'shutdown_inline') { $createsWanted = 2 }
    # Evaluate 1 has no exposure texture, so AutoExposure is added at creation and stays: one creation.
    if ($demoMode -eq 'exposure_alternate') { $flagsSource = 'auto_exposure_added'; $okCreates = @($creates | Where-Object { $_ -match "\bresult=ok frame=\d+ backend=$backend .* flags_source=$flagsSource " }) }
    # A recreation logs the frames after it too; the demo hashes only the sampled ones.
    $recreates = $AddonVisibleResize -or $demoMode -eq 'shutdown_thread' -or $demoMode -eq 'shutdown_inline' -or ($demoMode -eq 'render_vary' -and $noCreation)
    $createsBounded = $demoMode -eq 'render_vary' -and $noCreation
    if ($createsBounded) {
        if ($creates.Count -lt 1 -or $creates.Count -gt 3 -or $okCreates.Count -ne $creates.Count) { throw "${caseName}: render_vary without the creation: expected 1 to 3 creations, saw $($creates.Count)" }
    }
    elseif ($okCreates.Count -ne $creates.Count -or $creates.Count -lt $createsWanted -or (-not $AddonVisibleResize -and $creates.Count -ne $createsWanted)) {
        throw "${caseName}: expected $createsWanted addon_upscale_eval_create with backend=$backend flags_source=$flagsSource, saw $($creates.Count): $($creates -join ' | ')"
    }
    if ($demoMode -eq 'render_vary') {
        $sizes = @($all | Where-Object { $_ -match '\bevent=addon_ngx_params\b' } | ForEach-Object { if ($_ -match ' render=(\d+x\d+) ') { $Matches[1] } } | Select-Object -Unique)
        if ($sizes.Count -lt 3) { throw "${caseName}: render_vary: the render size did not change (sizes: $($sizes -join ','))" }
    }
    if (@('optimal_query', 'optimal_query_other') -contains $demoMode) {
        # Without the query really answered on the block the case proves nothing.
        $queries = @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_optimal_query\b' })
        if ($queries.Count -ne 1 -or $queries[0] -notmatch ' result=0x00000001 width_before=\d+ out_before=(\d+x\d+) width_after=(\d+) out_after=(\d+)x(\d+) quality_before=(-?\d+) quality_after=(-?\d+)') { throw "${caseName}: optimal_query: the query was not answered once: $($queries -join ' | ')" }
        if ([int]$Matches[2] -le [int]$Matches[3] -or $Matches[1] -eq "$($Matches[3])x$($Matches[4])") { throw "${caseName}: optimal_query: the query did not leave a render size in the block: $($queries[0])" }
        if (($demoMode -eq 'optimal_query_other') -ne ($Matches[5] -ne $Matches[6])) { throw "${caseName}: optimal_query: the quality left in the block is not the expected one: $($queries[0])" }
        $asked = @($all | Where-Object { $_ -match '\bevent=addon_ngx_create handle_id=\d+ feature=1 render=\d+x\d+ output=(\d+x\d+) ' } | ForEach-Object { if ($_ -match ' output=(\d+x\d+) ') { $Matches[1] } })
        if ($asked.Count -ne 1 -or $creates[0] -notmatch " output=$($asked[0]) ") { throw "${caseName}: optimal_query: the feature does not have the created output size ($($asked -join ',')): $($creates[0])" }
    }
    if (($demoMode -eq 'output_subrect' -or $demoMode -eq 'render_vary') -and $creates[0] -notmatch ' output=512x288 ') { throw "${caseName}: the feature does not have the smaller output: $($creates[0])" }
    if ($AddonVisibleSeparateParams -and @($all | Where-Object { $_ -match '\bevent=addon_ngx_create handle_id=\d+ feature=1 .* has_flags=1 ' }).Count -ne 1) {
        throw "${caseName}: the application's CreateFeature was not captured (event=addon_ngx_create)"
    }
    if ($AddonUpscaler -and -not $offAll) {
        $names = @($all | Where-Object { $_ -match '\bevent=addon_upscale_backend\b' })
        # create_fail_once: the injected first creation reports no backend.
        if ($injects -contains 'create_fail_once') { $names = @($names | Where-Object { $_ -notmatch ' frame=1 .* actual=none .* result=injected$' }) }
        if (-not $names.Count -or @($names | Where-Object { $_ -notmatch " requested=$backend actual=$backend .* result=ok$" }).Count) { throw "${caseName}: the backend that ran is not $backend : $($names -join ' | ')" }
    }
    if ($injects -contains 'module_reloaded') {
        $installs = @($all | Where-Object { $_ -match '\bevent=addon_ngx_hook status=installed .* symbol=NVSDK_NGX_D3D11_EvaluateFeature ' })
        if ($installs.Count -ne 2) { throw "${caseName}: the hooks were not installed again after the module was gone (installs=$($installs.Count))" }
    }
    $failFrame = if ($AddonUpscaleInjectFailure) { 240 } else { 0 }
    # First frame after which the add-on has stopped (0 = never).
    $stopAfter = 0
    if ($abandonInjected) { $stopAfter = 360 } elseif ($failFrame) { $stopAfter = 240 }
    foreach ($line in @($all | Where-Object { $_ -match '\bevent=addon_upscale_exposure\b' })) {
        if ($line -notmatch ' game=([0-9.]+) forwarded=([0-9.]+)$' -or $Matches[1] -ne $Matches[2]) { throw "${caseName}: the exposure scale of the application was not forwarded: $line" }
        if ($demoMode -eq 'exposure_scale' -and $Matches[1] -ne '0.500000') { throw "${caseName}: exposure_scale: the demo's scale is not 0.5: $line" }
    }
    # A failure lifted when the application shuts NGX down after it (evaluate 200): the add-on runs again afterwards.
    $revives = @($all | Where-Object { $_ -match '\bevent=addon_upscale_revive reason=host_ngx_shutdown count=1$' })
    $failRevive = $injects -contains 'fail_at_200' -and $demoMode -eq 'shutdown_inline'
    if ($failRevive -and $revives.Count -ne 1) { throw "${caseName}: expected one addon_upscale_revive after the injected failure, saw $($revives.Count)" }
    # A shutdown from a second thread waits for the add-on's evaluate in progress.
    if ($injects -contains 'slow_process' -and $demoMode -eq 'shutdown_thread') {
        $inside = $false; $seen = 0
        foreach ($line in $all) {
            if ($line -match '\bevent=addon_upscale_test_slow phase=(begin|end) ') { $inside = $Matches[1] -eq 'begin'; ++$seen }
            elseif ($inside -and $line -match '\bevent=addon_upscale_release_begin\b') { throw "${caseName}: the feature was released while an evaluate was using it: $line" }
        }
        if ($seen -ne 2) { throw "${caseName}: expected the slow evaluate markers, saw $seen" }
    }
    $records = @{}
    $copied = 0
    foreach ($line in $visible) {
        if ($line -notmatch '\bevent=addon_upscale_visible frame=(\d+) mode=(\w+) copied=([01]) reason=(\S+) output=\d+x\d+ host_before=([0-9A-F]{16}) addon=([0-9A-F]{16}) host_after=([0-9A-F]{16})$') { throw "${caseName}: malformed addon_upscale_visible: $line" }
        $frame = [int]$Matches[1]; $lineMode = $Matches[2]; $didCopy = $Matches[3] -eq '1'; $reason = $Matches[4]
        $before = $Matches[5]; $own = $Matches[6]; $after = $Matches[7]
        $wantMode = if ($modeCycle) { 'visible' } else { $mode }
        if ($lineMode -ne $wantMode) { throw "${caseName}: frame $frame mode=$lineMode, expected $wantMode" }
        if ($modeCycle -and ($frame -lt 200 -or $frame -ge 600)) { throw "${caseName}: frame $frame evaluated while the mode is off" }
        if ($unknownSize -and $frame -ge 200) { throw "${caseName}: frame $frame evaluated with an unknown output size" }
        if ($stopAfter -and $frame -gt $stopAfter) { throw "${caseName}: frame $frame evaluated after the add-on had to stop" }
        if ($before -eq ('0' * 16) -or $after -eq ('0' * 16)) { throw "${caseName}: frame $frame host output could not be read" }
        # Besides the sampled frames the add-on records the frames that follow a re-creation; the demo hashes only the sampled ones.
        $sampled = @(120, 240, 480, 960, 1920) -contains $frame
        if (-not $demo.ContainsKey($frame) -and ($sampled -or -not $recreates)) { throw "${caseName}: frame $frame has no demo_dlss_output" }
        # The evaluate on the deferred context is counted by the observer: later add-on frames are one ahead of the demo's.
        $shifted = $demoMode -eq 'deferred_context' -and $frame -gt 200
        if (-not $shifted -and $demo.ContainsKey($frame) -and $demo[$frame] -ne $after) { throw "${caseName}: frame $frame the demo consumes $($demo[$frame]), the add-on left $after in the DLSS output" }
        if ($records.ContainsKey($frame)) { throw "${caseName}: two add-on records for frame $frame" }
        $records[$frame] = 'visible'
        $expected = 'none'
        if ($mode -eq 'observe') { $expected = 'mode_observe' }
        elseif ($injects -contains 'format_mismatch') { $expected = 'format_mismatch' }
        elseif ($injects -contains 'size_mismatch') { $expected = 'size_mismatch' }
        elseif ($injects -contains 'host_failed') { $expected = 'host_evaluate_failed' }
        if ($frame -eq $failFrame -and $mode -eq 'visible') {
            if ($didCopy -or $reason -eq 'none') { throw "${caseName}: frame $frame failed evaluate but copied=$([int]$didCopy) reason=$reason" }
        }
        elseif ($failRevive -and $reason -eq 'injected_failure') { if ($didCopy) { throw "${caseName}: frame $frame failed evaluate but copied" } }
        elseif ($reason -ne $expected -or $didCopy -ne ($expected -eq 'none')) { throw "${caseName}: frame $frame copied=$([int]$didCopy) reason=$reason, expected reason=$expected" }
        if ($didCopy) {
            ++$copied
            if ($own -eq ('0' * 16)) { throw "${caseName}: frame $frame the add-on output could not be read" }
            if ($after -ne $own) { throw "${caseName}: frame $frame host_after=$after is not the backend output $own" }
            if ($before -eq $own) { throw "${caseName}: frame $frame the backend output equals the application's DLSS image ($own): the copy cannot be told apart" }
        }
        else {
            if ($after -ne $before) { throw "${caseName}: frame $frame copied=0 but the DLSS output changed ($before -> $after)" }
            if ($mode -eq 'observe' -and $own -eq $before) { throw "${caseName}: frame $frame the backend output equals the application's image in observe mode" }
        }
    }
    $idleCount = 0
    foreach ($line in $idle) {
        if ($line -notmatch '\bevent=addon_upscale_idle frame=(\d+) reason=(off|stopped|recreate_wait) host=([0-9A-F]{16}) actual=(\S+) last_error=(\S+)$') { throw "${caseName}: malformed addon_upscale_idle: $line" }
        $frame = [int]$Matches[1]; $reason = $Matches[2]; $hostHash = $Matches[3]; $actual = $Matches[4]; $lastError = $Matches[5]
        $want = if ($offAll -or ($modeCycle -and ($frame -lt 200 -or $frame -ge 600))) { 'off' } elseif ($stopAfter -and $frame -gt $stopAfter) { 'stopped' } else { '' }
        if ($failRevive -and $reason -eq 'stopped') { $want = 'stopped' }
        if ($reason -eq 'recreate_wait' -and ($demoMode -eq 'exposure_alternate' -or $demoMode -eq 'render_vary')) { $want = 'recreate_wait' }
        if ($reason -ne $want) { throw "${caseName}: frame $frame idle reason=$reason, expected '$want'" }
        if (-not $demo.ContainsKey($frame) -or $demo[$frame] -ne $hostHash) { throw "${caseName}: frame $frame idle: the demo does not consume the application's own image" }
        if ($reason -eq 'stopped' -and ($actual -ne 'none' -or $lastError -eq 'none')) { throw "${caseName}: frame $frame stopped, but status actual=$actual last_error=$lastError" }
        if ($records.ContainsKey($frame)) { throw "${caseName}: two add-on records for frame $frame" }
        $records[$frame] = 'idle'
        ++$idleCount
    }
    foreach ($frame in $demo.Keys) {
        # create_fail_once: nothing runs until the application's flags change at evaluate 200.
        if ($injects -contains 'create_fail_once' -and $frame -lt 200) { continue }
        if ($unknownSize -and $frame -ge 200) { continue }
        if (-not $records.ContainsKey($frame)) { throw "${caseName}: no add-on record for hashed demo frame $frame (addon_upscale_visible lines for $($visible.Count) of $($demo.Count) hashed demo frames)" }
    }
    if ($abandonInjected) {
        $reasonWanted = if ($injects -contains 'wait_idle') { 'wait_idle_failed' } else { 'host_ngx_gone' }
        $gone = @($all | Where-Object { $_ -match '\bevent=addon_upscale_bridge phase=abandoned\b' })
        $summary = @($all | Where-Object { $_ -match "\bevent=addon_upscale_abandon_summary reason=$reasonWanted evaluates=(\d+) succeeded=\d+ failures=\d+ copies=\d+ dropped=0 file_write_failed=0 truncated=0$" })
        if ($gone.Count -ne 1 -or $summary.Count -ne 1) { throw "${caseName}: expected one abandoned line and one abandon summary reason=$reasonWanted, saw $($gone.Count) and $($summary.Count)" }
    }
    elseif (@($all | Where-Object { $_ -match '\bevent=addon_upscale_abandon' }).Count) { throw "${caseName}: the bridge was abandoned without an injection" }
    if ($failFrame -and $errors.Count -lt 1) { throw "${caseName}: the injected failure on frame 240 left no error line" }
    if ($failRevive -and -not @($visible | Where-Object { $_ -match ' frame=(480|960|1920) .* copied=1 ' }).Count) { throw "${caseName}: nothing visible after the revive" }
    $errorsAllowed = if ($failFrame -or $failRevive -or $abandonInjected -or $injects -contains 'create_fail_once') { 1 } else { 0 }
    if ($errors.Count -gt $errorsAllowed) { throw "${caseName}: $($errors.Count) addon_upscale_eval_error line(s); first: $($errors[0])" }
    # D3: the add-on's work, copy included, leaves the application's D3D11 context state as it was (fingerprint on sampled frames;
    # not logged when started from the settings).
    $states = @($all | Where-Object { $_ -match '\bevent=addon_upscale_state phase=(create|evaluate|release) ' })
    if ($source -eq 'environment' -and -not $offAll) {
        if ($states.Count -lt 3) { throw "${caseName}: only $($states.Count) addon_upscale_state lines" }
        $moved = @($states | Where-Object { $_ -notmatch ' changed=none ' -or $_ -notmatch ' host_changed=none ' })
        if ($moved.Count) { throw "${caseName}: the context state changed: $($moved[0])" }
    }
    Write-Output "ADDON_VISIBLE case=$caseName mode=$mode backend=$backend source=$source flags_source=$flagsSource records=$($records.Count) copied=$copied idle=$idleCount creates=$($creates.Count)"
}

# E1.14e1 step Q (-AddonVisibleReference): supersampled reference of the demo (ReferenceImage.cpp). Fixed before any result:
# R = 64 samples per output pixel. Control: MAD(R16,R) below every trivial upscale; a wrong reference (R moved one output
# pixel) must not pass that same test. The previous-camera reference is reported only: the camera moves forward 0.01 per frame,
# a sub-pixel change that the test cannot see on every frame. Criterion: MAD(output,R) below every trivial upscale on every
# sampled frame. Edge pixels are reported only (a dark frame can have none).
function Assert-AddonReference($trace, $caseName) {
    $failed = @($trace | Where-Object { $_ -match '\bevent=demo_reference_error\b' })
    if ($failed.Count) { throw "${caseName}: reference error: $($failed[0])" }
    $sampled = @(120, 240, 480, 960, 1920)
    $inputs = @{}
    foreach ($line in @($trace | Where-Object { $_ -match '\bevent=demo_reference_inputs\b' })) {
        if ($line -notmatch '\bevent=demo_reference_inputs evaluate=(\d+) color=[0-9A-F]{16} depth=[0-9A-F]{16} motion=[0-9A-F]{16} render=\d+x\d+ jitter=\S+ camera=\S+ status=ok$') { throw "${caseName}: malformed demo_reference_inputs: $line" }
        $inputs[[int]$Matches[1]] = $true
    }
    foreach ($frame in $sampled) {
        if (-not $inputs.ContainsKey($frame) -or -not $inputs.ContainsKey($frame + 1)) { throw "${caseName}: no input hashes for evaluate $frame and the one after it" }
    }
    if (-not $AddonVisibleReference) {
        if (@($trace | Where-Object { $_ -match '\bevent=demo_reference(_edge|_control)? ' }).Count) { throw "${caseName}: reference metrics logged with the inputs-only switch" }
        Write-Output "ADDON_REFERENCE case=$caseName mode=inputs hashed=$($inputs.Count)"
        return
    }
    $number = { param($t) [double]::Parse($t, [Globalization.CultureInfo]::InvariantCulture) }
    $main = @{}; $edge = @{}; $control = @{}
    $trivialFields = 'output_mad=([0-9.]+) bilinear_mad=([0-9.]+) jitter_mad=([0-9.]+) antijitter_mad=([0-9.]+) nearest_mad=([0-9.]+)'
    foreach ($line in @($trace | Where-Object { $_ -match '\bevent=demo_reference ' })) {
        if ($line -notmatch "\bevent=demo_reference evaluate=(\d+) samples=64 size=\d+x\d+ $trivialFields bilinear_output_mad=[0-9.]+ nonfinite=0$") { throw "${caseName}: malformed demo_reference (or non-finite reference samples): $line" }
        if ($main.ContainsKey([int]$Matches[1])) { throw "${caseName}: two demo_reference lines for evaluate $($Matches[1])" }
        $main[[int]$Matches[1]] = @((& $number $Matches[2]), (& $number $Matches[3]), (& $number $Matches[4]), (& $number $Matches[5]), (& $number $Matches[6]))
    }
    foreach ($line in @($trace | Where-Object { $_ -match '\bevent=demo_reference_edge ' })) {
        if ($line -match '\bevent=demo_reference_edge evaluate=(\d+) edge_pixels=0 output_mad=-1\.000000 ') { $edge[[int]$Matches[1]] = @(); continue }
        if ($line -notmatch "\bevent=demo_reference_edge evaluate=(\d+) edge_pixels=[1-9]\d* $trivialFields$") { throw "${caseName}: malformed demo_reference_edge: $line" }
        $edge[[int]$Matches[1]] = @((& $number $Matches[2]), (& $number $Matches[3]), (& $number $Matches[4]), (& $number $Matches[5]), (& $number $Matches[6]))
    }
    foreach ($line in @($trace | Where-Object { $_ -match '\bevent=demo_reference_control ' })) {
        if ($line -notmatch '\bevent=demo_reference_control evaluate=(\d+) samples=16 samples_mad=([0-9.]+) previous_camera_mad=([0-9.]+) shift_pixel_mad=([0-9.]+) ') { throw "${caseName}: malformed demo_reference_control: $line" }
        $control[[int]$Matches[1]] = @((& $number $Matches[2]), (& $number $Matches[3]), (& $number $Matches[4]))
    }
    $names = @('bilinear', 'jitter', 'antijitter', 'nearest')
    $lost = @(); $ratio = [double]::MaxValue; $edgeRatio = [double]::MaxValue; $edgeFrames = 0; $previousRejected = 0
    foreach ($frame in $sampled) {
        if (-not ($main.ContainsKey($frame) -and $edge.ContainsKey($frame) -and $control.ContainsKey($frame))) { throw "${caseName}: reference metrics missing for evaluate $frame" }
        $v = $main[$frame]
        $best = ($v[1..4] | Measure-Object -Minimum).Minimum
        if (-not ($control[$frame][0] -lt $best)) { throw "${caseName}: reference control failed at evaluate ${frame}: 16 vs 64 samples $($control[$frame][0]) is not below the best trivial $best; no verdict" }
        if ($control[$frame][1] -ge $best) { ++$previousRejected }
        if (-not ($control[$frame][2] -ge $best)) { throw "${caseName}: wrong reference not rejected at evaluate ${frame}: one pixel shift $($control[$frame][2]) below the best trivial $best" }
        foreach ($i in 0..3) { if (-not ($v[0] -lt $v[$i + 1])) { $lost += "evaluate $frame output $($v[0]) not below $($names[$i]) $($v[$i + 1])" } }
        $ratio = [Math]::Min($ratio, $best / $v[0])
        if ($edge[$frame].Count) {
            ++$edgeFrames
            $edgeRatio = [Math]::Min($edgeRatio, (($edge[$frame][1..4] | Measure-Object -Minimum).Minimum) / $edge[$frame][0])
        }
    }
    if ($lost.Count) { throw "${caseName}: reference criterion failed: $($lost -join '; ')" }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    Write-Output "ADDON_REFERENCE case=$caseName mode=reference frames=$($sampled.Count) control=pass shifted_reference=rejected previous_camera_rejected=$previousRejected/$($sampled.Count) min_ratio=$($ratio.ToString('0.000', $inv)) min_edge_ratio=$(if ($edgeFrames) { $edgeRatio.ToString('0.000', $inv) } else { 'none' }) edge_frames=$edgeFrames"
}
