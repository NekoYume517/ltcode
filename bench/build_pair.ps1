# 生成 before / after 两个 bench 二进制，跑同一份网格。
#
# 为什么要这么绕：before 必须是**改动前**的 src，而 bench/ 是新增的、
# 不在任何提交里。所以做法是「先把 src/ 的改动 stash 掉 → 用当前 bench
# 编一份 → 恢复 → 再编一份」，两份二进制跑同一个 `--job table`。
#
# 两个二进制的 `sink=` 行必须**逐位相同** —— 那是「编码字节没变」的判据：
# 它把每个符号体、每个解码结果、每个 stats 字段、每个峰值界都 XOR 进一个
# UInt64 并打印出来，任何一位不同都会让这一行不同。
$ErrorActionPreference = "Stop"
$env:MOON_HOME = "D:\code\moonbit\audit\toolchain\1.0.0-rc1"
$env:Path = "$env:MOON_HOME\bin;" + $env:Path

Write-Host "== stashing src/ to build the BEFORE binary =="
git stash push -- src/ | Out-Null
try {
  moon build --release --target native | Out-Null
  Copy-Item _build\native\release\build\bench\bench.exe bench\bench_before.exe -Force
} finally {
  git stash pop | Out-Null
}

Write-Host "== building the AFTER binary =="
moon build --release --target native | Out-Null
Copy-Item _build\native\release\build\bench\bench.exe bench\bench_after.exe -Force

Write-Host "== running the same suite on both =="
& bench\bench_before.exe --job table --reps 7 | Set-Content bench\t_before.txt
& bench\bench_after.exe  --job table --reps 7 | Set-Content bench\t_after.txt

$b = (Get-Content bench\t_before.txt | Select-String "^sink=").Line
$a = (Get-Content bench\t_after.txt  | Select-String "^sink=").Line
Write-Host "before $b"
Write-Host "after  $a"
if ($b -ne $a) { Write-Host "!!! SINKS DIFFER - semantics changed !!!"; exit 1 }
Write-Host "sinks identical: encoded/decoded bytes and every stat are unchanged"
