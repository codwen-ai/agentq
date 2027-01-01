# The cloud-queue report's classifiers (queue + placement, 2027-01-01), driven straight out of the
# production file - the same pattern as
# test-cloud-evidence.ps1: a rename, or a reference to the caller's script scope, fails here rather than
# passing against a copy. No bucket and no clock are needed: `now` and the spec body are parameters.
param([string]$Source = (Join-Path (Split-Path $PSScriptRoot) 'bin\cloud-queue-report.ps1'))
$ErrorActionPreference = 'Stop'
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { Write-Host "PASS $Name" } else { Write-Host "FAIL $Name - $Detail"; $script:fail++ }
}

$tok = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$tok, [ref]$errs)
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-QueueFinding' }, $true))
Check 'the classifier is defined in the report script' ($fns.Count -eq 1) "found $($fns.Count) in $Source"
if (-not $fns.Count) { Write-Host '1 FAILED'; exit 1 }
. ([scriptblock]::Create(($fns[0].Extent.Text)))

$now = [datetime]::Parse('2026-12-03T12:00:00Z')
$entry = 'ws/linear-a/queue/20261203-112227-b2fa34.json'

Check 'an unclaimed entry past the age is a finding' ((Get-QueueFinding $entry '{}' $now 30).State -eq 'unclaimed') ''
Check '... and it says the client may still be waiting' ((Get-QueueFinding $entry '{}' $now 30).Why -match 'may still be waiting') ''
Check 'a marked entry past the age is a finding too, named as unretired' ((Get-QueueFinding $entry '{"abandonedAt":"2026-12-03T11:30:00Z"}' $now 30).State -eq 'abandoned-but-unretired') ''
Check '... because no runner has been up since' ((Get-QueueFinding $entry '{"abandonedAt":"2026-12-03T11:30:00Z"}' $now 30).Why -match 'no runner has been up') ''
Check 'an entry inside the age window is NOT a finding' ($null -eq (Get-QueueFinding 'ws/linear-a/queue/20261203-115900-abcdef.json' '{}' $now 30)) ''
Check 'the age is computed from the id, in minutes' ((Get-QueueFinding $entry '{}' $now 30).AgeMin -eq 37.6) "got $((Get-QueueFinding $entry '{}' $now 30).AgeMin)"
Check 'the boundary is exclusive: exactly MinAge is a finding' ($null -ne (Get-QueueFinding 'ws/linear-a/queue/20261203-113000-abcdef.json' '{}' $now 30)) ''
Check 'a foreign object in the queue is reported, not skipped' ((Get-QueueFinding 'ws/linear-a/queue/lock.json' '{}' $now 30).State -eq 'unreadable') ''
Check 'an unreadable spec is treated as UNMARKED' ((Get-QueueFinding $entry 'not json' $now 30).State -eq 'unclaimed') ''
Check 'an empty spec body is treated as UNMARKED' ((Get-QueueFinding $entry '' $now 30).State -eq 'unclaimed') ''
Check 'a discarded (non-job) id is never turned into a finding with a bogus age' ((Get-QueueFinding 'ws/linear-a/queue/lock.json' '{}' $now 30).AgeMin -eq $null) ''

# ---- placement classifier (2027-01-01) ------------------------------------------------------------
# Same fixtures as the script's own SelfTest: cloud rows counted; local rows counted with the
# Windows-path rows, the non-eligible kinds and the out-of-window rows excluded; a broken line is
# skipped; warn only over the floor AND only while a member lane is LIVE (an asleep lane is not).
foreach ($n in 'Get-PlacementCounts', 'Get-PlacementWarnings') {
  $m = @($ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true))
  Check "the $n classifier is defined in the report script" ($m.Count -eq 1) "found $($m.Count)"
  if ($m.Count -eq 1) { . ([scriptblock]::Create($m[0].Extent.Text)) }
}
$pnow = [datetime]::Parse('2027-01-01T12:00:00Z')
$plines = @(
  '{"event":"placement","where":"cloud","repo":"alpha","resource":"build:alpha","ts":"2027-01-01T11:00:00Z"}',
  '{"event":"placement","where":"local","repo":"alpha","resource":"build:alpha","reason":"-Where local","ts":"2027-01-01T11:10:00Z"}',
  '{"event":"placement","where":"local","repo":"alpha","resource":"build:alpha","reason":"-Where local","ts":"2027-01-01T11:20:00Z"}',
  '{"event":"placement","where":"local","repo":"alpha","resource":"build:alpha","reason":"-Where local","ts":"2027-01-01T11:30:00Z"}',
  '{"event":"placement","where":"local","repo":"alpha","resource":"verify:alpha","reason":"command names a Windows path/executable, stays local","ts":"2027-01-01T11:40:00Z"}',
  '{"event":"placement","where":"local","repo":"alpha","resource":"commit:alpha","reason":"-Where local","ts":"2027-01-01T11:50:00Z"}',
  '{"event":"placement","where":"local","repo":"beta","resource":"build:beta","reason":"AGENTQ_WHERE=local","ts":"2026-12-30T11:00:00Z"}',
  '{"event":"placement","broken'
)
$pc = Get-PlacementCounts $plines $pnow 24 @('build', 'verify')
Check 'placement: cloud rows counted' ($pc.Cloud -eq 1) "got $($pc.Cloud)"
Check 'placement: local rows counted; Windows-path, non-eligible kinds and old rows excluded' ($pc.Local -eq 3) "got $($pc.Local)"
Check 'placement: the reason split is kept per repo' ([int]$pc.ByRepo['alpha'].Reasons['-Where local'] -eq 3) ''
$pw = Get-PlacementWarnings $pc @{ alpha = @('w1') } @{ w1 = $true } 3
Check 'placement: over-floor repo with a live lane warns once, naming lane + reasons' (@($pw).Count -eq 1 -and $pw[0].Repo -eq 'alpha' -and @($pw[0].Live) -contains 'w1' -and $pw[0].Reasons -match '3x -Where local') "got $(@($pw).Count)"
Check 'placement: an asleep lane (no live entry) is not a warning' (@(Get-PlacementWarnings $pc @{ alpha = @('w1') } @{} 3).Count -eq 0) ''
Check 'placement: below the floor is not a warning' (@(Get-PlacementWarnings $pc @{ alpha = @('w1') } @{ w1 = $true } 4).Count -eq 0) ''

if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL OK'; exit 0 }
