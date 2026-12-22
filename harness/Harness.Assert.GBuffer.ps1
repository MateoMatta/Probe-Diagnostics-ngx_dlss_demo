# Harness.Assert.GBuffer.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: shader-bindings, frame-correlation, gbuffer-*, all-target-bindings assertions. Original V2 lines 3411-3733 moved as-is (only $PSScriptRoot -> $DemoRoot).
            if ($case.Name -eq 'shader-bindings') {
                $marker = @($trace | Where-Object { $_ -match '\bframe=120 event=gpu_sync_marker scope=taa_after_dispatch\b' })
                $completed = @($trace | Where-Object { $_ -match '\bframe=120 event=gpu_sync_complete scope=taa_after_dispatch\b' })
                if ($marker.Count -ne 1 -or $completed.Count -ne 1) {
                    throw "$($case.Name): GPU completion marker missing"
                }
                $inputs = @($trace | Where-Object { $_ -match '\bframe=120 event=taa_inputs\b' })
                $bindings = @($taa | Where-Object { $_ -match '\bframe=120 event=taa_bindings\b.*identity_valid=1' })
                if ($inputs.Count -ne 1 -or $bindings.Count -ne 1) {
                    throw "$($case.Name): missing frame 120 TAA inputs or binding verification"
                }
                $startMatch = [regex]::Match($inputs[0], '\bqpc=(\d+)')
                $endMatch = [regex]::Match($bindings[0], '\bqpc=(\d+)')
                if (-not $startMatch.Success -or -not $endMatch.Success) { throw "$($case.Name): missing QPC" }
                $startQpc = [long]$startMatch.Groups[1].Value
                $endQpc = [long]$endMatch.Groups[1].Value
                $markerQpc = [regex]::Match($marker[0], '\bqpc=(\d+)')
                $completeQpc = [regex]::Match($completed[0], '\bqpc=(\d+)')
                if (-not $markerQpc.Success -or -not $completeQpc.Success -or
                    $startQpc -ge $endQpc -or $endQpc -ge [long]$markerQpc.Groups[1].Value -or
                    [long]$markerQpc.Groups[1].Value -gt [long]$completeQpc.Groups[1].Value) {
                    throw "$($case.Name): GPU marker ordering is invalid"
                }
                $expected = @{}
                foreach ($entry in @(@('2:1', 'cs_t1_motion'), @('2:2', 'cs_t2_feedback_input'), @('3:1', 'cs_u1_feedback_output'))) {
                    $match = [regex]::Match($bindings[0], "\b$($entry[1])=([0-9A-Fa-f]+)")
                    if (-not $match.Success -or $match.Groups[1].Value -match '^0+$') {
                        throw "$($case.Name): missing resource $($entry[1])"
                    }
                    $expected[$entry[0]] = $match.Groups[1].Value.TrimStart('0').ToUpperInvariant()
                }
                $relevant = @{}
                $found = @{}
                $shaderHeaders = 0
                $shaderViews = 0
                $shaderSlots = 0
                $shaderCallbacks = $null
                $auxHeaders = 0
                $auxSlots = 0
                $auxViews = 0
                $auxCallbacks = $null
                $auxTypes = @{}
                $cleanShutdown = $false
                foreach ($line in [IO.File]::ReadLines($addonPath)) {
                    if ($line.Contains('event=logger_shutdown')) {
                        if ($line -match 'event=logger_shutdown dropped=0 file_write_failed=0 .*truncated=0') {
                            $cleanShutdown = $true
                        }
                        continue
                    }
                    if (-not $line.Contains('event=shader_') -and -not $line.Contains('event=addon_detach')) {
                        continue
                    }
                    if ($line -match 'event=(shader_bind|shader_view|shader_aux_bind) error=') { throw "$($case.Name): $line" }
                    if ($line -match 'event=shader_bind sequence=\d+ .* count=(\d+) qpc_valid=') {
                        ++$shaderHeaders
                        $shaderSlots += [long]$Matches[1]
                    }
                    elseif ($line -match 'event=shader_view sequence=\d+ index=') { ++$shaderViews }
                    elseif ($line -match 'event=addon_detach .*shader_bind_callbacks=(\d+)') { $shaderCallbacks = [long]$Matches[1] }
                    if ($line -match 'event=shader_aux_bind sequence=\d+ .*type=(\d+) count=(\d+) qpc_valid=') {
                        ++$auxHeaders
                        $auxTypes[$Matches[1]] = $true
                        $auxSlots += [long]$Matches[2]
                    }
                    elseif ($line -match 'event=shader_aux_slot sequence=\d+ index=') { ++$auxViews }
                    elseif ($line -match 'event=addon_detach .*shader_aux_callbacks=(\d+)') { $auxCallbacks = [long]$Matches[1] }
                    if ($line -match 'event=shader_bind sequence=(\d+) command_list=([0-9A-Fa-f]+) stages=32 .*type=(\d+) .*qpc_valid=1 qpc=(\d+)') {
                        $qpc = [long]$Matches[4]
                        if ($qpc -gt $startQpc -and $qpc -lt $endQpc) {
                            $relevant[$Matches[1]] = @{ Command = $Matches[2]; Type = $Matches[3] }
                        }
                    }
                    elseif ($line -match 'event=shader_view sequence=(\d+) index=\d+ binding=(\d+) view=0x[0-9A-Fa-f]+ resource=0x([0-9A-Fa-f]+)') {
                        $seq = $Matches[1]
                        if ($relevant.ContainsKey($seq)) {
                            $key = "$($relevant[$seq].Type):$($Matches[2])"
                            if ($expected.ContainsKey($key) -and $Matches[3].TrimStart('0').ToUpperInvariant() -eq $expected[$key]) {
                                $found[$key] = $relevant[$seq].Command
                            }
                        }
                    }
                }
                if ($found.Count -ne 3 -or $found['2:1'] -ne $found['2:2'] -or $found['2:1'] -ne $found['3:1']) {
                    throw "$($case.Name): TAA slots did not correlate within the same command list and QPC interval"
                }
                if ($null -eq $shaderCallbacks -or $shaderCallbacks -eq 0 -or
                    $shaderHeaders -ne $shaderCallbacks -or $shaderSlots -ne $shaderViews) {
                    throw "$($case.Name): shader callback or slot totals do not match"
                }
                if ($null -eq $auxCallbacks -or $auxCallbacks -eq 0 -or $auxHeaders -ne $auxCallbacks -or
                    $auxSlots -ne $auxViews -or -not $auxTypes.ContainsKey('0') -or -not $auxTypes.ContainsKey('6')) {
                    throw "$($case.Name): sampler or constant-buffer totals do not match"
                }
                if (-not $cleanShutdown) {
                    throw "$($case.Name): missing clean logger shutdown"
                }
                Write-Output "SHADER_BINDINGS callbacks=$shaderCallbacks slots=$shaderSlots"
                Write-Output "SHADER_AUX_BINDINGS callbacks=$auxCallbacks slots=$auxSlots types=sampler,constant_buffer"
                Write-Output "SHADER_CORRELATION frame=120 CS_t1=motion CS_t2=feedback_input CS_u1=feedback_output"
            }
        if ($case.Name -eq 'frame-correlation') {
            $evaluationQpc = [long]$qpcMatch.Groups[1].Value
            if ($evaluationQpc -le 0 -or -not @($ngx | Where-Object {
                $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b'
            }).Count) {
                throw "$($case.Name): frame 120 has no valid QPC or successful DLSS result"
            }
            $motion = $motionMatch.Groups[1].Value.TrimStart('0')
            $depth = $depthMatch.Groups[1].Value.TrimStart('0')
            if (-not $motion -or -not $depth) { throw "$($case.Name): null temporal resource" }
            $markers = @($addon | Where-Object { $_ -match 'event=diagnostic_present .*qpc_valid=1' } |
                ForEach-Object {
                    $present = [regex]::Match($_, '\bpresent_counter=(\d+)')
                    $qpc = [regex]::Match($_, '\bqpc=(\d+)')
                    if ($present.Success -and $qpc.Success) {
                        [pscustomobject]@{ Present = [long]$present.Groups[1].Value; Qpc = [long]$qpc.Groups[1].Value }
                    }
                })
            $before = @($markers | Where-Object { $_.Qpc -lt $evaluationQpc } | Sort-Object Qpc | Select-Object -Last 1)
            $after = @($markers | Where-Object { $_.Qpc -gt $evaluationQpc } | Sort-Object Qpc | Select-Object -First 1)
            if ($before.Count -ne 1 -or $after.Count -ne 1 -or $after[0].Present -ne $before[0].Present + 1) {
                throw "$($case.Name): frame 120 is outside a consecutive detailed present interval"
            }
            $motionLines = @($addon | Where-Object {
                $_ -match "event=bound_view .*present_counter=$($before[0].Present)\b.*role=color index=3 .*resource=0x0*$motion\b"
            })
            $found = $false
            foreach ($motionLine in $motionLines) {
                $sequence = [regex]::Match($motionLine, '\bsequence=(\d+)').Groups[1].Value
                $depthLines = @($addon | Where-Object {
                    $_ -match "event=bound_view sequence=$sequence\b.*present_counter=$($before[0].Present)\b.*role=depth .*resource=0x0*$depth\b"
                })
                $times = @($addon | Where-Object {
                    $_ -match "event=diagnostic_bind_time sequence=$sequence\b.*present_counter=$($before[0].Present)\b.*qpc_valid=1"
                })
                if ($depthLines.Count -eq 0 -or $times.Count -ne 1) { continue }
                $bindQpcMatch = [regex]::Match($times[0], '\bqpc=(\d+)')
                if (-not $bindQpcMatch.Success) { continue }
                $bindQpc = [long]$bindQpcMatch.Groups[1].Value
                if ($before[0].Qpc -lt $bindQpc -and $bindQpc -lt $evaluationQpc -and $evaluationQpc -lt $after[0].Qpc) {
                    $found = $true
                    Write-Output "CORRELATION frame=120 present=$($before[0].Present)->$($after[0].Present) sequence=$sequence"
                    break
                }
            }
            if (-not $found) { throw "$($case.Name): no matching timed motion/depth binding in the present interval" }
        }
        if ($case.Name -eq 'gbuffer-material') {
            $nonuniform = @($trace | Where-Object { $_ -match '\bframe=120 event=nonuniform_normal status=pass\b.*\bnaive=0 mapped=1 mirrored=1 sheared=1\b' })
            if ($nonuniform.Count -ne 1) { throw "$($case.Name): nonuniform normal diagnosis failed" }
            Write-Output "NONUNIFORM_NORMAL $($nonuniform[0])"
            if (@($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_material_result status=pass cases=7 mismatches=0 hr=0x00000000 normal_map_rejected=2 roughness_rejected=1\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=0\b' }).Count -eq 0) {
                throw "$($case.Name): missing valid textured-material result or LDR DLSS evaluation"
            }
            foreach ($index in 0..6) {
                if (@($trace | Where-Object { $_ -match "\bframe=120 event=gbuffer_material_case index=$index mismatches=0\b" }).Count -ne 1) {
                    throw "$($case.Name): missing material case $index"
                }
            }
            Write-Output 'GBUFFER_MATERIAL cases=7 mismatches=0 normal_map_controls=2 roughness_control=1'
        }
        if ($case.Name -eq 'gbuffer-reference') {
            if (@($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_reference_result status=pass cases=4 mismatches=0 hr=0x00000000 local_rejected=3 view_rejected=2\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=0\b' }).Count -eq 0) {
                throw "$($case.Name): missing valid shader reference or LDR DLSS evaluation"
            }
            Write-Output 'GBUFFER_REFERENCE cases=4 mismatches=0 shaders=demo_vs_ps'
        }
        if ($case.Name -eq 'gbuffer-content') {
            $frame = @($trace | Where-Object { $_ -match '\bframe=120 event=frame\b' })
            $result = @($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_content_result status=pass\b' })
            if ($frame.Count -ne 1 -or $frame[0] -notmatch '\bqpc=(\d+).*render=(\d+)x(\d+) .*offset=(\d+),(\d+)' -or
                $result.Count -ne 1 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=gbuffer_content_selftest status=pass\b.*\bnegative_controls=4\b' }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=0\b' }).Count -eq 0 -or
                @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                throw "$($case.Name): missing frame, content result, self-test or DLSS evaluation"
            }
            $null = $frame[0] -match '\bqpc=(\d+).*render=(\d+)x(\d+) .*offset=(\d+),(\d+)'
            $frameQpc = [long]$Matches[1]; $width = [long]$Matches[2]; $height = [long]$Matches[3]
            $offsetX = $Matches[4]; $offsetY = $Matches[5]
            if ($result[0] -notmatch 'pixels=(\d+) geometry=(\d+) diffuse_nonzero=(\d+) specular_or_emissive_nonzero=(\d+) emissive=\d+ invalid_opacity=0 invalid_normal=0 invalid_roughness=0 invalid_specular_flag=0 normal_tolerance=0.01\b' -or
                [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -lt 1024 -or
                [long]$Matches[3] -eq 0 -or [long]$Matches[4] -eq 0) {
                throw "$($case.Name): invalid G-buffer content result"
            }
            $geometry = $Matches[2]
            $gbuffer = @{}
            foreach ($role in @('diffuse', 'specular', 'normals', 'motion')) {
                $contracts = @($trace | Where-Object {
                    $_ -match "\bframe=120 event=resource_contract path=gbuffer role=$role resource=([0-9A-Fa-f]+).*same_device=1 status=pass\b"
                })
                if ($contracts.Count -ne 1 -or $contracts[0] -notmatch "role=$role resource=([0-9A-Fa-f]+)") {
                    throw "$($case.Name): missing $role contract"
                }
                $gbuffer[$role] = $Matches[1].TrimStart('0').ToUpperInvariant()
                if ($role -ne 'motion') {
                    $resource = [regex]::Escape($gbuffer[$role])
                    $reads = @($trace | Where-Object {
                        $_ -match "\bframe=120 event=color_readback label=gbuffer_$role resource=0*$resource region=$offsetX,$offsetY,$width,$height pixels=$($width * $height) nonfinite=0\b"
                    })
                    if ($reads.Count -ne 1) { throw "$($case.Name): missing or mismatched $role readback" }
                }
            }
            if (@($gbuffer.Values | Select-Object -Unique).Count -ne 4) {
                throw "$($case.Name): aliased G-buffer resources"
            }
            $presentQpcs = @($addon | ForEach-Object {
                if ($_ -match 'event=diagnostic_present .*qpc_valid=1 qpc=(\d+)') { [long]$Matches[1] }
            } | Where-Object { $_ -lt $frameQpc } | Sort-Object)
            if ($presentQpcs.Count -eq 0) { throw "$($case.Name): missing preceding present timestamp" }
            $previousPresent = $presentQpcs[-1]
            $times = @{}
            $slots = @{}
            foreach ($line in $addon) {
                if ($line -match 'event=diagnostic_bind_time sequence=(\d+) .*qpc_valid=1 qpc=(\d+)') {
                    $times[$Matches[1]] = [long]$Matches[2]
                } elseif ($line -match 'event=bound_view sequence=(\d+) .*role=color index=([0-3]) view=0x[0-9A-Fa-f]+ resource=0x([0-9A-Fa-f]+) status=texture_2d') {
                    $sequence = $Matches[1]; $index = [int]$Matches[2]; $resource = $Matches[3].TrimStart('0').ToUpperInvariant()
                    $role = @('diffuse', 'specular', 'normals', 'motion')[$index]
                    if ($resource -eq $gbuffer[$role]) {
                        if (-not $slots.ContainsKey($sequence)) { $slots[$sequence] = @{} }
                        $slots[$sequence][$index] = $true
                    }
                }
            }
            $matched = @($slots.Keys | Where-Object {
                $slots[$_].Count -eq 4 -and $times.ContainsKey($_) -and
                    $times[$_] -gt $previousPresent -and $times[$_] -lt $frameQpc
            })
            if ($matched.Count -eq 0) { throw "$($case.Name): G-buffer binding not found in frame 120 present interval" }
            Write-Output "GBUFFER_CONTENT frame=120 region=${width}x$height geometry=$geometry formats=srgb8,snorm16 slots=matched normal_tolerance=0.01"
        }
        if ($case.Name -eq 'all-target-bindings') {
            if (-not @($addon | Where-Object { $_ -match 'event=target_bind_capture mode=all scope=dx11_render_targets_and_depth' }).Count) {
                throw "$($case.Name): exhaustive target binding capture not active"
            }
            $seen = @{}
            $slots = @{}
            $times = @{}
            $expectedViews = @{}
            $observedViews = @{}
            $totalTargets = 0
            $targetLines = 0
            $callbackCount = $null
            $hostBinds = @{}   # present_counter -> host bind_targets lines (add-on window binds are logged as another event)
            foreach ($line in $addon) {
                if ($line -match 'event=(bind_targets|bound_view) error=') {
                    throw "$($case.Name): binding inspection error: $line"
                }
                if ($line -match 'event=bind_targets sequence=(\d+) .*target_count=(\d+) depth_view=0x([0-9A-Fa-f]+) .*detail=1') {
                    $seq = [long]$Matches[1]
                    if ($seen.ContainsKey($seq)) { throw "$($case.Name): duplicate bind sequence $seq" }
                    $seen[$seq] = [long]$Matches[2]
                    $totalTargets += [long]$Matches[2]
                    $counter = [regex]::Match($line, ' present_counter=(\d+) ')   # [regex] keeps $Matches intact
                    if ($counter.Success) { $presentIndex = [int]$counter.Groups[1].Value; $hostBinds[$presentIndex] = 1 + [int]$hostBinds[$presentIndex] }
                    if ($Matches[3] -notmatch '^0+$') { $expectedViews["${seq}:depth:0"] = $Matches[3].TrimStart('0').ToUpperInvariant() }
                }
                elseif ($line -match 'event=bind_target sequence=(\d+) index=(\d+) view=0x([0-9A-Fa-f]+)') {
                    $key = "$($Matches[1]):$($Matches[2])"
                    if ($slots.ContainsKey($key)) { throw "$($case.Name): duplicate target slot $key" }
                    $slots[$key] = $true
                    if ($Matches[3] -notmatch '^0+$') {
                        $expectedViews["$($Matches[1]):color:$($Matches[2])"] = $Matches[3].TrimStart('0').ToUpperInvariant()
                    }
                    ++$targetLines
                }
                elseif ($line -match 'event=bound_view sequence=(\d+) .*role=(color|depth) index=(\d+) view=0x([0-9A-Fa-f]+)') {
                    $key = "$($Matches[1]):$($Matches[2]):$($Matches[3])"
                    if ($observedViews.ContainsKey($key)) { throw "$($case.Name): duplicate bound view $key" }
                    $observedViews[$key] = $Matches[4].TrimStart('0').ToUpperInvariant()
                }
                elseif ($line -match 'event=diagnostic_bind_time sequence=(\d+) .*qpc_valid=1 qpc=\d+') {
                    $seq = [long]$Matches[1]
                    if ($times.ContainsKey($seq)) { throw "$($case.Name): duplicate binding timestamp $seq" }
                    $times[$seq] = $true
                }
                elseif ($line -match 'event=addon_detach .*target_bind_callbacks=(\d+)') { $callbackCount = [long]$Matches[1] }
            }
            if ($null -eq $callbackCount -or $callbackCount -eq 0 -or $seen.Count -ne $callbackCount -or
                $totalTargets -ne $targetLines -or $times.Count -ne $callbackCount -or
                $expectedViews.Count -ne $observedViews.Count) {
                throw "$($case.Name): callback or target counts do not match"
            }
            for ($seq = 1; $seq -le $callbackCount; ++$seq) {
                if (-not $seen.ContainsKey([long]$seq)) { throw "$($case.Name): missing bind sequence $seq" }
                for ($index = 0; $index -lt $seen[[long]$seq]; ++$index) {
                    if (-not $slots.ContainsKey("${seq}:$index")) { throw "$($case.Name): missing slot ${seq}:$index" }
                }
            }
            foreach ($key in $expectedViews.Keys) {
                if (-not $observedViews.ContainsKey($key) -or $observedViews[$key] -ne $expectedViews[$key]) {
                    throw "$($case.Name): missing or mismatched bound view $key"
                }
            }
            $gbuffer = @{}
            foreach ($line in $trace) {
                if ($line -match '\bframe=120 event=resource_contract path=gbuffer role=(diffuse|specular|normals|motion) resource=([0-9A-Fa-f]+).*region_checked=1 region_fits=1 same_device=1 status=pass') {
                    if ($gbuffer.ContainsKey($Matches[1])) { throw "$($case.Name): duplicate G-buffer role $($Matches[1])" }
                    $gbuffer[$Matches[1]] = $Matches[2].TrimStart('0').ToUpperInvariant()
                }
            }
            if ($gbuffer.Count -ne 4 -or @($gbuffer.Values | Select-Object -Unique).Count -ne 4) {
                throw "$($case.Name): missing, invalid or aliased frame 120 G-buffer resources"
            }
            $matchedSlots = @{}
            foreach ($line in $addon) {
                if ($line -match 'event=bound_view sequence=(\d+) .*role=color index=([0-3]) view=0x[0-9A-Fa-f]+ resource=0x([0-9A-Fa-f]+) status=texture_2d') {
                    $sequence = $Matches[1]; $index = [int]$Matches[2]
                    $role = @('diffuse', 'specular', 'normals', 'motion')[$index]
                    if ($Matches[3].TrimStart('0').ToUpperInvariant() -eq $gbuffer[$role]) {
                        if (-not $matchedSlots.ContainsKey($sequence)) { $matchedSlots[$sequence] = @{} }
                        $matchedSlots[$sequence][$index] = $true
                    }
                }
            }
            $matchingSequences = @($matchedSlots.Keys | Where-Object { $matchedSlots[$_].Count -eq 4 })
            if ($matchingSequences.Count -eq 0) { throw "$($case.Name): G-buffer resources not observed together in expected target slots" }
            Write-Output "GBUFFER frame=120 roles=4 matched_sequences=$($matchingSequences.Count) scope=target_bindings"
            Write-Output "TARGET_BINDINGS callbacks=$callbackCount target_slots=$targetLines views=$($observedViews.Count) gaps=0"
            # E1.11c: with the add-on evaluation active, no application-side binding (outside the add-on window) may reference a
            # resource the add-on owns (its output texture or the sentinels).
            if ($AddonUpscaleActive) {
                $owned = @{}
                foreach ($line in $addon) {
                    if ($line -match 'event=addon_upscale_trivial frame=\d+ addon_output=0x([0-9A-F]+) ') { $owned[$Matches[1].TrimStart('0')] = $true }
                    elseif ($line -match 'event=addon_upscale_sentinel counter=\d+ resources=(\S+)$') { foreach ($r in $Matches[1] -split ',') { $owned[$r.Substring(2).TrimStart('0')] = $true } }
                }
                if ($owned.Count -eq 0) { throw "$($case.Name): no add-on owned resource logged (nothing to check the bindings against)" }
                $hostViews = 0
                foreach ($line in $addon) {
                    if ($line -match 'event=bound_view sequence=(\d+) .* resource=0x([0-9A-Fa-f]+) ') {
                        ++$hostViews
                        if ($owned.ContainsKey($Matches[2].TrimStart('0').ToUpperInvariant())) { throw "$($case.Name): add-on resource 0x$($Matches[2]) bound outside the add-on window (sequence $($Matches[1]))" }
                    }
                }
                $window = @($addon | Where-Object { $_ -match 'event=addon_upscale_window_bind\b' }).Count
                if ($window -lt 1) { throw "$($case.Name): no add-on window binding recorded with the evaluation active" }
                # The view check above can hardly fail (the add-on output has no RTV/DSV bind flag), so the host bind COUNT per present
                # must also be what this case logs without the evaluation. Figures specific to this scene and demo, taken from the
                # inactive runs (27 all-target-bindings logs, 24 of 2026-12-21 and 3 of 2026-12-19, among them 163428, 181201, 183831, 195928: 23 binds in
                # every present from 3 on; present 2 is 23 except in 085004). The startup presents 0..2 split the same work
                # differently from run to run and their sum is one of three values, also without the evaluation: 639 (181201,
                # 183831, 195928), 657 (015427, 155446), 621 (085004). A difference of exactly 18 at startup therefore passes.
                $lastPresent = [int](@($hostBinds.Keys) | Measure-Object -Maximum).Maximum
                if ($lastPresent -lt 3) { throw "$($case.Name): too few presents to compare the host bind counts ($lastPresent)" }
                $startup = [int]$hostBinds[0] + [int]$hostBinds[1] + [int]$hostBinds[2]
                if (@(621, 639, 657) -notcontains $startup) { throw "$($case.Name): host bind_targets in presents 0..2 = $startup, expected 621, 639 or 657 as without the evaluation" }
                for ($present = 3; $present -le $lastPresent; ++$present) {
                    if ([int]$hostBinds[$present] -ne 23) { throw "$($case.Name): host bind_targets in present $present = $([int]$hostBinds[$present]), expected 23 as without the evaluation" }
                }
                Write-Output "TARGET_BINDINGS_WINDOW host_callbacks=$callbackCount window_callbacks=$window host_views=$hostViews addon_resources=$($owned.Count) addon_resources_on_host=0 startup_host_binds=$startup host_binds_per_present=23 presents_checked=$($lastPresent - 2)"
            }
        }
