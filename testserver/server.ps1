# Local test server for the "sum" exhibition site.
# - Serves index.html / concept.html on 127.0.0.1 only (not reachable from other computers).
# - /api/ask   : queues a request file for the AI sub-agent
# - /api/result: returns the sub-agent's answer when its response file appears
# - /api/ping  : reports whether the sub-agent is alive
# - Accounts and records now live in Supabase (see app.html); this server no longer stores them.
# ASCII only on purpose (Windows PowerShell 5.1 reads BOM-less files as ANSI).
param([int]$Port = 8765)
$ErrorActionPreference = 'Stop'

$root   = Split-Path -Parent $PSScriptRoot
$q      = Join-Path $PSScriptRoot 'queue'
$reqDir = Join-Path $q 'requests'
$resDir = Join-Path $q 'responses'
New-Item -ItemType Directory -Force -Path $reqDir, $resDir | Out-Null
Get-ChildItem -Path $reqDir, $resDir -File -ErrorAction SilentlyContinue | Remove-Item -Force
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $q 'STOP')
$utf8 = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText((Join-Path $q 'server.pid'), "$PID")
$aliveFile = Join-Path $q 'agent.alive'

$files = @{ '/' = 'index.html'; '/index.html' = 'index.html'; '/concept.html' = 'concept.html'; '/app.html' = 'app.html' }

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
Write-Host "READY http://127.0.0.1:$Port/"

function Send-Bytes($ctx, [int]$code, [string]$type, [byte[]]$bytes, [string]$cookie = '') {
    $r = $ctx.Response
    if ($cookie) { $r.Headers.Add('Set-Cookie', $cookie) }
    $r.StatusCode = $code
    $r.ContentType = $type
    $r.Headers.Add('Cache-Control', 'no-store')
    $r.ContentLength64 = $bytes.Length
    $r.OutputStream.Write($bytes, 0, $bytes.Length)
    $r.OutputStream.Close()
}
function Send-Json($ctx, [int]$code, [string]$json, [string]$cookie = '') {
    Send-Bytes $ctx $code 'application/json; charset=utf-8' ($utf8.GetBytes($json)) $cookie
}
function Read-JsonBody($ctx) {
    $req = $ctx.Request
    $origin = $req.Headers['Origin']
    if ($origin -and ($origin -ne ('http://127.0.0.1:' + $Port))) { Send-Json $ctx 403 '{"error":"origin"}'; return $null }
    if (-not ($req.ContentType -like 'application/json*')) { Send-Json $ctx 415 '{"error":"type"}'; return $null }
    if ($req.ContentLength64 -gt 70000) { Send-Json $ctx 413 '{"error":"too large"}'; return $null }
    $reader = New-Object IO.StreamReader($req.InputStream, $utf8)
    try { return ($reader.ReadToEnd() | ConvertFrom-Json) } catch { Send-Json $ctx 400 '{"error":"json"}'; return $null }
}

while ($listener.IsListening) {
    $ctx = $listener.GetContext()
    try {
        $req  = $ctx.Request
        $path = $req.Url.AbsolutePath
        $verb = $req.HttpMethod

        if ($verb -eq 'GET' -and $files.ContainsKey($path)) {
            $f = Join-Path $root $files[$path]
            Send-Bytes $ctx 200 'text/html; charset=utf-8' ([IO.File]::ReadAllBytes($f))
        }
        elseif ($verb -eq 'GET' -and $path -match '^/images/web/[a-z0-9-]+\.jpg$') {
            $f = Join-Path $root ($path.TrimStart('/').Replace('/', '\'))
            if (Test-Path $f) { Send-Bytes $ctx 200 'image/jpeg' ([IO.File]::ReadAllBytes($f)) }
            else { Send-Bytes $ctx 404 'text/plain; charset=utf-8' ($utf8.GetBytes('not found')) }
        }
        elseif ($verb -eq 'GET' -and $path -eq '/api/ping') {
            $alive = $false
            if (Test-Path $aliveFile) { $alive = ((Get-Date) - (Get-Item $aliveFile).LastWriteTime).TotalSeconds -lt 150 }
            Send-Json $ctx 200 ('{"ok":true,"agent":' + $alive.ToString().ToLower() + '}')
        }
        elseif ($verb -eq 'POST' -and $path -eq '/api/ask') {
            if ($req.ContentLength64 -gt 16384) { Send-Json $ctx 413 '{"error":"too large"}'; continue }
            $reader = New-Object IO.StreamReader($req.InputStream, $utf8)
            $raw = $reader.ReadToEnd()
            $body = $raw | ConvertFrom-Json
            if (@('plan', 'sum', 'qa', 'helper') -notcontains $body.mode) { Send-Json $ctx 400 '{"error":"bad mode"}'; continue }
            $pending = @(Get-ChildItem $reqDir -Filter *.json | Where-Object { -not (Test-Path (Join-Path $resDir $_.Name)) }).Count
            if ($pending -ge 5) { Send-Json $ctx 429 '{"error":"busy"}'; continue }
            $id = [guid]::NewGuid().ToString('N')
            $doc = '{"id":"' + $id + '","received":"' + (Get-Date).ToString('o') + '","body":' + $raw + '}'
            [IO.File]::WriteAllText((Join-Path $reqDir "$id.json"), $doc, $utf8)
            Send-Json $ctx 200 ('{"id":"' + $id + '"}')
        }
        elseif ($verb -eq 'GET' -and $path -eq '/api/result') {
            $id = $req.QueryString['id']
            if ($id -notmatch '^[0-9a-f]{32}$') { Send-Json $ctx 400 '{"status":"error"}'; continue }
            $resFile = Join-Path $resDir "$id.json"
            if (Test-Path $resFile) {
                $text = [IO.File]::ReadAllText($resFile, $utf8)
                $ok = $true
                try { $null = $text | ConvertFrom-Json } catch { $ok = $false }
                if ($ok -and $text.Length -lt 20000) { Send-Json $ctx 200 ('{"status":"done","data":' + $text + '}') }
                else { Send-Json $ctx 200 '{"status":"pending"}' }
            }
            elseif (Test-Path (Join-Path $reqDir "$id.json")) { Send-Json $ctx 200 '{"status":"pending"}' }
            else { Send-Json $ctx 404 '{"status":"error"}' }
        }
        else {
            Send-Bytes $ctx 404 'text/plain; charset=utf-8' ($utf8.GetBytes('not found'))
        }
    }
    catch {
        try { Send-Json $ctx 500 '{"error":"server"}' } catch { }
    }
}
