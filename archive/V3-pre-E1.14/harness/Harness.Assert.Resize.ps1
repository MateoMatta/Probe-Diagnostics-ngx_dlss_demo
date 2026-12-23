# Harness.Assert.Resize.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.12 mechanical extraction; dot-sourced in the entry script scope).
# Content: resource-resize / resource-resize-dlss assertions. Original V2 lines 1041-1385 moved as-is (only $PSScriptRoot -> $DemoRoot).
        if ($case.Name -in @('resource-resize', 'resource-resize-dlss')) {
            if (-not @($addon | Where-Object { $_ -match 'event=resource_lifetime_capture mode=enabled' }).Count -or
                @($addon | Where-Object { $_ -match 'event=resource_lifetime_error\b' }).Count) {
                throw "$($case.Name): resource lifetime capture unavailable or reported an error"
            }
            $live = @{}
            $seenGenerations = @{}
            $lifetimesByGeneration = @{}
            $lastSequence = 0L
            $creates = 0
            $destroys = 0
            $observed = 0
            $unknown = 0
            $epochs = @{}
            $seenEpochs = @{}
            $epochHistory = @{}
            $epochBegins = 0
            $epochEnds = 0
            $epochObservations = 0
            foreach ($line in $addon) {
                if ($line -match 'event=swapchain_buffer_epoch_error\b') {
                    throw "$($case.Name): swapchain buffer epoch error: $line"
                }
                if ($line -match 'event=swapchain_buffer_epoch action=(begin|end) swapchain=([0-9A-Fa-f]+) device=([0-9A-Fa-f]+) index=(\d+) resource=0x([0-9A-Fa-f]+) epoch=(\d+) resize=[01] qpc_valid=1 qpc=(\d+)') {
                    $action = $Matches[1]; $chain = $Matches[2]; $device = $Matches[3]
                    $index = $Matches[4]; $resource = $Matches[5]; $epoch = $Matches[6]
                    $qpc = [long]$Matches[7]
                    $key = "${chain}:${index}"
                    if ($qpc -le 0 -or $epoch -eq '0') { throw "$($case.Name): invalid swapchain epoch: $line" }
                    if ($action -eq 'begin') {
                        if ($epochs.ContainsKey($key) -or $seenEpochs.ContainsKey($epoch)) {
                            throw "$($case.Name): duplicate live or reused swapchain epoch: $line"
                        }
                        if ($line -notmatch '\bsize=(\d+x\d+)\b') {
                            throw "$($case.Name): missing swapchain buffer size: $line"
                        }
                        $epochs[$key] = @{ Chain = $chain; Index = $index; Device = $device; Resource = $resource; Epoch = $epoch; Qpc = $qpc; Size = $Matches[1]; End = $null }
                        $epochHistory[$epoch] = $epochs[$key]
                        $seenEpochs[$epoch] = $true
                        ++$epochBegins
                    } else {
                        if (-not $epochs.ContainsKey($key) -or $epochs[$key].Epoch -ne $epoch -or
                            $epochs[$key].Device -ne $device -or $epochs[$key].Resource -ne $resource -or
                            $qpc -lt $epochs[$key].Qpc) {
                            throw "$($case.Name): unmatched swapchain epoch end: $line"
                        }
                        $epochs[$key].End = $qpc
                        $epochs.Remove($key)
                        ++$epochEnds
                    }
                } elseif ($line -match 'event=swapchain_buffer_epoch\b') {
                    throw "$($case.Name): malformed swapchain epoch: $line"
                }
                if ($line -match 'event=swapchain_buffer_observe bind_sequence=\d+ device=([0-9A-Fa-f]+) resource=0x([0-9A-Fa-f]+) epoch=(\d+) status=(matched|ambiguous)') {
                    $device = $Matches[1]; $resource = $Matches[2]; $epoch = $Matches[3]; $status = $Matches[4]
                    $matchingEpochs = @($epochs.Values | Where-Object { $_.Device -eq $device -and $_.Resource -eq $resource })
                    if (($status -eq 'matched' -and ($matchingEpochs.Count -ne 1 -or $matchingEpochs[0].Epoch -ne $epoch)) -or
                        ($status -eq 'ambiguous' -and ($matchingEpochs.Count -lt 2 -or $epoch -ne '0'))) {
                        throw "$($case.Name): invalid swapchain buffer observation: $line"
                    }
                    ++$epochObservations
                } elseif ($line -match 'event=swapchain_buffer_observe\b') {
                    throw "$($case.Name): malformed swapchain observation: $line"
                }
                if ($line -match 'event=resource_lifetime action=(create|destroy|observe) sequence=(\d+) (?:bind_sequence=\d+ )?device=([0-9A-Fa-f]+) resource=0x([0-9A-Fa-f]+) generation=(\d+)') {
                    $action = $Matches[1]; $sequence = [long]$Matches[2]
                    $key = "$($Matches[3]):$($Matches[4])"; $generation = $Matches[5]
                    if ($sequence -le $lastSequence) { throw "$($case.Name): lifetime sequence out of order" }
                    $lastSequence = $sequence
                    if ($action -eq 'create') {
                        if ($live.ContainsKey($key) -or $seenGenerations.ContainsKey($generation) -or $generation -eq '0') {
                            throw "$($case.Name): duplicate live resource or generation"
                        }
                        $live[$key] = $generation; $seenGenerations[$generation] = $true; ++$creates
                        if ($line -notmatch '\bqpc_valid=1 qpc=(\d+)\b' -or [long]$Matches[1] -le 0) {
                            throw "$($case.Name): missing or invalid creation QPC"
                        }
                        $lifetimesByGeneration[$generation] = @{
                            Device = $key.Split(':')[0]
                            Resource = $key.Split(':')[1].TrimStart('0').ToUpperInvariant()
                            Created = [long]$Matches[1]; Destroyed = $null
                        }
                    } elseif ($action -eq 'destroy') {
                        if (-not $live.ContainsKey($key) -or $live[$key] -ne $generation) {
                            throw "$($case.Name): destruction does not match live generation"
                        }
                        if ($line -notmatch '\bqpc_valid=1 qpc=(\d+)\b' -or
                            [long]$Matches[1] -le 0 -or
                            [long]$Matches[1] -lt $lifetimesByGeneration[$generation].Created) {
                            throw "$($case.Name): missing, invalid or out-of-order destruction QPC"
                        }
                        $lifetimesByGeneration[$generation].Destroyed = [long]$Matches[1]
                        $live.Remove($key); ++$destroys
                    } elseif ($generation -eq '0') {
                        if ($live.ContainsKey($key) -or $line -notmatch '\bstatus=unknown\b') {
                            throw "$($case.Name): invalid unknown observation"
                        }
                        ++$unknown
                    } else {
                        if (-not $live.ContainsKey($key) -or $live[$key] -ne $generation -or $line -notmatch '\bstatus=live\b') {
                            throw "$($case.Name): observation does not match live generation"
                        }
                        ++$observed
                    }
                }
            }
            if ($creates -lt 2 -or $destroys -lt 2 -or $observed -lt 2) {
                throw "$($case.Name): insufficient lifecycle coverage: create=$creates destroy=$destroys observed=$observed"
            }
            if ($live.Count -ne 0 -or -not @($addon | Where-Object {
                $_ -match 'event=resource_lifetime_device_end\b.*\bremaining=0\b'
            }).Count) {
                throw "$($case.Name): tracked resources did not close cleanly with the device"
            }
            if ($epochs.Count -ne 0 -or $epochBegins -lt 3 -or $epochBegins -ne $epochEnds) {
                throw "$($case.Name): incomplete swapchain buffer epochs: begin=$epochBegins end=$epochEnds live=$($epochs.Count)"
            }
            foreach ($step in @(1, 2)) {
                if (@($trace | Where-Object { $_ -match "event=resize_request step=$step\b" }).Count -ne 1) {
                    throw "$($case.Name): missing resize request step $step"
                }
            }
            $mode = if ($case.Name -eq 'resource-resize-dlss') { 'DLSS' } else { 'TemporalAA' }
            $small = @($trace | Where-Object { $_ -match "event=frame mode=$mode\b.*display=640x360\b" })
            $large = @($trace | Where-Object { $_ -match "event=frame mode=$mode\b.*display=800x450\b" })
            $resizeBack = @($trace | Where-Object { $_ -match 'event=resize_request step=2\b' })[0]
            if ($resizeBack -notmatch '\bqpc=(\d+)') { throw "$($case.Name): missing resize timestamp" }
            $resizeBackQpc = [long]$Matches[1]
            $smallAfter = @($small | Where-Object {
                $_ -match '\bqpc=(\d+)' -and [long]$Matches[1] -gt $resizeBackQpc
            })
            if ($small.Count -lt 2 -or $large.Count -lt 1 -or $large[0] -notmatch 'previous_valid=0\b' -or
                $smallAfter.Count -lt 2 -or $smallAfter[0] -notmatch 'previous_valid=0\b' -or
                $smallAfter[1] -notmatch 'previous_valid=1\b' -or
                $large.Count -lt 2 -or $large[1] -notmatch 'previous_valid=1\b') {
                throw "$($case.Name): resize sizes or history invalidation not observed"
            }
            foreach ($pair in @(@($large[0], $large[1]), @($smallAfter[0], $smallAfter[1]))) {
                if ($pair[0] -notmatch '\bframe=(\d+)' ) { throw "$($case.Name): missing invalidation frame" }
                $firstFrame = [long]$Matches[1]
                if ($pair[1] -notmatch '\bframe=(\d+)' -or [long]$Matches[1] -ne $firstFrame + 1) {
                    throw "$($case.Name): history did not recover on the next sampled frame"
                }
                if ($mode -eq 'DLSS') {
                    $recoveryFrame = $Matches[1]
                    if (@($trace | Where-Object {
                        $_ -match "\bframe=$recoveryFrame event=ngx_dx11_evaluate_inputs\b.*\breset=0\b"
                    }).Count -ne 1) {
                        throw "$($case.Name): NGX reset did not clear on recovery frame $recoveryFrame"
                    }
                }
            }
            $previousGenerations = @{}
            $resizeEpochs = @{}
            $resizeBuffer = $null
            $event = if ($mode -eq 'DLSS') { 'ngx_dx11_evaluate_inputs' } else { 'taa_inputs' }
            $roles = if ($mode -eq 'DLSS') { @('color', 'output', 'motion', 'depth') } else {
                @('resolve_color', 'output', 'motion', 'motion_pass_depth', 'feedback1', 'feedback2')
            }
            foreach ($frameLine in @($small[0], $large[0], $smallAfter[0])) {
                if ($frameLine -notmatch '\bframe=(\d+)' ) { throw "$($case.Name): missing frame ID" }
                $frameId = $Matches[1]
                if ($frameLine -notmatch '\bqpc=(\d+).*?\bdisplay=(\d+x\d+)\b') {
                    throw "$($case.Name): missing frame timestamp or display dimensions"
                }
                $frameQpc = [long]$Matches[1]; $displaySize = $Matches[2]
                $frameEpochs = @($epochHistory.Values | Where-Object {
                    $_.Size -eq $displaySize -and $_.Qpc -le $frameQpc -and
                        $null -ne $_.End -and $frameQpc -lt $_.End
                })
                if ($frameEpochs.Count -ne 1) {
                    throw "$($case.Name): frame $frameId has $($frameEpochs.Count) matching swapchain buffer epochs"
                }
                $bufferKey = "$($frameEpochs[0].Chain):$($frameEpochs[0].Index)"
                if ($null -ne $resizeBuffer -and $resizeBuffer -ne $bufferKey) {
                    throw "$($case.Name): resize frames resolved to different swapchain buffer slots"
                }
                if ($resizeEpochs.ContainsKey($frameEpochs[0].Epoch)) {
                    throw "$($case.Name): resize frames reused a swapchain epoch"
                }
                $resizeBuffer = $bufferKey
                $resizeEpochs[$frameEpochs[0].Epoch] = $true
                $inputs = @($trace | Where-Object { $_ -match "\bframe=$frameId event=$event\b" })
                if ($inputs.Count -ne 1 -or $inputs[0] -notmatch '\bqpc=(\d+)') {
                    throw "$($case.Name): missing temporal input timestamp at frame $frameId"
                }
                $inputQpc = [long]$Matches[1]
                if ($mode -eq 'DLSS' -and $inputs[0] -notmatch '\breset=1\b') {
                    throw "$($case.Name): NGX reset missing at frame $frameId"
                }
                foreach ($role in $roles) {
                    if ($inputs[0] -notmatch "\b$role=([0-9A-Fa-f]+)") { throw "$($case.Name): missing $role" }
                    $resource = $Matches[1].TrimStart('0').ToUpperInvariant()
                    $matching = @($lifetimesByGeneration.Keys | Where-Object {
                        $life = $lifetimesByGeneration[$_]
                        $life.Resource -eq $resource -and $life.Created -le $inputQpc -and
                            ($null -eq $life.Destroyed -or $inputQpc -lt $life.Destroyed)
                    })
                    if ($matching.Count -ne 1) { throw "$($case.Name): $role at frame $frameId has $($matching.Count) live generations" }
                    if ($previousGenerations.ContainsKey($role) -and $previousGenerations[$role] -eq $matching[0]) {
                        throw "$($case.Name): $role was not recreated on resize"
                    }
                    $previousGenerations[$role] = $matching[0]
                }
            }
            if ($ResizeBackBufferOnly) {
                $createFlags = @($trace | Where-Object { $_ -match 'event=ngx_dx11_create_flags\b' })
                if ($createFlags.Count -lt 3 -or @($createFlags | Where-Object { $_ -notmatch '\bhdr=0\b' }).Count) {
                    throw "$($case.Name): DLSS was not created in LDR mode for all resize epochs"
                }
                $selectedFrames = if ($ResizeBackBufferStep -eq 1) { @($large[0], $large[1]) } else { @($smallAfter[0], $smallAfter[1]) }
                foreach ($frameLine in $selectedFrames) {
                    if ($frameLine -notmatch '\bqpc=(\d+) frame=(\d+) event=frame\b.*\bdisplay=(\d+x\d+)\b') {
                        throw "$($case.Name): invalid resize binding frame"
                    }
                    $frameQpc = [long]$Matches[1]; $frameId = $Matches[2]; $size = $Matches[3]
                    $frameEpochs = @($epochHistory.Values | Where-Object {
                        $_.Size -eq $size -and $_.Qpc -le $frameQpc -and $null -ne $_.End -and $frameQpc -lt $_.End
                    })
                    $consumer = @($trace | Where-Object { $_ -match "\bframe=$frameId event=resize_backbuffer_consumer\b" })
                    $input = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_inputs\b" })
                    $evaluation = @($trace | Where-Object { $_ -match "\bframe=$frameId event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($frameEpochs.Count -ne 1 -or $consumer.Count -ne 1 -or $input.Count -ne 1 -or $evaluation.Count -ne 1 -or
                        $consumer[0] -notmatch '\bqpc=(\d+).*source=([0-9A-Fa-f]+) ps_t0=\2 target=([0-9A-Fa-f]+) om_rtv0=\3 status=pass\b') {
                        throw "$($case.Name): missing valid backbuffer consumer for frame $frameId"
                    }
                    $consumerQpc = [long]$Matches[1]; $source = $Matches[2]; $targetKey = $Matches[3].TrimStart('0').ToUpperInvariant()
                    $epoch = $frameEpochs[0]
                    if ($targetKey -ne $epoch.Resource.TrimStart('0').ToUpperInvariant() -or
                        $consumerQpc -ge $epoch.End -or
                        $input[0] -notmatch "\boutput=$source\b" -or
                        $evaluation[0] -notmatch '\bqpc=(\d+)\b' -or
                        [long]$Matches[1] -ge $consumerQpc) {
                        throw "$($case.Name): DLSS output or target epoch mismatch at frame $frameId"
                    }
                    $evalQpc = [long]$Matches[1]
                    if ($BackBufferProvenanceOnly) {
                        $history = @($lifetimesByGeneration.Values | Where-Object {
                            $_.Device -eq $epoch.Device -and $_.Resource -eq $targetKey
                        })
                        $overlap = @($history | Where-Object {
                            $_.Created -lt $epoch.End -and ($null -eq $_.Destroyed -or $_.Destroyed -gt $epoch.Qpc)
                        })
                        if ($overlap.Count -ne 0) {
                            throw "$($case.Name): recorded resource generation overlaps backbuffer epoch $($epoch.Epoch)"
                        }
                        $earlier = @($history | Where-Object { $null -ne $_.Destroyed -and $_.Destroyed -le $epoch.Qpc }).Count
                        $later = @($history | Where-Object { $_.Created -ge $epoch.End }).Count
                    }
                    $target = [regex]::Escape($epoch.Resource)
                    $device = [regex]::Escape($epoch.Device)
                    $views = @($addon | Where-Object {
                        $_ -match "event=bound_view sequence=\d+ device=$device\b.* role=color index=0 view=0x[0-9A-Fa-f]+ resource=0x$target\b.* size=$size\b"
                    })
                    $matched = 0
                    foreach ($view in $views) {
                        if ($view -notmatch 'event=bound_view sequence=(\d+)\b') { continue }
                        $sequence = $Matches[1]
                        $times = @($addon | Where-Object { $_ -match "event=diagnostic_bind_time sequence=$sequence\b.* qpc_valid=1 qpc=(\d+)" })
                        $observations = @($addon | Where-Object {
                            $_ -match "event=swapchain_buffer_observe bind_sequence=$sequence device=$device resource=0x$target epoch=$($epoch.Epoch) status=matched\b"
                        })
                        if ($BackBufferProvenanceOnly -and $observations.Count -eq 1 -and
                            @($addon | Where-Object {
                                $_ -match "event=resource_lifetime action=observe sequence=\d+ bind_sequence=$sequence device=$device resource=0x$target generation=0 status=unknown\b"
                            }).Count -ne 1) {
                            throw "$($case.Name): swapchain observation did not retain unknown resource provenance"
                        }
                        if ($times.Count -eq 1 -and $observations.Count -eq 1 -and
                            $times[0] -match '\bqpc=(\d+)\b' -and [long]$Matches[1] -gt $evalQpc -and
                            [long]$Matches[1] -lt $consumerQpc) { ++$matched }
                    }
                    $chain = [regex]::Escape($epoch.Chain)
                    $presents = @($addon | Where-Object {
                        $_ -match "event=diagnostic_present present_counter=\d+ swapchain=$chain qpc_valid=1 qpc=(\d+)" -and
                            [long]$Matches[1] -gt $frameQpc -and [long]$Matches[1] -lt $epoch.End
                    })
                    if ($matched -lt 1 -or $presents.Count -lt 1 -or
                        $presents[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -le $consumerQpc) {
                        throw "$($case.Name): no matching timed ReShade backbuffer binding and subsequent present for frame $frameId"
                    }
                    Write-Output "RESIZE_BACKBUFFER step=$ResizeBackBufferStep frame=$frameId size=$size epoch=$($epoch.Epoch) bound=1 dlss_output=matched present=observed"
                    if ($BackBufferProvenanceOnly) {
                        Write-Output "BACKBUFFER_PROVENANCE step=$ResizeBackBufferStep frame=$frameId epoch=$($epoch.Epoch) generation=unknown overlapping_generations=0 earlier_generations=$earlier later_generations=$later"
                    }
                }
            }
            if ($ResizeGpuOnly) {
                foreach ($step in @(1, 2)) {
                    $frame = if ($step -eq 1) { 120 } else { 240 }
                    $expectedOld = if ($step -eq 1) { '640x360' } else { '800x450' }
                    $expectedNew = if ($step -eq 1) { '800x450' } else { '640x360' }
                    $submit = @($trace | Where-Object { $_ -match "\bframe=$frame event=resize_gpu_submit step=$step\b" })
                    $complete = @($trace | Where-Object { $_ -match "event=resize_gpu_complete step=$step\b" })
                    $request = @($trace | Where-Object { $_ -match "event=resize_request step=$step\b" })
                    if ($submit.Count -ne 1 -or $complete.Count -ne 1 -or $request.Count -ne 1 -or
                        $submit[0] -notmatch "\bqpc=(\d+).*submitted_frame=$frame output=([0-9A-Fa-f]+) size=$expectedOld\b") {
                        throw "$($case.Name): missing GPU resize submission for step $step"
                    }
                    $submitQpc = [long]$Matches[1]; $old = $Matches[2]; $oldKey = $old.TrimStart('0').ToUpperInvariant()
                    if ($complete[0] -notmatch "\bqpc=(\d+) frame=(\d+) event=resize_gpu_complete step=$step submitted_frame=$frame observed_frame=(\d+) old_output=$old new_output=([0-9A-Fa-f]+) old_size=$expectedOld new_size=$expectedNew wait_ms=(\d+)\b") {
                        throw "$($case.Name): invalid GPU resize completion for step $step"
                    }
                    $completeQpc = [long]$Matches[1]; $observedFrame = [long]$Matches[2]
                    $reportedFrame = [long]$Matches[3]; $new = $Matches[4]; $newKey = $new.TrimStart('0').ToUpperInvariant()
                    if ($request[0] -notmatch '\bqpc=(\d+)\b') { throw "$($case.Name): missing resize request time" }
                    $requestQpc = [long]$Matches[1]
                    if (-not $oldKey -or -not $newKey -or $oldKey -eq $newKey -or $observedFrame -ne $reportedFrame -or
                        $observedFrame -le $frame -or $submitQpc -ge $requestQpc -or $requestQpc -ge $completeQpc) {
                        throw "$($case.Name): invalid marker or resize ordering for step $step"
                    }
                    $oldInputs = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_inputs\b.*output=$old\b" })
                    $newInputs = @($trace | Where-Object { $_ -match "\bframe=$observedFrame event=ngx_dx11_evaluate_inputs\b.*output=$new\b.*reset=1\b" })
                    $oldEval = @($trace | Where-Object { $_ -match "\bframe=$frame event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    $newEval = @($trace | Where-Object { $_ -match "\bframe=$observedFrame event=ngx_dx11_evaluate_result result=0x00000001\b" })
                    if ($oldInputs.Count -ne 1 -or $newInputs.Count -ne 1 -or $oldEval.Count -ne 1 -or $newEval.Count -ne 1 -or
                        $oldEval[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $submitQpc -or
                        $newEval[0] -notmatch '\bqpc=(\d+)\b' -or [long]$Matches[1] -ge $completeQpc) {
                        throw "$($case.Name): GPU marker not correlated with successful DLSS evaluations"
                    }
                    $oldLife = @($lifetimesByGeneration.Values | Where-Object {
                        $_.Resource -eq $oldKey -and $_.Created -le $submitQpc -and
                            $null -ne $_.Destroyed -and $_.Destroyed -gt $completeQpc
                    })
                    $newLife = @($lifetimesByGeneration.Values | Where-Object {
                        $_.Resource -eq $newKey -and $_.Created -le $completeQpc -and
                            $null -ne $_.Destroyed -and $_.Destroyed -gt $completeQpc
                    })
                    $oldEpoch = @($epochHistory.Values | Where-Object {
                        $_.Size -eq $expectedOld -and $_.Qpc -le $submitQpc -and $null -ne $_.End -and $_.End -gt $submitQpc
                    })
                    $newEpoch = @($epochHistory.Values | Where-Object {
                        $_.Size -eq $expectedNew -and $_.Qpc -le $completeQpc -and $null -ne $_.End -and $_.End -gt $completeQpc
                    })
                    if ($oldLife.Count -ne 1 -or $newLife.Count -ne 1 -or $oldEpoch.Count -ne 1 -or $newEpoch.Count -ne 1 -or
                        $oldEpoch[0].Epoch -eq $newEpoch[0].Epoch) {
                        throw "$($case.Name): lifetime or swapchain epoch mismatch for step $step"
                    }
                    Write-Output "RESIZE_GPU step=$step sizes=$expectedOld->$expectedNew marker_complete=1 generations=2 swapchain_epochs=2"
                }
            }
            Write-Output "RESOURCE_LIFETIMES create=$creates destroy=$destroys live_observations=$observed unknown_observations=$unknown"
            Write-Output "SWAPCHAIN_EPOCHS begin=$epochBegins end=$epochEnds observations=$epochObservations"
            Write-Output "RESOURCE_CORRELATION three_sizes=1 swapchain_epochs=1 roles=$($roles.Count) mode=$mode history_recovery=next_frame"
        }
