# ASCII only on purpose (Windows PowerShell 5.1 reads BOM-less files as ANSI).
# Source of truth: data\sea-items.json
# 1) embeds the items into app.html between the SEA-DATA markers
# 2) writes the review table (path comes from meta.mdFile)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding($false)
$jsonPath = Join-Path $root 'data\sea-items.json'
$obj = [System.IO.File]::ReadAllText($jsonPath, $utf8) | ConvertFrom-Json
$items = @($obj.items)
if ($items.Count -lt 20) { throw "need at least 20 items, got $($items.Count)" }

# --- 1) embed into app.html
$compact = ConvertTo-Json -InputObject $items -Compress -Depth 6
$compact = $compact.Replace('</', '<\/')
$begin = '/*SEA-DATA:BEGIN*/'
$end = '/*SEA-DATA:END*/'
$appPath = Join-Path $root 'app.html'
$html = [System.IO.File]::ReadAllText($appPath, $utf8)
$i = $html.IndexOf($begin)
$j = $html.IndexOf($end)
if ($i -lt 0 -or $j -lt $i) { throw 'markers not found in app.html' }
$new = $html.Substring(0, $i + $begin.Length) + "`nvar SEAITEMS=" + $compact + ";`n" + $html.Substring($j)
[System.IO.File]::WriteAllText($appPath, $new, $utf8)

# --- 2) review table
function Map($table, $keys) { ($keys | ForEach-Object { $table.$_ }) -join ', ' }
$m = $obj.meta
$lines = @("# $($m.mdTitle)", '')
$lines += $m.mdHead
$lines += ''
$lines += '| ' + ($m.cols -join ' | ') + ' |'
$lines += '|' + ((1..$m.cols.Count | ForEach-Object { '---' }) -join '|') + '|'
foreach ($it in $items) {
  $chk = ''
  if ($it.check) { $chk = $m.checkLabel + ' (' + (Map $m.checkL $it.check) + '): ' + $it.why }
  $row = @($it.ko, $it.en, $it.zh, $m.kindL.($it.kind), (Map $m.seasonL $it.seasons), $m.depthL.($it.depth), $m.toolL.($it.tool), (Map $m.tagL $it.tags), $it.status, $chk)
  $lines += '| ' + ($row -join ' | ') + ' |'
}
$lines += ''
$lines += '**' + $m.note + '**'
$mdPath = Join-Path $root ($m.mdFile -replace '/', '\')
[System.IO.File]::WriteAllText($mdPath, (($lines -join "`r`n") + "`r`n"), $utf8)
Write-Output ("items=" + $items.Count + " app.html updated, review table written")
