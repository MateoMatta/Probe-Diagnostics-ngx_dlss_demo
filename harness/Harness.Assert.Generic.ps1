# Harness.Assert.Generic.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Generic per-case assertions (frame1-mv, status=error, toksvig ...). Original V2 lines 1386-1427 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($case.Name -ne 'shader-bindings' -and
            -not @($addon | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count) {
            # An abandoned bridge keeps its D3D12 device, so ReShade never unloads the add-on. Only for a declared injection, and
            # only with the counters of the moment of abandonment, all zero.
            $abandoned = @($addon | Where-Object { $_ -match '\bevent=addon_upscale_abandon_summary .* dropped=0 file_write_failed=0 truncated=0$' })
            if (-not $abandonInjected -or $abandoned.Count -ne 1) { throw "$($case.Name): missing clean logger shutdown" }
            Write-Output "ABANDON_SHUTDOWN case=$($case.Name) logger_shutdown=missing_expected summary=$($abandoned[0] -replace '^.*event=', '')"
        }
        if ($case.Name -eq 'frame1-mv') { Assert-Frame1Mv $trace $case.Name }
        # E1.2: deny-by-default. Any status=error line fails unless its event is in $script:StatusErrorExceptions (empty).
        $statusErrors = @($trace | Where-Object { $_ -match '\bstatus=error\b' -and -not (Test-StatusErrorException $_) })
        # Demo test mode render_vary: its own jitter check expects the render size to be the viewport.
        if ($AddonVisibleDemo -eq 'render_vary') { $statusErrors = @($statusErrors | Where-Object { $_ -notmatch ' event=jitter_projection status=error stage=viewport$' }) }
        if ($statusErrors.Count) { throw "$($case.Name): $($statusErrors.Count) trace line(s) with status=error; first: $($statusErrors[0])" }
        if (@($trace | Where-Object {
            $_ -match 'event=(readback_error|color_readback_error|exposure_readback_error|output_test_error|influence_error|combined_error|stencil_clear_error|taa_binding_error|taa_history_error|taa_influence_error|gpu_sync_error|temporal_parameter_error|multiswap_error|late_addon_error|gbuffer_content_error|gbuffer_reference_error|scene_visible_material_error|scene_mip_error)\b'
        }).Count) {
            throw "$($case.Name): diagnostic error; inspect archived trace"
        }
        if ($case.Name -in @('objects-dlss-camera', 'stencil-reset', 'jitter-ldr', 'scene-jitter', 'scene-jitter-sweep', 'history-dlss')) {
            $jitterChecks = @($trace | Where-Object { $_ -match 'event=jitter_projection status=pass\b' })
            if ($jitterChecks.Count -lt 3) { throw "$($case.Name): insufficient jitter projection checks" }
            $negativeControls = 0
            foreach ($line in $jitterChecks) {
                if ($line -notmatch '\bframe=(\d+) event=jitter_projection status=pass samples=3 render=(\d+x\d+) ngx=([-0-9.]+),([-0-9.]+) projected=[-0-9.]+,[-0-9.]+ max_error=[0-9.]+ tolerance=0\.001000 sign_x_rejected=([01]) sign_y_rejected=([01]) double_scale_x_rejected=([01]) double_scale_y_rejected=([01])') {
                    throw "$($case.Name): malformed jitter projection result: $line"
                }
                $frame = $Matches[1]; $size = $Matches[2]; $x = $Matches[3]; $y = $Matches[4]
                if ($Matches[5] -eq '1' -and $Matches[6] -eq '1' -and $Matches[7] -eq '1' -and $Matches[8] -eq '1') { ++$negativeControls }
                $jitterPattern = [regex]::Escape("$x,$y")
                $inputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*render=$size\b.*jitter=$jitterPattern\b" })
                $frames = @($trace | Where-Object { $_ -match "\bframe=$frame event=frame\b.*render=$size\b.*jitter=$jitterPattern\b" })
                if ($inputs.Count -ne 1 -or $frames.Count -ne 1) {
                    throw "$($case.Name): jitter not correlated with frame and NGX parameters: $line"
                }
            }
            if ($negativeControls -lt 1) { throw "$($case.Name): jitter negative controls were not exercised" }
            Write-Output "JITTER_PROJECTION frames=$($jitterChecks.Count) points_per_frame=3 negative_controls=$negativeControls"
        }
        if ($ToksvigOnly) {
            $toksvig = @($trace | Where-Object { $_ -match '\bframe=120 event=toksvig_result status=pass cases=33 mismatches=0 nonfinite=0 zero_power_nonfinite=5 max_error=([0-9.]+) hr=0x00000000\b' })
            if ($toksvig.Count -ne 1 -or $toksvig[0] -notmatch '\bmax_error=([0-9.]+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                throw "$($case.Name): invalid Toksvig reference result"
            }
            Write-Output "TOKSVIG $($toksvig[0])"
        }
