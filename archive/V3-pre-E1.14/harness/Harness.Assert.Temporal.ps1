# Harness.Assert.Temporal.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Evaluation/frame timing, identity, reprojection, objects, history, mode-transition assertions. Original V2 lines 3145-3410 moved as-is (only $PSScriptRoot -> $DemoRoot).
        $evaluations = @($trace | Where-Object { $_ -match '\bevent=(taa_inputs|ngx_dx11_evaluate_inputs)\b' })
        $sampledFrames = @($trace | Where-Object { $_ -match '\bevent=frame mode=' })
        $frameTimings = @($trace | Where-Object { $_ -match '\bevent=frame_timing frame_start_interval_ns=\d+ animation_delta_seconds=' })
        if ($sampledFrames.Count -eq 0 -or $frameTimings.Count -ne $sampledFrames.Count) {
            throw "$($case.Name): missing sampled frame timing"
        }
        if ($evaluations.Count -gt 0) {
            if (@($trace | Where-Object { $_ -match 'event=resource_contract_selftest status=pass cases=5\b' }).Count -ne 1) {
                throw "$($case.Name): resource contract self-test missing or failed"
            }
            $contracts = @{}
            foreach ($line in $trace) {
                if ($line -match '\bframe=(\d+) event=resource_contract path=(taa|dlss) role=(\w+)\b.*\bstatus=(pass|absent_optional)\b') {
                    $key = "$($Matches[1]):$($Matches[2]):$($Matches[3])"
                    if ($contracts.ContainsKey($key)) { throw "$($case.Name): duplicate resource contract $key" }
                    $contracts[$key] = $Matches[4]
                }
            }
            foreach ($line in $evaluations) {
                if ($line -notmatch '\bframe=(\d+) event=(taa_inputs|ngx_dx11_evaluate_inputs)\b') {
                    throw "$($case.Name): invalid evaluation line"
                }
                $frame = $Matches[1]
                $path = if ($Matches[2] -eq 'taa_inputs') { 'taa' } else { 'dlss' }
                $roles = if ($path -eq 'taa') { @('color', 'depth', 'motion', 'output', 'feedback1', 'feedback2') } else { @('color', 'depth', 'motion', 'output', 'exposure') }
                foreach ($role in $roles) {
                    $key = "${frame}:${path}:${role}"
                    if (-not $contracts.ContainsKey($key) -or
                        ($contracts[$key] -ne 'pass' -and -not ($role -eq 'exposure' -and $contracts[$key] -eq 'absent_optional'))) {
                        throw "$($case.Name): missing valid resource contract $key"
                    }
                }
            }
        }
        if ($case.Name -eq 'identity-selftest') {
            $identityResults = @($trace | Where-Object { $_ -match '\bframe=120 event=identity_selftest\b' })
            if ($identityResults.Count -ne 1 -or
                $identityResults[0] -notmatch '\bstatus=pass cases=14 pixels=106496 mismatches=0 hr=0x00000000\b') {
                throw "$($case.Name): identity self-test missing or failed: $identityResults"
            }
        }
        if ($case.Readback -and -not @($trace | Where-Object { $_ -match 'event=readback_selftest status=pass' }).Count) {
            throw "$($case.Name): GPU readback self-test missing or failed"
        }
        $checks = @($trace | Where-Object { $_ -match 'event=motion_reprojection_check scope=' })
        if ($case.Name -eq 'static-temporal' -and
            ($checks.Count -lt 3 -or @($checks | Where-Object { $_ -notmatch 'compared=256' -or $_ -notmatch '\bmismatches=0\b' }).Count)) {
            throw "$($case.Name): static reprojection validation failed"
        }
        if ($case.Name -eq 'camera-temporal' -or ($case.Name -eq 'history-taa' -and $case.Readback) -or $LdrOutputOnly) {
            if ($checks.Count -lt 3 -or @($checks | Where-Object {
                $_ -notmatch 'compared=256' -or $_ -notmatch '\bmismatches=0\b' -or
                $_ -notmatch '\bmax_expected=([0-9.eE+-]+)' -or
                [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) -le 0.02
            }).Count) {
                throw "$($case.Name): camera-motion reprojection validation failed"
            }
            $controls = @($trace | Where-Object { $_ -match 'event=motion_convention_controls\b' })
            if ($controls.Count -lt 3) { throw "$($case.Name): missing motion convention controls" }
            foreach ($line in $controls) {
                if ($line -notmatch '\binformative=(\d+) reversed_rejected=(\d+) normalized_rejected=(\d+)' -or
                    [int]$Matches[1] -lt 20 -or [int]$Matches[2] -lt 20 -or [int]$Matches[3] -lt 20) {
                    throw "$($case.Name): insufficient evidence against reversed or normalized motion: $line"
                }
            }
        }
        if ($case.Name -like 'objects-*') {
            $models = @($trace | Where-Object { $_ -match 'event=object_motion_models' })
            foreach ($index in @(0, 1)) {
                if (-not @($models | Where-Object { $_ -match "matches$index=[1-9]\d*\b" }).Count) {
                    throw "$($case.Name): no distinguishable matches for object model $index"
                }
                if ($case.Name -ne 'objects-baseline') {
                    $ids = @($trace | Where-Object { $_ -match '\bframe=120 event=object_id_motion_check\b' })
                    if ($ids.Count -ne 1 -or $ids[0] -notmatch 'compared0=[1-9]\d* matches0=[1-9]\d* mismatches0=0' -or
                        $ids[0] -notmatch 'compared1=[1-9]\d* matches1=[1-9]\d* mismatches1=0' -or
                        $ids[0] -notmatch 'distinct0=[1-9]\d*' -or $ids[0] -notmatch 'distinct1=[1-9]\d*' -or
                        $ids[0] -notmatch 'id_without_motion_stencil=0') {
                        throw "$($case.Name): object ID comparison failed at frame 120"
                    }
                    $depthSamples = @($trace | Where-Object { $_ -match '\bframe=120 event=readback label=depth\b' })
                    if ($depthSamples.Count -ne 1 -or
                        $depthSamples[0] -notmatch 'id0_pixels=[1-9]\d* id1_pixels=[1-9]\d* ambiguous_pixels=0\b') {
                        throw "$($case.Name): missing IDs or ambiguous stencil over full render region"
                    }
                }
            }
            if ($case.Name -eq 'objects-baseline' -or $case.Name -eq 'objects-temporal') {
                foreach ($label in @('motion', 'depth')) {
                    $samples = @($trace | Where-Object { $_ -match "\bframe=120 event=readback label=$label\b" })
                    if ($samples.Count -ne 1 -or $samples[0] -notmatch 'full_hash=([0-9A-F]{16})\b') {
                        throw "$($case.Name): missing frame 120 $label sample hash"
                    }
                    $hash = $Matches[1]
                    if ($case.Name -eq 'objects-baseline') { $baselineHashes[$label] = $hash }
                    elseif ($hash -ne $baselineHashes[$label]) {
                        throw "$($case.Name): frame 120 $label samples changed with object ID pass"
                    }
                }
            }
        }
        if ($case.Name -eq 'coplanar-overlap') {
            $depthSamples = @($trace | Where-Object { $_ -match '\bframe=120 event=readback label=depth\b' })
            if ($depthSamples.Count -ne 1 -or $depthSamples[0] -notmatch '\bambiguous_pixels=[1-9]\d*\b') {
                throw "$($case.Name): expected full-region overlap was not detected"
            }
            $ids = @($trace | Where-Object { $_ -match '\bframe=120 event=object_id_motion_check\b' })
            if ($ids.Count -ne 1 -or $ids[0] -notmatch '\bambiguous=[1-9]\d*\b') {
                throw "$($case.Name): expected sampled overlap was not rejected as ambiguous"
            }
            if (-not $OverlapOnly) {
                foreach ($label in @('motion', 'depth')) {
                    $samples = @($trace | Where-Object { $_ -match "\bframe=120 event=readback label=$label\b" })
                    if ($samples.Count -ne 1 -or $samples[0] -notmatch 'full_hash=([0-9A-F]{16})\b' -or
                        $Matches[1] -ne $baselineHashes[$label]) {
                        throw "$($case.Name): full-region $label hash differs from baseline"
                    }
                }
            }
        }
        if ($case.Name -eq 'stencil-reset') {
            if ($checks.Count -lt 3 -or @($checks | Where-Object {
                $_ -notmatch 'compared=256 stencil_set=0 stencil_unset=256' -or $_ -notmatch '\bmismatches=0\b'
            }).Count) { throw "$($case.Name): stencil-unset reprojection validation failed" }
            foreach ($frame in @(120, 121, 240, 241)) {
                $reset = if ($frame -eq 120 -or $frame -eq 240) { 1 } else { 0 }
                $previous = 1 - $reset
                if (-not @($trace | Where-Object { $_ -match "frame=$frame event=frame .*previous_valid=$previous .*diagnostic_reset=$reset\b" }).Count -or
                    -not @($trace | Where-Object { $_ -match "frame=$frame event=ngx_dx11_evaluate_inputs .*reset=$reset\b" }).Count) {
                    throw "$($case.Name): missing expected reset or recovery at frame $frame"
                }
            }
            if (-not @($trace | Where-Object { $_ -match 'frame=240 event=frame .*diagnostic_cut=1' }).Count) {
                throw "$($case.Name): camera-cut evidence missing"
            }
        }
        $ngx = @($trace | Where-Object { $_ -match 'event=ngx_dx11_evaluate_result' })
        if (@($ngx | Where-Object { $_ -notmatch 'result=0x00000001' }).Count) {
            throw "$($case.Name): sampled NGX evaluation failed"
        }
        $taa = @($trace | Where-Object { $_ -match 'event=taa_bindings' })
        if (@($taa | Where-Object { $_ -notmatch 'identity_valid=1' }).Count) {
            throw "$($case.Name): invalid TAA bindings"
        }
        if ($case.Name -in @('history-taa', 'history-dlss')) {
            $mode = if ($case.Name -eq 'history-taa') { 'TemporalAA' } else { 'DLSS' }
            $bindingsByFrame = @{}
            if ($mode -eq 'TemporalAA') {
                foreach ($line in $taa) {
                    if ($line -notmatch '\bframe=(\d+) event=taa_bindings\b.*cs_t2_feedback_input=([0-9A-Fa-f]+) cs_u1_feedback_output=([0-9A-Fa-f]+) feedback1=([0-9A-Fa-f]+) feedback2=([0-9A-Fa-f]+) identity_valid=1\b') {
                        throw "$($case.Name): malformed history bindings: $line"
                    }
                    $frameId = [int]$Matches[1]
                    if ($bindingsByFrame.ContainsKey($frameId)) { throw "$($case.Name): duplicate history binding for frame $frameId" }
                    $bindingsByFrame[$frameId] = @{ Input = $Matches[2]; Output = $Matches[3]; First = $Matches[4]; Second = $Matches[5] }
                }
            }
            foreach ($frameId in @(120, 121, 240, 241)) {
                $reset = if ($frameId -eq 120 -or $frameId -eq 240) { 1 } else { 0 }
                $valid = 1 - $reset
                $cut = if ($frameId -eq 240) { 1 } else { 0 }
                $recovery = 1 - $reset
                $frames = @($trace | Where-Object {
                    $_ -match "\bframe=$frameId event=frame mode=$mode\b.*previous_valid=$valid\b.*diagnostic_reset=$reset diagnostic_cut=$cut diagnostic_recovery=$recovery\b"
                })
                if ($frames.Count -ne 1) { throw "$($case.Name): missing history state at frame $frameId" }
                if ($mode -eq 'TemporalAA') {
                    $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_inputs\b.*feedback_valid=$valid\b" })
                    if ($inputs.Count -ne 1 -or -not $bindingsByFrame.ContainsKey($frameId)) {
                        throw "$($case.Name): missing TAA history validity or bindings at frame $frameId"
                    }
                } else {
                    $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_inputs\b.*reset=$reset\b" })
                    $results = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($inputs.Count -ne 1 -or $results.Count -ne 1) {
                        throw "$($case.Name): missing DLSS reset or successful evaluation at frame $frameId"
                    }
                }
            }
            if ($mode -eq 'TemporalAA') {
                if ($HistoryOnly -and @($trace | Where-Object { $_ -match 'event=taa_history_selftest status=pass format=rgba16_snorm region=1,1,2,2\b' }).Count -ne 1) {
                    throw "$($case.Name): missing SNORM readback selftest"
                }
                $pairs = 0
                foreach ($frameId in ($bindingsByFrame.Keys | Sort-Object)) {
                    if (-not $bindingsByFrame.ContainsKey($frameId + 1)) { continue }
                    $current = $bindingsByFrame[$frameId]; $next = $bindingsByFrame[$frameId + 1]
                    if ($current.First -ne $next.First -or $current.Second -ne $next.Second -or
                        $current.Output -ne $next.Input -or $current.Input -ne $next.Output) {
                        throw "$($case.Name): feedback did not alternate between frames $frameId and $($frameId + 1)"
                    }
                    ++$pairs
                }
                if ($pairs -lt 4) { throw "$($case.Name): insufficient consecutive history bindings" }
                if ($HistoryOnly) { foreach ($frameId in @(120, 121, 240, 241)) {
                    $consecutive = if ($frameId -eq 121 -or $frameId -eq 241) { 1 } else { 0 }
                    $content = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_history_content\b" })
                    if ($content.Count -ne 1 -or $content[0] -notmatch '\binput=([0-9A-Fa-f]+) output=([0-9A-Fa-f]+) size=(\d+)x(\d+) pixels=(\d+) output_changed=(\d+) output_nonzero=(\d+) input_unchanged=1 consecutive=([01]) previous_exact=([01]) status=pass\b') {
                        throw "$($case.Name): invalid history content result for frame $frameId"
                    }
                    $inputResource = $Matches[1]; $outputResource = $Matches[2]; $width = [long]$Matches[3]; $height = [long]$Matches[4]
                    $pixels = [long]$Matches[5]; $changed = [long]$Matches[6]; $nonzero = [long]$Matches[7]
                    if ($pixels -ne $width * $height -or $changed -le 0 -or $nonzero -le 0 -or
                        [int]$Matches[8] -ne $consecutive -or [int]$Matches[9] -ne $consecutive -or
                        $bindingsByFrame[$frameId].Input -ne $inputResource -or $bindingsByFrame[$frameId].Output -ne $outputResource) {
                        throw "$($case.Name): history contents do not match bindings or preceding frame $frameId"
                    }
                }
                Write-Output "TAA_HISTORY reset_frames=120,240 recovered=121,241 alternating_pairs=$pairs content_frames=4 previous_exact=2 scope=bindings_and_readback"
                }
                if ($TaaInfluenceOnly) {
                    foreach ($frameId in @(120, 121, 240, 241)) {
                        $valid = if ($frameId -eq 121 -or $frameId -eq 241) { 1 } else { 0 }
                        $begin = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_influence_begin\b" })
                        $result = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_influence_result\b" })
                        if ($begin.Count -ne 1 -or $result.Count -ne 1 -or
                            $begin[0] -notmatch '\bqpc=(\d+).*input=([0-9A-Fa-f]+) feedback_output=([0-9A-Fa-f]+) resolved=([0-9A-Fa-f]+) pixels=(\d+) black_rgb=0 feedback_valid=([01])\b') {
                            throw "$($case.Name): missing influence control for frame $frameId"
                        }
                        $beginQpc = [long]$Matches[1]; $inputResource = $Matches[2]; $outputResource = $Matches[3]; $resolved = $Matches[4]
                        $sourcePixels = [long]$Matches[5]; $beginValid = [int]$Matches[6]
                        if ($result[0] -notmatch "\bqpc=(\d+).*input=$inputResource feedback_output=$outputResource resolved=$resolved size=(\d+)x(\d+) pixels=(\d+) feedback_valid=([01]) changed_rgb=(\d+) restored=1 bindings=1 status=pass\b") {
                            throw "$($case.Name): invalid influence result for frame $frameId"
                        }
                        $endQpc = [long]$Matches[1]; $width = [long]$Matches[2]; $height = [long]$Matches[3]
                        $pixels = [long]$Matches[4]; $resultValid = [int]$Matches[5]; $changed = [long]$Matches[6]
                        $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=taa_inputs\b.*output=$resolved\b.*feedback_valid=$valid\b" })
                        if ($endQpc -le $beginQpc -or $pixels -ne $width * $height -or $pixels -ne $sourcePixels -or
                            $beginValid -ne $valid -or $resultValid -ne $valid -or
                            ($valid -eq 0 -and $changed -ne 0) -or ($valid -eq 1 -and $changed * 100 -lt $pixels) -or
                            $bindingsByFrame[$frameId].Input -ne $inputResource -or $bindingsByFrame[$frameId].Output -ne $outputResource -or
                            $inputs.Count -ne 1) {
                            throw "$($case.Name): influence mismatch for frame $frameId"
                        }
                        Write-Output "TAA_INFLUENCE frame=$frameId feedback_valid=$valid pixels=$pixels changed_rgb=$changed restored=exact"
                    }
                }
            } else {
                Write-Output 'DLSS_HISTORY reset_frames=120,240 recovered=121,241 scope=parameters_and_success'
            }
        }
        if (($case.Name -eq 'objects-dlss-camera' -or $case.Name -eq 'stencil-reset') -and $ngx.Count -eq 0) {
            throw "$($case.Name): no sampled NGX evaluations"
        }
        if (($case.Name -eq 'static-temporal' -or $case.Name -eq 'objects-temporal') -and $taa.Count -eq 0) {
            throw "$($case.Name): no sampled TAA bindings"
        }
        if ($case.Name -eq 'mode-transitions') {
            foreach ($mode in @('DLSS', 'TemporalAA', 'None')) {
                if (-not @($trace | Where-Object { $_ -match "event=frame mode=$mode\b" }).Count) {
                    throw "$($case.Name): missing mode $mode"
                }
            }
            if ($ngx.Count -eq 0 -or $taa.Count -eq 0) { throw "$($case.Name): missing temporal evaluations" }
        }
        if ($case.Name -eq 'frame-correlation') {
            $inputLines = @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_inputs\b' })
            if ($inputLines.Count -ne 1) { throw "$($case.Name): missing unique frame 120 DLSS inputs" }
            $inputLine = $inputLines[0]
            $qpcMatch = [regex]::Match($inputLine, '\bqpc=(\d+)')
            $motionMatch = [regex]::Match($inputLine, '\bmotion=([0-9A-Fa-f]+)')
            $depthMatch = [regex]::Match($inputLine, '\bdepth=([0-9A-Fa-f]+)')
            if (-not $qpcMatch.Success -or -not $motionMatch.Success -or -not $depthMatch.Success) {
                throw "$($case.Name): missing QPC or resource identities"
            }
        }
