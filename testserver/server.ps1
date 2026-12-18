# Local test server for the "sum" exhibition site.
# - Serves index.html / concept.html on 127.0.0.1 only (not reachable from other computers).
# - /api/ask   : queues a request file for the AI sub-agent
# - /api/result: returns the sub-agent's answer when its response file appears
# - /api/ping  : reports whether the sub-agent is alive
# - /api/signup, /api/login, /api/logout, /api/me, /api/record : simple accounts
#     Users are stored in testserver/userdata/users.json (id + salted PBKDF2-SHA256 hash only).
#     Records are stored in testserver/userdata/records.json. Both files are git-ignored.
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

# ---- accounts (kept on the server, never in the browser) ----
$dataDir   = Join-Path $PSScriptRoot 'userdata'
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
$usersFile = Join-Path $dataDir 'users.json'
$recFile   = Join-Path $dataDir 'records.json'
$histFile  = Join-Path $dataDir 'history.json'
function Load-Map([string]$file) {
    $m = @{}
    if (Test-Path $file) {
        $o = [IO.File]::ReadAllText($file, $utf8) | ConvertFrom-Json
        if ($o) { foreach ($p in $o.PSObject.Properties) { $m[$p.Name] = $p.Value } }
    }
    return $m
}
function Save-Map($map, [string]$file) {
    $json = ConvertTo-Json -InputObject $map -Depth 6
    $tmp = "$file.tmp"
    [IO.File]::WriteAllText($tmp, $json, $utf8)
    Move-Item -Force -Path $tmp -Destination $file
}
$users    = Load-Map $usersFile
$records  = Load-Map $recFile
$history  = Load-Map $histFile
$sessions = @{}
$fails    = @{}
$iterations = 150000
$allowedKeys = @('sum_lang','sum_got','sum_line','sum_last','sum_ds','sum_xl','sum_plan','sum_route','sum_chat')
$rng = [Security.Cryptography.RandomNumberGenerator]::Create()
function New-Bytes([int]$n) { $b = New-Object byte[] $n; $rng.GetBytes($b); return ,$b }
function Get-Hash([string]$pw, [byte[]]$salt, [int]$iter) {
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($pw, $salt, $iter, [Security.Cryptography.HashAlgorithmName]::SHA256)
    try { return ,$kdf.GetBytes(32) } finally { $kdf.Dispose() }
}
function Test-Equal([byte[]]$a, [byte[]]$b) {
    if ($a.Length -ne $b.Length) { return $false }
    $d = 0
    for ($i = 0; $i -lt $a.Length; $i++) { $d = $d -bor ($a[$i] -bxor $b[$i]) }
    return ($d -eq 0)
}
$dummySalt = New-Bytes 16

# ---- my history (per user, newest first, max 200, only what the session owner may see) ----
$zoneIds = @('inhale','dive','exhale','tools','map','day')
$hrefRe  = '^#(start|today|walk|inhale|dive|exhale|tools|map|day|cards|share)$'
function Clean-Str($v, [int]$max) {
    $s = [string]$v
    if ($s.Length -gt $max) { $s = $s.Substring(0, $max) }
    return $s
}
function Get-History([string]$u) {
    if ($history.ContainsKey($u) -and $history[$u]) { return ,@($history[$u]) }
    return ,@()
}
function New-HistoryEntry($b) {
    $kind = [string]$b.kind; $via = [string]$b.via; $by = [string]$b.by; $lang = [string]$b.lang
    if (@('chat','route') -notcontains $kind) { return $null }
    if (@('helper','plan','ask') -notcontains $via) { return $null }
    if (@('ai','rule') -notcontains $by) { return $null }
    if (@('ko','en','zh') -notcontains $lang) { $lang = 'ko' }
    if ($b.input -is [string]) { $inp = Clean-Str $b.input 200 }
    elseif ($b.input) {
        $inp = [ordered]@{}
        $t = 0
        if ([int]::TryParse([string]$b.input.time, [ref]$t) -and $t -ge 1 -and $t -le 30) { $inp['time'] = $t }
        if (@('breath','tools','sea','day','any') -contains [string]$b.input.interest) { $inp['interest'] = [string]$b.input.interest }
        if (@('spring','summer','autumn','winter') -contains [string]$b.input.season) { $inp['season'] = [string]$b.input.season }
        if (@('calm','windy','rough') -contains [string]$b.input.cond) { $inp['cond'] = [string]$b.input.cond }
    }
    else { return $null }
    $lines = @(); if ($b.output.lines) { $lines = @(@($b.output.lines) | Select-Object -First 8 | ForEach-Object { Clean-Str $_ 300 }) }
    $links = @()
    if ($b.output.links) {
        $links = @(@($b.output.links) | Select-Object -First 3 | Where-Object { $_ -and ([string]$_.href) -match $hrefRe } | ForEach-Object { @{ href = [string]$_.href; label = (Clean-Str $_.label 30) } })
    }
    $route = $null
    if ($b.output.route -and $b.output.route.ids) {
        $ids = @(@($b.output.route.ids) | Where-Object { $zoneIds -contains [string]$_ } | Select-Object -Unique | ForEach-Object { [string]$_ })
        if ($ids.Count -gt 0) {
            $mn = [ordered]@{}; $wy = [ordered]@{}
            foreach ($z in $ids) {
                $m = 2; if ([int]::TryParse([string]$b.output.route.min.$z, [ref]$m)) { } else { $m = 2 }
                if ($m -lt 1) { $m = 1 }; if ($m -gt 10) { $m = 10 }
                $mn[$z] = $m; $wy[$z] = Clean-Str $b.output.route.why.$z 60
            }
            $route = [ordered]@{ ids = $ids; min = $mn; why = $wy }
        }
    }
    if ($kind -eq 'route' -and -not $route) { return $null }
    $out = [ordered]@{ lines = $lines; links = $links }
    if ($route) { $out['route'] = $route }
    $e = [ordered]@{
        id = (-join ((New-Bytes 8) | ForEach-Object { $_.ToString('x2') }))
        at = (Get-Date).ToString('o')
        kind = $kind; via = $via; by = $by; fallback = [bool]$b.fallback; lang = $lang
        title = (Clean-Str $b.title 40); input = $inp; output = $out
    }
    return $e
}
function Test-OriginOnly($ctx) {
    $origin = $ctx.Request.Headers['Origin']
    if ($origin -and ($origin -ne ('http://127.0.0.1:' + $Port))) { Send-Json $ctx 403 '{"error":"origin"}'; return $false }
    return $true
}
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
function Get-SessionUser($req) {
    $c = $req.Cookies['sid']
    if (-not $c) { return $null }
    $s = $sessions[$c.Value]
    if (-not $s) { return $null }
    if ($s.exp -lt (Get-Date)) { $sessions.Remove($c.Value); return $null }
    return $s.user
}
function New-Session([string]$user) {
    $tok = -join ((New-Bytes 32) | ForEach-Object { $_.ToString('x2') })
    $sessions[$tok] = @{ user = $user; exp = (Get-Date).AddHours(12) }
    return $tok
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
        elseif ($verb -eq 'GET' -and $path -eq '/api/me') {
            $u = Get-SessionUser $req
            if ($u) {
                $st = @{}
                if ($records.ContainsKey($u) -and $records[$u].state) { foreach ($p in $records[$u].state.PSObject.Properties) { $st[$p.Name] = [string]$p.Value } }
                Send-Json $ctx 200 (ConvertTo-Json -InputObject @{ ok = $true; user = $u; state = $st } -Depth 5 -Compress)
            }
            else { Send-Json $ctx 200 '{"ok":true,"user":null}' }
        }
        elseif ($verb -eq 'POST' -and $path -eq '/api/signup') {
            $b = Read-JsonBody $ctx; if ($null -eq $b) { continue }
            $id = ([string]$b.id).Trim().ToLower(); $pw = [string]$b.pw
            if ($id -notmatch '^[a-z0-9_]{4,20}$') { Send-Json $ctx 400 '{"error":"bad_id"}'; continue }
            if ($pw.Length -lt 8 -or $pw.Length -gt 64) { Send-Json $ctx 400 '{"error":"bad_pw"}'; continue }
            if ($pw.ToLower() -eq $id) { Send-Json $ctx 400 '{"error":"same"}'; continue }
            if ($users.ContainsKey($id)) { Send-Json $ctx 409 '{"error":"exists"}'; continue }
            $salt = New-Bytes 16
            $hash = Get-Hash $pw $salt $iterations
            $users[$id] = @{ algo = 'PBKDF2-SHA256'; iter = $iterations; salt = [Convert]::ToBase64String($salt); hash = [Convert]::ToBase64String($hash); created = (Get-Date).ToString('o') }
            Save-Map $users $usersFile
            $tok = New-Session $id
            Send-Json $ctx 200 ('{"ok":true,"user":"' + $id + '"}') ('sid=' + $tok + '; Path=/; HttpOnly; SameSite=Strict; Max-Age=43200')
        }
        elseif ($verb -eq 'POST' -and $path -eq '/api/login') {
            $b = Read-JsonBody $ctx; if ($null -eq $b) { continue }
            $id = ([string]$b.id).Trim().ToLower(); $pw = [string]$b.pw
            if ($id -notmatch '^[a-z0-9_]{4,20}$' -or $pw.Length -lt 1 -or $pw.Length -gt 64) { Send-Json $ctx 401 '{"error":"bad"}'; continue }
            $f = $fails[$id]
            if ($f -and $f.until -gt (Get-Date)) { Send-Json $ctx 429 '{"error":"locked"}'; continue }
            $good = $false
            if ($users.ContainsKey($id)) {
                $u = $users[$id]
                $calc = Get-Hash $pw ([Convert]::FromBase64String([string]$u.salt)) ([int]$u.iter)
                $good = Test-Equal $calc ([Convert]::FromBase64String([string]$u.hash))
            }
            else { $null = Get-Hash $pw $dummySalt $iterations }
            if (-not $good) {
                $n = 1; if ($f) { $n = $f.n + 1 }
                $until = [datetime]::MinValue; if ($n -ge 5) { $until = (Get-Date).AddSeconds(60); $n = 0 }
                $fails[$id] = @{ n = $n; until = $until }
                Send-Json $ctx 401 '{"error":"bad"}'; continue
            }
            $fails.Remove($id)
            $tok = New-Session $id
            Send-Json $ctx 200 ('{"ok":true,"user":"' + $id + '"}') ('sid=' + $tok + '; Path=/; HttpOnly; SameSite=Strict; Max-Age=43200')
        }
        elseif ($verb -eq 'POST' -and $path -eq '/api/logout') {
            $c = $req.Cookies['sid']
            if ($c) { $sessions.Remove($c.Value) }
            Send-Json $ctx 200 '{"ok":true}' 'sid=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0'
        }
        elseif ($verb -eq 'POST' -and $path -eq '/api/record') {
            $u = Get-SessionUser $req
            if (-not $u) { Send-Json $ctx 401 '{"error":"login"}'; continue }
            $b = Read-JsonBody $ctx; if ($null -eq $b) { continue }
            if (-not $b.state) { Send-Json $ctx 400 '{"error":"state"}'; continue }
            $st = @{}; $total = 0
            foreach ($p in $b.state.PSObject.Properties) {
                if ($allowedKeys -notcontains $p.Name) { continue }
                $v = [string]$p.Value
                if ($v.Length -gt 30000) { continue }
                $total += $v.Length
                $st[$p.Name] = $v
            }
            if ($total -gt 60000) { Send-Json $ctx 413 '{"error":"too large"}'; continue }
            $records[$u] = @{ updated = (Get-Date).ToString('o'); state = [pscustomobject]$st }
            Save-Map $records $recFile
            Send-Json $ctx 200 '{"ok":true}'
        }
        elseif ($path -eq '/api/history' -or $path -match '^/api/history/[0-9a-f]{16}$') {
            $u = Get-SessionUser $req
            if (-not $u) { Send-Json $ctx 401 '{"error":"login"}'; continue }
            if (-not (Test-OriginOnly $ctx)) { continue }
            $cur = Get-History $u
            $hid = ''; if ($path -match '^/api/history/([0-9a-f]{16})$') { $hid = $Matches[1] }
            if ($verb -eq 'GET' -and $hid -eq '') {
                $items = @($cur | ForEach-Object { @{ id = $_.id; at = $_.at; kind = $_.kind; via = $_.via; by = $_.by; title = $_.title } })
                Send-Json $ctx 200 (ConvertTo-Json -InputObject @{ ok = $true; count = $items.Count; items = $items } -Depth 6 -Compress)
            }
            elseif ($verb -eq 'GET') {
                $hit = @($cur | Where-Object { $_.id -eq $hid })
                if ($hit.Count -eq 0) { Send-Json $ctx 404 '{"error":"none"}' }
                else { Send-Json $ctx 200 (ConvertTo-Json -InputObject @{ ok = $true; item = $hit[0] } -Depth 8 -Compress) }
            }
            elseif ($verb -eq 'POST' -and $hid -eq '') {
                $b = Read-JsonBody $ctx; if ($null -eq $b) { continue }
                $e = New-HistoryEntry $b
                if ($null -eq $e) { Send-Json $ctx 400 '{"error":"bad_entry"}'; continue }
                $history[$u] = @(@($e) + $cur | Select-Object -First 200)
                Save-Map $history $histFile
                Send-Json $ctx 200 ('{"ok":true,"id":"' + $e.id + '"}')
            }
            elseif ($verb -eq 'DELETE' -and $hid -ne '') {
                $keep = @($cur | Where-Object { $_.id -ne $hid })
                if ($keep.Count -eq $cur.Count) { Send-Json $ctx 404 '{"error":"none"}'; continue }
                $history[$u] = $keep
                Save-Map $history $histFile
                Send-Json $ctx 200 '{"ok":true}'
            }
            elseif ($verb -eq 'DELETE') {
                $history[$u] = @()
                Save-Map $history $histFile
                Send-Json $ctx 200 '{"ok":true}'
            }
            else { Send-Json $ctx 405 '{"error":"method"}' }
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
