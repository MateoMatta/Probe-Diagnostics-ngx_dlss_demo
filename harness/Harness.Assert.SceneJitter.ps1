# Harness.Assert.SceneJitter.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: -SceneJitterOnly assertions. Original V2 lines 1428-2244 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($SceneJitterOnly) {
            foreach ($phase in 1..64) {
                $projection = @($trace | Where-Object { $_ -match "\bframe=$phase event=jitter_projection status=pass\b" })
                if ($projection.Count -ne 1 -or $projection[0] -notmatch '\bngx=([-0-9.]+),([-0-9.]+)') {
                    throw "$($case.Name): missing phase $phase"
                }
                $actualX = [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture)
                $actualY = [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture)
                $expected = @(2, 3 | ForEach-Object {
                    $base = $_; $index = $phase; $factor = 1.0 / $base; $value = 0.0
                    while ($index -gt 0) {
                        $value += ($index % $base) * $factor
                        $index = [math]::Floor($index / $base)
                        $factor /= $base
                    }
                    $value - 0.5
                })
                if ([math]::Abs($actualX - $expected[0]) -gt 0.000002 -or
                    [math]::Abs($actualY - $expected[1]) -gt 0.000002) {
                    throw "$($case.Name): incorrect Halton phase $phase"
                }
            }
            $scene = @($trace | Where-Object { $_ -match '\bevent=scene_jitter_result\b' })
            if ($scene.Count -ne 4) { throw "$($case.Name): expected four scene jitter results" }
            $subpixel = @($trace | Where-Object { $_ -match '\bevent=scene_subpixel\b' })
            if ($subpixel.Count -ne 4) { throw "$($case.Name): expected four subpixel comparisons" }
            foreach ($sceneFrame in 120..123) {
            $sceneLine = @($scene | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_jitter_result\b" })
            if ($sceneLine.Count -ne 1 -or $sceneLine[0] -notmatch '\bstatus=pass render=(\d+)x(\d+) ngx=([-0-9.]+),([-0-9.]+) pixels=(\d+) geometry=(\d+) same_mismatch=(\d+) primary_changed=0 opposite_changed=(\d+) edges=(\d+) edges_changed=(\d+) x_match=(\d+) x_wrong=(\d+) x_double=(\d+) y_match=(\d+) y_wrong=(\d+) y_double=(\d+) tolerance=2\b') {
                throw "$($case.Name): invalid scene jitter result for frame $sceneFrame"
            }
            $width=[long]$Matches[1]; $height=[long]$Matches[2]; $jx=$Matches[3]; $jy=$Matches[4]
            $pixels=[long]$Matches[5]; $geometry=[long]$Matches[6]; $same=[long]$Matches[7]
            $changed=[long]$Matches[8]; $edges=[long]$Matches[9]; $edgesChanged=[long]$Matches[10]
            $xMatch=[long]$Matches[11]; $xWrong=[long]$Matches[12]; $xDouble=[long]$Matches[13]
            $yMatch=[long]$Matches[14]; $yWrong=[long]$Matches[15]; $yDouble=[long]$Matches[16]
            if ($pixels -ne ($width - 4) * ($height - 4) -or $geometry -lt 1024 -or $same * 1000 -gt $pixels -or
                $changed -lt 100 -or $edges -lt 100 -or $edgesChanged -lt 100 -or
                $xMatch * 100 -lt $pixels * 95 -or $yMatch * 100 -lt $pixels * 95 -or
                ($xMatch - $xWrong) * 100 -le $pixels -or ($yMatch - $yWrong) * 100 -le $pixels -or
                ($xMatch - $xDouble) * 100 -le $pixels -or ($yMatch - $yDouble) * 100 -le $pixels) {
                throw "$($case.Name): invalid scene jitter pixel thresholds"
            }
            $jitterPattern = [regex]::Escape("$jx,$jy")
            if (@($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=jitter_projection status=pass samples=3 render=${width}x$height ngx=$jitterPattern\b" }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1 -or
                @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=frame\b.*diagnostic_camera=0\b" }).Count -ne 1) {
                throw "$($case.Name): missing fixed-camera frame, matching jitter or successful DLSS evaluation"
            }
            $subpixelLine = @($subpixel | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_subpixel\b" })
            if ($subpixelLine.Count -ne 1 -or $subpixelLine[0] -notmatch '\bstatus=pass scale=8 materials=(\d+) alpha_mismatch=0 invalid_id=0 invalid_high_id=0 stable=(\d+) mismatch=(\d+) boundary=(\d+) boundary_mismatch=(\d+) sign_x=(\d+) double_x=(\d+) sign_y=(\d+) double_y=(\d+)\b') {
                throw "$($case.Name): invalid subpixel comparison for frame $sceneFrame"
            }
            $visibleCount=[long]$Matches[1]; $stable=[long]$Matches[2]; $stableMismatch=[long]$Matches[3]
            $boundary=[long]$Matches[4]; $boundaryMismatch=[long]$Matches[5]
            $signX=[long]$Matches[6]; $doubleX=[long]$Matches[7]; $signY=[long]$Matches[8]; $doubleY=[long]$Matches[9]
            $offsetX=[double]::Parse($jx, [cultureinfo]::InvariantCulture)
            $offsetY=[double]::Parse($jy, [cultureinfo]::InvariantCulture)
            if ($visibleCount -lt 1 -or $stable -lt $width * $height / 2 -or $stableMismatch * 1000 -gt $stable -or
                $boundary -lt 50 -or $boundaryMismatch * 100 -gt $boundary -or
                ([math]::Abs($offsetX) -ge 0.125 -and ($signX -lt 50 -or $doubleX -lt 50)) -or
                ([math]::Abs($offsetY) -ge 0.125 -and ($signY -lt 50 -or $doubleY -lt 50))) {
                throw "$($case.Name): invalid subpixel thresholds for frame $sceneFrame"
            }
            if ($sceneFrame -eq 120) { $expectedVisible = $visibleCount; $expectedGeometry = $geometry }
            Write-Output "SCENE_SUBPIXEL frame=$sceneFrame materials=$visibleCount stable=$stable mismatches=$stableMismatch boundary=$boundary boundary_mismatches=$boundaryMismatch sign_x=$signX double_x=$doubleX sign_y=$signY double_y=$doubleY"
            Write-Output "SCENE_JITTER frame=$sceneFrame pixels=$pixels same_mismatch=$same primary_changed=0 opposite_changed=$changed edges=$edges edges_changed=$edgesChanged x_match=$xMatch x_wrong=$xWrong y_match=$yMatch y_wrong=$yWrong"
            }
            Write-Output 'HALTON_PHASES count=64 independently_checked=1'
            $repeatDepth = @($trace | Where-Object { $_ -match '\bevent=scene_repeat_depth\b' })
            if ($repeatDepth.Count -ne 1 -or $repeatDepth[0] -notmatch '\bstatus=pass pixels=(\d+) mismatches=(\d+) max_difference=(\d+)\b' -or
                [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -gt [long]$Matches[1] -or
                (([long]$Matches[2] -eq 0) -ne ([long]$Matches[3] -eq 0))) {
                throw "$($case.Name): invalid repeated G-buffer depth observation"
            }
            Write-Output "SCENE_REPEAT_DEPTH $($repeatDepth[0])"
            $passDepths = @($trace | Where-Object { $_ -match '\bevent=scene_pass_depths\b' })
            if ($passDepths.Count -ne 1 -or $passDepths[0] -notmatch '\bstatus=pass pixels=(\d+) id_vs_original=(\d+) reference_vs_original=(\d+) reference_vs_id=(\d+)\b') {
                throw "$($case.Name): invalid scene pass depth observation"
            }
            $pixels=[long]$Matches[1]; $idVsOriginal=[long]$Matches[2]; $referenceVsOriginal=[long]$Matches[3]; $referenceVsId=[long]$Matches[4]
            if ($pixels -ne $width * $height -or $idVsOriginal -gt $pixels -or $referenceVsOriginal -gt $pixels -or
                $referenceVsId -gt $pixels -or $idVsOriginal -gt $referenceVsOriginal + $referenceVsId -or
                $referenceVsOriginal -gt $idVsOriginal + $referenceVsId -or $referenceVsId -gt $idVsOriginal + $referenceVsOriginal) {
                throw "$($case.Name): inconsistent scene pass depth counts"
            }
            if ($idVsOriginal -ne 0 -or $referenceVsOriginal -ne 0 -or $referenceVsId -ne 0) {
                throw "$($case.Name): scene passes selected different depths"
            }
            Write-Output "SCENE_PASS_DEPTHS $($passDepths[0])"
            $coverageRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_coverage_row\b' })
            $frontRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_front_alpha_row\b' })
            $frontResult = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_front_alpha_result\b' })
            $layerRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_layer_row\b' })
            $observationRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_observation_row\b' })
            $observationResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_observation_result\b' })
            $drawRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_draw\b' })
            $groupRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_draw_group\b' })
            $layerResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_layer_result\b' })
            $layerErrors = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_layer_error\b' })
            $a2cControl = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_a2c_control\b' })
            $a2cDifferences = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_a2c_difference\b' })
            $tieResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_result\b' })
            $tiePixelRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_pixel\b' })
            $tieControls = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_control\b' })
            $limitResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_result\b' })
            $limitPixelRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_pixel\b' })
            $opaqueResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_opaque_depth_result\b' })
            $opaqueRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_opaque_depth_row\b' })
            $visibleResults = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_visible_result\b' })
            $visibleRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_limit_visible_pixel\b' })
            $tieRunRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_tie_run\b' })
            $drawOrderRows = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_alpha_draw_order\b' })
            $identityEventsAll = @($trace | Where-Object { $_ -match '\bevent=gbuffer_identity' })
            if ($SceneCoverageCapture) {
                if ($coverageRows.Count -ne $height) { throw "$($case.Name): missing coverage rows" }
                $seenCoverageRows = @{}
                $coverageDataByRow = @{}
                foreach ($row in $coverageRows) {
                    if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed coverage row"
                    }
                    $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                    if ($rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 22 -or $seenCoverageRows.ContainsKey($rowIndex)) {
                        throw "$($case.Name): invalid or duplicate coverage row"
                    }
                    $seenCoverageRows[$rowIndex] = $true
                    $coverageDataByRow[$rowIndex] = $data
                }
                Write-Output "SCENE_COVERAGE_ROWS rows=$($coverageRows.Count) pixels=$($width * $height)"
                if ($frontRows.Count -ne $height -or $frontResult.Count -ne 1 -or
                    $frontResult[0] -notmatch '\bstatus=pass pixels=(\d+) covered=(\d+) below_cutoff=(\d+) selected_matches=(\d+) opacity_mismatch=0 tolerance=0\.002000\b' -or
                    [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -lt 1000 -or
                    [long]$Matches[3] -lt 100 -or [long]$Matches[4] -lt 100) {
                    throw "$($case.Name): invalid front alpha candidate result"
                }
                $seenFrontRows = @{}
                foreach ($row in $frontRows) {
                    if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed front alpha row"
                    }
                    $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                    if ($rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 38 -or $seenFrontRows.ContainsKey($rowIndex)) {
                        throw "$($case.Name): invalid or duplicate front alpha row"
                    }
                    $seenFrontRows[$rowIndex] = $true
                }
                Write-Output "SCENE_FRONT_ALPHA $($frontResult[0]) rows=$($frontRows.Count)"
                if ($layerErrors.Count -ne 0 -or $layerResults.Count -ne 7 -or $layerRows.Count -ne 7 * $height) {
                    throw "$($case.Name): missing or failed alpha layers: $($layerErrors -join '; ')"
                }
                $seenLayers = @{}
                if ($frontResult[0] -notmatch '\bcovered=(\d+)\b') { throw "$($case.Name): invalid first-layer count" }
                $previousCovered = [long]$Matches[1]
                $layerCoverage = @{ 0 = $previousCovered }
                foreach ($entry in $layerResults) {
                    if ($entry -notmatch '\blayer=(\d+) status=pass pixels=(\d+) covered=(\d+) below_cutoff=(\d+) selected_matches=(\d+) opacity_mismatch=0 tolerance=0\.002000\b') {
                        throw "$($case.Name): invalid alpha layer result"
                    }
                    $layer = [int]$Matches[1]; $pixels = [long]$Matches[2]; $covered = [long]$Matches[3]
                    $below = [long]$Matches[4]; $matched = [long]$Matches[5]
                    if ($layer -ne $seenLayers.Count + 1 -or $pixels -ne $width * $height -or
                        $covered -gt $previousCovered -or $below -gt $covered -or $matched -gt $covered -or
                        ($layer -eq 1 -and ($covered -lt 100 -or $matched -lt 1))) {
                        throw "$($case.Name): inconsistent alpha layer $layer"
                    }
                    $seenLayers[$layer] = @{}
                    $layerCoverage[$layer] = $covered
                    $previousCovered = $covered
                    Write-Output "SCENE_ALPHA_LAYER $entry"
                }
                foreach ($row in $layerRows) {
                    if ($row -notmatch '\blayer=(\d+) row=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed alpha layer row"
                    }
                    $layer = [int]$Matches[1]; $rowIndex = [int]$Matches[2]; $rowWidth = [long]$Matches[3]; $data = $Matches[4]
                    if (-not $seenLayers.ContainsKey($layer) -or $rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 38 -or $seenLayers[$layer].ContainsKey($rowIndex)) {
                        throw "$($case.Name): invalid or duplicate alpha layer row"
                    }
                    $seenLayers[$layer][$rowIndex] = $true
                }
                if ($observationRows.Count -ne 8 * $height -or $observationResults.Count -ne 8) {
                    throw "$($case.Name): missing alpha observation rows"
                }
                $seenObservationResults = @{}
                foreach ($entry in $observationResults) {
                    if ($entry -notmatch '\blayer=(\d+) status=pass covered=(\d+) nonzero_gradient=(\d+) nonzero_primitive=(\d+)\b') {
                        throw "$($case.Name): invalid alpha observation result"
                    }
                    $layer = [int]$Matches[1]; $covered = [long]$Matches[2]
                    $gradient = [long]$Matches[3]; $primitive = [long]$Matches[4]
                    if ($layer -ge 8 -or $seenObservationResults.ContainsKey($layer) -or
                        -not $layerCoverage.ContainsKey($layer) -or $covered -ne $layerCoverage[$layer] -or
                        $gradient -gt $covered -or $primitive -gt $covered -or
                        ($layer -eq 0 -and ($gradient -eq 0 -or $primitive -eq 0))) {
                        throw "$($case.Name): inconsistent alpha observation result for layer $layer"
                    }
                    $seenObservationResults[$layer] = $covered
                }
                $seenObservations = @{}
                foreach ($row in $observationRows) {
                    if ($row -notmatch '\blayer=(\d+) row=(\d+) width=(\d+) data=([0-9A-F]+)$') {
                        throw "$($case.Name): malformed alpha observation row"
                    }
                    $layer = [int]$Matches[1]; $rowIndex = [int]$Matches[2]; $rowWidth = [long]$Matches[3]; $data = $Matches[4]
                    $key = "$layer,$rowIndex"
                    if ($layer -ge 8 -or $rowIndex -ge $height -or $rowWidth -ne $width -or
                        $data.Length -ne $width * 72 -or $seenObservations.ContainsKey($key)) {
                        throw "$($case.Name): invalid or duplicate alpha observation row"
                    }
                    $seenObservations[$key] = $true
                }
                Write-Output "SCENE_ALPHA_OBSERVATIONS rows=$($observationRows.Count) pixels=$($width * $height * 8)"
                $drawMaps = @{}
                $usedGroups = @{}
                foreach ($entry in $drawRows) {
                    if ($entry -notmatch '\blayer=(\d+) draw=(\d+) material=(\d+) group=(\d+) index_start=(\d+) vertex_start=(\d+) instance=(\d+) indices=(\d+) transform_sha256=([0-9a-f]{64})$') {
                        throw "$($case.Name): malformed alpha draw mapping"
                    }
                    $layer = [int]$Matches[1]; $draw = [int]$Matches[2]; $material = [int]$Matches[3]
                    $group = [int]$Matches[4]; $indices = [long]$Matches[8]
                    if ($layer -ge 8 -or $material -le 0 -or $group -le 0 -or $indices -le 0 -or $indices % 3 -ne 0) {
                        throw "$($case.Name): invalid alpha draw mapping"
                    }
                    $usedGroups[$group] = $true
                    if (-not $drawMaps.ContainsKey($layer)) { $drawMaps[$layer] = [System.Collections.Generic.List[string]]::new() }
                    if ($draw -ne $drawMaps[$layer].Count + 1) { throw "$($case.Name): nonsequential alpha draw ID" }
                    $drawMaps[$layer].Add(($Matches[2..9] -join ','))
                }
                if ($drawMaps.Count -ne 8 -or $drawMaps[0].Count -eq 0) { throw "$($case.Name): missing alpha draw mappings" }
                for ($layer = 1; $layer -lt 8; ++$layer) {
                    if (-not $drawMaps.ContainsKey($layer) -or
                        ($drawMaps[$layer] -join ';') -cne ($drawMaps[0] -join ';')) {
                        throw "$($case.Name): alpha draw mapping changed between layers"
                    }
                }
                $seenGroups = @{}
                foreach ($entry in $groupRows) {
                    if ($entry -notmatch '\bgroup=(\d+) index_sha256=([0-9a-f]{64}) position_sha256=([0-9a-f]{64}) uv_sha256=([0-9a-f]{64}) transform_sha256=([0-9a-f]{64})$') {
                        throw "$($case.Name): malformed alpha group fingerprint"
                    }
                    $group = [int]$Matches[1]
                    if (-not $usedGroups.ContainsKey($group) -or $seenGroups.ContainsKey($group)) {
                        throw "$($case.Name): unexpected or duplicate alpha group fingerprint"
                    }
                    $seenGroups[$group] = $true
                }
                if ($seenGroups.Count -ne $usedGroups.Count) { throw "$($case.Name): missing alpha group fingerprints" }
                Write-Output "SCENE_ALPHA_DRAW_MAP layers=8 draws_per_layer=$($drawMaps[0].Count)"
                if ($a2cControl.Count -ne 1 -or $a2cControl[0] -notmatch '\bstatus=pass pixels=(\d+) changed=(\d+) farther=0\b' -or
                    [long]$Matches[1] -ne $width * $height -or [long]$Matches[2] -ne $a2cDifferences.Count) {
                    throw "$($case.Name): invalid scene alpha-to-coverage control"
                }
                $seenA2c = @{}
                foreach ($entry in $a2cDifferences) {
                    if ($entry -notmatch '\bx=(\d+) y=(\d+) enabled_depth=([0-9A-F]{6}) disabled_depth=([0-9A-F]{6})\b') {
                        throw "$($case.Name): malformed alpha-to-coverage difference"
                    }
                    $x = [int]$Matches[1]; $y = [int]$Matches[2]; $enabled = [Convert]::ToUInt32($Matches[3], 16)
                    $disabled = [Convert]::ToUInt32($Matches[4], 16); $point = "$x,$y"
                    if ($x -ge $width -or $y -ge $height -or $disabled -ge $enabled -or $seenA2c.ContainsKey($point)) {
                        throw "$($case.Name): invalid alpha-to-coverage difference"
                    }
                    $seenA2c[$point] = $true
                }
                Write-Output "SCENE_A2C_CONTROL $($a2cControl[0])"
                # D24 ties (currentDepth == previousDepth) and the 8-layer limit: findings, not failures; the checks below are internal consistency.
                if ($tieResults.Count -ne 8 -or $tieControls.Count -ne 32 -or $limitResults.Count -ne 1) {
                    throw "$($case.Name): missing alpha tie or limit results"
                }
                $tieByLayer = @{}
                $tieSeen = 0
                foreach ($entry in $tieResults) {
                    if ($entry -notmatch '\blayer=(\d+) ties=(\d+) same_primitive=(\d+) distinct_primitive=(\d+) tie_pixels=(\d+) distinct_pixels=(\d+) prev_covered=(\d+) pixels=(\d+) status=pass$') {
                        throw "$($case.Name): invalid alpha tie result"
                    }
                    $tieLayer = [int]$Matches[1]; $tieTotal = [long]$Matches[2]; $tieSame = [long]$Matches[3]; $tieDistinct = [long]$Matches[4]
                    $tiePixelCount = [long]$Matches[5]; $tieDistinctPixels = [long]$Matches[6]; $tiePrevCovered = [long]$Matches[7]; $tieAllPixels = [long]$Matches[8]
                    if ($tieLayer -ne $tieSeen + 1 -or $tieTotal -ne $tieSame + $tieDistinct -or $tieAllPixels -ne $width * $height -or
                        $tiePixelCount -gt $tieAllPixels -or $tiePixelCount -gt $tieTotal -or $tieDistinctPixels -gt $tiePixelCount -or
                        $tieDistinctPixels -gt $tieDistinct -or $tiePrevCovered -ne $layerCoverage[$tieLayer - 1] -or $tieSame -ne $tiePrevCovered) {
                        throw "$($case.Name): inconsistent alpha tie counts for layer $tieLayer"
                    }
                    $tieSeen = $tieLayer
                    $tieByLayer[$tieLayer] = @{ Same = $tieSame; Distinct = $tieDistinct; TiePixels = $tiePixelCount; DistinctPixels = $tieDistinctPixels; Logged = 0; LoggedDistinct = 0; RunPixels = 0L }
                    Write-Output "SCENE_ALPHA_TIES $entry"
                }
                $seenTiePixels = @{}
                foreach ($entry in $tiePixelRows) {
                    if ($entry -notmatch '\blayer=(\d+) x=(\d+) y=(\d+) same_primitive=(\d+) distinct_primitive=(\d+) distinct_draw_id_sum=(\d+)$') {
                        throw "$($case.Name): malformed alpha tie pixel"
                    }
                    $tieLayer = [int]$Matches[1]; $tieX = [long]$Matches[2]; $tieY = [long]$Matches[3]
                    $tieSame = [long]$Matches[4]; $tieDistinct = [long]$Matches[5]; $tieKey = "$tieLayer,$tieX,$tieY"
                    if (-not $tieByLayer.ContainsKey($tieLayer) -or $tieX -ge $width -or $tieY -ge $height -or $tieDistinct -lt 1 -or
                        $tieSame -gt 1 -or [long]$Matches[6] -lt $tieDistinct -or $seenTiePixels.ContainsKey($tieKey)) {
                        throw "$($case.Name): invalid alpha tie pixel"
                    }
                    $seenTiePixels[$tieKey] = $true
                    $tieByLayer[$tieLayer].Logged++
                    $tieByLayer[$tieLayer].LoggedDistinct += $tieDistinct
                }
                $seenRunPixels = @{}
                foreach ($entry in $tieRunRows) {
                    if ($entry -notmatch '\blayer=(\d+) y=(\d+) x=(\d+) len=(\d+)$') {
                        throw "$($case.Name): malformed alpha tie run"
                    }
                    $runLayer = [int]$Matches[1]; $runY = [long]$Matches[2]; $runX = [long]$Matches[3]; $runLen = [long]$Matches[4]
                    if (-not $tieByLayer.ContainsKey($runLayer) -or $runLen -lt 1 -or $runY -ge $height -or $runX + $runLen -gt $width) {
                        throw "$($case.Name): invalid alpha tie run"
                    }
                    foreach ($runPixel in $runX..($runX + $runLen - 1)) {
                        $runKey = "$runLayer,$runPixel,$runY"
                        if ($seenRunPixels.ContainsKey($runKey)) { throw "$($case.Name): overlapping alpha tie runs" }
                        $seenRunPixels[$runKey] = $true
                    }
                    $tieByLayer[$runLayer].RunPixels += $runLen
                }
                # Every distinct-pixel row must lie inside a logged tie run.
                foreach ($key in $seenTiePixels.Keys) {
                    if (-not $seenRunPixels.ContainsKey($key)) { throw "$($case.Name): distinct tie pixel $key outside every tie run" }
                }
                $tieDistinctTotal = 0L; $tieSameTotal = 0L; $tieDistinctLayers = 0
                foreach ($tieLayer in 1..8) {
                    $tieInfo = $tieByLayer[$tieLayer]
                    # No coordinate cap: every distinct pixel row and every tie pixel (as horizontal runs) must be present.
                    if ($tieInfo.Logged -ne $tieInfo.DistinctPixels -or $tieInfo.LoggedDistinct -ne $tieInfo.Distinct -or
                        $tieInfo.RunPixels -ne $tieInfo.TiePixels) {
                        throw "$($case.Name): alpha tie pixel evidence disagrees with layer $tieLayer result"
                    }
                    $tieDistinctTotal += $tieInfo.Distinct; $tieSameTotal += $tieInfo.Same
                    if ($tieInfo.Distinct -gt 0) { ++$tieDistinctLayers }
                }
                # Draw-order hashes: capture passes, tie passes, control passes and the limit pass must all share one order.
                if ($drawOrderRows.Count -ne 49) { throw "$($case.Name): expected 49 draw-order hashes, found $($drawOrderRows.Count)" }
                $orderHash = $null; $captureOrderByLayer = @{}
                foreach ($entry in $drawOrderRows) {
                    if ($entry -notmatch '\bpass=(\w+) layer=(\d+) draws=(\d+) hash=([0-9a-f]{16})$') {
                        throw "$($case.Name): malformed draw-order hash"
                    }
                    if ([long]$Matches[3] -ne $drawMaps[0].Count) { throw "$($case.Name): draw-order draw count differs from capture" }
                    if ($null -eq $orderHash) { $orderHash = $Matches[4] }
                    if ($Matches[4] -cne $orderHash) { throw "$($case.Name): draw order differs in pass $($Matches[1]) layer $($Matches[2])" }
                    if ($Matches[1] -ceq 'capture') { $captureOrderByLayer[[int]$Matches[2]] = $Matches[4] }
                }
                if ($captureOrderByLayer.Count -ne 8) { throw "$($case.Name): missing capture draw-order hashes" }
                $controlSeen = @{}
                foreach ($entry in $tieControls) {
                    if ($entry -notmatch '\blayer=(\d+) kind=(material|draw|primitive|positive) baseline_same_primitive=(\d+) baseline_distinct_primitive=(\d+) baseline_tie_pixels=(\d+) control_distinct=(\d+) control_same=(\d+) control_tie_pixels=(\d+) capture_hash=([0-9a-f]{16}) control_hash=([0-9a-f]{16}) status=pass$') {
                        throw "$($case.Name): alpha tie control failed or malformed: $entry"
                    }
                    $cLayer = [int]$Matches[1]; $cKind = $Matches[2]
                    $cBaseSame = [long]$Matches[3]; $cBaseDistinct = [long]$Matches[4]; $cBasePixels = [long]$Matches[5]
                    $cDistinct = [long]$Matches[6]; $cSame = [long]$Matches[7]; $cPixels = [long]$Matches[8]
                    $cCapture = $Matches[9]; $cHash = $Matches[10]
                    $cKey = "$cLayer,$cKind"
                    if ($cLayer -lt 1 -or $cLayer -gt 8 -or $controlSeen.ContainsKey($cKey) -or
                        $cBaseSame -ne $tieByLayer[$cLayer].Same -or $cBaseDistinct -ne $tieByLayer[$cLayer].Distinct -or
                        $cBasePixels -ne $tieByLayer[$cLayer].TiePixels -or $cPixels -ne $cBasePixels -or
                        $cCapture -cne $orderHash -or $cHash -cne $cCapture) {
                        throw "$($case.Name): alpha tie control $cKey disagrees with the baseline or the draw order"
                    }
                    if ($cKind -ceq 'positive') {
                        if ($cSame -ne $cBaseSame -or $cDistinct -ne $cBaseDistinct) { throw "$($case.Name): positive tie control $cKey did not reproduce the baseline" }
                    } elseif ($cSame -ne 0 -or $cDistinct -ne $cBaseSame + $cBaseDistinct -or $cDistinct -eq 0) {
                        throw "$($case.Name): mutated tie control $cKey did not turn every baseline tie into distinct"
                    }
                    $controlSeen[$cKey] = $true
                }
                if ($controlSeen.Count -ne 32) { throw "$($case.Name): missing alpha tie controls" }
                Write-Output "SCENE_ALPHA_TIE_CONTROL layers=8 kinds=material,draw,primitive,positive controls=$($controlSeen.Count) layer1_baseline_same=$($tieByLayer[1].Same) draw_order_hash=$orderHash"
                foreach ($entry in $tieControls) { if ($entry -match '\blayer=1 ') { Write-Output "SCENE_ALPHA_TIE_CONTROL $entry" } }
                Write-Output "SCENE_ALPHA_TIE_RUNS rows=$($tieRunRows.Count) tie_pixels=$($seenRunPixels.Count)"
                if ($limitResults[0] -notmatch '\blayers=8 status=pass remaining_after_limit=(\d+) extra_fragments=(\d+) remaining_opacity_ge_half=(\d+) extra_opacity_ge_half=(\d+) pixels=(\d+)$' -or
                    [long]$Matches[5] -ne $width * $height) {
                    throw "$($case.Name): invalid alpha limit result"
                }
                $limitRemaining = [long]$Matches[1]; $limitExtra = [long]$Matches[2]
                $limitRemainingHalf = [long]$Matches[3]; $limitExtraHalf = [long]$Matches[4]
                if ($limitRemaining -gt $width * $height -or $limitExtra -lt $limitRemaining -or $limitRemainingHalf -gt $limitRemaining -or
                    $limitExtraHalf -gt $limitExtra -or $limitExtraHalf -lt $limitRemainingHalf -or
                    ($limitRemaining -eq 0) -ne ($limitExtra -eq 0) -or ($limitRemainingHalf -eq 0) -ne ($limitExtraHalf -eq 0)) {
                    throw "$($case.Name): inconsistent alpha limit counts"
                }
                if ($limitPixelRows.Count -ne $limitRemaining) { throw "$($case.Name): alpha limit pixel evidence count mismatch" }
                $seenLimitPixels = @{}; $limitLoggedExtra = 0L
                foreach ($entry in $limitPixelRows) {
                    if ($entry -notmatch '\bx=(\d+) y=(\d+) extra_fragments=(\d+) extra_opacity_ge_half=(\d+)$') {
                        throw "$($case.Name): malformed alpha limit pixel"
                    }
                    $limitKey = "$($Matches[1]),$($Matches[2])"
                    if ([long]$Matches[1] -ge $width -or [long]$Matches[2] -ge $height -or [long]$Matches[3] -lt 1 -or
                        [long]$Matches[4] -gt [long]$Matches[3] -or $seenLimitPixels.ContainsKey($limitKey)) {
                        throw "$($case.Name): invalid alpha limit pixel"
                    }
                    $seenLimitPixels[$limitKey] = $true
                    $limitLoggedExtra += [long]$Matches[3]
                }
                if ($limitLoggedExtra -ne $limitExtra) {
                    throw "$($case.Name): alpha limit pixel evidence disagrees with result"
                }
                Write-Output "SCENE_ALPHA_TIE_SUMMARY layers=8 same_primitive=$tieSameTotal distinct_primitive=$tieDistinctTotal layers_with_distinct_ties=$tieDistinctLayers"
                Write-Output "SCENE_ALPHA_LIMIT $($limitResults[0])"
                # ---- E1.5: opaque ceiling, visible limit count, intersection with the profile-changed pixels ----
                $e15Present = ($opaqueResults.Count + $opaqueRows.Count + $visibleResults.Count + $visibleRows.Count) -gt 0
                if (-not $e15Present) {
                    if (-not $Replay) { throw "$($case.Name): E1.5 opaque-ceiling events missing from the trace" }
                    Write-Output "LIMIT_VS_CHANGED status=unavailable reason=trace_predates_e1_5 limit=$limitRemaining"
                } else {
                    if ($opaqueResults.Count -ne 1 -or $visibleResults.Count -ne 1 -or $opaqueRows.Count -ne $height) {
                        throw "$($case.Name): E1.5 expected 1 opaque result, 1 visible result and $height opaque rows (got $($opaqueResults.Count), $($visibleResults.Count), $($opaqueRows.Count))"
                    }
                    if ($opaqueResults[0] -notmatch '\bstatus=pass ceiling=(on|off) view=(forward|reverse) pixels=(\d+) opaque_pixels=(\d+)$' -or
                        [long]$Matches[3] -ne $width * $height) {
                        throw "$($case.Name): invalid opaque depth result: $($opaqueResults[0])"
                    }
                    $ceilingMode = $Matches[1]; $viewMode = $Matches[2]; $opaquePixelsLogged = [long]$Matches[4]
                    if (-not $Replay) {
                        if (($ceilingMode -eq 'off') -ne [bool]$SceneOpaqueCeilingOff) { throw "$($case.Name): trace ceiling=$ceilingMode contradicts -SceneOpaqueCeilingOff=$SceneOpaqueCeilingOff" }
                        if (($viewMode -eq 'reverse') -ne [bool]$SceneReverseView) { throw "$($case.Name): trace view=$viewMode contradicts -SceneReverseView=$SceneReverseView" }
                    }
                    # opaque depth (D24, 6 hex digits per pixel) and the selected-surface depth from the coverage rows (offset 8, 6 digits)
                    $opaqueDepthValues = New-Object 'int[]' ($width * $height)
                    $seenOpaqueRows = @{}
                    foreach ($row in $opaqueRows) {
                        if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') { throw "$($case.Name): malformed opaque depth row" }
                        $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                        if ($rowIndex -ge $height -or $rowWidth -ne $width -or $data.Length -ne $width * 6 -or $seenOpaqueRows.ContainsKey($rowIndex)) {
                            throw "$($case.Name): invalid or duplicate opaque depth row"
                        }
                        $seenOpaqueRows[$rowIndex] = $true
                        for ($px = 0; $px -lt $width; $px++) { $opaqueDepthValues[$rowIndex * $width + $px] = [Convert]::ToInt32($data.Substring($px * 6, 6), 16) }
                    }
                    $opaqueCounted = 0L; $selectedInFront = 0L; $selectedAtOpaque = 0L
                    for ($py = 0; $py -lt $height; $py++) {
                        $coverageData = $coverageDataByRow[[long]$py]
                        for ($px = 0; $px -lt $width; $px++) {
                            $opaqueD = $opaqueDepthValues[$py * $width + $px]
                            $selectedD = [Convert]::ToInt32($coverageData.Substring($px * 22 + 8, 6), 16)
                            if ($opaqueD -ne 16777215) { $opaqueCounted++ }
                            if ($selectedD -gt $opaqueD) { throw "$($case.Name): selected surface depth $selectedD is behind the opaque ceiling $opaqueD at ($px,$py)" }
                            if ($selectedD -lt $opaqueD) { $selectedInFront++ } else { $selectedAtOpaque++ }
                        }
                    }
                    if ($opaqueCounted -ne $opaquePixelsLogged) { throw "$($case.Name): opaque_pixels=$opaquePixelsLogged disagrees with the rows ($opaqueCounted)" }
                    if ($ceilingMode -eq 'off' -and $opaqueCounted -ne 0) { throw "$($case.Name): control run has a non-far opaque depth" }
                    if ($ceilingMode -eq 'on' -and ($opaqueCounted -lt 1000 -or $selectedAtOpaque -lt 1000)) {
                        throw "$($case.Name): opaque ceiling inert (opaque_pixels=$opaqueCounted selected_at_opaque=$selectedAtOpaque)"
                    }
                    Write-Output "SCENE_OPAQUE_CEILING ceiling=$ceilingMode view=$viewMode opaque_pixels=$opaqueCounted selected_at_opaque=$selectedAtOpaque selected_in_front_of_opaque=$selectedInFront"
                    # visible limit count
                    if ($visibleResults[0] -notmatch '\blayers=8 status=pass ceiling=(on|off) limit_visible=(\d+) visible_fragments=(\d+) visible_opacity_ge_half_pixels=(\d+) pixels=(\d+)$' -or
                        [long]$Matches[5] -ne $width * $height -or $Matches[1] -ne $ceilingMode) {
                        throw "$($case.Name): invalid visible limit result: $($visibleResults[0])"
                    }
                    $limitVisible = [long]$Matches[2]; $visibleFragments = [long]$Matches[3]; $visibleHalfPixels = [long]$Matches[4]
                    if ($limitVisible -gt $limitRemaining) { throw "$($case.Name): limit_visible=$limitVisible exceeds limit=$limitRemaining" }
                    if ($visibleFragments -gt $limitExtra -or $visibleFragments -lt $limitVisible -or $visibleHalfPixels -gt $limitVisible -or
                        ($limitVisible -eq 0) -ne ($visibleFragments -eq 0)) { throw "$($case.Name): inconsistent visible limit counts" }
                    if ($visibleRows.Count -ne $limitVisible) { throw "$($case.Name): visible limit pixel evidence count mismatch" }
                    # layer-8 (zero-based 7) depth per pixel: a visible deeper fragment lies strictly behind it and not behind the opaque depth
                    $layer7Data = @{}
                    foreach ($row in $layerRows) {
                        if ($row -match '\blayer=7 row=(\d+) width=\d+ data=([0-9A-F]+)$') { $layer7Data[[long]$Matches[1]] = $Matches[2] }
                    }
                    if ($layer7Data.Count -ne $height) { throw "$($case.Name): missing layer 7 rows for the visible-limit cross-check" }
                    $limitByPixel = @{}
                    foreach ($entry in $limitPixelRows) {
                        if ($entry -match '\bx=(\d+) y=(\d+) extra_fragments=(\d+) extra_opacity_ge_half=(\d+)$') { $limitByPixel["$($Matches[1]),$($Matches[2])"] = @([long]$Matches[3], [long]$Matches[4]) }
                    }
                    $visibleByPixel = @{}; $visibleSum = 0L; $visibleHalfCount = 0L
                    foreach ($entry in $visibleRows) {
                        if ($entry -notmatch '\bx=(\d+) y=(\d+) visible_fragments=(\d+) visible_opacity_ge_half=(\d+)$') { throw "$($case.Name): malformed visible limit pixel" }
                        $vx = [long]$Matches[1]; $vy = [long]$Matches[2]; $vAll = [long]$Matches[3]; $vHalf = [long]$Matches[4]
                        $vKey = "$vx,$vy"
                        if ($vx -ge $width -or $vy -ge $height -or $vAll -lt 1 -or $vHalf -gt $vAll -or $visibleByPixel.ContainsKey($vKey) -or -not $limitByPixel.ContainsKey($vKey)) {
                            throw "$($case.Name): invalid visible limit pixel $vKey (not a limit pixel, duplicate or out of range)"
                        }
                        if ($vAll -gt $limitByPixel[$vKey][0] -or $vHalf -gt $limitByPixel[$vKey][1]) { throw "$($case.Name): visible fragments exceed the limit fragments at $vKey" }
                        $layer7Depth = [Convert]::ToInt32($layer7Data[$vy].Substring([int]$vx * 38 + 8, 6), 16)
                        $opaqueAt = $opaqueDepthValues[$vy * $width + $vx]
                        if ($layer7Depth -ge $opaqueAt) { throw "$($case.Name): visible fragment at $vKey is not in front of the opaque depth (layer8=$layer7Depth opaque=$opaqueAt)" }
                        $visibleByPixel[$vKey] = @($vAll, $vHalf)
                        $visibleSum += $vAll; if ($vHalf -gt 0) { $visibleHalfCount++ }
                    }
                    if ($visibleSum -ne $visibleFragments -or $visibleHalfCount -ne $visibleHalfPixels) { throw "$($case.Name): visible limit pixel evidence disagrees with the result" }
                    if ($ceilingMode -eq 'off') {
                        if ($limitVisible -ne $limitRemaining -or $visibleFragments -ne $limitExtra) {
                            throw "$($case.Name): control (ceiling off) must give limit_visible == limit (got $limitVisible vs $limitRemaining)"
                        }
                        foreach ($vKey in $limitByPixel.Keys) {
                            if (-not $visibleByPixel.ContainsKey($vKey) -or $visibleByPixel[$vKey][0] -ne $limitByPixel[$vKey][0] -or $visibleByPixel[$vKey][1] -ne $limitByPixel[$vKey][1]) {
                                throw "$($case.Name): control (ceiling off) pixel $vKey differs between limit and visible counts"
                            }
                        }
                    }
                    # published profile-changed pixels (30 forward + 59 reverse) -> intersection with the limit and visible sets
                    if (-not (Test-Path -LiteralPath $ChangedPixelsFile -PathType Leaf)) { throw "$($case.Name): changed pixel file not found: $ChangedPixelsFile" }
                    $changedTotal = 0; $changedView = 0; $unresolvedTotal = 0; $unresolvedView = 0
                    $changedSeen = @{}; $changedViewSet = @{}; $changedUnresolved = @{}
                    $changedSummary = $null
                    foreach ($changedLine in [System.IO.File]::ReadAllLines($ChangedPixelsFile)) {
                        if ($changedLine.Length -eq 0 -or $changedLine.StartsWith('#')) { continue }
                        if ($changedLine -match '^event=scene_profile_changed_summary changed=(\d+) forward=(\d+) reverse=(\d+) unresolved=(\d+)') {
                            $changedSummary = @([long]$Matches[1], [long]$Matches[2], [long]$Matches[3], [long]$Matches[4]); continue
                        }
                        if ($changedLine -notmatch '^event=scene_profile_changed_pixel view=(forward|reverse) x=(\d+) y=(\d+) .*\bhit_layer=(-?\d+)\b') { throw "$($case.Name): malformed changed pixel line: $changedLine" }
                        $cView = $Matches[1]; $cx = [long]$Matches[2]; $cy = [long]$Matches[3]; $cHit = [long]$Matches[4]
                        $cKey = "$cView,$cx,$cy"
                        if ($cx -ge $width -or $cy -ge $height -or $changedSeen.ContainsKey($cKey) -or $cHit -lt 0 -or $cHit -gt 7) { throw "$($case.Name): invalid or duplicate changed pixel $cKey" }
                        $changedSeen[$cKey] = $true; $changedTotal++
                        $unresolved = $cHit -ge 1
                        if ($unresolved) { $unresolvedTotal++ }
                        if ($cView -eq $viewMode) {
                            $changedView++; $changedViewSet["$cx,$cy"] = $true
                            if ($unresolved) { $unresolvedView++; $changedUnresolved["$cx,$cy"] = $true }
                        }
                    }
                    if ($null -eq $changedSummary -or $changedSummary[0] -ne $changedTotal -or $changedSummary[1] + $changedSummary[2] -ne $changedTotal -or $changedSummary[3] -ne $unresolvedTotal) {
                        throw "$($case.Name): changed pixel file summary disagrees with its rows (rows=$changedTotal unresolved=$unresolvedTotal)"
                    }
                    if ($changedView -eq 0) { throw "$($case.Name): no changed pixels published for view=$viewMode" }
                    $intersection = 0; $intersectionVisible = 0; $unresolvedInLimit = 0; $unresolvedInVisible = 0
                    foreach ($k in $limitByPixel.Keys) {
                        if ($changedViewSet.ContainsKey($k)) {
                            $intersection++
                            if ($visibleByPixel.ContainsKey($k)) { $intersectionVisible++ }
                            if ($changedUnresolved.ContainsKey($k)) { $unresolvedInLimit++; if ($visibleByPixel.ContainsKey($k)) { $unresolvedInVisible++ } }
                        }
                    }
                    if ($intersectionVisible -gt $intersection -or $intersection -gt $limitRemaining -or $limitVisible -gt $limitRemaining) { throw "$($case.Name): inconsistent intersection counts" }
                    Write-Output "LIMIT_VS_CHANGED limit=$limitRemaining limit_visible=$limitVisible changed=$changedTotal intersection=$intersection view=$viewMode ceiling=$ceilingMode changed_view=$changedView intersection_visible=$intersectionVisible unresolved27_total=$unresolvedTotal unresolved27_view=$unresolvedView unresolved27_in_limit=$unresolvedInLimit unresolved27_in_visible=$unresolvedInVisible source=$([System.IO.Path]::GetFileName($ChangedPixelsFile))"
                    # ---- E1.6: identity of the ORIGINAL G-buffer pass (events gbuffer_identity*) ----
                    $idErrors = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_error\b' })
                    $idHashLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_hash\b' })
                    $idResults = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity pixels=' })
                    $idRowLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_row\b' })
                    $idAlphaRowLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_alpha_row\b' })
                    $idCrossLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_crosscheck\b' })
                    $idDrawLines = @($trace | Where-Object { $_ -match '\bframe=119 event=gbuffer_identity_draws\b' })
                    $e16Present = ($idHashLines.Count + $idResults.Count + $idRowLines.Count + $idAlphaRowLines.Count + $idCrossLines.Count + $idDrawLines.Count) -gt 0
                    if (-not $e16Present) {
                        if (-not $Replay) { throw "$($case.Name): E1.6 gbuffer_identity events missing from the trace" }
                        Write-Output 'GBUFFER_IDENTITY status=unavailable reason=trace_predates_e1_6'
                    } else {
                        if ($idErrors.Count -ne 0) { throw "$($case.Name): gbuffer identity errors: $($idErrors -join '; ')" }
                        if ($idHashLines.Count -ne 2) { throw "$($case.Name): expected 2 gbuffer_identity_hash lines (before/after), got $($idHashLines.Count)" }
                        $idHash = @{}
                        foreach ($hashLine in $idHashLines) {
                            if ($hashLine -notmatch '\bstage=(before|after) identity_pass=(on|off) pixels=(\d+) slot0_sha256=([0-9a-f]{64}) depth_stencil_sha256=([0-9a-f]{64})$' -or
                                [long]$Matches[3] -ne $width * $height -or $idHash.ContainsKey($Matches[1])) {
                                throw "$($case.Name): malformed or duplicate gbuffer_identity_hash line: $hashLine"
                            }
                            $idHash[$Matches[1]] = @($Matches[2], $Matches[4], $Matches[5])
                        }
                        if (-not $idHash.ContainsKey('before') -or -not $idHash.ContainsKey('after')) { throw "$($case.Name): gbuffer_identity_hash needs before and after" }
                        $identityMode = $idHash['before'][0]
                        if ($idHash['after'][0] -ne $identityMode) { throw "$($case.Name): identity_pass differs between the before and after hash lines" }
                        if (-not $Replay -and (($identityMode -eq 'off') -ne [bool]$GBufferIdentityOff)) { throw "$($case.Name): trace identity_pass=$identityMode contradicts -GBufferIdentityOff=$GBufferIdentityOff" }
                        if ($idHash['before'][1] -ne $idHash['after'][1] -or $idHash['before'][2] -ne $idHash['after'][2]) {
                            throw "$($case.Name): original G-buffer slot 0 / depth+stencil hash changed across the identity pass"
                        }
                        Write-Output "GBUFFER_IDENTITY_HASH identity_pass=$identityMode before_after_equal=1 slot0_sha256=$($idHash['after'][1]) depth_stencil_sha256=$($idHash['after'][2])"
                        if ($IdentityHashReferenceLog) {
                            if (-not (Test-Path -LiteralPath $IdentityHashReferenceLog -PathType Leaf)) { throw "$($case.Name): reference log not found: $IdentityHashReferenceLog" }
                            $refHash = $null; $refMode = $null
                            foreach ($refLine in [System.IO.File]::ReadLines($IdentityHashReferenceLog)) {
                                if ($refLine.Contains('event=gbuffer_identity_hash') -and $refLine -match '\bstage=after identity_pass=(on|off) pixels=(\d+) slot0_sha256=([0-9a-f]{64}) depth_stencil_sha256=([0-9a-f]{64})$') {
                                    $refMode = $Matches[1]; $refHash = @($Matches[3], $Matches[4])
                                }
                            }
                            if ($null -eq $refHash) { throw "$($case.Name): reference log has no gbuffer_identity_hash stage=after line" }
                            if ($refMode -eq $identityMode) { throw "$($case.Name): reference identity_pass=$refMode equals this run; the control needs one run with and one without the pass" }
                            if ($refHash[0] -ne $idHash['after'][1] -or $refHash[1] -ne $idHash['after'][2]) {
                                throw "$($case.Name): slot 0 / depth+stencil hash differs between identity_pass=$identityMode and the reference identity_pass=$refMode"
                            }
                            Write-Output "IDENTITY_HASH_CONTROL this_identity_pass=$identityMode reference_identity_pass=$refMode slot0_equal=1 depth_stencil_equal=1 reference=$([System.IO.Path]::GetFileName($IdentityHashReferenceLog))"
                        }
                        if ($identityMode -eq 'off') {
                            if ($idResults.Count -ne 0 -or $idRowLines.Count -ne 0 -or $idAlphaRowLines.Count -ne 0 -or $idCrossLines.Count -ne 0 -or $idDrawLines.Count -ne 0) {
                                throw "$($case.Name): identity pass disabled but identity events were logged"
                            }
                            Write-Output 'GBUFFER_IDENTITY status=disabled (control run: only the slot 0 / depth hashes are checked)'
                        } else {
                            if ($idResults.Count -ne 1 -or $idCrossLines.Count -ne 1 -or $idDrawLines.Count -ne 1 -or $idRowLines.Count -ne $height -or $idAlphaRowLines.Count -ne $height) {
                                throw "$($case.Name): expected 1 identity result, 1 crosscheck, 1 draw summary and $height identity/alpha rows (got $($idResults.Count), $($idCrossLines.Count), $($idDrawLines.Count), $($idRowLines.Count), $($idAlphaRowLines.Count))"
                            }
                            $npix = $width * $height
                            if ($idResults[0] -notmatch '\bpixels=(\d+) identified=(\d+) ambiguous=(\d+) background=(\d+) unidentified=(\d+) fragments=(\d+) draws=(\d+) materials=(\d+) sum_ok=1$' -or [long]$Matches[1] -ne $npix) {
                                throw "$($case.Name): invalid gbuffer_identity result: $($idResults[0])"
                            }
                            $loggedIdentity = @([long]$Matches[2], [long]$Matches[3], [long]$Matches[4], [long]$Matches[5], [long]$Matches[6], [long]$Matches[7], [long]$Matches[8])
                            if ($idDrawLines[0] -notmatch '\bdraws=(\d+) distinct_hashes=(\d+)$' -or [long]$Matches[1] -ne $loggedIdentity[5] -or [long]$Matches[1] -ne [long]$Matches[2]) {
                                throw "$($case.Name): draw table / normalized hash count mismatch (hash collision?): $($idDrawLines[0])"
                            }
                            $idKind = New-Object 'char[]' $npix
                            $idMat = New-Object 'long[]' $npix; $idPrim = New-Object 'long[]' $npix
                            $idDrawHash = New-Object 'long[]' $npix; $idCount = New-Object 'long[]' $npix
                            $seenIdRows = @{}
                            foreach ($row in $idRowLines) {
                                if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-FIU]+)$') { throw "$($case.Name): malformed identity row" }
                                $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                                if ($rowIndex -ge $height -or $rowWidth -ne $width -or $data.Length -ne $width * 29 -or $seenIdRows.ContainsKey($rowIndex)) { throw "$($case.Name): invalid or duplicate identity row" }
                                $seenIdRows[$rowIndex] = $true
                                for ($px = 0; $px -lt $width; $px++) {
                                    $o = $px * 29; $p = $rowIndex * $width + $px
                                    $idKind[$p] = $data[$o]
                                    $idMat[$p] = [Convert]::ToInt64($data.Substring($o + 1, 8), 16)
                                    $idPrim[$p] = [Convert]::ToInt64($data.Substring($o + 9, 8), 16)
                                    $idDrawHash[$p] = [Convert]::ToInt64($data.Substring($o + 17, 8), 16)
                                    $idCount[$p] = [Convert]::ToInt64($data.Substring($o + 25, 4), 16)
                                }
                            }
                            $kindIdentified = 0L; $kindAmbiguous = 0L; $kindBackground = 0L; $kindUnidentified = 0L; $fragmentSum = 0L; $materialVsCoverage = 0L
                            for ($p = 0; $p -lt $npix; $p++) {
                                $py = [long][math]::Floor($p / $width); $px = $p % $width
                                $coverageData = $coverageDataByRow[$py]
                                $originalDepth = [Convert]::ToInt32($coverageData.Substring($px * 22 + 8, 6), 16)
                                $kind = $idKind[$p]
                                if ($kind -eq 'I' -or $kind -eq 'A') {
                                    if ($idMat[$p] -lt 1 -or $idMat[$p] -gt $loggedIdentity[6] -or $idDrawHash[$p] -eq 0 -or ($kind -eq 'I') -ne ($idCount[$p] -eq 1) -or $idCount[$p] -lt 1) { throw "$($case.Name): invalid identified pixel ($px,$py)" }
                                    $fragmentSum += $idCount[$p]
                                    if ($kind -eq 'I') { $kindIdentified++ } else { $kindAmbiguous++ }
                                    if ($idMat[$p] -ne [Convert]::ToInt64($coverageData.Substring($px * 22, 8), 16)) { $materialVsCoverage++ }
                                } elseif ($kind -eq 'B' -or $kind -eq 'U') {
                                    if ($idCount[$p] -ne 0 -or $idMat[$p] -ne 0 -or $idPrim[$p] -ne 0 -or $idDrawHash[$p] -ne 0) { throw "$($case.Name): background/unidentified pixel ($px,$py) carries an identity" }
                                    if (($kind -eq 'B') -ne ($originalDepth -eq 16777215)) { throw "$($case.Name): pixel ($px,$py) kind=$kind contradicts the original depth $originalDepth" }
                                    if ($kind -eq 'B') { $kindBackground++ } else { $kindUnidentified++ }
                                } else { throw "$($case.Name): unknown identity kind at ($px,$py)" }
                            }
                            if ($kindIdentified + $kindAmbiguous + $kindBackground + $kindUnidentified -ne $npix) { throw "$($case.Name): identified+ambiguous+background+unidentified != $npix" }
                            if ($kindIdentified -ne $loggedIdentity[0] -or $kindAmbiguous -ne $loggedIdentity[1] -or $kindBackground -ne $loggedIdentity[2] -or $kindUnidentified -ne $loggedIdentity[3] -or $fragmentSum -ne $loggedIdentity[4]) {
                                throw "$($case.Name): identity rows disagree with the logged totals"
                            }
                            if ($kindUnidentified -ne 0) { throw "$($case.Name): $kindUnidentified covered pixels have no fragment passing depth EQUAL (identity pass does not reproduce the original depth)" }
                            Write-Output "GBUFFER_IDENTITY pixels=$npix identified=$kindIdentified ambiguous=$kindAmbiguous background=$kindBackground unidentified=$kindUnidentified sum=$($kindIdentified + $kindAmbiguous + $kindBackground + $kindUnidentified) fragments=$fragmentSum draws=$($loggedIdentity[5]) distinct_draw_hashes=$($loggedIdentity[5]) materials=$($loggedIdentity[6]) material_vs_coverage_mismatch=$materialVsCoverage view=$viewMode"
                            if ($materialVsCoverage -ne 0) { throw "$($case.Name): $materialVsCoverage identified pixels disagree with the independent coverage material id" }
                            # second pass (layer-0 alpha capture) identity, same normalized hash, compared with the identity pass
                            $alFlag = New-Object 'bool[]' $npix
                            $alMat = New-Object 'long[]' $npix; $alPrim = New-Object 'long[]' $npix; $alHash = New-Object 'long[]' $npix
                            $seenAlphaIdRows = @{}
                            foreach ($row in $idAlphaRowLines) {
                                if ($row -notmatch '\brow=(\d+) width=(\d+) data=([0-9A-F]+)$') { throw "$($case.Name): malformed identity alpha row" }
                                $rowIndex = [long]$Matches[1]; $rowWidth = [long]$Matches[2]; $data = $Matches[3]
                                if ($rowIndex -ge $height -or $rowWidth -ne $width -or $data.Length -ne $width * 25 -or $seenAlphaIdRows.ContainsKey($rowIndex)) { throw "$($case.Name): invalid or duplicate identity alpha row" }
                                $seenAlphaIdRows[$rowIndex] = $true
                                for ($px = 0; $px -lt $width; $px++) {
                                    $o = $px * 25; $p = $rowIndex * $width + $px
                                    $alFlag[$p] = $data[$o] -eq '1'
                                    $alMat[$p] = [Convert]::ToInt64($data.Substring($o + 1, 8), 16)
                                    $alPrim[$p] = [Convert]::ToInt64($data.Substring($o + 9, 8), 16)
                                    $alHash[$p] = [Convert]::ToInt64($data.Substring($o + 17, 8), 16)
                                }
                            }
                            $flagged = 0L; $compared = 0L; $crossMismatches = 0L; $skippedAmbiguous = 0L; $notIdentified = 0L; $matDiff = 0L; $primDiff = 0L; $hashDiff = 0L
                            for ($p = 0; $p -lt $npix; $p++) {
                                if (-not $alFlag[$p]) {
                                    if ($alMat[$p] -ne 0 -or $alPrim[$p] -ne 0 -or $alHash[$p] -ne 0) { throw "$($case.Name): unflagged alpha identity carries data at pixel $p" }
                                    continue
                                }
                                $flagged++
                                if ($idKind[$p] -eq 'A') { $skippedAmbiguous++; continue }
                                $compared++
                                if ($idKind[$p] -ne 'I') { $crossMismatches++; $notIdentified++; continue }
                                $differs = $false
                                if ($idMat[$p] -ne $alMat[$p]) { $matDiff++; $differs = $true }
                                if ($idPrim[$p] -ne $alPrim[$p]) { $primDiff++; $differs = $true }
                                if ($idDrawHash[$p] -ne $alHash[$p]) { $hashDiff++; $differs = $true }
                                if ($differs) { $crossMismatches++ }
                            }
                            if ($frontResult[0] -notmatch '\bselected_matches=(\d+)\b' -or [long]$Matches[1] -ne $flagged) { throw "$($case.Name): flagged alpha identity pixels ($flagged) != layer-0 selected_matches" }
                            if ($idCrossLines[0] -notmatch '\bcompared=(\d+) mismatches=(\d+) skipped_ambiguous=(\d+) not_identified=(\d+) material_differs=(\d+) primitive_differs=(\d+) hash_differs=(\d+)$' -or
                                [long]$Matches[1] -ne $compared -or [long]$Matches[2] -ne $crossMismatches -or [long]$Matches[3] -ne $skippedAmbiguous) {
                                throw "$($case.Name): demo crosscheck disagrees with the V2 recomputation (V2 compared=$compared mismatches=$crossMismatches skipped_ambiguous=$skippedAmbiguous): $($idCrossLines[0])"
                            }
                            Write-Output "IDENTITY_CROSSCHECK compared=$compared mismatches=$crossMismatches skipped_ambiguous=$skippedAmbiguous flagged=$flagged not_identified=$notIdentified material_differs=$matDiff primitive_differs=$primDiff hash_differs=$hashDiff view=$viewMode"
                            if ($compared -lt 100) { throw "$($case.Name): identity crosscheck compared too few pixels ($compared)" }
                            if ($crossMismatches -ne 0) {
                                throw "$($case.Name): IDENTITY_CROSSCHECK mismatches=$crossMismatches of compared=$compared (not_identified=$notIdentified material=$matDiff primitive=$primDiff draw_hash=$hashDiff)"
                            }
                            # sample: the limit pixels, the profile-changed pixels of this view and 200 random pixels (fixed seed)
                            $sampleRows = New-Object System.Collections.Generic.List[string]
                            $sampleCounts = @{ identified = 0; ambiguous = 0; background = 0; unidentified = 0 }
                            $sampleSets = @(
                                @('limit', @($limitByPixel.Keys | Sort-Object { [long]($_ -split ',')[1] * $width + [long]($_ -split ',')[0] })),
                                @('changed', @($changedViewSet.Keys | Sort-Object { [long]($_ -split ',')[1] * $width + [long]($_ -split ',')[0] })))
                            $randomKeys = New-Object System.Collections.Generic.List[string]
                            $rng = New-Object System.Random 20261221
                            $randomSeen = @{}
                            while ($randomKeys.Count -lt 200) {
                                $rp = $rng.Next(0, $npix)
                                if ($randomSeen.ContainsKey($rp)) { continue }
                                $randomSeen[$rp] = $true
                                $randomKeys.Add("$($rp % $width),$([long][math]::Floor($rp / $width))")
                            }
                            $sampleSets += , @('random', @($randomKeys))
                            $sampleSizes = @{}
                            foreach ($set in $sampleSets) {
                                $sampleSizes[$set[0]] = @($set[1]).Count
                                foreach ($key in $set[1]) {
                                    $xy = $key -split ','
                                    $sx = [long]$xy[0]; $sy = [long]$xy[1]; $p = $sy * $width + $sx
                                    switch ($idKind[$p]) { 'I' { $sampleCounts.identified++ } 'A' { $sampleCounts.ambiguous++ } 'B' { $sampleCounts.background++ } 'U' { $sampleCounts.unidentified++ } }
                                    $sampleRows.Add(('event=gbuffer_identity_sample set={0} view={1} x={2} y={3} kind={4} material={5} primitive={6} draw_hash={7:X8} count={8} alpha_flag={9} alpha_material={10} alpha_primitive={11} alpha_draw_hash={12:X8}' -f $set[0], $viewMode, $sx, $sy, $idKind[$p], $idMat[$p], $idPrim[$p], $idDrawHash[$p], $idCount[$p], [int]$alFlag[$p], $alMat[$p], $alPrim[$p], $alHash[$p]))
                                }
                            }
                            if ($sampleSizes['limit'] -ne $limitRemaining -or $sampleSizes['changed'] -ne $changedView -or $sampleSizes['random'] -ne 200) { throw "$($case.Name): identity sample sizes are inconsistent" }
                            $sampleFile = ''
                            if (-not $Replay) {
                                $sampleFile = Join-Path $caseDirectory 'gbuffer-identity-sample.txt'
                                [System.IO.File]::WriteAllLines($sampleFile, [string[]]$sampleRows.ToArray(), [System.Text.Encoding]::ASCII)
                            }
                            Write-Output "IDENTITY_SAMPLE limit=$($sampleSizes['limit']) changed=$($sampleSizes['changed']) random=200 rows=$($sampleRows.Count) identified=$($sampleCounts.identified) ambiguous=$($sampleCounts.ambiguous) background=$($sampleCounts.background) unidentified=$($sampleCounts.unidentified) view=$viewMode file=$(if ($sampleFile) { [System.IO.Path]::GetFileName($sampleFile) } else { 'none(replay)' })"
                        }
                    }
                }
            } elseif ($coverageRows.Count -ne 0 -or $frontRows.Count -ne 0 -or $frontResult.Count -ne 0 -or
                      $layerRows.Count -ne 0 -or $layerResults.Count -ne 0 -or $layerErrors.Count -ne 0 -or
                      $observationRows.Count -ne 0 -or $observationResults.Count -ne 0 -or $drawRows.Count -ne 0 -or $groupRows.Count -ne 0 -or
                      $a2cControl.Count -ne 0 -or $a2cDifferences.Count -ne 0 -or $tieResults.Count -ne 0 -or $tiePixelRows.Count -ne 0 -or
                      $tieControls.Count -ne 0 -or $limitResults.Count -ne 0 -or $limitPixelRows.Count -ne 0 -or
                      $opaqueResults.Count -ne 0 -or $opaqueRows.Count -ne 0 -or $visibleResults.Count -ne 0 -or $visibleRows.Count -ne 0 -or
                      $tieRunRows.Count -ne 0 -or $drawOrderRows.Count -ne 0 -or $identityEventsAll.Count -ne 0) {
                throw "$($case.Name): unexpected coverage capture"
            }
            $normals = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_normal_maps\b' })
            if ($normals.Count -ne 1 -or $normals[0] -notmatch '\bstatus=pass maps=(\d+) pixels=(\d+) normal_changed=(\d+) roughness_changed=(\d+) baseline_mismatch=0 diffuse_changed=0 original_changed=0 other_changed=0\b' -or
                [long]$Matches[1] -lt 1 -or [long]$Matches[3] -lt 100) {
                throw "$($case.Name): real scene normal map test failed"
            }
            $normalChanged = [long]$Matches[3]
            Write-Output "SCENE_NORMAL_MAPS maps=$($Matches[1]) pixels=$($Matches[2]) normal_changed=$($Matches[3]) roughness_changed=$($Matches[4])"
            $implicitPoints = @($trace | Where-Object { $_ -match '\bframe=119 event=scene_implicit_point\b' })
            if ($implicitPoints.Count -lt 100) { throw "$($case.Name): insufficient implicit sampling points" }
            $seenPoints = @{}
            foreach ($point in $implicitPoints) {
                if ($point -notmatch '\bindex=(\d+) id=(\d+) depth=([0-9A-F]{6}) normal=([-+0-9.eE]+),([-+0-9.eE]+),([-+0-9.eE]+) lod=([-+0-9.eE]+) name=(.+)$') {
                    throw "$($case.Name): malformed implicit sampling point"
                }
                $index = [long]$Matches[1]; $id = [long]$Matches[2]; $depth = $Matches[3]
                if ($index -ge $width * $height -or $index % 61 -ne 0 -or $id -eq 0 -or $seenPoints.ContainsKey($index)) {
                    throw "$($case.Name): invalid or duplicate implicit sampling point"
                }
                if ($SceneCoverageCapture) {
                    $rowIndex = [long][math]::Floor($index / $width)
                    $offset = [int](($index % $width) * 22)
                    $data = $coverageDataByRow[$rowIndex]
                    if ([Convert]::ToUInt32($data.Substring($offset, 8), 16) -ne $id -or
                        $data.Substring($offset + 8, 6) -ne $depth) {
                        throw "$($case.Name): coverage row disagrees with implicit sampling point"
                    }
                }
                $seenPoints[$index] = $true
            }
            Write-Output "SCENE_IMPLICIT_POINTS count=$($implicitPoints.Count) stride=61"
            $materials = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_material_maps\b' })
            if ($materials.Count -ne 1 -or $materials[0] -notmatch '\bstatus=pass diffuse_maps=(\d+) diffuse_changed=(\d+) specular_maps=(\d+) specular_changed=(\d+)\b' -or
                [long]$Matches[1] -lt 1 -or [long]$Matches[2] -lt 100 -or
                [long]$Matches[3] -lt 1 -or [long]$Matches[4] -lt 100) {
                throw "$($case.Name): real scene material map test failed"
            }
            $diffuseChanged = [long]$Matches[2]; $specularChanged = [long]$Matches[4]
            Write-Output "SCENE_MATERIAL_MAPS diffuse_maps=$($Matches[1]) diffuse_changed=$diffuseChanged specular_maps=$($Matches[3]) specular_changed=$specularChanged"
            $reference = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_material_reference\b' })
            if ($reference.Count -ne 1 -or $reference[0] -notmatch '\bstatus=pass pixels=(\d+) id_mismatch=0 nonfinite=0 diffuse_mismatch=0 specular_mismatch=0 normal_mismatch=0 roughness_mismatch=0 normal_skipped=0 roughness_skipped=0 diffuse_control=(\d+) specular_control=(\d+) normal_control=(\d+) roughness_control=(\d+)\b' -or
                [long]$Matches[1] -ne $expectedGeometry -or [long]$Matches[2] -lt 100 -or
                [long]$Matches[3] -lt 100 -or [long]$Matches[4] -lt 100 -or [long]$Matches[5] -lt 100) {
                throw "$($case.Name): invalid scene material reference"
            }
            Write-Output "SCENE_MATERIAL_REFERENCE pixels=$($Matches[1]) mismatches=0 skipped=0 diffuse_control=$($Matches[2]) specular_control=$($Matches[3]) normal_control=$($Matches[4]) roughness_control=$($Matches[5])"
            $implicit = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_implicit_sampling\b' })
            if ($implicit.Count -ne 1 -or $implicit[0] -notmatch '\bstatus=pass pixels=(\d+) mismatch=0 wrong_gradient_rejected=(\d+) minified=(\d+) fractional_lod=(\d+) lod_clamp_mismatch=0 max_error=([0-9.]+) min_lod=([-0-9.]+) max_lod=([-0-9.]+)\b' -or
                [long]$Matches[1] -lt 1000 -or [long]$Matches[2] -lt 100 -or [long]$Matches[3] -lt 100) {
                throw "$($case.Name): implicit scene sampling test failed"
            }
            Write-Output "SCENE_IMPLICIT_SAMPLING $($implicit[0])"
            foreach ($name in @('arch', 'bricks')) {
                $entry = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_implicit_sampling_material\b.*\bname=$name\s*$" })
                if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bpixels=(\d+) wrong_gradient_rejected=(\d+)\b' -or
                    [long]$Matches[1] -lt 100 -or [long]$Matches[2] -lt 10) {
                    throw "$($case.Name): implicit normal sampling missing control for $name"
                }
                Write-Output "SCENE_IMPLICIT_MATERIAL $($entry[0])"
            }
            $visible = @($trace | Where-Object { $_ -match '\bframe=120 event=scene_visible_material\b' })
            if ($visible.Count -ne $expectedVisible) { throw "$($case.Name): visible material count differs" }
            $seenIds = @{}; $seenNames = @{}; $sumPixels = 0L; $sumDiffuse = 0L; $sumSpecular = 0L; $sumNormal = 0L
            foreach ($entry in $visible) {
                if ($entry -notmatch '\bid=(\d+) pixels=(\d+) maps=(\d+) diffuse_changed=(\d+) specular_changed=(\d+) normal_changed=(\d+) ref_checked=(\d+) diffuse_bad=0 specular_bad=0 normal_bad=0 roughness_bad=0 normal_skipped=0 roughness_skipped=0 name=(\S+)\s*$') {
                    throw "$($case.Name): malformed visible material: $entry"
                }
                $id=[int]$Matches[1]; $count=[long]$Matches[2]; $maps=[int]$Matches[3]
                $diff=[long]$Matches[4]; $spec=[long]$Matches[5]; $normal=[long]$Matches[6]
                $checked=[long]$Matches[7]; $name=$Matches[8]
                if ($seenIds.ContainsKey($id) -or $count -lt 1 -or $checked -ne $count -or
                    $diff -gt $count -or $spec -gt $count -or $normal -gt $count -or
                    (($maps -band 2) -eq 0 -and $spec -ne 0) -or (($maps -band 4) -eq 0 -and $normal -ne 0)) {
                    throw "$($case.Name): inconsistent visible material $name"
                }
                $seenIds[$id] = $true; $seenNames[$name] = @($maps, $diff, $spec, $normal)
                $sumPixels += $count; $sumDiffuse += $diff; $sumSpecular += $spec; $sumNormal += $normal
            }
            if ($sumPixels -ne $expectedGeometry -or $sumDiffuse -ne $diffuseChanged -or
                $sumSpecular -ne $specularChanged -or $sumNormal -ne $normalChanged) {
                throw "$($case.Name): material totals differ from the image"
            }
            foreach ($name in @('arch', 'bricks')) {
                if (-not $seenNames.ContainsKey($name) -or $seenNames[$name][0] -ne 7 -or
                    $seenNames[$name][1] -lt 100 -or $seenNames[$name][2] -lt 100 -or $seenNames[$name][3] -lt 100) {
                    throw "$($case.Name): missing visible textured material $name"
                }
            }
            Write-Output "VISIBLE_MATERIALS count=$expectedVisible pixels=$sumPixels arch_and_bricks=verified"
        }
