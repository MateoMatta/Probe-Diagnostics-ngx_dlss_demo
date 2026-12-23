# Harness.Assert.Output.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: Assert-OutputTests, Assert-ColorReadback. Original V2 lines 440-498 moved as-is (only $PSScriptRoot -> $DemoRoot).
function Assert-OutputTests($trace, $caseName, $consumerName, $addon) {
    $results = @($trace | Where-Object { $_ -match 'event=output_test_result\b' })
    if ($results.Count -ne 8) { throw "${caseName}: expected 8 output tests, got $($results.Count)" }
    foreach ($result in $results) {
        if ($result -notmatch '\bframe=(\d+) event=output_test_result resource=([0-9A-Fa-f]+) size=(\d+)x(\d+) pixels=(\d+) sentinel=0 nonfinite=0 nonzero=(\d+) status=pass') {
            throw "${caseName}: invalid output test: $result"
        }
        $frame = $Matches[1]; $resource = $Matches[2]; $width = [long]$Matches[3]; $height = [long]$Matches[4]
        $pixels = [long]$Matches[5]; $nonzero = [long]$Matches[6]
        if ($pixels -ne $width * $height -or $nonzero -eq 0) { throw "${caseName}: invalid output pixel count" }
        $controls = @($trace | Where-Object { $_ -match "\bframe=$frame event=output_test_control resource=$resource pixels=$pixels sentinel=$pixels\b" })
        $inputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*output=$resource\b" })
        $evaluations = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" })
        $consumers = @($trace | Where-Object { $_ -match "\bframe=$frame event=output_test_consumer source=$resource ps_t0=$resource target=([0-9A-Fa-f]+) om_rtv0=\1 status=pass\b" })
        if ($controls.Count -ne 1 -or $inputs.Count -ne 1 -or $evaluations.Count -ne 1 -or $consumers.Count -ne 1) {
            throw "${caseName}: sentinel, NGX output, or $consumerName binding mismatch on frame $frame"
        }
        if ($consumerName -eq 'backbuffer_blit') {
            if ($result -notmatch '\bsentinel_rgb=(\d+)\b' -or [long]$Matches[1] -gt [math]::Floor($pixels / 1000)) {
                throw "${caseName}: insufficient RGB change on frame $frame"
            }
            if ($consumers[0] -notmatch '\btarget=([0-9A-Fa-f]+)\b') { throw "${caseName}: missing blit target" }
            $target = $Matches[1].TrimStart('0')
            if (-not @($addon | Where-Object { $_ -match "event=back_buffer index=0 resource=0x0*$target\b" }).Count) {
                throw "${caseName}: blit target is not an observed swapchain backbuffer"
            }
        }
        $qpcs = @()
        foreach ($entry in @($inputs[0], $controls[0], $evaluations[0], $result, $consumers[0])) {
            if ($entry -notmatch '\bqpc=(\d+)\b') { throw "${caseName}: output event has no QPC" }
            $qpcs += [long]$Matches[1]
        }
        for ($i = 1; $i -lt $qpcs.Count; ++$i) {
            if ($qpcs[$i] -le $qpcs[$i - 1]) { throw "${caseName}: output event ordering is invalid" }
        }
    }
    Write-Output "OUTPUT_TEST frames=$($results.Count) sentinel_overwritten=1 consumer=$consumerName"
}

function Assert-ColorReadback($trace, $caseName, $minimum = 1) {
    $colors = @($trace | Where-Object { $_ -match 'event=color_readback label=dlss_color\b' })
    if ($colors.Count -lt $minimum) { throw "${caseName}: insufficient DLSS color readbacks: $($colors.Count)" }
    foreach ($color in $colors) {
        if ($color -notmatch '\bframe=(\d+) event=color_readback label=dlss_color resource=([0-9A-Fa-f]+) region=(\d+),(\d+),(\d+),(\d+) pixels=(\d+) nonfinite=(\d+) nonzero=(\d+)') {
            throw "${caseName}: malformed color readback: $color"
        }
        $frame = $Matches[1]; $resource = $Matches[2]; $x = $Matches[3]; $y = $Matches[4]
        $width = [long]$Matches[5]; $height = [long]$Matches[6]
        if ([long]$Matches[7] -ne $width * $height -or [long]$Matches[8] -ne 0 -or [long]$Matches[9] -eq 0) {
            throw "${caseName}: invalid or all-black RGB input color: $color"
        }
        $inputs = @($trace | Where-Object {
            $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs color=$resource\b.*render=${width}x${height} offset=$x,$y\b"
        })
        if ($inputs.Count -ne 1) { throw "${caseName}: color readback does not match NGX input and region: $color" }
    }
    Write-Output "COLOR_READBACK captures=$($colors.Count) finite=1 input_identity=matched"
}

