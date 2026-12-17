# Used by the AI sub-agent. Waits for the next unanswered request.
# Prints one line: "REQUEST <full path>", "STOP", or "NO_REQUEST".
# ASCII only on purpose.
param([int]$Seconds = 90)
$q      = Join-Path $PSScriptRoot 'queue'
$reqDir = Join-Path $q 'requests'
$resDir = Join-Path $q 'responses'
$alive  = Join-Path $q 'agent.alive'
$stop   = Join-Path $q 'STOP'
New-Item -ItemType Directory -Force -Path $reqDir, $resDir | Out-Null
$end = (Get-Date).AddSeconds($Seconds)
while ((Get-Date) -lt $end) {
    [IO.File]::WriteAllText($alive, (Get-Date).ToString('o'))
    if (Test-Path $stop) { Write-Output 'STOP'; exit 0 }
    $next = Get-ChildItem $reqDir -Filter *.json -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime |
        Where-Object { -not (Test-Path (Join-Path $resDir $_.Name)) } |
        Select-Object -First 1
    if ($next) { Write-Output ('REQUEST ' + $next.FullName); exit 0 }
    Start-Sleep -Milliseconds 700
}
Write-Output 'NO_REQUEST'
