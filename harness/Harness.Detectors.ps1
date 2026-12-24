# Harness.Detectors.ps1 - part of dx11-diagnostic-harness-V3.ps1 (E1.14e1 detector runs).
# Content: the verdict of an Application Verifier run.

# Application Verifier keeps one binary log per process in %USERPROFILE%\AppVerifierLogs; only appverif.exe can turn it into XML.
# appverif asks for the highest rights available: RunAsInvoker keeps it as the current user (the logs are the user's own).
function Assert-NoVerifierStop($process, $caseDirectory, $caseName, $since) {
    $process.Refresh()
    if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction Stop; $process.WaitForExit() }
    $logDirectory = Join-Path $env:USERPROFILE 'AppVerifierLogs'
    $logs = @(Get-ChildItem -LiteralPath $logDirectory -Filter 'ngx_dlss_demo_av.exe.*.dat' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $since })
    if (-not $logs.Count) { throw "${caseName}: Application Verifier wrote no log for this run (is it enabled for ngx_dlss_demo_av.exe?)" }
    foreach ($log in $logs) { Copy-Item -LiteralPath $log.FullName -Destination $caseDirectory }
    $xmlPath = Join-Path $caseDirectory 'appverifier-log.xml'
    $previous = $env:__COMPAT_LAYER
    try {
        $env:__COMPAT_LAYER = 'RunAsInvoker'
        $export = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\appverif.exe') -PassThru -WindowStyle Hidden `
            -ArgumentList "-export log -for ngx_dlss_demo_av.exe -with to=`"$xmlPath`""
        if (-not $export.WaitForExit(60000)) { Stop-Process -Id $export.Id; throw "${caseName}: appverif log export timed out" }
    }
    finally { $env:__COMPAT_LAYER = $previous }
    if (-not (Test-Path -LiteralPath $xmlPath -PathType Leaf)) { throw "${caseName}: appverif exported no log (exit $($export.ExitCode))" }
    [xml]$xml = [IO.File]::ReadAllText($xmlPath)
    $sessions = @($xml.SelectNodes("//*[local-name()='logSession']"))
    # The export takes appverif's latest log: it must be of this run.
    foreach ($session in $sessions) {
        $started = [datetime]::ParseExact(([string]$session.TimeStarted), 'yyyy-MM-dd : HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        if ($started -lt $since.AddSeconds(-2)) { throw "${caseName}: the exported verifier log is older than this run ($($session.TimeStarted))" }
    }
    if (-not $sessions.Count) { throw "${caseName}: the exported verifier log has no session" }
    $stops = @($xml.SelectNodes("//*[local-name()='logEntry']") | ForEach-Object {
        "StopCode=$($_.StopCode) Severity=$($_.Severity) Layer=$($_.LayerName) text=$(([string]$_.message).Trim())" })
    [IO.File]::WriteAllLines((Join-Path $caseDirectory 'verifier-stops.txt'), [string[]](@("sessions=$($sessions.Count) stops=$($stops.Count)") + $stops))
    Write-Output "APP_VERIFIER_LOG case=$caseName logs=$($logs.Count) sessions=$($sessions.Count) stops=$($stops.Count)"
    if ($stops.Count) { throw "${caseName}: Application Verifier: $($stops.Count) stop(s); first: $($stops[0])" }
}
