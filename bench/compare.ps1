$env:MOON_HOME="D:\code\moonbit\audit\toolchain\1.0.0-rc1"; $env:Path="$env:MOON_HOME\bin;"+$env:Path

function Parse-Us([string]$s) {
  if ($s -match '^([\d.]+)us$') { return [double]$Matches[1] }
  if ($s -match '^([\d.]+)ms$') { return [double]$Matches[1] * 1000.0 }
  if ($s -match '^([\d.]+)s$')  { return [double]$Matches[1] * 1000000.0 }
  return -1
}

function Load($path) {
  $h = @{}
  foreach ($line in Get-Content $path) {
    if ($line -match '^(\S+)\s+K=(\d+)\s+oh=([\d.]+)\s+sl=(\d+)\s+min=(\S+)') {
      $key = "$($Matches[1])|K=$($Matches[2])|oh=$($Matches[3])|sl=$($Matches[4])"
      $h[$key] = Parse-Us $Matches[5]
    }
  }
  return $h
}

$b = Load bench\t_before.txt
$a = Load bench\t_after.txt
$rows = @()
foreach ($k in $b.Keys) {
  if ($a.ContainsKey($k)) {
    $bv = $b[$k]; $av = $a[$k]
    $r = if ($av -gt 0) { $bv / $av } else { 0 }
    $rows += [pscustomobject]@{ Key = $k; Before = $bv; After = $av; Ratio = $r }
  }
}
$rows | Sort-Object Key | ForEach-Object {
  "{0,-46} {1,12:N1} {2,12:N1} {3,8:N2}x" -f $_.Key, $_.Before, $_.After, $_.Ratio
}
