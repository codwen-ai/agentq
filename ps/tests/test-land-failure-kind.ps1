# WHAT a failed gate/cloud run MEANS (2026-11-30).
#
# WHY: the land pre-gate read EVERY non-zero exit as "the topic is red" and quarantined the branch for six
# hours - even when the gate had never judged the tree (a Linux pool answering 64 to a Windows-only wrapper,
# a queue timeout, an install that never happened). Measured over 7 days: 204 `land-topic-quarantined`
# events, and 1007 of 1062 `cloud-fail` journal rows carried an EMPTY `reason`, so neither the operator nor
# the gate could tell "the machine failed" from "the branch is broken" - two classes that need opposite
# responses (retry the machinery vs fix the branch). The classification is now pure and testable:
#   * Get-GateFailureKind  (agentq-v2.ps1)   - a pre-gate exit  -> 'red' | 'infra'
#   * Get-CloudFailReason  (agentq-cloud.ps1) - a cloud run's phases -> a sentence naming the class
# Part A drives the REAL text of the first, part B the REAL text of the second (both extracted, never
# re-implemented, fail-closed if the anchor is gone), part C pins the wiring so a refactor cannot silently
# drop the branch that consults the verdict.
# Mutations (env AQGK_MUTATE): 'nored' drops the members-wins rule, 'noinfra' drops the infra-code table,
# 'nocloud' empties the cloud sentence - each must make the suite go red.
param([string]$V2 = (Join-Path $PSScriptRoot '..\bin\agentq-v2.ps1'), [string]$Cloud = (Join-Path $PSScriptRoot '..\bin\agentq-cloud.ps1'))
$ErrorActionPreference = 'Stop'
$V2 = (Resolve-Path $V2).Path
$Cloud = (Resolve-Path $Cloud).Path
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function Get-FnText([string]$path, [string]$name) {
  $txt = [IO.File]::ReadAllText($path)
  $m = [regex]::Match($txt, "(?ms)^function $([regex]::Escape($name)).*?^}")
  if (-not $m.Success) { return $null }
  $m.Value
}

# ------------------------------------------------------------------ part A: Get-GateFailureKind (real text)
Write-Host '=== A) Get-GateFailureKind, exercised in the REAL function text ==='
$fnA = Get-FnText $V2 'Get-GateFailureKind'
Check 'A: Get-GateFailureKind is present in agentq-v2.ps1' ($null -ne $fnA)
if (-not $fnA) { Write-Host 'cannot continue'; exit 1 }
switch ($env:AQGK_MUTATE) {
  'nored' { $mid = $fnA -replace '\$members\.Count', '0'; if ($mid -ne $fnA) { $fnA = $mid } else { Write-Host 'mutation nored did not apply' -ForegroundColor Red; exit 1 } }
  'noinfra' { $mid = $fnA -replace '\$infraCodes\.ContainsKey\(\$ExitCode\)', '$false'; if ($mid -ne $fnA) { $fnA = $mid } else { Write-Host 'mutation noinfra did not apply' -ForegroundColor Red; exit 1 } }
}
Invoke-Expression $fnA
function K([int]$e, [int]$d, [string[]]$m, [string]$l = '') { Get-GateFailureKind -ExitCode $e -DurSec $d -FailedMembers $m -LogText $l }

$r = K 1 240 @('gate:platform', 'knip') ''
Check 'A: named members -> red' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
Check 'A: the red reason NAMES the members' ("$($r.why)" -match 'gate:platform') "$($r.why)"

$r = K 1 240 @() ''
Check 'A: exit 1 after 240s with no member -> red' ($r.kind -eq 'red') "got: $($r.kind)"
$r = K 1 3 @() ''
Check 'A: a PLAIN exit 1 stays red even in 3s (the fake gate fails fast on real content)' ($r.kind -eq 'red') "got: $($r.kind)"

foreach ($code in @(2, 3, 7, 64, 65, 124, 137)) {
  $r = K $code 600 @() ''
  Check "A: exit $code is infra at ANY duration" ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
}
$r = K 64 1 @() ''
Check 'A: exit 64 is infra in 1s too (the old rule only excused <=5s)' ($r.kind -eq 'infra') "got: $($r.kind)"
# F1/F3 (2026-12-25): 66 = the cloud run's evidence is incomplete (the runner's final log upload did not land: run
# 20261225-101415-437f97 returned exit 0 with its log cut inside build-perf). The gate never proved a verdict, so it
# is the machinery: a red verdict would quarantine a green topic for 6 h for a lost upload.
$r = K 66 190 @() "CLOUD-LAND-GATE: cloud evidence incomplete (no '[devcloud] exit' trailer) - re-run, this is not a failure of your change"
Check 'A: exit 66 (cloud evidence incomplete) is infra, never red' ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
# The patterns must NOT over-match: a log that merely mentions a timeout word is still a content verdict.
$r = K 1 240 @() 'the gate ran with -TimeoutMin 5 and then reported 2 failures'
Check 'A: a bare "TimeoutMin" mention does NOT become infra' ($r.kind -eq 'red') "got: $($r.kind)"

# A signature in the log discriminates when no member was named and the code looks like content.
$r = K 1 300 @() "Error: Cannot find module '@codai/config'"
Check 'A: a missing-module log -> infra, not red' ($r.kind -eq 'infra') "got: $($r.kind)"
$r = K 1 300 @() 'bash: line 1: ./run.sh: /bin/bash^M: bad interpreter'
Check 'A: a bad-interpreter log -> infra' ($r.kind -eq 'infra') "got: $($r.kind)"
# MEASURED 2026-12-16: a RED platform gate was reported to the fleet as `kind: infra` ("the runner could
# not start the command") because its 1 MB log mentioned `no such file or directory` somewhere inside the
# MEMBERS' own output. Two pins, both directions: the runner's own FAILED marker wins over any coincidental
# phrase, and the bare phrase alone is no longer evidence about the runner at all.
$r = K 1 66 @() "gate-run: 0.03s  gate:journal  pass`n`ngate-run: FAILED`n x gate:land: FAILED in the platform gate (pnpm gate:platform)`n`nsee: no such file or directory"
Check 'A: the platform gate RUN marker wins over a coincidental phrase -> red' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
$r = K 1 66 @() 'a member printed: no such file or directory while probing a missing fixture'
Check 'A: a bare "no such file or directory" alone is NOT infra' ($r.kind -eq 'red') "got: $($r.kind)"
# MEASURED 2026-12-19: agentq's own gate (run-all.ps1) named two red suites in its summary, yet a healthy
# suite's "timed out" elsewhere in the log made the verdict infra and the land re-ran the gate in the queue.
$raLog = "git net timeout exit=0 pass=21 fail=0`n  the push timed out as designed`nsession key     exit=1 pass=28 fail=3`nTOTAL sec=1272 suites=86 failed=2 skipped=0`nFAILED: session key, shared janitor"
$r = K 1 1272 @() $raLog
Check 'A: run-all''s FAILED summary wins over a coincidental "timed out" -> red' ($r.kind -eq 'red' -and $r.why -match 'session key, shared janitor') "got: $($r.kind) / $($r.why)"
$r = K 1 1272 @() "suite x exit=0`n  the push timed out as designed`nTOTAL sec=60 suites=3 failed=0 skipped=0"
Check 'A: no FAILED summary keeps the old reading (a "timed out" log stays infra)' ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
# MEASURED 2026-12-20 (codai land/devcloud-distributed-1220b): the gate ran 154 s and failed in build-perf,
# yet the verdict was infra because a PASSING test is named "... a bad interpreter probes to null".
$bpLog = "[gate:claude-marker] ok default test path resolves under the repo root; a bad interpreter probes to null (2.802347ms)`ngate-run: OK`n[devcloud:stderr]  x gate:land: FAILED in the build-perf artifact sizes - fix the violation above, do not weaken the gate.`nCLOUD-LAND-GATE: FAILED (remote exit 1) - see x.log"
$r = K 1 168 @() $bpLog
Check 'A: the gate''s own FAILED marker for ANY stage wins over a test name -> red' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
$r = K 1 168 @() '[gate:claude-marker] ok default test path resolves under the repo root; a bad interpreter probes to null (2.8ms)'
Check 'A: a test NAME that says "bad interpreter" is not an infra signature' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
$r = K 1 168 @() "all members pass`nCLOUD-LAND-GATE: FAILED (remote exit 1) - see x.log`nthe push timed out as designed"
Check 'A: CLOUD-LAND-GATE FAILED with remote exit 1 is a content verdict -> red' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
# MEASURED 2026-12-28 (brivio, GREEN's B0 pre-gate, tree 141e9f16ad): the gate ran 128 guards, printed
# `land-gate: 127/128 green in 291 s` and the `BRIVIO-CLOUD-GATE: FAILED (remote exit 1)` trailer - a real test failure -
# and the land called it infra ("a git network step failed") and went on to the in-lock gate. The pool's bundle-only
# checkout has no origin, so a PASSING QA guard's `git fetch --deepen=1000 origin ... || true` prints the two fatal lines
# below in EVERY brivio gate log: no red brivio pre-gate could quarantine its topic (4 that morning). A gate that printed
# its own verdict RAN: whatever it says is about the content, never the machine. The excerpt keeps the real line shapes
# (log lines 550, 1846-1847, 2182, 2185, 2189), including a passing test whose NAME quotes 'land-gate: N/N green'.
$bvNoise = "? judge: a pass needs BOTH the runner's exit 0 and the gate's own 'land-gate: N/N green' (2.117239ms)`nfatal: 'origin' does not appear to be a git repository`nfatal: Could not read from remote repository."
$bvLog = "land-gate: 121 CI guards + 6 gate-only guards, 8 at a time`n$bvNoise`n-- FAIL Infra guard self-tests`nland-gate: 127/128 green in 291 s; slowest: vitest 80s`n[devcloud] exit 1`nBRIVIO-CLOUD-GATE: FAILED (remote exit 1) - see x.log"
$r = K 1 300 @() $bvLog
Check 'A: brivio''s red verdict (127/128 green + its FAILED trailer) wins over the git-network lines -> red' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
$r = K 1 300 @() "$bvNoise`nland-gate: 127/128 green in 291 s; slowest: vitest 80s"
Check 'A: the land-gate N/M summary alone, N < M, is a content verdict -> red' ($r.kind -eq 'red' -and $r.why -match '127/128') "got: $($r.kind) / $($r.why)"
$r = K 1 300 @() "$bvNoise`nBRIVIO-CLOUD-GATE: FAILED (remote exit 1) - see x.log"
Check 'A: any <NAME>-GATE: FAILED (remote exit 1) trailer is a content verdict -> red' ($r.kind -eq 'red') "got: $($r.kind) / $($r.why)"
$r = K 1 40 @() $bvNoise
Check 'A: CONTROL the same git-network lines with NO verdict line stay infra' ($r.kind -eq 'infra' -and $r.why -match 'git network') "got: $($r.kind) / $($r.why)"
$r = K 1 300 @() "$bvNoise`nland-gate: 128/128 green in 291 s"
Check 'A: CONTROL an all-green summary (128/128) is no red verdict: the signature still decides (infra)' ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
$r = K 1 300 @() "$bvNoise`nBRIVIO-CLOUD-GATE: cloud evidence incomplete - re-run"
Check 'A: CONTROL a trailer that is not FAILED (remote exit 1) is no verdict (infra)' ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
# MEASURED 2026-12-20 (codai ws6-tracker-mm42): `git diff --check HEAD~1` exits 2 for the errors it lists.
$r = K 2 0 @() "plan/kodwen-multimodal-plan.csv:9: trailing whitespace.`n+2,MM-10c,recall latency`nplan/kodwen-multimodal-plan.csv:10: trailing whitespace."
Check 'A: git diff --check''s own list makes exit 2 a content verdict -> red' ($r.kind -eq 'red' -and $r.why -match 'diff --check') "got: $($r.kind) / $($r.why)"
$r = K 2 12 @() 'usage: gate [-x] <tree>'
Check 'A: any other exit 2 stays infra' ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
$r = K 1 300 @() "AssertionError: expected 3 to equal 4"
Check 'A: an assertion log -> red (a real test failure)' ($r.kind -eq 'red') "got: $($r.kind)"
$r = K 1 300 @('') ''
Check 'A: members WIN over an infra-looking exit code' ((K 64 600 @('gate:x') '').kind -eq 'red') "got: $((K 64 600 @('gate:x') '').kind)"
# A null/empty member list must not be read as "no members" by accident.
$r = K 1 240 $null ''
Check 'A: a $null member list still resolves to red on a plain exit 1' ($r.kind -eq 'red') "got: $($r.kind)"

# ------------------------------------------------------------------ part B: Get-CloudFailReason (real text)
Write-Host ''
Write-Host '=== B) Get-CloudFailReason, exercised in the REAL function text ==='
$fnB = Get-FnText $Cloud 'Get-CloudFailReason'
Check 'B: Get-CloudFailReason is present in agentq-cloud.ps1' ($null -ne $fnB)
if (-not $fnB) { Write-Host 'cannot continue'; exit 1 }
if ($env:AQGK_MUTATE -eq 'nocloud') { $mid = $fnB -replace 'return "the command ran', 'return ""; "the command ran'; $fnB = $mid }
Invoke-Expression $fnB

$ranPhases = [pscustomobject]@{ sync = 1; install = 8; run = 42 }
$s = Get-CloudFailReason -Exit 1 -Phases $ranPhases
Check 'B: a run phase > 0 -> "the command ran"' ($s -match 'command ran') "got: $s"
Check 'B: the sentence carries the exit code' ($s -match 'exited 1') "$s"
Check 'B: the sentence is never empty' ($s.Trim().Length -gt 0) "$s"

$noRun = [pscustomobject]@{ sync = 1; install = 12; run = 0 }
$s = Get-CloudFailReason -Exit 1 -Phases $noRun
Check 'B: run phase 0 -> "never reached the run phase" (the machine)' ($s -match 'never reached the run phase') "got: $s"
Check 'B: that sentence names the machine' ($s -match 'the machine, not the command') "$s"

foreach ($ph in @($null, ([pscustomobject]@{}))) {
  $s = Get-CloudFailReason -Exit 137 -Phases $ph
  Check "B: phases=$($ph -eq $null ? 'null' : 'empty') -> still a sentence, never empty" ($s.Trim().Length -gt 0) "got: '$s'"
  Check 'B: and it names the command never completing' ($s -match 'never reached the run phase') "$s"
}

# The runner reports TENTHS of a second (Math.round(ms / 100) / 10). The old '^\d+$' test read every such
# run - 48.1 s of a real command - as "never reached the run phase, the machine" (2026-12-19). Both shapes
# the client really sees: a number in a pscustomobject, and the phases parsed out of result.json.
$s = Get-CloudFailReason -Exit 1 -Phases ([pscustomobject]@{ sync = 0.4; install = 0; run = 48.1 })
Check 'B: a fractional run phase (48.1 s) -> "the command ran"' ($s -match 'command ran' -and $s -match 'run 48\.1s') "got: $s"
$s = Get-CloudFailReason -Exit 1 -Phases ('{"sync":0.4,"install":12.7,"run":0.3}' | ConvertFrom-Json)
Check 'B: phases parsed from result.json with a fractional run -> "the command ran"' ($s -match 'command ran' -and $s -match 'run 0\.3s') "got: $s"
$s = Get-CloudFailReason -Exit 1 -Phases ('{"sync":0.4,"install":0,"run":0.0}' | ConvertFrom-Json)
Check 'B: a run phase of 0.0 still reads as never ran' ($s -match 'never reached the run phase') "got: $s"
# mutation: the OLD integer-only test must fail the fractional case, or the case pins nothing
$oldB = $fnB.Replace('''^\d+(\.\d+)?$'' -and [double]$run', '''^\d+$'' -and [int]$run')
Check 'B: mutation (integer-only regex) applied' ($oldB -ne $fnB)
if ($oldB -ne $fnB) {
  Invoke-Expression $oldB
  Check 'B: mutant caught (48.1 s misread as never ran)' ((Get-CloudFailReason -Exit 1 -Phases ([pscustomobject]@{ run = 48.1 })) -match 'never reached the run phase')
  Invoke-Expression $fnB
}
# A refusal (the runner refused the checkout, or the client rejected a stale result) names itself.
$s = Get-CloudFailReason -Exit 65 -Phases ([pscustomobject]@{ sync = 1.2 }) -Refusal 'the runner refused the job: tree mismatch'
Check 'B: a refusal names the refusal and the exit' ($s -match 'tree mismatch' -and $s -match 'exit 65' -and $s -match 'never ran') "got: $s"

# ------------------------------------------------------------------ part C: the wiring is pinned
Write-Host ''
Write-Host '=== C) the call sites consult the verdict ==='
$v2txt = [IO.File]::ReadAllText($V2)
$cltxt = [IO.File]::ReadAllText($Cloud)
Check 'C: the pre-gate failure branch consults $gkind.kind' ($v2txt -match "if \(\`$gkind\.kind -eq 'infra'\)")
Check 'C: an infra pre-gate failure journals land-pregate-infra' ($v2txt -match "event = 'land-pregate-infra'")
Check 'C: an infra pre-gate failure does NOT quarantine (skips before Set-LandQuarantine)' (
  $v2txt -match "(?ms)kind -eq 'infra'\).*?PregateResult = 'skipped'\s*\r?\n\s*return.*?B\) Quarantine the topic")
Check 'C: the failure journal row carries the kind' ($v2txt -match "event = 'land-pregate-failed'.*?kind = \`$gkind\.kind")
Check 'C: the cloud row sets a reason on a fail' ($cltxt -match "if \(\`$ev -eq 'cloud-fail'\) \{ \`$j\.reason = Get-CloudFailReason")
Check 'C: the timeout row names the machine' ($cltxt -match "no result before the deadline.*the machine or the network, not the command")

# ------------------------------------------- part D: the IN-QUEUE gate failure (the second decision site)
Write-Host ''
Write-Host '=== D) the in-queue gate failure is classified, and infra never quarantines ==='
# The pre-gate is not the only place a gate verdict decides a topic's fate: the in-queue gate fails INSIDE
# the cap-1 land lock, where a wrong quarantine is the most expensive. A mutation that drops the guard must
# make this part go red.
$dTxt = $v2txt
if ($env:AQGK_MUTATE -eq 'nogueard') {
  $mid = $dTxt -replace "if \(\`$gkind\.kind -eq 'infra'\) \{\r?\n", "if (`$false) {`n"
  if ($mid -ne $dTxt) { $dTxt = $mid } else { Write-Host 'mutation nogueard did not apply' -ForegroundColor Red; exit 1 }
}
Check 'D: the in-queue failure also calls Get-GateFailureKind (on $gx)' ($dTxt -match 'Get-GateFailureKind -ExitCode \$gx')
Check 'D: the land-gate-failed row carries the kind' ($dTxt -match "event = 'land-gate-failed'.*?kind = \`$gkind\.kind")
Check 'D: an infra in-queue verdict journals land-gate-infra' ($dTxt -match "event = 'land-gate-infra'")
Check 'D: an infra in-queue verdict does NOT quarantine (guards the branch that calls Set-LandQuarantine)' (
  $dTxt -match "(?ms)if \(\`$gkind\.kind -eq 'infra'\) \{.*?\} elseif \(@\(\`$picked\)\.Count -eq 1\).*?Set-LandQuarantine")
Check 'D: the quarantine branch is an ELSEIF of the infra guard (they are mutually exclusive)' (
  $dTxt -match "\} elseif \(@\(\`$picked\)\.Count -eq 1\) \{")
Check 'D: nothing is pushed on an infra verdict either (the same failExit = 6 path)' (
  $dTxt -match "(?ms)kind -eq 'infra'\).*?failExit = 6; return")

# ----------------------------- part E: ADR 0037 item 1 - a LOST cloud member never judged the tree (d) + (e)
Write-Host ''
Write-Host '=== E) ADR 0037 item 1: a lost cloud member is infra, the gate re-runs once, the topic keeps its place ==='
# MEASURED 2026-12-27: GCE stopped ws-codai-b2 under land gate 20261227-143303-daa342; the client waited for the silence
# abort, the land read its exit 3 as "the gate never got its turn (timed out in the queue)" for a job that HAD been
# claimed, released land:codai and the topic re-queued at the TAIL (119 min of aging lost).
# (e) the texts: 67 is its own infra code, and an exit 3 whose client says the job WAS claimed is not a queue timeout.
$claimedLog = "gate-run: 41.2s gate:model-numbers pass`n[agentq-cloud] 20261227-103124-a76f8a no result: claimed=true host=ws-codai cause=stall quiet=2400s"
$unclaimedLine = '[agentq-cloud] 20261227-000000-aaaaaa no result: claimed=false host=- cause=deadline quiet=0s'
$r = K 67 140 @() '[agentq-cloud] 20261227-143303-daa342 no result: claimed=true host=ws-codai-b2 cause=member-lost quiet=50s'
Check 'E: exit 67 (member lost) is infra' ($r.kind -eq 'infra') "got: $($r.kind) / $($r.why)"
Check 'E: the 67 reason names the lost member, not the topic' ("$($r.why)" -match '(?i)member') "$($r.why)"
$r = K 3 2500 @() $claimedLog
Check 'E: a CLAIMED exit 3 is infra' ($r.kind -eq 'infra') "got: $($r.kind)"
Check 'E: a claimed exit 3 says the gate STARTED on its member and went silent (not a queue timeout)' (
  ("$($r.why)" -match 'started on ws-codai') -and ("$($r.why)" -match '40 min') -and ("$($r.why)" -notmatch 'never got its turn')) "$($r.why)"
$r = K 3 2500 @() $unclaimedLine
Check 'E: an UNCLAIMED exit 3 keeps "never got its turn"' ("$($r.why)" -match 'never got its turn') "$($r.why)"
$r = K 3 2500 @() ''
Check 'E: a bare exit 3 (no client line) keeps "never got its turn"' ("$($r.why)" -match 'never got its turn') "$($r.why)"
# (d) the re-run decision, from the REAL text
$fnE = Get-FnText $V2 'Test-GateMemberLost'
Check 'E: Test-GateMemberLost is present in agentq-v2.ps1' ($null -ne $fnE)
if ($fnE) {
  Invoke-Expression $fnE
  Check 'E: exit 67 -> member lost' ((Test-GateMemberLost 67 '') -eq $true)
  Check 'E: a claimed exit 3 (silence) -> member lost' ((Test-GateMemberLost 3 $claimedLog) -eq $true)
  Check 'E: an UNCLAIMED exit 3 -> NOT member lost (no member ran it)' ((Test-GateMemberLost 3 $unclaimedLine) -eq $false)
  Check 'E: a bare exit 3 -> NOT member lost' ((Test-GateMemberLost 3 '') -eq $false)
  Check 'E: exit 1 with a claimed line -> NOT member lost (a verdict came back)' ((Test-GateMemberLost 1 $claimedLog) -eq $false)
  Check 'E: exit 0 -> NOT member lost' ((Test-GateMemberLost 0 $claimedLog) -eq $false)
  Check 'E: the LAST client line wins (a lost member, then an unclaimed wait inside the same gate)' ((Test-GateMemberLost 3 ($claimedLog + "`n" + $unclaimedLine)) -eq $false)
}
# the wiring: the in-lock gate re-runs ONCE on a lost member, then hands the lock on with the ADR 0029 head marker
$fnM = Get-FnText $V2 'Set-LandRequeueHeadMarker'
Check 'E: Set-LandRequeueHeadMarker is present (the head marker for a lost member)' ($null -ne $fnM)
Check 'E: the head marker carries the FIRST queue time (rankFrom before created)' ($fnM -and $fnM -match 'rankFrom' -and $fnM -match "'created'")
Check 'E: the in-queue gate re-runs ONCE when its member was lost' ($dTxt -match '(?s)Test-GateMemberLost \$script:GateExit.*?land-gate-member-lost.*?memberRetried = \$true')
Check 'E: a re-run that is infra again writes the head marker (single-topic pick)' ($dTxt -match "(?s)memberRetried -and \`$gkind\.kind -eq 'infra'.*?Set-LandRequeueHeadMarker")
Check 'E: the head marker is consumed by Invoke-LandRequeueHead with its own reason' ($dTxt -match "(?s)function Invoke-LandRequeueHead.*?P \`$m 'reason'")

Write-Host ''
if ($fail) { Write-Host "TEARDOWN: $fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'OK: all land/cloud failure-kind assertions passed'
exit 0
