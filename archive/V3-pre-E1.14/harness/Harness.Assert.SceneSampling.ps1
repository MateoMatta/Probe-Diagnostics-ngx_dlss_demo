# Harness.Assert.SceneSampling.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: -SceneSamplingOnly assertions. Original V2 lines 2327-2682 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($SceneSamplingOnly) {
            foreach ($name in @('arch', 'bricks')) {
                $line = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_result status=pass name=$name\b" })
                if ($line.Count -ne 1 -or $line[0] -notmatch '\bsamples=240 channels=960 linear_bad=0 point_mip_bad=0 anisotropic_integer_bad=0 nonfinite=0 max_linear=([0-9.]+) max_point_mip=([0-9.]+) max_anisotropic_integer=([0-9.]+) wrong_mip_rejected=(\d+) nearest_rejected=(\d+) wrap_rejected=(\d+)\b' -or
                    [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [long]$Matches[4] -lt 20 -or [long]$Matches[5] -lt 20 -or [long]$Matches[6] -lt 20 -or
                    @($trace | Where-Object { $_ -match '\bframe=120 event=ngx_dx11_evaluate_result result=0x00000001\b' }).Count -ne 1) {
                    throw "$($case.Name): invalid sampling comparison for $name"
                }
                Write-Output "SCENE_SAMPLING $($line[0])"
                $fractional = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_anisotropic_fractional\b.*\bname=$name\b" })
                if ($fractional.Count -ne 1 -or $fractional[0] -notmatch '\bstatus=(pass|issue)\b.*\bchannels=640 mismatches=(\d+) max_error=([0-9.]+) tolerance=0\.002000 nearest_mip_bad=(\d+) nearest_mip_max_error=([0-9.]+)\b' -or
                    (($Matches[1] -eq 'pass') -ne ([long]$Matches[2] -eq 0)) -or
                    [long]$Matches[2] -gt 640 -or [long]$Matches[4] -gt 640) {
                    throw "$($case.Name): missing fractional anisotropic observation for $name"
                }
                $fractionalBad = [long]$Matches[2]; $pointBad = [long]$Matches[4]; $fractionalSum = 0L; $pointSum = 0L
                foreach ($lod in @('1.250', '2.375', '4.750', '9.625')) {
                    $lodPattern = [regex]::Escape($lod)
                    $lodLine = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_anisotropic_lod name=$name lod=$lodPattern\b" })
                    if ($lodLine.Count -ne 1 -or $lodLine[0] -notmatch '\bchannels=160 trilinear_bad=(\d+) nearest_mip_bad=(\d+)\b' -or
                        [long]$Matches[1] -gt 160 -or [long]$Matches[2] -gt 160) {
                        throw "$($case.Name): invalid anisotropic LOD observation for $name"
                    }
                    $fractionalSum += [long]$Matches[1]; $pointSum += [long]$Matches[2]
                }
                if ($fractionalSum -ne $fractionalBad -or $pointSum -ne $pointBad) {
                    throw "$($case.Name): anisotropic LOD totals differ for $name"
                }
                Write-Output "SCENE_SAMPLING_ANISOTROPIC $($fractional[0])"
                $anisotropy = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_anisotropy_comparison name=$name\b" })
                if ($anisotropy.Count -ne 1 -or $anisotropy[0] -notmatch '\bchannels=960 different_1x=(\d+) different_4x=(\d+) different_8x=(\d+) tolerance=0\.002000\b' -or
                    [long]$Matches[1] -gt 960 -or [long]$Matches[2] -gt 960 -or [long]$Matches[3] -gt 960) {
                    throw "$($case.Name): invalid anisotropy comparison for $name"
                }
                Write-Output "SCENE_SAMPLING_ANISOTROPY $($anisotropy[0])"
                $empirical = @($trace | Where-Object { $_ -match "\bframe=120 event=scene_sampling_empirical_model\b.*\bname=$name\b" })
                if ($empirical.Count -ne 1 -or $empirical[0] -notmatch '\bstatus=(match|different) name=\S+ channels=640 mismatches=(\d+) max_error=([0-9.]+) tolerance=0\.002000\b' -or
                    (($Matches[1] -eq 'match') -ne ([long]$Matches[2] -eq 0)) -or [long]$Matches[2] -gt 640) {
                    throw "$($case.Name): invalid empirical mip model observation for $name"
                }
                Write-Output "SCENE_SAMPLING_EMPIRICAL $($empirical[0])"
            }
            $synthetic = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_result\b' })
            if ($synthetic.Count -ne 1 -or $synthetic[0] -notmatch '\bstatus=pass levels=11 samples=240 channels=960 source_bad=0 nonfinite=0 linear_bad=0 point_mip_bad=0 aniso_integer_bad=0 grad_linear_bad=0 grad_control=(\d+) grad_linear_max=([0-9.]+)\b' -or
                [long]$Matches[1] -lt 100 -or [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) -gt 0.002) {
                throw "$($case.Name): synthetic mip comparison failed"
            }
            Write-Output "SYNTHETIC_MIP $($synthetic[0])"
            $syntheticAniso = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_anisotropic\b' })
            if ($syntheticAniso.Count -ne 1 -or $syntheticAniso[0] -notmatch '\bstatus=(pass|issue) fractional_bad=(\d+) fractional_max=([0-9.]+) grad_bad=(\d+) grad_max=([0-9.]+) elongated_different=(\d+) elongated_max_difference=([0-9.]+)\b' -or
                (($Matches[1] -eq 'pass') -ne ([long]$Matches[2] -eq 0 -and [long]$Matches[4] -eq 0)) -or
                [long]$Matches[2] -gt 640 -or [long]$Matches[4] -gt 960 -or [long]$Matches[6] -gt 960) {
                throw "$($case.Name): invalid synthetic anisotropic observation"
            }
            Write-Output "SYNTHETIC_ANISOTROPIC $($syntheticAniso[0])"
            foreach ($lod in @('0.000', '1.250', '2.375', '4.750', '7.000', '9.625')) {
                $lodPattern = [regex]::Escape($lod)
                $lodLine = @($trace | Where-Object { $_ -match "\bframe=120 event=synthetic_mip_lod lod=$lodPattern\b" })
                if ($lodLine.Count -ne 1 -or $lodLine[0] -notmatch '\bexpected=[0-9.]+ linear=[0-9.]+ aniso1=[0-9.]+ aniso4=[0-9.]+ aniso8=[0-9.]+ aniso16=[0-9.]+ grad_linear=[0-9.]+ grad_aniso16=[0-9.]+ grad_elongated=[0-9.]+\b') {
                    throw "$($case.Name): invalid synthetic observation for LOD $lod"
                }
                Write-Output "SYNTHETIC_LOD $($lodLine[0])"
            }
            $sweep = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_sweep\b' })
            if ($sweep.Count -ne 1 -or $sweep[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 linear_bad=0 point_mip_bad=0 aniso_integer_bad=0 aniso1_bad=0 grad_linear_bad=0 grad_control=(\d+) aniso_fractional_bad=(\d+)\b' -or
                [long]$Matches[1] -lt 20 -or [long]$Matches[2] -gt 124) {
                throw "$($case.Name): synthetic fractional sweep failed"
            }
            $points = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_sweep_point\b' })
            if ($points.Count -ne 33) { throw "$($case.Name): expected 33 sweep points" }
            $lastValue = -1.0
            for ($i = 0; $i -lt 33; ++$i) {
                if ($points[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) aniso1=([0-9.]+) aniso4=([0-9.]+) aniso8=([0-9.]+) aniso16=([0-9.]+)\b' -or [int]$Matches[1] -ne $i) {
                    throw "$($case.Name): malformed sweep point $i"
                }
                $number = [cultureinfo]::InvariantCulture
                $actualLod = [double]::Parse($Matches[2], $number)
                $aniso1 = [double]::Parse($Matches[3], $number)
                $aniso16 = [double]::Parse($Matches[6], $number)
                $expectedLod = 1.0 + $i / 32.0
                if ([math]::Abs($actualLod - $expectedLod) -gt 0.00001 -or
                    [math]::Abs($aniso1 - (16.0 + 20.0 * $expectedLod) / 255.0) -gt 0.002 -or
                    $aniso16 -lt $lastValue - 0.002 -or $aniso16 -lt 0.139 -or $aniso16 -gt 0.222) {
                    throw "$($case.Name): invalid synthetic sweep values at point $i"
                }
                $lastValue = $aniso16
            }
            Write-Output "SYNTHETIC_SWEEP $($sweep[0])"
            $model = @($trace | Where-Object { $_ -match '\bframe=120 event=synthetic_mip_sweep_model\b' })
            if ($model.Count -ne 1 -or $model[0] -notmatch '\bstatus=(match|different) channels=132 bad_4x=(\d+) max_4x=([0-9.]+) bad_8x=(\d+) max_8x=([0-9.]+) bad_16x=(\d+) max_16x=([0-9.]+) linear_rejected=(\d+) tolerance=0\.002000\b' -or
                (($Matches[1] -eq 'match') -ne ([long]$Matches[2] -eq 0 -and [long]$Matches[4] -eq 0 -and [long]$Matches[6] -eq 0)) -or
                [long]$Matches[2] -gt 132 -or [long]$Matches[4] -gt 132 -or [long]$Matches[6] -gt 132 -or [long]$Matches[8] -gt 132) {
                throw "$($case.Name): invalid synthetic sweep model observation"
            }
            Write-Output "SYNTHETIC_SWEEP_MODEL $($model[0])"
            $basis = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_basis_result\b' })
            if ($basis.Count -ne 1 -or $basis[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 invalid=0 linear_bad=0 model_status=(match|different) model_bad=(\d+) model_max=([0-9.]+) gradient_different=(\d+) gradient_max=([0-9.]+) linear_rejected=(\d+)\b' -or
                (($Matches[1] -eq 'match') -ne ([long]$Matches[2] -eq 0)) -or
                [long]$Matches[2] -gt 33 -or [long]$Matches[4] -gt 33 -or [long]$Matches[6] -gt 33) {
                throw "$($case.Name): invalid mip basis result"
            }
            Write-Output "MIP_BASIS_RESULT $($basis[0])"
            $warpBasis = @($trace | Where-Object { $_ -match '\bframe=120 event=warp_basis_result\b' })
            if ($warpBasis.Count -ne 1 -or $warpBasis[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 invalid=0 linear_bad=0 aniso1_bad=0 aniso4_bad=0 aniso8_bad=0 aniso16_bad=0 max_error=([0-9.]+) wrong_mip_rejected=(\d+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or [long]$Matches[2] -lt 30) {
                throw "$($case.Name): WARP basis comparison failed"
            }
            Write-Output "WARP_BASIS_RESULT $($warpBasis[0])"
            $state = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_state_result\b' })
            if ($state.Count -ne 1 -or $state[0] -notmatch '\bstatus=pass samples=33 source_bad=0 nonfinite=0 linear_bias_bad=0 address_different=(\d+) bias_different=(\d+) lod_clamp_different=(\d+) max_level_error=([0-9.]+)\b') {
                throw "$($case.Name): invalid sampler state result"
            }
            $reportedAddress = [int]$Matches[1]; $reportedBias = [int]$Matches[2]; $reportedClamp = [int]$Matches[3]
            $reportedMax = [double]::Parse($Matches[4], [cultureinfo]::InvariantCulture)
            $statePoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_state_point\b' })
            if ($statePoints.Count -ne 33) { throw "$($case.Name): expected 33 sampler state points" }
            $values = @()
            for ($i = 0; $i -lt 33; ++$i) {
                if ($statePoints[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) linear=([0-9.]+) aniso1=([0-9.]+) aniso4=([0-9.]+) aniso8=([0-9.]+) aniso16=([0-9.]+) address_clamp=([0-9.]+) bias=([0-9.]+) linear_bias=([0-9.]+) lod_clamp=([0-9.]+)\b' -or [int]$Matches[1] -ne $i) {
                    throw "$($case.Name): malformed sampler state point $i"
                }
                $row = @(2..11 | ForEach-Object { [double]::Parse($Matches[$_], [cultureinfo]::InvariantCulture) })
                if ([math]::Abs($row[0] - (1 + $i / 32.0)) -gt 0.00001 -or
                    [math]::Abs($row[1] - $i / 32.0) -gt 0.002 -or
                    [math]::Abs($row[2] - $i / 32.0) -gt 0.002 -or
                    ($i -le 24 -and [math]::Abs($row[8] - ($i / 32.0 + 0.25)) -gt 0.002)) {
                    throw "$($case.Name): sampler control failed at point $i"
                }
                $values += ,$row
            }
            $addressCount = 0; $biasCount = 0; $clampCount = 0; $maxError = 0.0
            for ($i = 0; $i -lt 33; ++$i) {
                $row = $values[$i]
                if ([math]::Abs($row[6] - $row[5]) -gt 0.002) { ++$addressCount }
                if ($i -le 24 -and [math]::Abs($row[7] - $values[$i + 8][5]) -gt 0.002) { ++$biasCount }
                if ([math]::Abs($row[9] - $values[16][5]) -gt 0.002) { ++$clampCount }
                $maxError = [math]::Max($maxError, [math]::Abs($row[5] - $i / 32.0))
            }
            if ($addressCount -ne $reportedAddress -or $biasCount -ne $reportedBias -or $clampCount -ne $reportedClamp -or
                [math]::Abs($maxError - $reportedMax) -gt 0.000002) {
                throw "$($case.Name): sampler state totals differ from points"
            }
            Write-Output "MIP_STATE_RESULT $($state[0])"
            foreach ($i in @(0, 8, 16, 24, 32)) { Write-Output "MIP_STATE_POINT $($statePoints[$i])" }
            $orientation = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_orientation_result\b' })
            if ($orientation.Count -ne 1 -or $orientation[0] -notmatch '\bstatus=pass samples=33 nonfinite=0 invalid=0 gradient_info_bad=0 roundtrip_max=([0-9.]+) rotated_different=(\d+) rotated_max=([0-9.]+) axis_different=(\d+) axis_max=([0-9.]+) diagonal_different=(\d+) diagonal_max=([0-9.]+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001 -or
                [long]$Matches[2] -gt 33 -or [long]$Matches[4] -gt 33 -or [long]$Matches[6] -gt 33) {
                throw "$($case.Name): invalid orientation sweep result"
            }
            $orientationPoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_orientation_point\b' })
            if ($orientationPoints.Count -ne 33) { throw "$($case.Name): expected 33 orientation points" }
            for ($i = 0; $i -lt 33; ++$i) {
                if ($orientationPoints[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) gradient=([0-9.]+) actual_lod=([0-9.]+) level_high=([0-9.]+) isotropic_high=([0-9.]+) rotated_high=([0-9.]+) x8_high=([0-9.]+) y8_high=([0-9.]+) diagonal_positive_high=([0-9.]+) diagonal_negative_high=([0-9.]+) x8_other=([0-9.]+) diagonal_other=([0-9.]+)\b' -or
                    [int]$Matches[1] -ne $i -or
                    [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - (1 + $i / 32.0)) -gt 0.00001 -or
                    [math]::Abs([double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) - (1 + $i / 32.0)) -gt 0.00001) {
                    throw "$($case.Name): invalid orientation point $i"
                }
                Write-Output "MIP_ORIENTATION_POINT $($orientationPoints[$i])"
            }
            Write-Output "MIP_ORIENTATION_RESULT $($orientation[0])"
            $precision = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_precision_result\b' })
            if ($precision.Count -ne 1 -or $precision[0] -notmatch '\bstatus=pass samples=33 nudge_info_bad=0 up_changed=(\d+) down_changed=(\d+) up_resolved=(\d+) down_resolved=(\d+) diagonal_sign_different=(\d+) linear_grad_different=(\d+) linear_grad_max=([0-9.]+) linear_grad_model_bad=(\d+) linear_grad_model_max=([0-9.]+)\b' -or
                [long]$Matches[1] -gt 33 -or [long]$Matches[2] -gt 33 -or [long]$Matches[3] -gt 33 -or [long]$Matches[4] -gt 33 -or [long]$Matches[5] -gt 33 -or [long]$Matches[6] -gt 33 -or [long]$Matches[8] -gt 33) {
                throw "$($case.Name): invalid precision sweep result"
            }
            $precisionPoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_precision_point\b' })
            if ($precisionPoints.Count -ne 33) { throw "$($case.Name): expected 33 precision points" }
            for ($i = 0; $i -lt 33; ++$i) {
                if ($precisionPoints[$i] -notmatch '\bindex=(\d+) lod=([0-9.]+) actual_lod=([0-9.]+) up_lod=([0-9.]+) down_lod=([0-9.]+) level_high=([0-9.]+) grad_high=([0-9.]+) up_high=([0-9.]+) down_high=([0-9.]+) linear_grad_high=([0-9.]+)\b' -or [int]$Matches[1] -ne $i) {
                    throw "$($case.Name): malformed precision point $i"
                }
                $number = [cultureinfo]::InvariantCulture
                $actual = [double]::Parse($Matches[3], $number)
                $up = [double]::Parse($Matches[4], $number)
                $down = [double]::Parse($Matches[5], $number)
                if ([math]::Abs($actual - (1 + $i / 32.0)) -gt 0.00001 -or
                    [math]::Abs($up - $actual - 1.0 / 4096.0) -gt 0.00001 -or
                    [math]::Abs($down - $actual + 1.0 / 4096.0) -gt 0.00001) {
                    throw "$($case.Name): invalid gradient perturbation at point $i"
                }
                Write-Output "MIP_PRECISION_POINT $($precisionPoints[$i])"
            }
            Write-Output "MIP_PRECISION_RESULT $($precision[0])"
            $fine = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_result\b' })
            if ($fine.Count -ne 1 -or $fine[0] -notmatch '\bstatus=pass samples=231 source_bad=0 nonfinite=0 invalid=0 gradient_bad=0 packing_bad=0 gradient_max=([0-9.]+) axis_diagonal_2=(\d+) axis_diagonal_4=(\d+) axis_diagonal_8=(\d+) axis_diagonal_16=(\d+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001 -or
                [long]$Matches[2] -gt 231 -or [long]$Matches[3] -gt 231 -or [long]$Matches[4] -gt 231 -or [long]$Matches[5] -gt 231) {
                throw "$($case.Name): invalid fine LOD sweep result"
            }
            $finePoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_point\b' })
            $fineGroups = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_group\b' })
            $centers = @(1.3125, 1.34375, 1.375, 1.46875, 1.53125, 1.65625, 1.6875)
            if ($finePoints.Count -ne 231 -or $fineGroups.Count -ne 7) { throw "$($case.Name): missing fine LOD sweep points or groups" }
            for ($i = 0; $i -lt 231; ++$i) {
                if ($finePoints[$i] -notmatch '\bgroup=(\d+) index=(\d+) lod=([0-9.]+) actual_lod=([0-9.]+) level=([0-9.]+) isotropic=([0-9.]+) axis=([0-9.,]+) diagonal=([0-9.,]+) axis_other=([0-9.,]+) diagonal_other=([0-9.,]+)\b') {
                    throw "$($case.Name): malformed fine sweep point $i"
                }
                $group = [math]::Floor($i / 33); $index = $i % 33
                $expected = $centers[$group] + ($index - 16) / 4096.0
                if ([int]$Matches[1] -ne $group -or [int]$Matches[2] -ne $index -or
                    [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - $expected) -gt 0.000001 -or
                    [math]::Abs([double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) - $expected) -gt 0.00001) {
                    throw "$($case.Name): invalid fine sweep position $i"
                }
                foreach ($field in 7..10) {
                    if (($Matches[$field] -split ',').Count -ne 4) { throw "$($case.Name): invalid fine sweep vector $i" }
                }
                Write-Output "MIP_FINE_POINT $($finePoints[$i])"
            }
            for ($i = 0; $i -lt 7; ++$i) {
                if ($fineGroups[$i] -notmatch '\bgroup=(\d+) center=([0-9.]+) transitions=(\d+)\b' -or
                    [int]$Matches[1] -ne $i -or [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - $centers[$i]) -gt 0.00001 -or [long]$Matches[3] -gt 32) {
                    throw "$($case.Name): invalid fine sweep group $i"
                }
                Write-Output "MIP_FINE_GROUP $($fineGroups[$i])"
            }
            Write-Output "MIP_FINE_RESULT $($fine[0])"
            $aspect = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_fine_aspect\b' })
            if ($aspect.Count -ne 1 -or $aspect[0] -notmatch '\bsamples=231 axis_iso_2=(\d+) axis_iso_4=(\d+) axis_iso_8=(\d+) axis_iso_16=(\d+) other_nonzero=(\d+) other_max=([0-9.]+)\b' -or
                [long]$Matches[1] -gt 231 -or [long]$Matches[2] -gt 231 -or [long]$Matches[3] -gt 231 -or
                [long]$Matches[4] -gt 231 -or [long]$Matches[5] -gt 924) {
                throw "$($case.Name): invalid fine aspect observations"
            }
            Write-Output "MIP_FINE_ASPECT $($aspect[0])"
            $micro = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_micro_result\b' })
            if ($micro.Count -ne 1 -or $micro[0] -notmatch '\bstatus=pass samples=514 source_bad=0 nonfinite=0 invalid=0 gradient_bad=0 duplicate_gradient=0 decreasing_gradient=0 gradient_max=([0-9.]+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.00001) {
                throw "$($case.Name): invalid micro LOD sweep result"
            }
            $microPoints = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_micro_point\b' })
            $microGroups = @($trace | Where-Object { $_ -match '\bframe=120 event=mip_micro_group\b' })
            $microStarts = @(1.312744140625, 1.533203125)
            if ($microPoints.Count -ne 514 -or $microGroups.Count -ne 2) { throw "$($case.Name): missing micro LOD sweep points or groups" }
            for ($i = 0; $i -lt 514; ++$i) {
                if ($microPoints[$i] -notmatch '\bgroup=(\d+) index=(\d+) lod=([0-9.]+) actual_lod=([0-9.]+) gradient=([0-9.]+) high=([0-9.]+) other=([0-9.]+)\b') {
                    throw "$($case.Name): malformed micro sweep point $i"
                }
                $group = [math]::Floor($i / 257); $index = $i % 257
                $expected = $microStarts[$group] + $index / 1048576.0
                if ([int]$Matches[1] -ne $group -or [int]$Matches[2] -ne $index -or
                    [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - $expected) -gt 0.00000001 -or
                    [math]::Abs([double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) - $expected) -gt 0.00001) {
                    throw "$($case.Name): invalid micro sweep position $i"
                }
            }
            for ($i = 0; $i -lt 2; ++$i) {
                if ($microGroups[$i] -notmatch '\bgroup=(\d+) start=([0-9.]+) end=([0-9.]+) transitions=(\d+) small=(\d+) large=(\d+) decreases=(\d+)\b' -or
                    [int]$Matches[1] -ne $i -or [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - $microStarts[$i]) -gt 0.00000001 -or
                    [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - ($microStarts[$i] + 1.0 / 4096.0)) -gt 0.00000001 -or
                    [long]$Matches[4] -gt 256 -or [long]$Matches[5] + [long]$Matches[6] -ne [long]$Matches[4] -or [long]$Matches[7] -gt [long]$Matches[4]) {
                    throw "$($case.Name): invalid micro sweep group $i"
                }
                Write-Output "MIP_MICRO_GROUP $($microGroups[$i])"
            }
            Write-Output "MIP_MICRO_RESULT $($micro[0])"
            foreach ($low in @(1, 2, 4)) {
                $ulp = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_ulp_result status=pass base=$low\b" })
                if ($ulp.Count -ne 1 -or $ulp[0] -notmatch '\bsamples=258 source_bad=0 nonfinite=0 invalid=0 gradient_bad=0\b') {
                    throw "$($case.Name): invalid ULP sweep result for mip $low"
                }
                $ulpPoints = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_ulp_point base=$low\b" })
                $ulpGroups = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_ulp_group base=$low\b" })
                if ($ulpPoints.Count -ne 258 -or $ulpGroups.Count -ne 2) { throw "$($case.Name): missing ULP sweep for mip $low" }
                for ($i = 0; $i -lt 258; ++$i) {
                    if ($ulpPoints[$i] -notmatch '\bgroup=(\d+) index=(\d+) bits=([0-9A-F]{8}) gradient=([0-9.]+) lod=([0-9.]+) high=([0-9.]+) other=([0-9.]+)\b') {
                        throw "$($case.Name): malformed ULP point $i for mip $low"
                    }
                    $group = [math]::Floor($i / 129); $index = $i % 129
                    $center = if ($group -eq 0) { 2.484375 } else { 2.89453125 }
                    $centerFloat = [single]($center * [math]::Pow(2, $low - 1))
                    $centerBits = [BitConverter]::ToUInt32([BitConverter]::GetBytes($centerFloat), 0)
                    $actualBits = [Convert]::ToUInt32($Matches[3], 16)
                    $actualGradient = [single][double]::Parse($Matches[4], [cultureinfo]::InvariantCulture)
                    $gradientBits = [BitConverter]::ToUInt32([BitConverter]::GetBytes($actualGradient), 0)
                    if ([int]$Matches[1] -ne $group -or [int]$Matches[2] -ne $index -or
                        $actualBits -ne ($centerBits + $index - 64) -or $gradientBits -ne $actualBits) {
                        throw "$($case.Name): incorrect adjacent float at point $i for mip $low"
                    }
                }
                for ($group = 0; $group -lt 2; ++$group) {
                    if ($ulpGroups[$group] -notmatch '\bgroup=(\d+) transitions=(\d+) large=(\d+) decreases=(\d+) max_step=([0-9.]+)\b' -or
                        [int]$Matches[1] -ne $group -or [long]$Matches[2] -gt 128 -or
                        [long]$Matches[3] -gt [long]$Matches[2] -or [long]$Matches[4] -gt [long]$Matches[2]) {
                        throw "$($case.Name): invalid ULP group $group for mip $low"
                    }
                    Write-Output "MIP_ULP_GROUP $($ulpGroups[$group])"
                }
                Write-Output "MIP_ULP_RESULT $($ulp[0])"
            }
            foreach ($lod in @('1.25000', '1.37500', '1.50000', '1.62500', '1.75000')) {
                $lodPattern = [regex]::Escape($lod)
                $point = @($trace | Where-Object { $_ -match "\bframe=120 event=mip_basis_point lod=$lodPattern\b" })
                if ($point.Count -ne 1 -or $point[0] -notmatch '\blinear_high=([0-9.]+) aniso_low=([0-9.]+) aniso_high=([0-9.]+) other_mips=([0-9.]+) grad_high=([0-9.]+)\b' -or
                    [math]::Abs([double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) - ([double]::Parse($lod, [cultureinfo]::InvariantCulture) - 1)) -gt 0.002 -or
                    [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) + [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - 1) -gt 0.002 -or
                    [double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) -gt 0.002) {
                    throw "$($case.Name): invalid mip basis point $lod"
                }
                Write-Output "MIP_BASIS_POINT $($point[0])"
            }
            foreach ($spatialCase in @('center', 'subtexel')) {
                $expectedX = if ($spatialCase -eq 'subtexel') { 0.25 } else { 0.0 }
                $expectedY = if ($spatialCase -eq 'subtexel') { 0.375 } else { 0.0 }
                $spatial = @($trace | Where-Object { $_ -match "\bframe=120 event=spatial_sampling_result status=pass case=$spatialCase\b" })
                if ($spatial.Count -ne 1 -or $spatial[0] -notmatch '\bprobes=961 kernels=6 source_bad=0 nonfinite=0 out_of_range=0 linear_bad=0 moments_ok=1 direction_ok=1 x_vs_y=([0-9.]+) positive_vs_negative=([0-9.]+)\b' -or
                    [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -le 0.2 -or
                    [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) -le 0.2) {
                    throw "$($case.Name): spatial sampling test failed for $spatialCase"
                }
                foreach ($kernel in @('linear', 'x4', 'x8', 'y8', 'diagonal_positive', 'diagonal_negative')) {
                    $entry = @($trace | Where-Object { $_ -match "\bframe=120 event=spatial_sampling_kernel case=$spatialCase name=$kernel\b" })
                    if ($entry.Count -ne 1 -or $entry[0] -notmatch '\bsum=([-0-9.]+) mean_x=([-0-9.]+) mean_y=([-0-9.]+) var_x=([-0-9.]+) var_y=([-0-9.]+) cov_xy=([-0-9.]+) edge=([0-9.]+)\b' -or
                        [math]::Abs([double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) - 1.0) -gt 0.02 -or
                        [math]::Abs([double]::Parse($Matches[2], [cultureinfo]::InvariantCulture) - $expectedX) -gt 0.1 -or
                        [math]::Abs([double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) - $expectedY) -gt 0.1 -or
                        [double]::Parse($Matches[7], [cultureinfo]::InvariantCulture) -gt 0.001) {
                        throw "$($case.Name): invalid $spatialCase spatial kernel $kernel"
                    }
                    Write-Output "SPATIAL_KERNEL $($entry[0])"
                }
                Write-Output "SPATIAL_RESULT $($spatial[0])"
                $pattern = @($trace | Where-Object { $_ -match "\bframe=120 event=spatial_pattern_result status=pass case=$spatialCase\b" })
                if ($pattern.Count -ne 1 -or $pattern[0] -notmatch '\btiles=961 samples=5766 source_bad=0 nonfinite=0 mismatches=0 max_error=([0-9.]+) tolerance=0\.002000 wrong_axis_rejected=(\d+) point_rejected=(\d+)\b' -or
                    [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                    [long]$Matches[2] -lt 100 -or [long]$Matches[3] -lt 100) {
                    throw "$($case.Name): spatial pattern reconstruction failed for $spatialCase"
                }
                Write-Output "SPATIAL_PATTERN $($pattern[0])"
            }
            foreach ($direction in @('horizontal', 'vertical', 'diagonal')) {
                $kernel = @($trace | Where-Object { $_ -match "\bframe=120 event=multimip_kernel name=$direction\b" })
                if ($kernel.Count -ne 1 -or $kernel[0] -notmatch '\bmip0=([0-9.]+) mip1=([0-9.]+) edge0=([0-9.]+) edge1=([0-9.]+)\b') {
                    throw "$($case.Name): missing multimip kernel $direction"
                }
                $mip0 = [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture)
                $mip1 = [double]::Parse($Matches[2], [cultureinfo]::InvariantCulture)
                if ($mip0 -le 0.05 -or $mip1 -le 0.05 -or [math]::Abs($mip0 + $mip1 - 1) -ge 0.02 -or
                    [double]::Parse($Matches[3], [cultureinfo]::InvariantCulture) -ge 0.001 -or
                    [double]::Parse($Matches[4], [cultureinfo]::InvariantCulture) -ge 0.001) {
                    throw "$($case.Name): invalid multimip kernel $direction"
                }
                Write-Output "MULTIMIP_KERNEL $($kernel[0])"
            }
            $multimip = @($trace | Where-Object { $_ -match '\bframe=120 event=multimip_result\b' })
            if ($multimip.Count -ne 1 -or $multimip[0] -notmatch '\bstatus=pass tiles=961 samples=5766 source_bad=0 nonfinite=0 invalid=0 kernel_ok=1 mismatches=0 max_error=([0-9.]+) tolerance=0\.002000 wrong_axis=(\d+) missing_mip0=(\d+) missing_mip1=(\d+)\b' -or
                [double]::Parse($Matches[1], [cultureinfo]::InvariantCulture) -gt 0.002 -or
                [long]$Matches[2] -lt 100 -or [long]$Matches[3] -lt 100 -or [long]$Matches[4] -lt 100) {
                throw "$($case.Name): multimip reconstruction failed"
            }
            Write-Output "MULTIMIP_RESULT $($multimip[0])"
        }
