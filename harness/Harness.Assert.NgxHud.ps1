# Harness.Assert.NgxHud.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: NGX evaluate-input assertions, hud-resources, jitter delta. Original V2 lines 3734-3868 moved as-is (only $PSScriptRoot -> $DemoRoot).
        # V2 (Stage 1 c): every sampled NGX evaluate must carry one ngx_dx11_eval_contract line on the same frame whose
        # render/jitter/motion_scale/reset equal ngx_dx11_evaluate_inputs, with a finite perspective projection whose
        # aspect (m11/m00) matches the render viewport. Negative control: the swapped aspect (m00/m11) must be rejected.
        $evalInputs = @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_evaluate_inputs\b' })
        # E1.2 (A1): a DLSS case with zero eval inputs is a FAIL; the contract/readback/MV/jitter assertions below run for
        # every DLSS case instead of silently vanishing when the trace has no ngx_dx11_evaluate_inputs lines.
        $dlssCase = Test-DlssCase $case
        if ($dlssCase -and $evalInputs.Count -eq 0) { throw "$($case.Name): DLSS case has no ngx_dx11_evaluate_inputs lines (contract, readback, mv_sanity and jitter_delta cannot be checked)" }
        $runEvalAssertions = $dlssCase -or $evalInputs.Count -gt 0
        if ($runEvalAssertions) {
            $contracts = @{}
            foreach ($line in @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_eval_contract\b' })) {
                if ($line -notmatch '\bframe=(\d+) event=ngx_dx11_eval_contract render=(\d+)x(\d+) .*\bjitter=([-0-9.]+),([-0-9.]+) motion_scale=([-0-9.]+),([-0-9.]+) reset=(-?\d+) pre_exposure=(-?inf|[-0-9.]+) exposure_scale=(-?inf|[-0-9.]+) frame_time_delta_ms=(-?inf|[-0-9.]+) .*\btransparency_mask=([0-9A-Fa-fx]+) reactive_mask=([0-9A-Fa-fx]+) .*\bproj_m00=([-0-9.]+) proj_m11=([-0-9.]+) .*\bprojection=perspective fov_y_deg=(-?inf|[-0-9.]+) fov_x_deg=(-?inf|[-0-9.]+) aspect=(-?inf|[-0-9.]+) plane_ndc0=(\S+) plane_ndc1=(\S+) status=pass$') {
                    throw "$($case.Name): malformed or failing NGX eval contract: $line"
                }
                if ($contracts.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate NGX eval contract on frame $($Matches[1])" }
                $contracts[$Matches[1]] = @($Matches[0..20])
            }
            $preExposures = @{}; $masks = @{}; $fovs = @{}; $planes = @{}; $aspectControl = 'rejected'
            foreach ($evalInput in $evalInputs) {
                if ($evalInput -notmatch '\bframe=(\d+) event=ngx_dx11_evaluate_inputs .*\brender=(\d+)x(\d+) offset=\d+,\d+ jitter=([-0-9.]+),([-0-9.]+) motion_scale=([-0-9.]+),([-0-9.]+) reset=(\d)') {
                    throw "$($case.Name): malformed NGX evaluate inputs: $evalInput"
                }
                $frameKey = $Matches[1]; $inputMatch = @($Matches[0..8])
                if (-not $contracts.ContainsKey($frameKey)) { throw "$($case.Name): NGX evaluate on frame $frameKey has no eval contract" }
                $contract = $contracts[$frameKey]
                for ($i = 2; $i -le 8; ++$i) {
                    if ([double]::Parse($contract[$i], [cultureinfo]::InvariantCulture) -ne [double]::Parse($inputMatch[$i], [cultureinfo]::InvariantCulture)) {
                        throw "$($case.Name): eval contract field $i ($($contract[$i])) differs from evaluate inputs ($($inputMatch[$i])) on frame $frameKey"
                    }
                }
                $m00 = [double]::Parse($contract[14], [cultureinfo]::InvariantCulture)
                $m11 = [double]::Parse($contract[15], [cultureinfo]::InvariantCulture)
                $viewportAspect = [double]$inputMatch[2] / [double]$inputMatch[3]
                if ([math]::Abs($m11 / $m00 - $viewportAspect) -gt 0.001) { throw "$($case.Name): projection aspect $($m11 / $m00) != viewport $viewportAspect on frame $frameKey" }
                # Swapped-aspect control is only discriminating for non-square viewports; a square one is reported, not failed.
                if ([math]::Abs($viewportAspect - 1.0) -gt 0.01 -and [math]::Abs($m00 / $m11 - $viewportAspect) -le 0.001) { throw "$($case.Name): swapped-aspect negative control not rejected on frame $frameKey" }
                if ([math]::Abs($viewportAspect - 1.0) -le 0.01) { $aspectControl = 'not_applicable_square' }
                $preExposures[$contract[9]] = $true
                $masks["transparency=$($contract[12]) reactive=$($contract[13])"] = $true
                $fovs["$($contract[16])x$($contract[17])"] = $true
                $planes["$($contract[19])/$($contract[20])"] = $true
            }
            if ($contracts.Count -ne $evalInputs.Count) { throw "$($case.Name): $($contracts.Count) eval contracts for $($evalInputs.Count) evaluates" }
            Write-Output "DLSS_EVAL_CONTRACT case=$($case.Name) frames=$($evalInputs.Count) cross_checked=1 aspect_negative_control=$aspectControl pre_exposure=$(@($preExposures.Keys) -join ',') masks=$(@($masks.Keys) -join ';') fov_y_x_deg=$(@($fovs.Keys) -join ',') planes_ndc0_ndc1=$(@($planes.Keys) -join ',')"
        }
        if ($case.Name -eq 'hud-resources') { Assert-HudResources $trace $case.Name }
        # V2 (Stage 1 c, GITC-inspired): NGX parameter readback, MV sanity and jitter-delta tracking, all on the sampled frames
        # that carry an eval contract. Negative controls live in the trace: missing_key_control must be not_found and the
        # MV selftest must detect its synthetic NaN/Inf/huge values exactly.
        if ($runEvalAssertions) {
            $invariant = [cultureinfo]::InvariantCulture
            $readbackLines = @($trace | Where-Object { $_ -match '\bevent=ngx_param_readback\b' })
            $readbackFrames = @{}
            foreach ($line in $readbackLines) {
                if ($line -notmatch '\bframe=(\d+) event=ngx_param_readback .*\bmismatches=0 mismatch_keys=none missing_key_control=not_found status=pass$') {
                    throw "$($case.Name): NGX parameter readback failed or malformed: $line"
                }
                if ($readbackFrames.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate NGX parameter readback on frame $($Matches[1])" }
                $readbackFrames[$Matches[1]] = $true
            }
            if ($readbackLines.Count -ne $contracts.Count) { throw "$($case.Name): $($readbackLines.Count) NGX parameter readbacks for $($contracts.Count) eval contracts" }
            foreach ($frameKey in $contracts.Keys) {
                if (-not $readbackFrames.ContainsKey($frameKey)) { throw "$($case.Name): eval contract on frame $frameKey has no NGX parameter readback" }
            }
            Write-Output "NGX_PARAM_READBACK case=$($case.Name) frames=$($readbackLines.Count) mismatches=0 missing_key_control=not_found"

            # E1.8a: add-on NGX observer. Hook evidence + per-evaluate pointer equality against the demo (the ngx_param_readback line
            # carries color/output/depth/motion and is checked against the real resources above). Pairing: addon `frame` = ordinal of the
            # evaluate seen by the hook = demo frame (DLSS runs from frame 1 in this case); equal counts over the demo's sampled frames.
            $observeLines = if ($null -eq $addon) { @() } else { @($addon | Where-Object { $_ -match '\bevent=addon_ngx_evaluate\b' }) }
            if ($case.Name -eq 'ngx-observe') {
                if ($observeLines.Count -eq 0) { throw "$($case.Name): add-on logged 0 addon_ngx_evaluate events (OPTISCALER_ADDON_NGX_OBSERVE unset or hook not installed)" }
                $hookLines = @($addon | Where-Object { $_ -match '\bevent=addon_ngx_hook status=installed module=\S*nvngx\.dll symbol=NVSDK_NGX_D3D11_EvaluateFeature\b' })
                if ($hookLines.Count -ne 1) { throw "$($case.Name): expected exactly one addon_ngx_hook status=installed line, saw $($hookLines.Count)" }
                $sumLines = @($addon | Where-Object { $_ -match '\bevent=addon_ngx_observe_summary evaluates=(\d+) missing=(\d+) hook_installed=1\b' })
                if ($sumLines.Count -ne 1) { throw "$($case.Name): expected exactly one addon_ngx_observe_summary with hook_installed=1, saw $($sumLines.Count)" }
                [void]($sumLines[0] -match 'evaluates=(\d+) missing=(\d+)')
                if ([int]$Matches[2] -ne 0) { throw "$($case.Name): add-on reported $($Matches[2]) evaluates with a missing resource pointer" }
                if ([int]$Matches[1] -ne $observeLines.Count) { throw "$($case.Name): add-on summary evaluates=$($Matches[1]) != $($observeLines.Count) addon_ngx_evaluate lines" }
                $addonEvals = @{}
                $expectedOrdinal = 1
                foreach ($line in $observeLines) {
                    if ($line -notmatch '\bevent=addon_ngx_evaluate frame=(\d+) present=\d+ color=0x([0-9A-Fa-f]+) output=0x([0-9A-Fa-f]+) depth=0x([0-9A-Fa-f]+) mv=0x([0-9A-Fa-f]+) status=ok$') {
                        throw "$($case.Name): malformed or non-ok addon_ngx_evaluate: $line"
                    }
                    if ([int]$Matches[1] -ne $expectedOrdinal) { throw "$($case.Name): addon_ngx_evaluate ordinals not contiguous (expected $expectedOrdinal, saw $($Matches[1]))" }
                    ++$expectedOrdinal
                    $addonEvals[$Matches[1]] = @(2..5 | ForEach-Object { [Convert]::ToUInt64($Matches[$_], 16) })
                }
                if ($observeLines.Count -lt $readbackLines.Count) { throw "$($case.Name): add-on saw $($observeLines.Count) evaluates, fewer than the demo's $($readbackLines.Count) sampled evaluates" }
                $paired = 0
                foreach ($line in $readbackLines) {
                    if ($line -notmatch '\bframe=(\d+) event=ngx_param_readback .*\bcolor=([0-9A-Fa-f]+) output=([0-9A-Fa-f]+) depth=([0-9A-Fa-f]+) motion=([0-9A-Fa-f]+) resource_type=') {
                        throw "$($case.Name): ngx_param_readback without the four resource pointers: $line"
                    }
                    $frameKey = $Matches[1]
                    if (-not $addonEvals.ContainsKey($frameKey)) { throw "$($case.Name): demo evaluate on frame $frameKey has no addon_ngx_evaluate" }
                    $demoPointers = @(2..5 | ForEach-Object { [Convert]::ToUInt64($Matches[$_], 16) })
                    $names = @('color', 'output', 'depth', 'mv')
                    for ($i = 0; $i -lt 4; ++$i) {
                        if ($demoPointers[$i] -ne $addonEvals[$frameKey][$i]) {
                            throw "$($case.Name): frame $frameKey $($names[$i]) pointer differs: demo 0x$($demoPointers[$i].ToString('X')) addon 0x$($addonEvals[$frameKey][$i].ToString('X'))"
                        }
                    }
                    ++$paired
                }
                if ($paired -ne $contracts.Count) { throw "$($case.Name): paired $paired addon evaluates for $($contracts.Count) demo eval contracts" }
                Write-Output "ADDON_NGX_OBSERVE case=$($case.Name) demo_sampled=$($contracts.Count) addon_total=$($observeLines.Count) paired=$paired pointers_equal=4/4 hook=$($hookLines[0] -replace '^.*module=(\S+) symbol=(\S+) .*$','$1!$2')"
            }
            elseif ($observeLines.Count -ne 0) { throw "$($case.Name): add-on logged $($observeLines.Count) addon_ngx_evaluate events with OPTISCALER_ADDON_NGX_OBSERVE unset" }

            $mvLines = @($trace | Where-Object { $_ -match '\bevent=mv_sanity (?!stage=)' })   # E1.3: stage=pre_clear/post_render_mv lines are checked by Assert-Frame1Mv
            $mvFrames = @{}; $mvMax = 0.0
            foreach ($line in $mvLines) {
                if ($line -notmatch '\bframe=(\d+) event=mv_sanity .*\bnonfinite=0 out_of_range=0 max_abs=([-0-9.]+) .*\bstatus=pass$') {
                    throw "$($case.Name): MV sanity failed or malformed: $line"
                }
                if ($mvFrames.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate MV sanity on frame $($Matches[1])" }
                $mvFrames[$Matches[1]] = $true
                $mvMax = [math]::Max($mvMax, [double]::Parse($Matches[2], $invariant))
            }
            if ($mvLines.Count -ne $contracts.Count) { throw "$($case.Name): $($mvLines.Count) MV sanity lines for $($contracts.Count) sampled evaluates" }
            foreach ($frameKey in $contracts.Keys) {
                if (-not $mvFrames.ContainsKey($frameKey)) { throw "$($case.Name): sampled evaluate on frame $frameKey has no MV sanity" }
            }
            $mvSelftests = @($trace | Where-Object { $_ -match '\bevent=mv_sanity_selftest\b' })
            $mvSelftestsPass = @($mvSelftests | Where-Object { $_ -match '\bevent=mv_sanity_selftest pixels=9 nonfinite=3 expected_nonfinite=3 out_of_range=2 expected_out_of_range=2 scaled_out_of_range=1 expected_scaled_out_of_range=1 status=pass$' })
            if ($mvSelftests.Count -ne 1 -or $mvSelftestsPass.Count -ne 1) { throw "$($case.Name): expected exactly one passing mv_sanity_selftest, saw $($mvSelftests.Count) ($($mvSelftestsPass.Count) passing)" }
            Write-Output "MV_SANITY case=$($case.Name) frames=$($mvLines.Count) nonfinite=0 out_of_range=0 max_abs=$($mvMax.ToString('0.######', $invariant)) selftest=pass"

            $jitterLines = @($trace | Where-Object { $_ -match '\bevent=jitter_delta\b' })
            $jitterFrames = @{}; $validCount = 0; $reasons = @{}; $maxJitterError = 0.0
            foreach ($line in $jitterLines) {
                if ($line -notmatch '\bframe=(\d+) event=jitter_delta jitter=([-0-9.]+),([-0-9.]+) prev_jitter=([-0-9.]+),([-0-9.]+) render=(\d+)x(\d+) delta_norm=([-0-9.]+),([-0-9.]+) valid=([01]) reason=(reset|size_change|first|ok)$') {
                    throw "$($case.Name): malformed jitter delta: $line"
                }
                $frameKey = $Matches[1]; $jitterMatch = @($Matches[0..11])
                if ($jitterFrames.ContainsKey($frameKey)) { throw "$($case.Name): duplicate jitter delta on frame $frameKey" }
                $jitterFrames[$frameKey] = $true
                if (-not $contracts.ContainsKey($frameKey)) { throw "$($case.Name): jitter delta on frame $frameKey has no eval contract" }
                $contract = $contracts[$frameKey]
                $jitter = @(2, 3 | ForEach-Object { [double]::Parse($jitterMatch[$_], $invariant) })
                $previous = @(4, 5 | ForEach-Object { [double]::Parse($jitterMatch[$_], $invariant) })
                $delta = @(8, 9 | ForEach-Object { [double]::Parse($jitterMatch[$_], $invariant) })
                $renderSize = @([double]$jitterMatch[6], [double]$jitterMatch[7])
                $valid = $jitterMatch[10] -eq '1'; $reason = $jitterMatch[11]
                if ($contract[2] -ne $jitterMatch[6] -or $contract[3] -ne $jitterMatch[7]) { throw "$($case.Name): jitter delta render $($jitterMatch[6])x$($jitterMatch[7]) differs from eval contract $($contract[2])x$($contract[3]) on frame $frameKey" }
                for ($axis = 0; $axis -lt 2; ++$axis) {
                    if ([math]::Abs($jitter[$axis] - [double]::Parse($contract[4 + $axis], $invariant)) -gt 1e-5) { throw "$($case.Name): jitter delta jitter differs from eval contract on frame $frameKey" }
                    $expectedDelta = if ($valid) { ($jitter[$axis] - $previous[$axis]) / $renderSize[$axis] } else { 0.0 }
                    $deltaError = [math]::Abs($delta[$axis] - $expectedDelta)
                    $maxJitterError = [math]::Max($maxJitterError, $deltaError)
                    if ($deltaError -gt 1e-5) { throw "$($case.Name): jitter delta_norm axis $axis $($delta[$axis]) != recomputed $expectedDelta on frame $frameKey" }
                }
                if ($valid -ne ($reason -eq 'ok')) { throw "$($case.Name): jitter delta valid=$($jitterMatch[10]) inconsistent with reason=$reason on frame $frameKey" }
                if ([int]$contract[8] -eq 1 -and $valid) { throw "$($case.Name): jitter delta valid=1 on reset frame $frameKey" }
                $previousKey = [string]([int]$frameKey - 1)
                if ($contracts.ContainsKey($previousKey)) {
                    $previousContract = $contracts[$previousKey]
                    for ($axis = 0; $axis -lt 2; ++$axis) {
                        if ([math]::Abs($previous[$axis] - [double]::Parse($previousContract[4 + $axis], $invariant)) -gt 1e-5) { throw "$($case.Name): jitter delta prev_jitter differs from frame $previousKey eval contract on frame $frameKey" }
                    }
                }
                if ($valid) { ++$validCount }
                $reasons[$reason] = 1 + [int]$reasons[$reason]
            }
            if ($jitterLines.Count -ne $contracts.Count) { throw "$($case.Name): $($jitterLines.Count) jitter deltas for $($contracts.Count) sampled evaluates" }
            # E1.2 (A7): expected reasons per case. reason=first is required everywhere (frame 1 is always sampled).
            $expectedReasons = @{ first = 1 }
            if ($script:ExpectedJitterReasonsByCase.ContainsKey($case.Name)) {
                foreach ($reasonName in $script:ExpectedJitterReasonsByCase[$case.Name].Keys) { $expectedReasons[$reasonName] = $script:ExpectedJitterReasonsByCase[$case.Name][$reasonName] }
            }
            foreach ($reasonName in $expectedReasons.Keys) {
                if ([int]$reasons[$reasonName] -lt $expectedReasons[$reasonName]) {
                    throw "$($case.Name): jitter_delta reason '$reasonName' expected >= $($expectedReasons[$reasonName]) but saw $([int]$reasons[$reasonName]) (reasons: $(@($reasons.Keys | Sort-Object | ForEach-Object { "${_}:$($reasons[$_])" }) -join ','))"
                }
            }
            Write-Output "JITTER_DELTA case=$($case.Name) frames=$($jitterLines.Count) valid=$validCount reasons=$(@($reasons.Keys | Sort-Object | ForEach-Object { "${_}:$($reasons[$_])" }) -join ',') max_delta_error=$($maxJitterError.ToString('0.#######', $invariant))"
        }
