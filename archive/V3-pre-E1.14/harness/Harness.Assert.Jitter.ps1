# Harness.Assert.Jitter.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Phase sweep, G-buffer jitter, jitter raster, jitter-ldr assertions. Original V2 lines 2683-2865 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($ScenePhaseSweepOnly) {
            $sweepScenes = @($trace | Where-Object { $_ -match '\bevent=scene_jitter_result\b' })
            $sweepPixels = @($trace | Where-Object { $_ -match '\bevent=scene_subpixel\b' })
            if ($sweepScenes.Count -ne 64 -or $sweepPixels.Count -ne 64) {
                throw "$($case.Name): expected 64 scene and subpixel comparisons"
            }
            $stableTotal=0L; $mismatchTotal=0L; $boundaryTotal=0L; $boundaryMismatchTotal=0L
            $signXTotal=0L; $doubleXTotal=0L; $signYTotal=0L; $doubleYTotal=0L
            foreach ($sceneFrame in 120..183) {
                $sceneLine = @($sweepScenes | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_jitter_result\b" })
                if ($sceneLine.Count -ne 1 -or $sceneLine[0] -notmatch '\bstatus=pass render=(\d+)x(\d+) ngx=([-0-9.]+),([-0-9.]+) pixels=(\d+) geometry=(\d+) same_mismatch=(\d+) primary_changed=0 opposite_changed=(\d+) edges=(\d+) edges_changed=(\d+) x_match=(\d+) x_wrong=(\d+) x_double=(\d+) y_match=(\d+) y_wrong=(\d+) y_double=(\d+) tolerance=2\b') {
                    throw "$($case.Name): invalid scene frame $sceneFrame"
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
                    throw "$($case.Name): invalid scene thresholds for frame $sceneFrame"
                }
                $phase = (($sceneFrame - 1) % 64) + 1
                $expected = @(2, 3 | ForEach-Object {
                    $base = $_; $index = $phase; $factor = 1.0 / $base; $value = 0.0
                    while ($index -gt 0) {
                        $value += ($index % $base) * $factor
                        $index = [math]::Floor($index / $base); $factor /= $base
                    }
                    $value - 0.5
                })
                $offsetX=[double]::Parse($jx, [cultureinfo]::InvariantCulture)
                $offsetY=[double]::Parse($jy, [cultureinfo]::InvariantCulture)
                if ([math]::Abs($offsetX - $expected[0]) -gt 0.000002 -or
                    [math]::Abs($offsetY - $expected[1]) -gt 0.000002) {
                    throw "$($case.Name): wrong Halton phase $phase"
                }
                $jitterPattern = [regex]::Escape("$jx,$jy")
                if (@($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=jitter_projection status=pass samples=3 render=${width}x$height ngx=$jitterPattern\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$sceneFrame event=frame\b.*diagnostic_camera=0\b" }).Count -ne 1) {
                    throw "$($case.Name): frame $sceneFrame is not fixed-camera or does not match NGX"
                }
                $subpixelLine = @($sweepPixels | Where-Object { $_ -match "\bframe=$sceneFrame event=scene_subpixel\b" })
                if ($subpixelLine.Count -ne 1 -or $subpixelLine[0] -notmatch '\bstatus=pass scale=8 materials=(\d+) alpha_mismatch=0 invalid_id=0 invalid_high_id=0 stable=(\d+) mismatch=(\d+) boundary=(\d+) boundary_mismatch=(\d+) sign_x=(\d+) double_x=(\d+) sign_y=(\d+) double_y=(\d+)\b') {
                    throw "$($case.Name): invalid subpixel frame $sceneFrame"
                }
                $visible=[long]$Matches[1]; $stable=[long]$Matches[2]; $mismatch=[long]$Matches[3]
                $boundary=[long]$Matches[4]; $boundaryMismatch=[long]$Matches[5]
                $signX=[long]$Matches[6]; $doubleX=[long]$Matches[7]; $signY=[long]$Matches[8]; $doubleY=[long]$Matches[9]
                if ($visible -lt 1 -or $stable -lt $width * $height / 2 -or $mismatch * 1000 -gt $stable -or
                    $boundary -lt 50 -or $boundaryMismatch * 100 -gt $boundary -or
                    ([math]::Abs($offsetX) -ge 0.125 -and ($signX -lt 50 -or $doubleX -lt 50)) -or
                    ([math]::Abs($offsetY) -ge 0.125 -and ($signY -lt 50 -or $doubleY -lt 50))) {
                    throw "$($case.Name): invalid subpixel thresholds for frame $sceneFrame"
                }
                $stableTotal += $stable; $mismatchTotal += $mismatch; $boundaryTotal += $boundary; $boundaryMismatchTotal += $boundaryMismatch
                $signXTotal += $signX; $doubleXTotal += $doubleX; $signYTotal += $signY; $doubleYTotal += $doubleY
            }
            Write-Output "SCENE_PHASE_SWEEP phases=64 stable=$stableTotal mismatches=$mismatchTotal boundary=$boundaryTotal boundary_mismatches=$boundaryMismatchTotal sign_x=$signXTotal double_x=$doubleXTotal sign_y=$signYTotal double_y=$doubleYTotal"
        }
        if ($GBufferJitterOnly) {
            $bindings = @($trace | Where-Object { $_ -match '\bevent=gbuffer_jitter_binding\b' })
            if ($bindings.Count -ne 4) { throw "$($case.Name): expected four G-buffer jitter bindings" }
            $raster = @($trace | Where-Object { $_ -match '\bevent=gbuffer_jitter_raster\b' })
            if ($raster.Count -ne 4) { throw "$($case.Name): expected four G-buffer shader raster results" }
            $quadrants = @{}
            foreach ($frame in 2..5) {
                $entry = @($bindings | Where-Object { $_ -match "\bframe=$frame event=gbuffer_jitter_binding\b" })
                if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bstatus=pass render=(\d+x\d+) ngx=([-0-9.]+),([-0-9.]+) matrix_max_error=0\.00000000 vs_b0=pass diffuse_rtv=pass vertex_shader=bound\b') {
                    throw "$($case.Name): invalid G-buffer jitter binding for frame $frame"
                }
                $render = $Matches[1]; $jx = $Matches[2]; $jy = $Matches[3]
                $jitterPattern = [regex]::Escape("$jx,$jy")
                if (@($trace | Where-Object { $_ -match "\bframe=$frame event=jitter_projection status=pass samples=3 render=$render ngx=$jitterPattern\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1) {
                    throw "$($case.Name): G-buffer jitter does not match NGX for frame $frame"
                }
                if (@($raster | Where-Object { $_ -match "\bframe=$frame event=gbuffer_jitter_raster status=pass render=$render ngx=$jitterPattern coverage=[01],[01],[01],[01] mismatches=0 cross_axis_mismatches=0 sign_rejected=2 double_scale_rejected=2 hr=0x00000000\b" }).Count -ne 1) {
                    throw "$($case.Name): G-buffer shader raster controls failed for frame $frame"
                }
                $xValue = [double]::Parse($jx, [Globalization.CultureInfo]::InvariantCulture)
                $yValue = [double]::Parse($jy, [Globalization.CultureInfo]::InvariantCulture)
                if ([Math]::Abs($xValue) -lt 0.03 -or [Math]::Abs($yValue) -lt 0.03) {
                    throw "$($case.Name): insufficient jitter to distinguish controls for frame $frame"
                }
                $quadrants["$($xValue -gt 0),$($yValue -gt 0)"] = $true
            }
            if ($quadrants.Count -ne 4) { throw "$($case.Name): expected all four jitter sign combinations" }
            Write-Output 'GBUFFER_JITTER bindings=4 matching_ngx=4 matrices_exact=4 shader_raster=4 sign_combinations=4 controls=16'
        }
        if ($JitterRasterOnly) {
            $raster = @($trace | Where-Object { $_ -match '\bevent=jitter_raster\b' })
            if ($raster.Count -ne 4) { throw "$($case.Name): expected four raster results, got $($raster.Count)" }
            $quadrants = @{}
            foreach ($frame in 2..5) {
                $entry = @($raster | Where-Object { $_ -match "\bframe=$frame event=jitter_raster\b" })
                if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bstatus=pass render=(\d+x\d+) ngx=([-0-9.]+),([-0-9.]+) coverage=([01],[01],[01],[01]) mismatches=0 cross_axis_mismatches=0 sign_rejected=2 double_scale_rejected=2 hr=0x00000000\b') {
                    throw "$($case.Name): invalid raster result for frame $frame"
                }
                $render = $Matches[1]; $jx = $Matches[2]; $jy = $Matches[3]; $coverage = $Matches[4]
                $jitterPattern = [regex]::Escape("$jx,$jy")
                if (@($trace | Where-Object { $_ -match "\bframe=$frame event=jitter_projection status=pass samples=3 render=$render ngx=$jitterPattern\b" }).Count -ne 1 -or
                    @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" }).Count -ne 1) {
                    throw "$($case.Name): raster result for frame $frame does not match projection and successful DLSS evaluation"
                }
                $xValue = [double]::Parse($jx, [Globalization.CultureInfo]::InvariantCulture)
                $yValue = [double]::Parse($jy, [Globalization.CultureInfo]::InvariantCulture)
                if ([Math]::Abs($xValue) -lt 0.03 -or [Math]::Abs($yValue) -lt 0.03) {
                    throw "$($case.Name): insufficient jitter to distinguish controls for frame $frame"
                }
                $quadrants["$($xValue -gt 0),$($yValue -gt 0)"] = $true
                Write-Output "JITTER_RASTER frame=$frame render=$render jitter=$jx,$jy coverage=$coverage controls=4"
            }
            if ($quadrants.Count -ne 4) { throw "$($case.Name): raster cases do not cover all four sign combinations" }
            Write-Output 'JITTER_RASTER_SUMMARY frames=4 sign_combinations=4 pixels=16 gpu_negative_controls=16'
        }
        if ($case.Name -eq 'jitter-ldr') {
            if (-not @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags flags=0x[0-9A-Fa-f]+ hdr=0\b' }).Count -or
                @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b.*\bhdr=1\b' }).Count) {
                throw "$($case.Name): DLSS was not created in LDR mode"
            }
            foreach ($role in @('color', 'output')) {
                if (-not @($trace | Where-Object {
                    $_ -match "event=resource_contract path=dlss role=$role\b.*format=28\b.*status=pass"
                }).Count) { throw "$($case.Name): missing RGBA8_UNORM $role contract" }
            }
            if (-not @($trace | Where-Object { $_ -match 'event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count) {
                throw "$($case.Name): no successful DLSS evaluation"
            }
            Write-Output 'DLSS_LDR hdr_flag=0 input=RGBA8_UNORM output=RGBA8_UNORM evaluation=success'
            if ($LdrOutputOnly) {
                if (-not @($trace | Where-Object { $_ -match 'event=ldr_color_selftest status=pass region=1,1,2,2 rgba=17,83,147,23 sentinel=4\b' }).Count) {
                    throw "$($case.Name): missing LDR color selftest"
                }
                Assert-ColorReadback $trace $case.Name 8
                Assert-OutputTests $trace $case.Name 'backbuffer_blit' $addon
                $begin = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_begin\b' })
                $results = @($trace | Where-Object { $_ -match '\bframe=120 event=influence_result\b' })
                if ($begin.Count -ne 1 -or $results.Count -ne 1 -or
                    $begin[0] -notmatch '\bqpc=(\d+).*event=influence_begin source=([0-9A-Fa-f]+) target=([0-9A-Fa-f]+) pixels=(\d+) black_rgb=0\b') {
                    throw "$($case.Name): missing blit influence control"
                }
                $beginQpc = [long]$Matches[1]; $source = $Matches[2]; $target = $Matches[3]; $sourcePixels = [long]$Matches[4]
                if ($results[0] -notmatch "\bqpc=(\d+).*event=influence_result target=$target size=(\d+)x(\d+) pixels=(\d+) changed_rgb=(\d+) restore_mismatch=0 status=pass\b") {
                    throw "$($case.Name): invalid blit influence result"
                }
                $resultQpc = [long]$Matches[1]; $width = [long]$Matches[2]; $height = [long]$Matches[3]
                $pixels = [long]$Matches[4]; $changed = [long]$Matches[5]
                if ($resultQpc -le $beginQpc -or $pixels -ne $width * $height -or
                    $sourcePixels -ne $pixels -or $changed * 100 -lt $pixels) {
                    throw "$($case.Name): insufficient blit influence or incorrect event order"
                }
                $inputs = @($trace | Where-Object { $_ -match "\bframe=120 event=ngx_dx11_evaluate_inputs\b.*output=$source\b" })
                $evaluations = @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' })
                $bindings = @($trace | Where-Object { $_ -match "\bframe=120 event=output_test_consumer source=$source ps_t0=$source target=$target om_rtv0=$target status=pass\b" })
                $swapTarget = $target.TrimStart('0')
                if ($inputs.Count -ne 1 -or $evaluations.Count -ne 1 -or $bindings.Count -ne 1 -or
                    -not @($addon | Where-Object { $_ -match "event=back_buffer index=0 resource=0x0*$swapTarget\b" }).Count -or
                    $evaluations[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $beginQpc) {
                    throw "$($case.Name): blit influence not correlated with NGX and swapchain"
                }
                if ($inputs[0] -notmatch '\brender=(\d+)x(\d+) offset=(\d+),(\d+)\b') {
                    throw "$($case.Name): missing NGX render region"
                }
                $region = "$($Matches[3]),$($Matches[4]),$($Matches[1]),$($Matches[2])"
                foreach ($role in @('depth', 'motion')) {
                    if ($inputs[0] -notmatch "\b$role=([0-9A-Fa-f]+)\b") {
                        throw "$($case.Name): missing NGX $role input"
                    }
                    $resource = $Matches[1]
                    $samples = @($trace | Where-Object {
                        $_ -match "\bframe=120 event=readback label=$role resource=$resource region=$region samples=256 nonfinite=0\b"
                    })
                    if ($samples.Count -ne 1) { throw "$($case.Name): $role readback does not match the NGX input" }
                }
                Write-Output "BLIT_INFLUENCE pixels=$pixels changed_rgb=$changed restored=exact swapchain=matched"
                Write-Output 'TEMPORAL_INPUTS frame=120 depth=matched motion=matched finite_samples=256'
            }
        }
