# Test double for run-build.ps1 in land gates (ADR 0003 W2-5 tests). Logs every gate call; a gate whose
# purpose names a 'blocker' topic waits while $env:FAKE_GATE_HOLD exists (max 2 min); a tree that
# contains bad.txt fails the gate.
param([string]$Root, [switch]$Wait, [int]$TimeoutMin, [string]$Purpose, [string]$Command)
Add-Content -LiteralPath $env:FAKE_GATE_LOG -Value $Purpose
# P1 (2026-12-25, test-land-gate-attest.ps1): the LANDER moves its own slot while its pre-gate runs - what b0b362b5 did in
# codai/task-5 at 15:34:25Z (`checkout` to a new branch at origin/main, 7 s after the pre-gate detached the slot onto its
# merge commit). FAKE_GATE_MOVE_FOR is a regex on the purpose; FAKE_GATE_MOVE_TO is '<new branch>@<start ref>'.
if ($env:FAKE_GATE_MOVE_FOR -and $Purpose -match $env:FAKE_GATE_MOVE_FOR -and "$env:FAKE_GATE_MOVE_TO" -match '^(.+)@(.+)$') {
  & git -C $Root checkout -q -B $Matches[1] $Matches[2] 2>$null
}
# The tree agentq SAYS this gate judges (AGENTQ_GATE_TREE, P1): "<purpose>|<tree>".
if ($env:FAKE_GATE_GATE_TREE_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_GATE_TREE_LOG -Value ("{0}|{1}" -f $Purpose, "$env:AGENTQ_GATE_TREE") }
# A runner that executed nothing: the FIRST call whose purpose matches FAKE_GATE_EXIT64_FOR answers 64 at once.
if ($env:FAKE_GATE_EXIT64_FOR -and $Purpose -match $env:FAKE_GATE_EXIT64_FOR) {
  $m64 = Join-Path (Split-Path -Parent $env:FAKE_GATE_LOG) 'fake-gate-64.done'
  if (-not (Test-Path -LiteralPath $m64)) { New-Item -ItemType File -Force -Path $m64 | Out-Null; exit 64 }
}
# Which tree the gate saw (land pre-gate tests): "<purpose>|<tree hash>|<root>".
if ($env:FAKE_GATE_TREE_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_TREE_LOG -Value ("{0}|{1}|{2}" -f $Purpose, "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim(), $Root) }
# Which placement the caller asked for, so a suite can prove a Windows-only gate wrapper is never
# cloud-placed (test-land-pregate.ps1, 2026-11-26): "<purpose>|<local|auto|cloud|>".
if ($env:FAKE_GATE_WHERE_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_WHERE_LOG -Value ("{0}|{1}" -f $Purpose, "$env:AGENTQ_WHERE") }
# What the gate COMMAND inherited from the land (test-land-share-lock, 2026-12-24): the in-lock gate's link and
# class are one-hop - recorded on its agentq ticket, never inherited by the command. "<purpose>|<for>|<class>".
if ($env:FAKE_GATE_ENV_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_ENV_LOG -Value ("{0}|{1}|{2}" -f $Purpose, "$env:AGENTQ_GATE_FOR", "$env:AGENTQ_GATE_CLASS") }
$i = 0
while ($Purpose -match 'blocker' -and $env:FAKE_GATE_HOLD -and (Test-Path -LiteralPath $env:FAKE_GATE_HOLD) -and $i -lt 240) { Start-Sleep -Milliseconds 500; $i++ }
# ADR 0038 D1 stage 1 (test-land-pregate.ps1 case 10, 2027-01-01): ANOTHER land moves origin/<onto> while this gate runs,
# so the verdict this gate writes is stale by the time the land takes its lock. FAKE_GATE_ADVANCE_FOR is a regex on the
# purpose; FAKE_GATE_ADVANCE_CLONE a clone of the fixture origin whose FAKE_GATE_ADVANCE_ONTO (default dev) gets one new
# commit per matching call, at most FAKE_GATE_ADVANCE_TIMES (default 1) times (counted in <clone>.count).
if ($env:FAKE_GATE_ADVANCE_FOR -and $env:FAKE_GATE_ADVANCE_CLONE -and $Purpose -match $env:FAKE_GATE_ADVANCE_FOR) {
  $advClone = $env:FAKE_GATE_ADVANCE_CLONE
  $advCount = "$advClone.count"
  $advN = if (Test-Path -LiteralPath $advCount) { [int]("$(Get-Content -LiteralPath $advCount -Raw)".Trim()) } else { 0 }
  $advMax = if ("$env:FAKE_GATE_ADVANCE_TIMES" -match '^\d+$') { [int]$env:FAKE_GATE_ADVANCE_TIMES } else { 1 }
  if ($advN -lt $advMax) {
    $advOnto = if ($env:FAKE_GATE_ADVANCE_ONTO) { $env:FAKE_GATE_ADVANCE_ONTO } else { 'dev' }
    $advN++
    & git -C $advClone fetch -q origin 2>$null
    & git -C $advClone checkout -q -B $advOnto "origin/$advOnto" 2>$null
    Set-Content -LiteralPath (Join-Path $advClone "advance-$advN.txt") -Value "another land $advN $([guid]::NewGuid().ToString('N'))"
    & git -C $advClone add "advance-$advN.txt" 2>$null
    & git -C $advClone -c user.name=t -c user.email=t@t commit -qm "another land $advN" 2>$null
    & git -C $advClone push -q origin $advOnto 2>$null
    Set-Content -LiteralPath $advCount -Value "$advN"
  }
}
# 72 (test-land-gate-attest G12): a gc `reflog expire` rewrites the gated slot's HEAD reflog while the gate runs - the OLDEST
# entry is dropped, HEAD does not move. FAKE_GATE_REFLOG_DROP_FOR is a regex on the purpose.
if ($env:FAKE_GATE_REFLOG_DROP_FOR -and $Purpose -match $env:FAKE_GATE_REFLOG_DROP_FOR) {
  $rn = @(& git -C $Root log -g --format=%H HEAD 2>$null).Count
  if ($rn -ge 2) { & git -C $Root reflog delete "HEAD@{$($rn - 1)}" 2>$null }
}
# 72 (G12b, the control): the slot is moved and moved BACK while the gate runs - same HEAD and tree, only the reflog shows it.
if ($env:FAKE_GATE_BOUNCE_FOR -and $Purpose -match $env:FAKE_GATE_BOUNCE_FOR) {
  $h0 = "$(& git -C $Root rev-parse HEAD 2>$null)".Trim()
  & git -C $Root checkout -q --detach 'HEAD^' 2>$null
  & git -C $Root checkout -q --detach $h0 2>$null
}
# A CLOUD gate's evidence (P1): FAKE_GATE_ATTEST=1 writes the log run-build would, under <Root>\.copilot-tmp\build-logs,
# with the cloud client's `[agentq-cloud] queued <id>` line and the runner's `[devcloud] attest ... tree <T>` line for the
# tree this gate actually saw. FAKE_GATE_ATTEST_TREE (for purposes matching FAKE_GATE_ATTEST_FOR, or every call when
# that is unset) attests another tree instead: a cloud run that judged something else.
$bad = Test-Path -LiteralPath (Join-Path $Root 'bad.txt')
if ($env:FAKE_GATE_ATTEST -eq '1') {
  $aSha = "$(git -C $Root rev-parse HEAD 2>$null)".Trim(); $aTree = "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if ($env:FAKE_GATE_ATTEST_TREE -and (-not $env:FAKE_GATE_ATTEST_FOR -or $Purpose -match $env:FAKE_GATE_ATTEST_FOR)) { $aTree = $env:FAKE_GATE_ATTEST_TREE }
  $ld = Join-Path $Root '.copilot-tmp\build-logs'
  New-Item -ItemType Directory -Force -Path $ld | Out-Null
  $jid = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
  $body = @(
    "=== $Command", "=== cwd $Root", "=== session $env:AGENTQ_SESSION  started $(Get-Date -Format o)", '',
    "[agentq-cloud] queued $jid on ws-fake (fake/zone) in 0.1s: $Command", '',
    "[devcloud] attest sha $aSha delta e3b0c44298fc tree $aTree (0.1s)",
    "$(if ($bad) { 'gate: FAILED' } else { 'gate: passed' })", '', "[devcloud] exit $(if ($bad) { 1 } else { 0 })"
  )
  [IO.File]::WriteAllLines((Join-Path $ld "$jid-fake-gate.log"), [string[]]$body)
}
# An own-tree REUSE (codai scripts/ops/cloud-land-gate.ps1 L367-431): FAKE_GATE_REUSE=<tree> writes the log that gate leaves
# when it skipped its cloud run because <tree>, the land's OWN tree, already had a fresh verdict - no cloud job, no attest.
if ($env:FAKE_GATE_REUSE) {
  $ld = Join-Path $Root '.copilot-tmp\build-logs'
  New-Item -ItemType Directory -Force -Path $ld | Out-Null
  $rid = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
  $gt = "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  $body = @(
    "=== $Command", "=== cwd $Root", "=== session $env:AGENTQ_SESSION  started $(Get-Date -Format o)", '',
    "=== land-gate trees: land's OWN tree = $env:FAKE_GATE_REUSE ; rebased gate tree (HEAD^{tree}) = $gt",
    "=== gate-verdict reuse: the land's own tree $env:FAKE_GATE_REUSE already has a fresh verdict ('$Command' passed 2026-12-26T16:00:00.000Z, cloud-land-gate, 1.2 h ago) - the rebased tree moved with main ($gt), the land's own content did not; skipping the ~212 s cloud run",
    "CLOUD-LAND-GATE: PASS (reused a green verdict for the land's own tree - no cloud run)"
  )
  [IO.File]::WriteAllLines((Join-Path $ld "$rid-fake-gate.log"), [string[]]$body)
}
# A gate that leaves a DETACHED grandchild behind (W1 review, AGENTQ r3 2026-12-28): for purposes matching
# FAKE_GATE_SPAWN_FOR it starts a 10-min sleeper and does not wait for it, recording "<pid>|<start utc>" in
# FAKE_GATE_SPAWN_FILE. A gate tree in a kill-on-close job object loses the sleeper when the job is closed.
if ($env:FAKE_GATE_SPAWN_FOR -and $env:FAKE_GATE_SPAWN_FILE -and $Purpose -match $env:FAKE_GATE_SPAWN_FOR) {
  $gc = Start-Process -FilePath ([Environment]::ProcessPath) -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 600' -WindowStyle Hidden -PassThru
  Add-Content -LiteralPath $env:FAKE_GATE_SPAWN_FILE -Value ("{0}|{1}" -f $gc.Id, $gc.StartTime.ToUniversalTime().ToString('o'))
}
if ($bad) { exit 1 }
# A PASSING gate records its verdict for the exact tree it judged, as codai's cloud gate wrapper does since 67b9d97d
# (scripts/ci/cloud-gate-verdict.mjs): an empty file named after HEAD^{tree} in $env:FAKE_GATE_VERDICT_DIR (B5' tests,
# test-land-batch-faults.ps1 E5-E7). Opt-in: unset, nothing is recorded.
if ($env:FAKE_GATE_VERDICT_DIR) {
  $vt = "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if ($vt) { New-Item -ItemType Directory -Force $env:FAKE_GATE_VERDICT_DIR | Out-Null; [IO.File]::WriteAllText((Join-Path $env:FAKE_GATE_VERDICT_DIR $vt), '') }
}
exit 0
