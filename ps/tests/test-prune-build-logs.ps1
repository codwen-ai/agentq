# Fixture test for ps/bin/prune-build-logs.ps1 - the build-log retention pruner. Guards the two keep
# rules (age OR newest-N), the dry-run default, the silent skip of a locked file and the report
# totals. Hermetic: it builds a temp tree under %TEMP% (three repo-shaped build-logs dirs, 207 files
# with explicit LastWriteTime), runs the REAL pruner twice (dry run, then -Apply) and removes the
# tree at the end. The live fleet (E:\gh, E:\GitHub) is never walked or touched.
param([string]$Tool = (Join-Path $PSScriptRoot '..\bin\prune-build-logs.ps1'))

$ErrorActionPreference = 'Stop'
$pass = 0
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { $script:pass++; Write-Output "PASS $Name" }
  else { $script:fail++; Write-Output "FAIL $Name$(if ($Detail) { ' - ' + $Detail })" }
}
function Count-Files([string]$Path) { @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue).Count }
function Invoke-Pruner([string[]]$Argv) {
  $out = @(& pwsh @Argv 2>&1 | ForEach-Object { "$_" })
  $script:code = $LASTEXITCODE
  ($out -join "`n")
}
function New-FixtureFile([string]$Dir, [string]$Name, [datetime]$When) {
  $p = Join-Path $Dir $Name
  Set-Content -LiteralPath $p -Value "log $Name" -Encoding ascii
  (Get-Item -LiteralPath $p).LastWriteTime = $When
  $p
}

if (-not (Test-Path -LiteralPath $Tool -PathType Leaf)) { Write-Output "FAIL pruner tool exists - not found: $Tool"; exit 1 }

$base = Join-Path ([IO.Path]::GetTempPath()) ('pbl-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$fakeRoot = Join-Path $base 'fake'
$logsA = Join-Path $fakeRoot 'repoA\.copilot-tmp\build-logs'
$logsB = Join-Path $fakeRoot 'repoB\.copilot-tmp\build-logs'
$logsC = Join-Path $fakeRoot 'repoC\.copilot-tmp\build-logs'
$logFile = Join-Path $base 'prune.log'
$lockedHandle = $null
$lockedFile = $null
$cleanupOk = $false

try {
  New-Item -ItemType Directory -Force $logsA, $logsB, $logsC | Out-Null
  $now = Get-Date

  # repoA (120 files): newest-first positions 1..99 are minutes old (fresh), position 100 is a
  # 1-day-old file (kept by AGE only - it sits past the newest 40), positions 101..119 are 30 days
  # old and position 120 is 60 days old (all deleted).
  for ($i = 1;  $i -le 40;  $i++) { New-FixtureFile $logsA ('newest-{0:D3}.log' -f $i) $now.AddMinutes(-1 * $i) | Out-Null }
  for ($i = 41; $i -le 99;  $i++) { New-FixtureFile $logsA ('recent-{0:D3}.log' -f $i) $now.AddMinutes(-1 * $i) | Out-Null }
  New-FixtureFile $logsA 'stale-100.log' $now.AddDays(-1) | Out-Null
  for ($i = 101; $i -le 119; $i++) { New-FixtureFile $logsA ('aged-{0:D3}.log' -f $i) $now.AddDays(-30).AddSeconds(-1 * $i) | Out-Null }
  New-FixtureFile $logsA 'ancient-120.log' $now.AddDays(-60) | Out-Null

  # repoB (45 files): ALL 20 days old, so the age rule keeps none of them and ONLY -KeepNewest 40 can.
  for ($i = 1; $i -le 45; $i++) { New-FixtureFile $logsB ('b-{0:D3}.log' -f $i) $now.AddDays(-20).AddSeconds(-1 * $i) | Out-Null }

  # repoC (42 files): 40 fresh (kept by both rules). The 41st newest is a 30-day-old file held open
  # WITHOUT sharing (the lock case - it IS a prune candidate) and the 42nd is a 40-day-old file that
  # proves the sweep still deletes past a locked one.
  for ($i = 1; $i -le 40; $i++) { New-FixtureFile $logsC ('c-new-{0:D3}.log' -f $i) $now.AddMinutes(-1 * $i) | Out-Null }
  $lockedFile = New-FixtureFile $logsC 'c-old-041.log' $now.AddDays(-30)
  New-FixtureFile $logsC 'c-old-042.log' $now.AddDays(-40) | Out-Null
  $lockedHandle = [IO.File]::Open($lockedFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)

  $before = Count-Files $fakeRoot
  Check 'fixture holds exactly 207 files before any run' ($before -eq 207) "count=$before"

  # ---- dry run (no -KeepNewest/-MinAgeDays: exercises the documented defaults) --------------------
  $dryOut = Invoke-Pruner @('-NoProfile', '-File', $Tool, '-Roots', $fakeRoot, '-Log', $logFile)
  $dryCode = $script:code
  Check 'dry run exits 0' ($dryCode -eq 0) "exit=$dryCode"
  Check 'dry run reports the default -KeepNewest 40' ([bool]($dryOut -match 'keepNewest=40'))
  Check 'dry run reports the default -MinAgeDays 14' ([bool]($dryOut -match 'minAgeDays=14'))
  $afterDry = Count-Files $fakeRoot
  Check 'dry run deletes nothing (file count unchanged)' ($afterDry -eq 207) "count=$afterDry"
  Check 'dry run leaves the oldest candidate on disk' (Test-Path -LiteralPath (Join-Path $logsA 'aged-101.log'))
  Check 'dry run leaves the repoB tail on disk' (Test-Path -LiteralPath (Join-Path $logsB 'b-045.log'))

  # ---- apply --------------------------------------------------------------------------------------
  $applyOut = Invoke-Pruner @('-NoProfile', '-File', $Tool, '-Roots', $fakeRoot, '-Log', $logFile, '-KeepNewest', '40', '-MinAgeDays', '14', '-Apply')
  $applyCode = $script:code
  Check 'apply run exits 0 (locked file skipped, not an error)' ($applyCode -eq 0) "exit=$applyCode"
  Check 'the locked file is still there (deletion was skipped silently)' (Test-Path -LiteralPath $lockedFile)

  Check 'newest file 1 of 40 kept' (Test-Path -LiteralPath (Join-Path $logsA 'newest-001.log'))
  Check 'the 40th newest file kept' (Test-Path -LiteralPath (Join-Path $logsA 'newest-040.log'))
  Check 'a 30-day-old file beyond position 40 deleted' (-not (Test-Path -LiteralPath (Join-Path $logsA 'aged-115.log')))
  Check 'the 30-day-old file directly after the kept set deleted' (-not (Test-Path -LiteralPath (Join-Path $logsA 'aged-101.log')))
  Check 'the 60-day-old file deleted' (-not (Test-Path -LiteralPath (Join-Path $logsA 'ancient-120.log')))
  Check 'a 1-day-old file at position 100 kept (age wins over newest-40)' (Test-Path -LiteralPath (Join-Path $logsA 'stale-100.log'))
  $countA = Count-Files $logsA
  Check 'repoA keeps exactly 100 of its 120 files' ($countA -eq 100) "count=$countA"

  Check 'repoB newest file kept (keep-newest rule, age cannot)' (Test-Path -LiteralPath (Join-Path $logsB 'b-001.log'))
  Check 'repoB 40th newest kept' (Test-Path -LiteralPath (Join-Path $logsB 'b-040.log'))
  Check 'repoB 41st newest deleted' (-not (Test-Path -LiteralPath (Join-Path $logsB 'b-041.log')))
  Check 'repoB oldest deleted' (-not (Test-Path -LiteralPath (Join-Path $logsB 'b-045.log')))
  $countB = Count-Files $logsB
  Check 'repoB keeps exactly 40 of its 45 files' ($countB -eq 40) "count=$countB"

  Check 'a fresh repoC file survives' (Test-Path -LiteralPath (Join-Path $logsC 'c-new-001.log'))
  Check 'the unlocked stale file next to the locked one was deleted' (-not (Test-Path -LiteralPath (Join-Path $logsC 'c-old-042.log')))
  $countAll = Count-Files $fakeRoot
  Check 'tree holds 181 files after apply (207 - 26 deletions)' ($countAll -eq 181) "count=$countAll"
  Check 'report totals match the fixture' ([bool]($applyOut -match 'totals: dirs=3 files=207 kept=180 deleted=26'))
  Check 'the skipped lock is counted in the report' ([bool]($applyOut -match 'locked=1'))
  Check 'the run was appended to the -Log file' (Test-Path -LiteralPath $logFile)
}
finally {
  if ($lockedHandle) { $lockedHandle.Dispose() }
  if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue }
  $cleanupOk = -not (Test-Path -LiteralPath $base)
}

Check 'the temp tree was removed at the end' $cleanupOk
Write-Output ''
Write-Output "RESULT pass=$pass fail=$fail"
if ($fail -gt 0) { exit 1 }
exit 0
