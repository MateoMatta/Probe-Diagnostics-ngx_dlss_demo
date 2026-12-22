# Harness.Assert.Pipeline.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: objects/history-dlss, late-addon, multi-swapchain, gpu-pipeline assertions. Original V2 lines 2866-3144 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($case.Name -in @('objects-dlss-camera', 'stencil-reset', 'history-dlss')) {
            $selftest = @($trace | Where-Object { $_ -match 'event=color_selftest status=pass region=1,1,2,2' })
            if ($selftest.Count -ne 1) {
                throw "$($case.Name): missing color selftest or DLSS color readback"
            }
            Assert-ColorReadback $trace $case.Name
            $exposureTest = @($trace | Where-Object { $_ -match 'event=exposure_selftest status=pass expected=0.5' })
            $exposures = @($trace | Where-Object { $_ -match 'event=exposure_readback label=dlss_exposure\b' })
            if ($exposureTest.Count -ne 1 -or $exposures.Count -lt 1) {
                throw "$($case.Name): missing exposure selftest or DLSS exposure readback"
            }
            foreach ($exposure in $exposures) {
                if ($exposure -notmatch '\bframe=(\d+) event=exposure_readback label=dlss_exposure resource=([0-9A-Fa-f]+) bits=0x[0-9A-Fa-f]+ value=\S+ finite=1\b') {
                    throw "$($case.Name): malformed or non-finite exposure readback: $exposure"
                }
                $frame = $Matches[1]; $resource = $Matches[2]
                $inputs = @($trace | Where-Object {
                    $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*exposure=$resource\b"
                })
                if ($inputs.Count -ne 1) {
                    throw "$($case.Name): exposure readback does not match the NGX input: $exposure"
                }
            }
            Write-Output "EXPOSURE_READBACK selftest=pass captures=$($exposures.Count) finite=1 input_identity=matched"
            if ($InfluenceOnly -or $CombinedOnly) {
                $begin = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_begin\b' })
                $results = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_result\b' })
                if ($begin.Count -ne 1 -or $results.Count -ne 1 -or
                    $begin[0] -notmatch '\bsource=([0-9A-Fa-f]+) target=([0-9A-Fa-f]+) pixels=(\d+) black_rgb=0\b') {
                    throw "$($case.Name): missing influence test control"
                }
                $source = $Matches[1]; $target = $Matches[2]; $sourcePixels = [long]$Matches[3]
                if ($results[0] -notmatch "\btarget=$target size=(\d+)x(\d+) pixels=(\d+) changed_rgb=(\d+) restore_mismatch=0 status=pass\b") {
                    throw "$($case.Name): invalid influence result"
                }
                $width = [long]$Matches[1]; $height = [long]$Matches[2]
                $pixels = [long]$Matches[3]; $changed = [long]$Matches[4]
                if ($pixels -ne $width * $height -or $sourcePixels -ne $pixels -or $changed * 100 -lt $pixels) {
                    throw "$($case.Name): insufficient changed pixels"
                }
                $inputs = @($trace | Where-Object { $_ -match "\bframe=120 event=ngx_dx11_evaluate_inputs\b.*output=$source\b" })
                $evaluations = @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' })
                if ($inputs.Count -ne 1 -or $evaluations.Count -ne 1) { throw "$($case.Name): NGX output not correlated" }
                Write-Output "TONEMAP_INFLUENCE pixels=$pixels changed_rgb=$changed restored=exact exposure_recomputed=0"
            }
            if ($OutputOnly -or $CombinedOnly) {
                Assert-OutputTests $trace $case.Name 'tone_mapping'
            }
            if ($CombinedOnly) {
                $depth24 = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_depth format=d24s8 views=dsv,srv depth=0.75 stencil=73 samples=256 status=pass\b' })
                $depth32 = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_depth format=d32 views=dsv,srv depth=0.125 samples=256 status=pass\b' })
                $depth16 = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_depth format=d16 views=dsv,srv depth=0.5 samples=256 status=pass\b' })
                $stencil = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_stencil depth=0.75 stencil=19 samples=256 status=pass\b' })
                $srgb = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_srgb\b.*status=pass\b' })
                $back = @($trace | Where-Object { $_ -match '\bframe=120 event=combined_backbuffer\b' })
                if ($depth24.Count -ne 1 -or $depth32.Count -ne 1 -or $depth16.Count -ne 1 -or
                    $stencil.Count -ne 1 -or $srgb.Count -ne 1 -or $back.Count -ne 1 -or
                    $back[0] -notmatch '\bsource=([0-9A-Fa-f]+) ps_t0=\1 target=([0-9A-Fa-f]+) om_rtv0=\2 size=(\d+)x(\d+) pixels=(\d+) nonblack=(\d+) status=pass\b') {
                    throw "$($case.Name): combined depth or backbuffer test failed"
                }
                $source = $Matches[1]; $target = $Matches[2].TrimStart('0'); $width = [long]$Matches[3]; $height = [long]$Matches[4]
                $pixels = [long]$Matches[5]; $nonblack = [long]$Matches[6]
                if ($pixels -ne $width * $height -or $nonblack -eq 0) { throw "$($case.Name): invalid backbuffer content" }
                $influence = @($trace | Where-Object { $_ -match "\bframe=120 event=influence_result target=$source\b.*status=pass\b" })
                if ($influence.Count -ne 1 -or $influence[0] -notmatch '\bqpc=(\d+)\b') {
                    throw "$($case.Name): backbuffer source is not the influence-tested target"
                }
                $influenceQpc = [long]$Matches[1]
                if ($back[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -le $influenceQpc) {
                    throw "$($case.Name): backbuffer check did not follow tone-map influence test"
                }
                $swap = @($addon | Where-Object { $_ -match "event=back_buffer index=0 resource=0x0*$target\b" })
                if ($swap.Count -lt 1) { throw "$($case.Name): target was not observed as swapchain backbuffer" }
                Write-Output "COMBINED depth=d24s8,d32,d16 stencil_preserved=1 srgb=pass backbuffer_pixels=$pixels nonblack=$nonblack swapchain=matched"
            }
        }
        if ($case.Name -eq 'late-addon-resource') {
            $created = @($trace | Where-Object { $_ -match 'event=late_addon_texture_created resource=([0-9A-Fa-f]+)' })
            $registered = @($trace | Where-Object { $_ -match 'event=late_addon_registered resource=' })
            $bound = @($trace | Where-Object { $_ -match 'event=late_addon_bound resource=' })
            if ($created.Count -ne 1 -or $registered.Count -ne 1 -or $bound.Count -ne 1 -or
                $created[0] -notmatch '\bqpc=(\d+).*resource=([0-9A-Fa-f]+)') {
                throw "$($case.Name): missing late registration markers"
            }
            $creationQpc = [long]$Matches[1]; $resource = $Matches[2].TrimStart('0')
            if ($registered[0] -notmatch "\bqpc=(\d+).*resource=0*$resource\b" -or [long]$Matches[1] -le $creationQpc) {
                throw "$($case.Name): registration did not follow resource creation"
            }
            $registrationQpc = [long]$Matches[1]
            if ($bound[0] -notmatch "\bqpc=(\d+).*resource=0*$resource\b" -or [long]$Matches[1] -le $registrationQpc) {
                throw "$($case.Name): binding did not follow registration"
            }
            $lateLogs = @(Get-ChildItem -LiteralPath $lateDirectory -Filter 'OptiScaler-ReShade_*.log')
            if ($lateLogs.Count -ne 1) { throw "$($case.Name): expected one late add-on log, got $($lateLogs.Count)" }
            $lateLog = Get-Content -LiteralPath $lateLogs[0].FullName
            if (@($lateLog | Where-Object { $_ -match "event=resource_lifetime action=create\b.*resource=0x0*$resource\b" }).Count -ne 0 -or
                @($lateLog | Where-Object { $_ -match "event=resource_lifetime action=observe\b.*resource=0x0*$resource\b.*generation=0 status=unknown\b" }).Count -ne 1 -or
                @($lateLog | Where-Object { $_ -match 'event=addon_registered\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=late_addon_result status=complete\b' }).Count -ne 1 -or
                @($lateLog | Where-Object { $_ -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0' }).Count -ne 1) {
                throw "$($case.Name): pre-registration resource was not observed as unknown with clean logging"
            }
            $primaryCreates = @($addon | Where-Object { $_ -match "event=resource_lifetime action=create\b.*resource=0x0*$resource\b generation=[1-9]\d*\b" })
            if ($AddonLifecycleOnly) {
                # E1.13: under DLSS with the add-on's per-sample staging copies the texture address is reused by earlier short-lived
                # textures. Exactly one creation must match the texture itself (32x32, format 28), and it must be the last lifetime
                # event of that address before the demo's own creation marker.
                $events = @($addon | Where-Object { $_ -match "event=resource_lifetime action=(create|destroy)\b.*resource=0x0*$resource\b" -and $_ -match '\bqpc=(\d+)' -and [long]$Matches[1] -le $creationQpc })
                if (-not $events.Count -or $events[-1] -notmatch 'action=create\b.*\bsize=32x32 format=28\b') {
                    throw "$($case.Name): primary add-on did not observe pre-registration resource creation"
                }
                $primaryCreates = @($primaryCreates | Where-Object { $_ -match '\bsize=32x32 format=28\b' })
            }
            if ($primaryCreates.Count -ne 1) {
                throw "$($case.Name): primary add-on did not observe pre-registration resource creation"
            }
            $controlCreated = @($trace | Where-Object { $_ -match 'event=late_addon_control_created resource=' })
            if ($controlCreated.Count -ne 1 -or $controlCreated[0] -notmatch '\bqpc=(\d+).*resource=([0-9A-Fa-f]+)' -or
                [long]$Matches[1] -le $registrationQpc) {
                throw "$($case.Name): missing post-registration control"
            }
            $control = $Matches[2].TrimStart('0')
            $controlCreate = @($lateLog | Where-Object { $_ -match "event=resource_lifetime action=create\b.*resource=0x0*$control\b" })
            if ($controlCreate.Count -ne 1 -or $controlCreate[0] -notmatch '\bgeneration=([1-9]\d*)\b') {
                throw "$($case.Name): control creation generation missing"
            }
            $generation = $Matches[1]
            if (@($lateLog | Where-Object { $_ -match "event=resource_lifetime action=observe\b.*resource=0x0*$control\b generation=$generation status=live\b" }).Count -ne 1) {
                throw "$($case.Name): post-registration control was not observed live"
            }
            Write-Output 'LATE_ADDON pre_registration=unknown post_registration=live'
        }
        if ($case.Name -eq 'multi-swapchain') {
            $created = @($trace | Where-Object { $_ -match 'event=multiswap_created index=[01] chain=' })
            if ($created.Count -ne 2 -or
                @($trace | Where-Object { $_ -match 'event=multiswap_result status=pass chains=2 first=96x64 second=64x64' }).Count -ne 1 -or
                @($addon | Where-Object { $_ -match 'event=(resource_lifetime_error|swapchain_buffer_epoch_error)\b' }).Count) {
                throw "$($case.Name): multi-swapchain self-test failed"
            }
            $initChains = @($addon | Where-Object { $_ -match 'event=init_swapchain swapchain=.*resize=0\b' })
            if ($initChains.Count -lt 3) {
                throw "$($case.Name): ReShade did not observe the primary and both test swapchains"
            }
            $ids = @()
            foreach ($index in 0..1) {
                $marker = @($created | Where-Object { $_ -match "event=multiswap_created index=$index\b" })
                if ($marker.Count -ne 1 -or $marker[0] -notmatch '\bhwnd=([0-9A-Fa-f]+)') {
                    throw "$($case.Name): missing window for swapchain $index"
                }
                $hwnd = $Matches[1]
                $init = @($initChains | Where-Object { $_ -match "\bhwnd=$hwnd\b" })
                if ($init.Count -ne 1 -or $init[0] -notmatch '\bswapchain=([0-9A-Fa-f]+)') {
                    throw "$($case.Name): cannot correlate swapchain $index to ReShade"
                }
                $ids += $Matches[1]
            }
            if ($ids[0] -eq $ids[1]) { throw "$($case.Name): ReShade swapchain identifiers overlap" }
            $epochRecords = @{}
            foreach ($index in 0..1) {
                $id = $ids[$index]
                $starts = @($addon | Where-Object { $_ -match "event=swapchain_buffer_epoch action=begin swapchain=$id\b" })
                $ends = @($addon | Where-Object { $_ -match "event=swapchain_buffer_epoch action=end swapchain=$id\b" })
                $expected = if ($index -eq 0) { 2 } else { 1 }
                if ($starts.Count -ne $expected -or $ends.Count -ne $expected -or
                    @($addon | Where-Object { $_ -match "event=destroy_swapchain swapchain=$id resize=0\b" }).Count -ne 1) {
                    throw "$($case.Name): incomplete epoch lifecycle for test swapchain $index"
                }
                if ($index -eq 0 -and
                    (@($starts | Where-Object { $_ -match '\bresize=0\b.*\bsize=64x64\b' }).Count -ne 1 -or
                     @($starts | Where-Object { $_ -match '\bresize=1\b.*\bsize=96x64\b' }).Count -ne 1 -or
                     @($ends | Where-Object { $_ -match '\bresize=1\b' }).Count -ne 1)) {
                    throw "$($case.Name): first swapchain resize epochs incorrect"
                }
                if ($index -eq 1 -and ($starts[0] -notmatch '\bsize=64x64\b' -or
                    @($ends | Where-Object { $_ -match '\bresize=1\b' }).Count -ne 0)) {
                    throw "$($case.Name): second swapchain unexpectedly resized"
                }
                foreach ($line in $starts) {
                    if ($line -notmatch '\bepoch=(\d+)\b.*\bqpc_valid=1 qpc=(\d+)\b') {
                        throw "$($case.Name): missing epoch ID or QPC"
                    }
                    $epochId = $Matches[1]; $startQpc = [long]$Matches[2]
                    $matchingEnd = @($ends | Where-Object { $_ -match "\bepoch=$epochId\b" })
                    if ($matchingEnd.Count -ne 1 -or
                        $matchingEnd[0] -notmatch '\bqpc_valid=1 qpc=(\d+)\b') {
                        throw "$($case.Name): missing end for epoch $epochId"
                    }
                    $endQpc = [long]$Matches[1]
                    if ($startQpc -le 0 -or $endQpc -lt $startQpc) {
                        throw "$($case.Name): invalid epoch timing $epochId"
                    }
                    $epochRecords[$epochId] = @{ Index = $index; Begin = $startQpc; End = $endQpc; Line = $line }
                }
            }
            $before = @($epochRecords.Values | Where-Object { $_.Index -eq 0 -and $_.Line -match '\bsize=64x64\b' })
            $after = @($epochRecords.Values | Where-Object { $_.Index -eq 0 -and $_.Line -match '\bsize=96x64\b' })
            $other = @($epochRecords.Values | Where-Object { $_.Index -eq 1 })
            if ($before.Count -ne 1 -or $after.Count -ne 1 -or $other.Count -ne 1 -or
                $other[0].Begin -ge $before[0].End -or $other[0].End -le $after[0].Begin -or
                $before[0].End -gt $after[0].Begin) {
                throw "$($case.Name): second swapchain did not span the first swapchain resize"
            }
            Write-Output "MULTISWAP created=2 reshade_init_callbacks=$($initChains.Count)"
        }
        if ($case.Name -in @('gpu-pipeline', 'gpu-pipeline-dlss')) {
            $submissions = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_submit\b' })
            $completions = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_complete\b' })
            $results = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_result submitted=8 completed=8 max_outstanding=(\d+)' })
            if ($submissions.Count -ne 8 -or $completions.Count -ne 8 -or $results.Count -ne 1 -or
                $results[0] -notmatch 'max_outstanding=(\d+)' -or [int]$Matches[1] -lt 3) {
                throw "$($case.Name): incomplete multi-frame GPU query experiment"
            }
            for ($i = 0; $i -lt 8; ++$i) {
                $expectedFrame = 120 + $i
                if ($submissions[$i] -notmatch "\bsubmitted_frame=$expectedFrame\b" -or
                    $completions[$i] -notmatch "\bsubmitted_frame=$expectedFrame observed_frame=(\d+)\b" -or
                    [long]$Matches[1] -lt $expectedFrame) {
                    throw "$($case.Name): invalid query ordering for frame $expectedFrame"
                }
            }
            $immediate = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_immediate submitted_frame=\d+ status=(not_ready|complete)\b' })
            $summary = @($trace | Where-Object { $_ -match 'event=gpu_pipeline_immediate_summary not_ready=(\d+) complete=(\d+) unretired_before_first_drain=(\d+)' })
            if ($immediate.Count -ne 8 -or $summary.Count -ne 1 -or
                $summary[0] -notmatch 'not_ready=(\d+) complete=(\d+) unretired_before_first_drain=(\d+)' -or
                ([int]$Matches[1] + [int]$Matches[2]) -ne 8 -or [int]$Matches[3] -ne 2) {
                throw "$($case.Name): invalid immediate GPU query observations"
            }
            $notReadyCount = [int]$Matches[1]; $completeCount = [int]$Matches[2]
            if (@($immediate | Where-Object { $_ -match '\bstatus=not_ready\b' }).Count -ne $notReadyCount -or
                @($immediate | Where-Object { $_ -match '\bstatus=complete\b' }).Count -ne $completeCount) {
                throw "$($case.Name): GPU query summary does not match individual observations"
            }
            foreach ($frame in 120..127) {
                if (@($immediate | Where-Object { $_ -match "submitted_frame=$frame\b" }).Count -ne 1) {
                    throw "$($case.Name): missing immediate observation for frame $frame"
                }
            }
            if ($case.Name -eq 'gpu-pipeline-dlss') {
                if (-not @($addon | Where-Object { $_ -match 'event=resource_lifetime_capture mode=enabled' }).Count -or
                    @($addon | Where-Object { $_ -match 'event=resource_lifetime_error\b' }).Count -or
                    -not @($addon | Where-Object { $_ -match 'event=resource_lifetime_device_end\b.*\bremaining=0\b' }).Count) {
                    throw "$($case.Name): resource lifetime tracking incomplete"
                }
                $generations = @{}
                foreach ($line in $addon) {
                    if ($line -match 'event=resource_lifetime action=(create|destroy) sequence=\d+ device=([0-9A-Fa-f]+) resource=0x([0-9A-Fa-f]+) generation=(\d+) qpc_valid=1 qpc=(\d+)\b') {
                        $action = $Matches[1]; $resource = $Matches[3].TrimStart('0').ToUpperInvariant()
                        $generation = $Matches[4]; $qpc = [long]$Matches[5]
                        if ($action -eq 'create') {
                            if ($generations.ContainsKey($generation)) { throw "$($case.Name): duplicate lifetime generation" }
                            $generations[$generation] = @{ Resource = $resource; Created = $qpc; Destroyed = $null }
                        } else {
                            if (-not $generations.ContainsKey($generation) -or $generations[$generation].Resource -ne $resource -or
                                $null -ne $generations[$generation].Destroyed -or $qpc -lt $generations[$generation].Created) {
                                throw "$($case.Name): unmatched lifetime destruction"
                            }
                            $generations[$generation].Destroyed = $qpc
                        }
                    }
                }
                for ($i = 0; $i -lt 8; ++$i) {
                    $frame = 120 + $i
                    if ($submissions[$i] -notmatch '\bqpc=(\d+).*path=dlss output=([0-9A-Fa-f]+)\b') {
                        throw "$($case.Name): malformed DLSS submission"
                    }
                    $submitQpc = [long]$Matches[1]; $resource = $Matches[2]; $normalized = $resource.TrimStart('0').ToUpperInvariant()
                    if (-not $normalized -or $completions[$i] -notmatch "\bqpc=(\d+).*path=dlss output=$resource\b") {
                        throw "$($case.Name): completion resource does not match submission"
                    }
                    $completeQpc = [long]$Matches[1]
                    $inputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*output=$resource\b" })
                    $evaluations = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($inputs.Count -ne 1 -or $evaluations.Count -ne 1 -or
                        $evaluations[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $submitQpc -or
                        $completeQpc -le $submitQpc) {
                        throw "$($case.Name): NGX result and GPU query not ordered for frame $frame"
                    }
                    $live = @($generations.Values | Where-Object {
                        $_.Resource -eq $normalized -and $_.Created -le $submitQpc -and
                            $null -ne $_.Destroyed -and $_.Destroyed -gt $completeQpc
                    })
                    if ($live.Count -ne 1) {
                        throw "$($case.Name): output has $($live.Count) observed live generations through completion at frame $frame"
                    }
                }
                Write-Output 'DLSS_GPU_LIFETIME frames=8 evaluation=success outputs=live_through_completion scope=immediate_context'
            }
            Write-Output "GPU_IMMEDIATE $($summary[0])"
            Write-Output "GPU_PIPELINE submitted=8 completed=8 minimum_outstanding=3"
        }
