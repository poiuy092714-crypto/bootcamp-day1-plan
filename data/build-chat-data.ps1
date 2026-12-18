# ASCII only on purpose (Windows PowerShell 5.1 reads BOM-less files as ANSI).
# Source of truth: data\chat-faq.json -> writes the review table (path from meta.mdFile)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$utf8 = New-Object System.Text.UTF8Encoding($false)
$obj = [System.IO.File]::ReadAllText((Join-Path $root 'data\chat-faq.json'), $utf8) | ConvertFrom-Json
$items = @($obj.items)
if ($items.Count -lt 20) { throw "need at least 20 items, got $($items.Count)" }
$ids = @{}
foreach ($it in $items) { if ($ids.ContainsKey($it.id)) { throw "duplicate id $($it.id)" }; $ids[$it.id] = 1 }
foreach ($it in $items) { foreach ($n in @($it.next)) { if ($n -and -not $ids.ContainsKey($n)) { throw "$($it.id): unknown next $n" } } }
$m = $obj.meta
$lines = @("# $($m.mdTitle)", '')
$lines += $m.mdHead
$lines += '| ' + ($m.cols -join ' | ') + ' |'
$lines += '|' + ((1..$m.cols.Count | ForEach-Object { '---' }) -join '|') + '|'
$n = 0; $chkN = 0
foreach ($it in $items) {
  $n++
  $chk = ''
  if ($it.check) { $chkN++; $chk = $m.checkLabel + ' (' + (($it.check | ForEach-Object { $m.checkL.$_ }) -join ', ') + '): ' + $it.why }
  $row = @($n, $m.kindL.($it.kind), (($it.q | ForEach-Object { '"' + $_ + '"' }) -join ' / '), ($it.a -replace "`n", ' '), $it.src, $it.status, $chk)
  $lines += '| ' + ($row -join ' | ') + ' |'
}
$lines += ''
$lines += '**' + $m.note + '**'
$mdPath = Join-Path $root ($m.mdFile -replace '/', '\')
[System.IO.File]::WriteAllText($mdPath, (($lines -join "`r`n") + "`r`n"), $utf8)
Write-Output ("items=" + $items.Count + " flagged=" + $chkN + " written=" + $m.mdFile)
