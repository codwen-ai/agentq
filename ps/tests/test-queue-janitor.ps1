# Suite: queue-janitor liveness and reserved members (ticket 73(f), 2026-12-28)
# The janitor drains the queue of a DEAD member onto the live members of its stem. It used to judge liveness by the
# shared heartbeat alone, but the runner refreshes only `ws/<name>/busy` while a job runs: at 17:45:47Z it called
# brivio-b2 dead in the middle of a job and MOVED 0f53bf onto brivio-b1, a member reserved for land gates, where it
# died at checkout (exit 128). The rules are pure functions extracted from the real script (the house pattern).
[CmdletBinding()]
param([string]$Source = '')
$ErrorActionPreference = 'Stop'
# Both layouts, as test-devcloud-autoscale.ps1: the repo keeps ps\tests + ps\devcloud; the installed tree flattens
# both into bin\ beside the suite (install.ps1 maps tests\X and devcloud\X -> bin\X).
if (-not $Source) {
  $Source = Join-Path $PSScriptRoot 'queue-janitor.ps1'
  if (-not (Test-Path -LiteralPath $Source)) { $Source = Join-Path (Split-Path -Parent $PSScriptRoot) 'devcloud\queue-janitor.ps1' }
}
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { Write-Host "PASS $Name" } else { $script:fail++; Write-Host "FAIL $Name  $Detail" }
}
if (-not (Test-Path -LiteralPath $Source)) { Write-Host "FAIL janitor script not found: $Source"; exit 2 }
$src = Get-Content -LiteralPath $Source -Raw
$tok = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput($src, [ref]$tok, [ref]$errs)
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -match '^(Get-JanitorTime|Test-JanitorAlive|Test-JanitorSkip)$' }, $true))
Check 'the liveness and skip rules are functions in queue-janitor.ps1' ($fns.Count -eq 3) "found $($fns.Count)"
if ($fns.Count) { . ([scriptblock]::Create((($fns | ForEach-Object { $_.Extent.Text }) -join "`n"))) }

$now = [DateTime]::Parse('2026-12-28T17:45:47Z').ToUniversalTime()
function J([hashtable]$h) { $h | ConvertTo-Json -Compress }
$hbOld = J @{ at = '2026-12-28T17:32:58Z'; state = 'busy' }
$hbNew = J @{ at = '2026-12-28T17:44:00Z'; state = 'idle' }
$busyLive = J @{ job = '20261228-170721-7c9afe'; at = '2026-12-28T17:44:58Z'; until = '2026-12-28T17:47:58Z' }
$busyGone = J @{ job = '20261228-170721-7c9afe'; at = '2026-12-28T17:30:00Z'; until = '2026-12-28T17:33:00Z' }

Check 'a fresh heartbeat is alive' (Test-JanitorAlive -Heartbeat $hbNew -Busy '' -Now $now -AliveWithinMin 10) ''
Check 'a stale heartbeat with no busy marker is dead' (-not (Test-JanitorAlive -Heartbeat $hbOld -Busy '' -Now $now -AliveWithinMin 10)) ''
Check 'a stale heartbeat with a LIVE busy marker is alive (b2 at 17:45:47Z)' (Test-JanitorAlive -Heartbeat $hbOld -Busy $busyLive -Now $now -AliveWithinMin 10) ''
Check 'an expired busy marker does not keep a member alive' (-not (Test-JanitorAlive -Heartbeat $hbOld -Busy $busyGone -Now $now -AliveWithinMin 10)) ''
Check 'a busy marker without until is live for at + timeoutSec' (Test-JanitorAlive -Heartbeat $hbOld -Busy (J @{ job = 'x'; at = '2026-12-28T17:20:00Z'; timeoutSec = 3600 }) -Now $now -AliveWithinMin 10) ''
Check 'at + timeoutSec in the past is not live' (-not (Test-JanitorAlive -Heartbeat $hbOld -Busy (J @{ job = 'x'; at = '2026-12-28T15:00:00Z'; timeoutSec = 3600 }) -Now $now -AliveWithinMin 10)) ''
Check 'gcloud error text (a missing object) is no evidence of life' (-not (Test-JanitorAlive -Heartbeat 'ERROR: (gcloud.storage.cat) The following URLs matched no objects' -Busy 'ERROR: (gcloud.storage.cat) no objects' -Now $now -AliveWithinMin 10)) ''

Check 'a listed member is skipped' (Test-JanitorSkip -Name 'brivio-b1' -List @('brivio-b1')) ''
Check 'its siblings are not' ((-not (Test-JanitorSkip -Name 'brivio-b2' -List @('brivio-b1'))) -and (-not (Test-JanitorSkip -Name 'brivio' -List @('brivio-b1')))) ''
Check 'a listed stem covers every member' ((Test-JanitorSkip -Name 'brivio-b2' -List @('brivio')) -and (Test-JanitorSkip -Name 'brivio' -List @('brivio'))) ''
Check 'a name prefix is not a stem' (-not (Test-JanitorSkip -Name 'brivio2' -List @('brivio'))) ''
Check 'an empty or absent list skips nothing' ((-not (Test-JanitorSkip -Name 'brivio-b1' -List @())) -and (-not (Test-JanitorSkip -Name 'brivio-b1' -List $null))) ''

# --- the wiring a pure extract cannot see ---
Check 'liveness reads the busy marker next to the heartbeat' ($src.Contains('ws/$name/busy') -and $src.Contains('Test-JanitorAlive -Heartbeat $hb -Busy $busyRaw')) 'not wired'
Check 'a skipped member is never a destination' ($src -match '(?s)\$aList = @\(\$alive\.Keys \| Where-Object \{ \$alive\[\$_\] -and -not \(Test-JanitorSkip') 'destinations not filtered'
Check 'a skipped member is never drained' ($src -match '(?s)\$dList = @\(\$alive\.Keys \| Where-Object \{ -not \$alive\[\$_\] .*?-and -not \(Test-JanitorSkip') 'sources not filtered'
Check 'the skip list is config cloudJanitorSkip' ($src.Contains("cloudJanitorSkip")) ''

if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
