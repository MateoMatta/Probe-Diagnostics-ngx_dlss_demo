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
        if ($case.Name -eq 'hud-resources' -or $case.Name -eq 'hud-observe' -or $AddonLifecycleOnly) { Assert-HudResources $trace $case.Name }
        # E1.9: add-on HUD locator. hud-observe requires it; every other case must show no addon_hud_* event (env var unset).
        $addonHudLines = if ($null -eq $addon) { @() } else { @($addon | Where-Object { $_ -match '\bevent=addon_hud_' }) }
        if ($case.Name -eq 'hud-observe' -or $AddonLifecycleOnly) { Assert-AddonHudObserve $trace $addon $case.Name }
        elseif ($addonHudLines.Count -ne 0) { throw "$($case.Name): add-on logged $($addonHudLines.Count) addon_hud_* events with OPTISCALER_ADDON_HUD_OBSERVE unset" }
        # E1.11c: with -AddonUpscaleActive every case is checked for the core init and the evaluation; shader-bindings does not load the
        # whole add-on log, so only those lines are read for it.
        $addonOn = $addon
        if ($null -eq $addonOn -and $AddonUpscaleActive) {
            $addonOn = @([IO.File]::ReadLines($addonPath) | Where-Object { $_.Contains('event=core_') -or $_.Contains('event=addon_upscale') })
        }
        # E1.10: minimal core init. core-init requires it; every other case must show no core_init / core_shutdown event (env var unset).
        $addonCoreLines = if ($null -eq $addonOn) { @() } else { @($addonOn | Where-Object { $_ -match '\bevent=core_(init|shutdown)\b' }) }
        # -AddonVisibleConfig with Mode=off: the settings start nothing.
        $visibleIniOff = $case.Name -eq 'visible' -and $AddonVisibleConfig -and $AddonVisibleMode -eq 'off' -and -not $AddonVisibleEnvMode
        if ($case.Name -eq 'core-init') { Assert-AddonCoreInit $addon $caseDirectory $case.Name }
        elseif ($visibleIniOff) { if ($addonCoreLines.Count -ne 0) { throw "$($case.Name): core_init with Mode=off" } }
        elseif ($case.Name -in @('upscale-create', 'upscale-eval', 'visible') -or $AddonUpscaleActive) {
            # E1.14b: the 0x0 negative control of the create case makes NGX DLSS / DLSS-RR on D3D12 log these two error lines.
            $allowedCoreError = $null
            if ($case.Name -eq 'upscale-create' -and $AddonUpscaler -in @('dlss_12', 'dlssd_12')) { $allowedCoreError = '\[E\] (DLSSD?FeatureDx12::\S+ _CreateFeature result: BAD00002|NVSDK_NGX_D3D11_CreateFeature CreateFeature failed)' }
            # An injected stale NGX / creation failure makes the core log error lines of its own.
            if ($case.Name -eq 'visible' -and $AddonVisibleInject -match 'ngx_reload') { $allowedCoreError = '\[E\] ' }
            Assert-AddonCoreInit $addonOn $caseDirectory $case.Name $allowedCoreError -NoShutdown:($case.Name -eq 'visible' -and $abandonInjected)
        }
        elseif ($addonCoreLines.Count -ne 0) { throw "$($case.Name): add-on logged $($addonCoreLines.Count) core_init/core_shutdown events with OPTISCALER_ADDON_CORE_INIT unset" }
        # E1.11a: native FSR 2.2 DX11 create/release in the add-on. upscale-create requires it; every other case must show no addon_upscale_* event.
        $addonUpscaleLines = if ($null -eq $addon) { @() } else { @($addon | Where-Object { $_ -match '\bevent=addon_upscale_(route|create|cycle|handles|census[a-z_]*)\b' }) }
        if ($case.Name -eq 'upscale-create') { Assert-AddonUpscaleCreate $addon $case.Name }
        elseif ($addonUpscaleLines.Count -ne 0) { throw "$($case.Name): add-on logged $($addonUpscaleLines.Count) addon_upscale_* events with OPTISCALER_ADDON_UPSCALE_CREATE unset" }
        # E1.11b: evaluation into an add-on-owned texture. upscale-eval requires it (after the ngx-observe assertions below); every other case
        # must show none of its events.
        $addonEvalLines = if ($null -eq $addonOn) { @() } else { @($addonOn | Where-Object { $_ -match '\bevent=addon_upscale( |_(eval_|control\b|state\b|release\b|trivial\b|edge\b|sentinel\b|window_))' }) }
        # Only DLSS cases evaluate: in the other cases the enabled evaluation must have stayed idle.
        if ($AddonUpscaleActive -and $case.Name -ne 'upscale-eval') {
            if ($dlssCase) { Assert-AddonUpscaleEval $trace $addon $case.Name }
            else { Assert-AddonUpscaleIdle $addonOn $case.Name }
        }
        elseif ($case.Name -notin @('upscale-eval', 'visible') -and $addonEvalLines.Count -ne 0) { throw "$($case.Name): add-on logged $($addonEvalLines.Count) addon_upscale evaluation events with OPTISCALER_ADDON_UPSCALE_EVAL unset" }
        if ($AddonLifecycleOnly) { Assert-AddonLifecycle $trace $addon $lateDirectory $case.Name }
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
            if ($case.Name -in @('ngx-observe', 'upscale-eval')) {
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
            elseif (-not $AddonUpscaleActive -and $case.Name -ne 'visible' -and $observeLines.Count -ne 0) { throw "$($case.Name): add-on logged $($observeLines.Count) addon_ngx_evaluate events with OPTISCALER_ADDON_NGX_OBSERVE unset" }
            $addonE18b = if ($null -eq $addon) { @() } else { @($addon | Where-Object { $_ -match '\bevent=(addon_ngx_params|addon_mv_sanity|addon_depth_sanity|addon_readback_mode|addon_ngx_readback|addon_ngx_readback_summary)\b' }) }
            if ($case.Name -notin @('ngx-observe', 'upscale-eval', 'visible') -and -not $AddonUpscaleActive -and $addonE18b.Count -ne 0) { throw "$($case.Name): add-on logged $($addonE18b.Count) E1.8b events (addon_ngx_params / *_sanity / readback) with the observer env vars unset" }

            if ($case.Name -eq 'upscale-eval') { Assert-AddonUpscaleEval $trace $addon $case.Name }
            if ($case.Name -eq 'visible') { Assert-AddonVisible $trace $addon $case.Name }
            if ($case.Name -eq 'visible' -and ($AddonVisibleReference -or $AddonVisibleReferenceInputs)) { Assert-AddonReference $trace $case.Name }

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

            # E1.8b: add-on parameter VALUES (addon_ngx_params) and declared test-mode readback (addon_mv_sanity / addon_depth_sanity)
            # against the demo. Matching rule (from the real logs): the add-on `frame` is the ordinal of the evaluate (= the demo `frame=`
            # on every sampled frame, checked contiguous in E1.8a); every demo-sampled frame must have exactly one addon_ngx_params and the
            # add-on sanity events; numbers equal the demo ngx_dx11_eval_contract exactly (ints, flags, and floats: both sides print a
            # float32 with %.6f, so no tolerance), with the SDK-helper rule that a 0 MV scale / pre-exposure / exposure scale is stored
            # as 1.0 (same model as the demo's ngx_param_readback). addon_mv_sanity must equal the demo mv_sanity field by field.
            # addon_depth_sanity has no demo counterpart (the demo prints no depth statistics): its size/format/offset are checked
            # against the demo resource_contract role=depth and its statistics for self-consistency only.
            if ($case.Name -in @('ngx-observe', 'upscale-eval')) {
                $demoNum = { param($t) [double]::Parse($t, $invariant) }
                $contractRaw = @{}
                foreach ($line in @($trace | Where-Object { $_ -match '\bevent=ngx_dx11_eval_contract\b' })) { [void]($line -match '\bframe=(\d+) event='); $contractRaw[$Matches[1]] = $line }
                $resContracts = @{}
                foreach ($line in @($trace | Where-Object { $_ -match '\bevent=resource_contract path=dlss role=(color|depth|motion|output) ' })) {
                    if ($line -notmatch '\bframe=(\d+) event=resource_contract path=dlss role=(\w+) .*\bsize=(\d+)x(\d+) format=(\d+) ') { throw "$($case.Name): malformed resource_contract: $line" }
                    $resContracts["$($Matches[1])/$($Matches[2])"] = @($Matches[3], $Matches[4], $Matches[5])
                }
                $paramLines = @($addon | Where-Object { $_ -match '\bevent=addon_ngx_params\b' })
                if ($paramLines.Count -ne $observeLines.Count) { throw "$($case.Name): $($paramLines.Count) addon_ngx_params for $($observeLines.Count) addon_ngx_evaluate" }
                $addonParams = @{}
                foreach ($line in $paramLines) {
                    if ($line -notmatch '\bevent=addon_ngx_params frame=(\d+) render=(\d+)x(\d+) color_base=(\S+) depth_base=(\S+) mv_base=(\S+) output_base=(\S+) jitter=([-0-9.]+),([-0-9.]+) mv_scale=([-0-9.]+),([-0-9.]+) reset=(-?\d+) pre_exposure=([-0-9.]+) exposure_scale=([-0-9.]+) color_size=(\d+)x(\d+) color_format=(\d+) output_size=(\d+)x(\d+) output_format=(\d+) depth_size=(\d+)x(\d+) depth_format=(\d+) mv_size=(\d+)x(\d+) mv_format=(\d+) missing=(\S+) status=(\w+)$') {
                        throw "$($case.Name): malformed addon_ngx_params (a core key may be missing): $line"
                    }
                    if ($addonParams.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate addon_ngx_params on frame $($Matches[1])" }
                    if ($Matches[28] -ne 'ok') { throw "$($case.Name): addon_ngx_params status=$($Matches[28]) missing=$($Matches[27]) on frame $($Matches[1])" }
                    $addonParams[$Matches[1]] = @($Matches[0..28])
                }
                $valuesChecked = 0; $rolesChecked = 0; $basesChecked = 0; $missingSeen = @{}
                foreach ($frameKey in $contracts.Keys) {
                    if (-not $addonParams.ContainsKey($frameKey)) { throw "$($case.Name): demo evaluate on frame $frameKey has no addon_ngx_params" }
                    $a = $addonParams[$frameKey]; $c = $contracts[$frameKey]
                    if ($a[27] -ne 'none') { foreach ($k in $a[27].Split(',')) { $missingSeen[$k] = 1 + [int]$missingSeen[$k] } }
                    if ($a[2] -ne $c[2] -or $a[3] -ne $c[3]) { throw "$($case.Name): frame ${frameKey}: add-on render $($a[2])x$($a[3]) != demo contract $($c[2])x$($c[3])" }
                    $pairs = @(
                        @('jitter_x', $a[8], $c[4]), @('jitter_y', $a[9], $c[5]),
                        @('mv_scale_x', $a[10], $(if ((& $demoNum $c[6]) -eq 0) { '1' } else { $c[6] })), @('mv_scale_y', $a[11], $(if ((& $demoNum $c[7]) -eq 0) { '1' } else { $c[7] })),
                        @('reset', $a[12], $c[8]),
                        @('pre_exposure', $a[13], $(if ((& $demoNum $c[9]) -eq 0) { '1' } else { $c[9] })), @('exposure_scale', $a[14], $(if ((& $demoNum $c[10]) -eq 0) { '1' } else { $c[10] })))
                    foreach ($p in $pairs) {
                        if ((& $demoNum $p[1]) -ne (& $demoNum $p[2])) { throw "$($case.Name): frame ${frameKey}: add-on $($p[0])=$($p[1]) != demo contract $($p[2])" }
                        ++$valuesChecked
                    }
                    [void]($contractRaw[$frameKey] -match '\bcolor_base=(\d+,\d+) depth_base=(\d+,\d+) mv_base=(\d+,\d+) .*\boutput_base=(\d+,\d+) ')
                    $demoBases = @($Matches[1], $Matches[2], $Matches[3], $Matches[4])
                    for ($i = 0; $i -lt 4; ++$i) {
                        if ($a[4 + $i] -ne 'na,na') {
                            if ($a[4 + $i] -ne $demoBases[$i]) { throw "$($case.Name): frame ${frameKey}: add-on subrect base #$i $($a[4 + $i]) != demo contract $($demoBases[$i])" }
                            ++$basesChecked
                        }
                    }
                    $roleMap = @(@('color', 15, 17), @('output', 18, 20), @('depth', 21, 23), @('motion', 24, 26))
                    foreach ($r in $roleMap) {
                        $rc = $resContracts["$frameKey/$($r[0])"]
                        if ($null -eq $rc) { throw "$($case.Name): frame ${frameKey}: no demo resource_contract role=$($r[0])" }
                        $addonRole = @($a[$r[1]], $a[$r[1] + 1], $a[$r[1] + 2])
                        if ($addonRole[0] -ne $rc[0] -or $addonRole[1] -ne $rc[1] -or $addonRole[2] -ne $rc[2]) { throw "$($case.Name): frame ${frameKey}: add-on $($r[0]) size/format $($addonRole -join ',') != demo resource_contract $($rc -join ',')" }
                        ++$rolesChecked
                    }
                }
                Write-Output "ADDON_NGX_PARAMS case=$($case.Name) frames=$($contracts.Count) values_equal=$valuesChecked resource_descs_equal=$rolesChecked bases_equal=$basesChecked not_reported=$(if ($missingSeen.Count) { (@($missingSeen.Keys | Sort-Object) -join ',') } else { 'none' })"

                # Declared readback: addon_mv_sanity == demo mv_sanity on matching frames; depth self-consistency + demo resource_contract.
                $addonMv = @{}; $addonDepth = @{}
                foreach ($line in @($addon | Where-Object { $_ -match '\bevent=addon_mv_sanity\b' })) {
                    if ($line -notmatch '\bevent=addon_mv_sanity frame=(\d+) (render=.* status=pass)$') { throw "$($case.Name): addon_mv_sanity failed or malformed: $line" }
                    if ($addonMv.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate addon_mv_sanity on frame $($Matches[1])" }
                    $addonMv[$Matches[1]] = $Matches[2]
                }
                foreach ($line in @($addon | Where-Object { $_ -match '\bevent=addon_depth_sanity\b' })) {
                    if ($line -notmatch '\bevent=addon_depth_sanity frame=(\d+) render=(\d+)x(\d+) offset=(\d+,\d+) format=(\d+) pixels=(\d+) nonfinite=0 out_of_range=0 min=([-0-9.]+) max=([-0-9.]+) mean=([-0-9.]+) limit=0\.0,1\.0 status=pass$') { throw "$($case.Name): addon_depth_sanity failed or malformed: $line" }
                    if ($addonDepth.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate addon_depth_sanity on frame $($Matches[1])" }
                    $addonDepth[$Matches[1]] = @($Matches[0..9])
                }
                if ($addonMv.Count -eq 0) { throw "$($case.Name): add-on logged 0 addon_mv_sanity events (OPTISCALER_ADDON_NGX_READBACK unset or readback failed)" }
                if ($addonDepth.Count -eq 0) { throw "$($case.Name): add-on logged 0 addon_depth_sanity events (OPTISCALER_ADDON_NGX_READBACK unset or readback failed)" }
                if ($addonMv.Count -ne $addonDepth.Count) { throw "$($case.Name): $($addonMv.Count) addon_mv_sanity vs $($addonDepth.Count) addon_depth_sanity" }
                $expectedFrames = @{}
                foreach ($o in 1..$observeLines.Count) { if ($o -le 5 -or $o % 120 -eq 0) { $expectedFrames[[string]$o] = $true } }
                foreach ($f in $expectedFrames.Keys) { if (-not $addonMv.ContainsKey($f) -or -not $addonDepth.ContainsKey($f)) { throw "$($case.Name): add-on declared readback rule requires frame $f but addon_mv_sanity/addon_depth_sanity is missing" } }
                if ($addonMv.Count -ne $expectedFrames.Count) { throw "$($case.Name): $($addonMv.Count) add-on readback frames, rule expects $($expectedFrames.Count)" }
                $rbSum = @($addon | Where-Object { $_ -match '\bevent=addon_ngx_readback_summary sampled_frames=(\d+) params_partial=0$' })
                if ($rbSum.Count -ne 1) { throw "$($case.Name): expected exactly one addon_ngx_readback_summary with params_partial=0, saw $($rbSum.Count)" }
                [void]($rbSum[0] -match 'sampled_frames=(\d+)')
                if ([int]$Matches[1] -ne $addonMv.Count) { throw "$($case.Name): readback summary sampled_frames=$($Matches[1]) != $($addonMv.Count) addon_mv_sanity lines" }
                $mvEqual = 0; $depthChecked = 0; $depthMaxSeen = 0.0; $addonMvMax = 0.0
                foreach ($line in $mvLines) {
                    [void]($line -match '\bframe=(\d+) event=mv_sanity (render=.*)$')
                    $frameKey = $Matches[1]; $demoFields = $Matches[2]
                    if (-not $addonMv.ContainsKey($frameKey)) { throw "$($case.Name): demo mv_sanity on frame $frameKey has no addon_mv_sanity" }
                    if ($addonMv[$frameKey] -ne $demoFields) { throw "$($case.Name): frame ${frameKey}: addon_mv_sanity differs from demo mv_sanity: addon [$($addonMv[$frameKey])] demo [$demoFields]" }
                    [void]($demoFields -match '\bmax_abs=([-0-9.]+)'); $addonMvMax = [math]::Max($addonMvMax, (& $demoNum $Matches[1]))
                    ++$mvEqual
                }
                foreach ($frameKey in $contracts.Keys) {
                    if (-not $addonDepth.ContainsKey($frameKey)) { throw "$($case.Name): demo evaluate on frame $frameKey has no addon_depth_sanity" }
                    $d = $addonDepth[$frameKey]; $a = $addonParams[$frameKey]; $c = $contracts[$frameKey]
                    $rc = $resContracts["$frameKey/depth"]
                    if ($d[2] -ne $c[2] -or $d[3] -ne $c[3]) { throw "$($case.Name): frame ${frameKey}: addon_depth_sanity render $($d[2])x$($d[3]) != demo contract $($c[2])x$($c[3])" }
                    if ($d[5] -ne $rc[2]) { throw "$($case.Name): frame ${frameKey}: addon_depth_sanity format $($d[5]) != demo resource_contract depth format $($rc[2])" }
                    if ($d[4] -ne $a[5]) { if ($a[5] -ne 'na,na') { throw "$($case.Name): frame ${frameKey}: addon_depth_sanity offset $($d[4]) != addon depth_base $($a[5])" } }
                    if ([int64]$d[6] -ne ([int64]$d[2] * [int64]$d[3])) { throw "$($case.Name): frame ${frameKey}: addon_depth_sanity pixels $($d[6]) != render area" }
                    $dmin = & $demoNum $d[7]; $dmax = & $demoNum $d[8]; $dmean = & $demoNum $d[9]
                    if ($dmin -lt 0 -or $dmax -gt 1 -or $dmin -gt $dmax -or $dmean -lt $dmin -or $dmean -gt $dmax) { throw "$($case.Name): frame ${frameKey}: addon_depth_sanity statistics inconsistent (min=$($d[7]) max=$($d[8]) mean=$($d[9]))" }
                    $depthMaxSeen = [math]::Max($depthMaxSeen, $dmax)
                    ++$depthChecked
                }
                if ($depthMaxSeen -le 0) { throw "$($case.Name): addon_depth_sanity max never above 0 on any sampled frame (depth readback looks empty)" }
                Write-Output "ADDON_MV_SANITY case=$($case.Name) demo_frames=$mvEqual addon_frames=$($addonMv.Count) equal=$mvEqual max_abs=$($addonMvMax.ToString('0.######', $invariant))"
                Write-Output "ADDON_DEPTH_SANITY case=$($case.Name) frames=$depthChecked format_equals_demo_resource_contract=1 nonfinite=0 out_of_range=0 max_seen=$($depthMaxSeen.ToString('0.######', $invariant)) demo_counterpart=none"
            }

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
