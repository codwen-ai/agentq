# CS-56 (2026-11-19): `agentq land` installs the merged lockfile in the LAND slot before the gate.
# Without it a land that changes a lockfile pushes a tree whose node_modules are stale; only the
# pre-push typecheck notices, with type errors that look like code errors (brivio 2026-11-18/19:
# stripe 23.0.0 in the land slot vs 23.1.0 in the branch -> TS2322 on the ApiVersion literal, while the
# land gate ran 103/103 green because it does not typecheck).
# Isolated in %TEMP%; a fake `pnpm` on PATH records the cwd and argv it is called with.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqli-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_BATCH = '0'
$env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_SESSION = 'test-li'
$env:AGENTQ_RUN_BUILD = Join-Path $PSScriptRoot 'fake-gate.ps1'
# The suite takes 13 task slots and returns none. The task-slot budget is derived from the slot volume's REAL free disk
# (Get-TaskSlotBudget): on a hosted runner (D: 24.7 GB free) it is floor+1 = 11, so case 14's lease waited the lease's
# 60-min default (CI 52066688208: slot-admission-denied budget 11 held 11). Pin it, as the slot suites do.
$env:AGENTQ_TEST_SLOT_BUDGET = '1000,1000'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null

# A fake pnpm earlier on PATH: records "<cwd> :: <argv>" per call. Exits 0, or 7 when FAKE_PNPM_FAIL=1, or - when
# FAKE_PNPM_448=1 - prints pnpm's own bootstrap failure under Windows RedirectionGuard and exits 1 (EB3, 2026-12-25).
$fakebin = Join-Path $tmp 'fakebin'; New-Item -ItemType Directory -Force $fakebin | Out-Null
$env:FAKE_PNPM_LOG = Join-Path $tmp 'pnpm.log'
$cmd = @('@echo off', 'echo %CD% :: %*>>"%FAKE_PNPM_LOG%"', 'if "%FAKE_PNPM_448%"=="1" goto blocked', 'if "%FAKE_PNPM_FAIL%"=="1" exit /b 7', 'exit /b 0',
  ':blocked', 'echo ERR_PNPM_PACKAGE_MANAGER_INSPECT_OPTIONAL_DEPENDENCY Failed to inspect optional dependency: The path cannot be traversed because it contains an untrusted mount point. ^(os error 448^) 1>&2', 'exit /b 1')
[IO.File]::WriteAllLines((Join-Path $fakebin 'pnpm.cmd'), $cmd)
$env:PATH = "$fakebin;$env:PATH"
Remove-Item Env:FAKE_PNPM_FAIL, Env:FAKE_PNPM_448, Env:FAKE_GATE_ATTEST -ErrorAction SilentlyContinue

$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name  $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Journal { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json }) }
function Ev([string]$name) { @(Journal | Where-Object { $_.event -eq $name }) }
function PnpmCalls { if (Test-Path $env:FAKE_PNPM_LOG) { @(Get-Content $env:FAKE_PNPM_LOG | Where-Object { $_ -match 'install' }) } else { @() } }
function Remote([string]$f) { git -C $repo fetch -q origin 2>$null; (git -C $repo show "origin/dev:$f" 2>$null) -join '' }
function Tip { (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0] }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config core.autocrlf false
Set-Content (Join-Path $repo 'pnpm-lock.yaml') 'lockfileVersion: 9'
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$repoName = Split-Path -Leaf $repo
$cfg = Join-Path $tmp 'cfg.json'
# -Declared: config landInstallInGate.<repo> = true (F3: the repo's gate installs the exact lockfile itself)
# -ExactTree: config landExactTree.<repo> = codai's list (docs/**, plan/**, root *.md may be credited on an own-tree verdict)
# -Lane: config landOwnTreeLane.<repo> = true (ADR 0038 L3a: the holder credits such a land on its own tree's cloud verdict)
function Set-Cfg([switch]$Declared, [switch]$ExactTree, [switch]$Lane) {
  $extra = if ($Declared) { ",`"landInstallInGate`":{`"$repoName`":true}" } else { '' }
  if ($ExactTree) { $extra += ",`"landExactTree`":{`"$repoName`":[`"docs/**`",`"plan/**`",`"*.md`"]}" }
  if ($Lane) { $extra += ",`"landOwnTreeLane`":{`"$repoName`":true}" }
  "{`"taskSlotsPerRepo`":20,`"taskSlotsMachine`":22,`"minFreeCommitGB`":0,`"landGate`":{`"$repoName`":`"pnpm land:gate`"}$extra}" | Set-Content $cfg
}
Set-Cfg
$env:AGENTQ_CONFIG = $cfg
# F3 (ADR 0024 section 2): the land slot's install stamp, {lockfiles: {path: blob}, at, session, cmd}, or $null
function Stamp {
  $ls = Join-Path $env:CODAI_WT_ROOT "$repoName\land"
  if (-not (Test-Path $ls)) { return $null }
  $rel = "$(git -C $ls rev-parse --git-path agentq-deps.json 2>$null)".Trim()
  $f = if ([IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $ls $rel }
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable
}
function StampBlob { $s = Stamp; if ($s -and $s['lockfiles']) { "$($s['lockfiles']['pnpm-lock.yaml'])" } else { '' } }
function MainBlob { git -C $repo fetch -q origin 2>$null; "$(git -C $repo rev-parse 'origin/dev:pnpm-lock.yaml' 2>$null)".Trim() }
# The green ledger agentq and codai's scripts/ci/green-ledger.mjs share: <AGENTQ_HOME>/green/<repo>.json, keyed by
# "<tree>|<first 12 hex of sha1(gate command)>" (Get-GateKey). `where` says who recorded the verdict.
function Set-Green([string]$tree, [string]$where, [string]$gate = 'pnpm land:gate') {
  $f = Join-Path $env:AGENTQ_HOME "green\$repoName.json"
  $j = if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
  $h = [BitConverter]::ToString([Security.Cryptography.SHA1]::HashData([Text.Encoding]::UTF8.GetBytes($gate))).Replace('-', '').Substring(0, 12).ToLowerInvariant()
  $j["$tree|$h"] = [ordered]@{ at = [DateTime]::UtcNow.ToString('o'); sec = 200; where = $where; by = 'test'; gate = $gate }
  New-Item -ItemType Directory -Force (Split-Path $f) | Out-Null
  [IO.File]::WriteAllText($f, ($j | ConvertTo-Json -Depth 5))
}
function TreeOf($l) { "$(git -C $l.path rev-parse 'HEAD^{tree}')".Trim() }
# ADR 0038 L3a: the land's OWN tree (codai scripts/ci/green-ledger.mjs landOwnTree), built here independently of agentq:
# a throwaway index holding exactly these paths with their HEAD blobs, and nothing else.
function OwnTree($l, [string[]]$paths) {
  $idx = Join-Path $tmp ("own-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.index')
  $env:GIT_INDEX_FILE = $idx
  try {
    foreach ($p in $paths) { git -C $l.path update-index --add --cacheinfo "100644,$("$(git -C $l.path rev-parse "HEAD:$p")".Trim()),$p" }
    "$(git -C $l.path write-tree)".Trim()
  } finally { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $idx -Force -ErrorAction SilentlyContinue }
}
function GKey([string]$tree, [string]$gate = 'pnpm land:gate') { "$tree|" + [BitConverter]::ToString([Security.Cryptography.SHA1]::HashData([Text.Encoding]::UTF8.GetBytes($gate))).Replace('-', '').Substring(0, 12).ToLowerInvariant() }
function Green { $f = Join-Path $env:AGENTQ_HOME "green\$repoName.json"; if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable } else { @{} } }
# How many times the (fake) gate ran for a topic: fake-gate.ps1 appends each call's purpose to FAKE_GATE_LOG.
function GateRuns([string]$b) { if (Test-Path -LiteralPath $env:FAKE_GATE_LOG) { @(Get-Content -LiteralPath $env:FAKE_GATE_LOG | Where-Object { $_ -match "\b$b\b" }).Count } else { 0 } }

function Slot([string]$branch) {
  Push-Location $repo
  # One session per slot: the suite models DIFFERENT agents leasing (ADR 0012 refuses a second plain
  # task lease from the same session in one repo), so each lease gets its own session id.
  $prev = $env:AGENTQ_SESSION
  try {
    $env:AGENTQ_SESSION = "li-$branch"
    # -TimeoutMin 2: no slot frees in this fixture, so a refused lease fails the suite now instead of waiting 60 min
    $o = AQ lease -Purpose "work $branch" -Branch $branch -Ref origin/dev -Json -TimeoutMin 2
  } finally { $env:AGENTQ_SESSION = $prev; Pop-Location }
  $l = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  if (-not $l) { throw "lease for $branch refused (exit $code): $o" }
  git -C $l.path config core.autocrlf false
  $l
}
function Commit($l, [hashtable]$files, [string]$branch) {
  foreach ($k in $files.Keys) { $fp = Join-Path $l.path $k; New-Item -ItemType Directory -Force (Split-Path $fp) | Out-Null; Set-Content $fp $files[$k] }
  git -C $l.path add -A; git -C $l.path commit -qm "topic $branch"
  git -C $l.path push -q origin $branch 2>$null
}
function LandFrom([string]$dir, [string[]]$more) { Push-Location $dir; try { AQ @(@('land', '-Onto', 'dev', '-TimeoutMin', '5') + $more) } finally { Pop-Location } }

try {
  # 1. a topic that changes pnpm-lock.yaml: the land installs the merged lockfile IN THE LAND SLOT
  $l1 = Slot 'i1'; Commit $l1 @{ 'i1.txt' = 'i1'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# bumped" } 'i1'
  $o = LandFrom $l1.path @('-Branch', 'i1', '-Purpose', 'land i1')
  Check '1 land exits 0 and lands' ($code -eq 0 -and (Remote 'i1.txt') -eq 'i1') $o
  $calls = PnpmCalls
  Check '1 pnpm install --frozen-lockfile --prefer-offline was run' (@($calls | Where-Object { $_ -match 'install --frozen-lockfile --prefer-offline' }).Count -ge 1) ($calls -join ' ~ ')
  Check '1 it ran in the LAND slot, not the task slot' (@($calls | Where-Object { $_ -match '\\land :: install' }).Count -ge 1) ($calls -join ' ~ ')
  Check '1 journal land-install + land-install-ok' (@(Ev 'land-install').Count -eq 1 -and @(Ev 'land-install-ok').Count -eq 1)
  Check '1 the slot is back on its branch' ((git -C $l1.path symbolic-ref --short HEAD) -eq 'i1')

  # 2. a topic that changes no lockfile: no install at all (zero cost)
  $calls0 = @(PnpmCalls).Count
  $l2 = Slot 'i2'; Commit $l2 @{ 'i2.txt' = 'i2' } 'i2'
  $o = LandFrom $l2.path @('-Branch', 'i2', '-Purpose', 'land i2')
  Check '2 lands' ($code -eq 0 -and (Remote 'i2.txt') -eq 'i2') $o
  Check '2 no install when the lockfile did not change' (@(PnpmCalls).Count -eq $calls0 -and @(Ev 'land-install').Count -eq 1) ("$(@(PnpmCalls).Count) vs $calls0")

  # 3. an install that FAILS aborts the land (exit 10) and pushes nothing
  $before = Tip
  $l3 = Slot 'i3'; Commit $l3 @{ 'i3.txt' = 'i3'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# fail" } 'i3'
  $env:FAKE_PNPM_FAIL = '1'
  $o = LandFrom $l3.path @('-Branch', 'i3', '-Purpose', 'land i3')
  Check '3 a failing install -> exit 10' ($code -eq 10) "$code :: $o"
  Check '3 nothing pushed' ((Tip) -eq $before)
  Check '3 journal land-install-failed, no land-install-ok' (@(Ev 'land-install-failed').Count -ge 1 -and @(Ev 'land-install-ok').Count -eq 1)
  Remove-Item Env:FAKE_PNPM_FAIL -ErrorAction SilentlyContinue

  # 4. AGENTQ_NO_LAND_INSTALL=1 opts out (and the land still works)
  $env:AGENTQ_NO_LAND_INSTALL = '1'
  $l4 = Slot 'i4'; Commit $l4 @{ 'i4.txt' = 'i4'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# optout" } 'i4'
  $n = @(PnpmCalls).Count
  $ni = @(Ev 'land-install').Count
  $stamp4 = StampBlob
  $o = LandFrom $l4.path @('-Branch', 'i4', '-Purpose', 'land i4')
  Check '4 lands with the escape hatch' ($code -eq 0 -and (Remote 'i4.txt') -eq 'i4') $o
  Check '4 no install with AGENTQ_NO_LAND_INSTALL=1' (@(PnpmCalls).Count -eq $n -and @(Ev 'land-install').Count -eq $ni) "$(@(PnpmCalls).Count)/$n installs, $(@(Ev 'land-install').Count)/$ni journal"
  Check '4 F3: the opt-out leaves the install stamp STALE (it still names the last installed lockfile)' ($stamp4 -and (StampBlob) -eq $stamp4 -and (StampBlob) -ne (MainBlob)) "stamp before=$stamp4 after=$(StampBlob) main=$(MainBlob)"
  Remove-Item Env:AGENTQ_NO_LAND_INSTALL -ErrorAction SilentlyContinue

  # ---- F3 (2026-12-25, coordinator ba444d3f; ADR 0024 section 2): install on a STAMP, not on the topic's diff ----
  # 5. the stamp is stale (4's opt-out): a topic that changes NO lockfile still gets the install - the lag is fixed
  #    whatever caused it - and the stamp then names main's lockfile
  $n5 = @(PnpmCalls).Count
  $l5 = Slot 'i5'; Commit $l5 @{ 'i5.txt' = 'i5' } 'i5'
  $o = LandFrom $l5.path @('-Branch', 'i5', '-Purpose', 'land i5')
  Check '5 lands' ($code -eq 0 -and (Remote 'i5.txt') -eq 'i5') $o
  Check '5 a stale stamp installs although the topic changed no lockfile' (@(PnpmCalls).Count -eq $n5 + 1) "$(@(PnpmCalls).Count) vs $n5"
  Check '5 the stamp now names the installed lockfile' ((StampBlob) -and (StampBlob) -eq (MainBlob)) "stamp=$(StampBlob) main=$(MainBlob)"

  # 6. a fresh stamp: no install
  $n6 = @(PnpmCalls).Count
  $l6 = Slot 'i6'; Commit $l6 @{ 'i6.txt' = 'i6' } 'i6'
  $o = LandFrom $l6.path @('-Branch', 'i6', '-Purpose', 'land i6')
  Check '6 lands with no install (the stamp matches)' ($code -eq 0 -and (Remote 'i6.txt') -eq 'i6' -and @(PnpmCalls).Count -eq $n6) "$code installs $(@(PnpmCalls).Count) vs $n6 :: $o"

  # 7. pnpm cannot START here (os error 448), the repo DECLARES landInstallInGate, and the gate ran in the cloud and
  #    attested the exact tree: the land proceeds, journalled, and the stamp is NOT advanced (the next unrestricted
  #    land resyncs)
  Set-Cfg -Declared
  $env:FAKE_PNPM_448 = '1'; $env:FAKE_GATE_ATTEST = '1'
  $stamp7 = StampBlob
  $l7 = Slot 'i7'; Commit $l7 @{ 'i7.txt' = 'i7'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# blocked" } 'i7'
  $o = LandFrom $l7.path @('-Branch', 'i7', '-Purpose', 'land i7')
  Check '7 448 + declared + a cloud-attested gate -> lands' ($code -eq 0 -and (Remote 'i7.txt') -eq 'i7') "$code :: $o"
  Check '7 journal land-install-envblocked' (@(Ev 'land-install-envblocked').Count -eq 1) "events=$(@(Ev 'land-install-envblocked').Count)"
  Check '7 the stamp is NOT advanced' ((StampBlob) -eq $stamp7 -and (StampBlob) -ne (MainBlob)) "stamp before=$stamp7 after=$(StampBlob) main=$(MainBlob)"
  Remove-Item Env:FAKE_GATE_ATTEST -ErrorAction SilentlyContinue

  # 8. the same 448 with the gate run LOCALLY (no cloud attest): a gate on stale deps proves nothing -> exit 10,
  #    nothing pushed, and the topic is NOT quarantined (it is the environment, not the topic)
  $before8 = Tip
  $l8 = Slot 'i8'; Commit $l8 @{ 'i8.txt' = 'i8' } 'i8'
  $o = LandFrom $l8.path @('-Branch', 'i8', '-Purpose', 'land i8')
  Check '8 448 + declared + a LOCAL gate -> exit 10' ($code -eq 10) "$code :: $o"
  Check '8 nothing pushed' ((Tip) -eq $before8)
  Check '8 journal land-deps-stale-local-gate, no quarantine' (@(Ev 'land-deps-stale-local-gate').Count -eq 1 -and @(Ev 'land-gate-quarantined').Count -eq 0) "stale-local=$(@(Ev 'land-deps-stale-local-gate').Count) quarantined=$(@(Ev 'land-gate-quarantined').Count)"

  # 9. the same 448 in a repo that does NOT declare landInstallInGate: exit 10 as before
  Set-Cfg
  $env:FAKE_GATE_ATTEST = '1'
  $before9 = Tip
  $o = LandFrom $l8.path @('-Branch', 'i8', '-Purpose', 'land i8 undeclared')
  Check '9 448 + undeclared -> exit 10' ($code -eq 10) "$code :: $o"
  Check '9 nothing pushed' ((Tip) -eq $before9)
  Remove-Item Env:FAKE_PNPM_448 -ErrorAction SilentlyContinue

  # 10. a failure WITHOUT the 448 signature in a declared repo: exit 10 - only an environment block is skipped
  Set-Cfg -Declared
  $env:FAKE_PNPM_FAIL = '1'
  $before10 = Tip
  $o = LandFrom $l8.path @('-Branch', 'i8', '-Purpose', 'land i8 non-448')
  Check '10 non-448 failure + declared -> exit 10' ($code -eq 10) "$code :: $o"
  Check '10 nothing pushed' ((Tip) -eq $before10)
  Remove-Item Env:FAKE_PNPM_FAIL, Env:FAKE_GATE_ATTEST -ErrorAction SilentlyContinue

  # 11-15 (coordinator 56d6cfca option (b), 2026-12-26). With the land slot's deps stale (448), codai's gate credits a
  #    docs/plan/root-*.md land on the verdict a cloud run recorded for the land's OWN tree and runs nothing; F3 then
  #    refused it (exit 10) for want of an exact-tree attest, so every docs land failed while the stamp was stale.
  #    It counts now when BOTH hold: the repo declares landExactTree and the land touches nothing outside it, and the
  #    reused verdict was recorded by a cloud run (cloud-land-gate writes it only after its evidence-judged PASS).
  # 11. docs-only + a reused CLOUD own-tree verdict: lands
  Set-Cfg -Declared -ExactTree
  $env:FAKE_PNPM_448 = '1'
  $l11 = Slot 'i11'; Commit $l11 @{ 'n11.md' = 'n11' } 'i11'
  $own11 = TreeOf $l11; Set-Green $own11 'cloud-land-gate'; $env:FAKE_GATE_REUSE = $own11
  $stale11 = @(Ev 'land-deps-stale-local-gate').Count; $envb11 = @(Ev 'land-install-envblocked').Count
  $o = LandFrom $l11.path @('-Branch', 'i11', '-Purpose', 'land i11 docs reuse')
  Check '11 the deps were stale (448) for this land' (@(Ev 'land-install-envblocked').Count -eq $envb11 + 1) "envblocked $(@(Ev 'land-install-envblocked').Count) vs $envb11"
  Check '11 448 + docs-only + a reused CLOUD own-tree verdict -> lands' ($code -eq 0 -and (Remote 'n11.md') -eq 'n11') "$code :: $o"
  Check '11 journal land-deps-stale-reuse names the own tree and its cloud verdict' (@(Ev 'land-deps-stale-reuse' | Where-Object { "$($_.ownTree)" -eq $own11 -and "$($_.where)" -eq 'cloud-land-gate' }).Count -eq 1 -and @(Ev 'land-deps-stale-local-gate').Count -eq $stale11) "reuse=$(@(Ev 'land-deps-stale-reuse').Count) stale-local=$(@(Ev 'land-deps-stale-local-gate').Count)/$stale11"
  Check '11 the stamp is still NOT advanced (nothing installed)' ((StampBlob) -ne (MainBlob)) "stamp=$(StampBlob) main=$(MainBlob)"

  # 12. docs-only, but the reused own-tree verdict was recorded LOCALLY (a push-time run, maybe on stale deps): exit 10
  $l12 = Slot 'i12'; Commit $l12 @{ 'n12.md' = 'n12' } 'i12'
  $own12 = TreeOf $l12; Set-Green $own12 'push'; $env:FAKE_GATE_REUSE = $own12
  $before12 = Tip; $stale12 = @(Ev 'land-deps-stale-local-gate').Count
  $o = LandFrom $l12.path @('-Branch', 'i12', '-Purpose', 'land i12 docs local verdict')
  Check '12 448 + docs-only + a reused LOCAL verdict -> exit 10, nothing pushed' ($code -eq 10 -and (Tip) -eq $before12) "$code :: $o"
  Check '12 journal land-deps-stale-local-gate' (@(Ev 'land-deps-stale-local-gate').Count -eq $stale12 + 1) "stale-local=$(@(Ev 'land-deps-stale-local-gate').Count)/$stale12"

  # 13. docs-only, the gate claims a reuse but the ledger holds no verdict for that own tree: exit 10
  $l13 = Slot 'i13'; Commit $l13 @{ 'n13.md' = 'n13' } 'i13'
  $env:FAKE_GATE_REUSE = TreeOf $l13
  $before13 = Tip
  $o = LandFrom $l13.path @('-Branch', 'i13', '-Purpose', 'land i13 docs no verdict')
  Check '13 448 + docs-only + no recorded own-tree verdict -> exit 10, nothing pushed' ($code -eq 10 -and (Tip) -eq $before13) "$code :: $o"

  # 14. a CODE land in a repo that declares no landExactTree, with a reused cloud own-tree verdict: exit 10 (nothing is
  #     creditable on an own-tree verdict without the declaration)
  Set-Cfg -Declared
  $l14 = Slot 'i14'; Commit $l14 @{ 'i14.txt' = 'i14' } 'i14'
  $own14 = TreeOf $l14; Set-Green $own14 'cloud-land-gate'; $env:FAKE_GATE_REUSE = $own14
  $before14 = Tip
  $o = LandFrom $l14.path @('-Branch', 'i14', '-Purpose', 'land i14 code undeclared')
  Check '14 448 + a code land + no landExactTree -> exit 10, nothing pushed' ($code -eq 10 -and (Tip) -eq $before14) "$code :: $o"

  # 15. a CODE land in a repo that declares landExactTree, with a reused cloud own-tree verdict and no exact-tree attest:
  #     not pushed (its paths need an exact-tree verdict: land-gate-untrusted)
  Set-Cfg -Declared -ExactTree
  $l15 = Slot 'i15'; Commit $l15 @{ 'i15.txt' = 'i15' } 'i15'
  $own15 = TreeOf $l15; Set-Green $own15 'cloud-land-gate'; $env:FAKE_GATE_REUSE = $own15
  $before15 = Tip
  $o = LandFrom $l15.path @('-Branch', 'i15', '-Purpose', 'land i15 code declared')
  Check '15 448 + a code land + no exact-tree attest -> not pushed' ($code -ne 0 -and (Tip) -eq $before15 -and (Remote 'i15.txt') -ne 'i15') "$code :: $o"
  Remove-Item Env:FAKE_PNPM_448, Env:FAKE_GATE_REUSE -ErrorAction SilentlyContinue
  Set-Cfg

  # P (ADR 0038 L3a, coordinator 2b67e1b5 2026-12-28): ONE classifier. agentq's landExactTree answer for codai's globs (this
  #    checkout's config) must equal the rule codai's scripts/ops/cloud-land-gate.ps1 applies before an own-tree reuse
  #    (l.426, copied verbatim below) on every fixture path: root *.csv / *.txt stay out, as that rule keeps them out.
  $fm = [regex]::Match((Get-Content -LiteralPath (Join-Path (Split-Path $Aq) 'agentq-v2.ps1') -Raw), '(?ms)^function Test-LandExactTreeExempt\(.*?^\}')
  Check 'P Test-LandExactTreeExempt is defined in agentq-v2.ps1' $fm.Success
  if ($fm.Success) {
    Invoke-Expression $fm.Value
    $globs = @((Get-Content -LiteralPath (Join-Path (Split-Path $Aq) 'agentq-config.json') -Raw | ConvertFrom-Json -AsHashtable)['landExactTree']['codai'])
    $wrapperRule = { param($p) -not ($p -notmatch '^(docs|plan)/' -and $p -notmatch '^[^/]+\.md$') }
    $fixture = @('docs/a.md', 'docs/sub/b.ts', 'plan/x.csv', 'plan/deep/y.json', 'README.md', 'AGENTS.md', 'CHANGELOG.md', 'docs.md', 'plan.md',
      'Docs/Upper.md', 'README.MD', '.md', '.hidden.md', 'x.md.bak', 'notes.txt', 'data.csv', 'TRACKER.csv', 'apps/x.md', 'packages/y/README.md',
      '.github/z.md', 'scripts/doc.md', 'docs', 'plan', 'planner/a.md', 'documentation/a.md', 'a/docs/b.md', '"docs/caf\303\251.md"',
      'package.json', 'pnpm-lock.yaml', 'apps/hub/src/index.ts')
    $differ = @($fixture | Where-Object { [bool](Test-LandExactTreeExempt $_ $globs) -ne [bool](& $wrapperRule $_) })
    Check "P agentq's landExactTree classifier == cloud-land-gate.ps1's rule on $($fixture.Count) paths" ($globs.Count -gt 0 -and -not $differ.Count) "globs=$($globs -join ',') differ: $($differ -join ', ')"
    Check 'P root *.csv / *.txt are not creditable' (-not (Test-LandExactTreeExempt 'data.csv' $globs) -and -not (Test-LandExactTreeExempt 'notes.txt' $globs))
  }

  # 16-22 (ADR 0038 L3a option 2, coordinator 2b67e1b5 2026-12-28): the verdict-only docs lane. With landOwnTreeLane on, a
  #    land whose every path is creditable under landExactTree and that deletes nothing is credited IN THE HOLDER on the
  #    verdict a CLOUD run recorded for its OWN tree: the gate wrapper never starts. Anything else runs the gate as before.
  $env:FAKE_GATE_LOG = Join-Path $tmp 'gate.log'
  Set-Cfg -ExactTree -Lane
  # 16. docs/** + a root *.md with a cloud verdict for its own tree: lands, NO gate run, one journal line (verdict key, own
  #     tree, the sha it pushed), and the pushed tree recorded green for the gate (codai's pre-push hook reads it)
  $l16 = Slot 'i16'; Commit $l16 @{ 'n16.md' = 'n16'; 'docs/d16.md' = 'd16' } 'i16'
  $own16 = OwnTree $l16 @('docs/d16.md', 'n16.md'); Set-Green $own16 'cloud-land-gate'
  $o = LandFrom $l16.path @('-Branch', 'i16', '-Purpose', 'land i16 docs lane')
  Check '16 a docs land with a cloud own-tree verdict lands' ($code -eq 0 -and (Remote 'n16.md') -eq 'n16' -and (Remote 'docs/d16.md') -eq 'd16') "$code :: $o"
  Check '16 the gate never ran' ((GateRuns 'i16') -eq 0) "gate runs: $(GateRuns 'i16')"
  $tip16 = Tip; $cr16 = @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i16' })
  Check '16 one journal line: verdict key, own tree, cloud origin, the landed sha' ($cr16.Count -eq 1 -and "$($cr16[0].ownTree)" -eq $own16 -and "$($cr16[0].verdictKey)" -eq (GKey $own16) -and "$($cr16[0].where)" -eq 'cloud-land-gate' -and "$($cr16[0].at)" -and "$($cr16[0].sha)" -eq $tip16) "n=$($cr16.Count) $(@($cr16) | ConvertTo-Json -Compress -Depth 3)"
  $g16 = (Green)[(GKey "$(git -C $repo rev-parse "$tip16^{tree}")".Trim())]
  Check '16 the landed tree is recorded green for the gate' ($g16 -and "$($g16['where'])" -eq 'land' -and "$($g16['verified'])" -eq 'owntree') "$($g16 | ConvertTo-Json -Compress)"
  # 17. docs only, but its own-tree verdict was recorded LOCALLY (a push-time run): the gate runs, the miss is journaled
  $l17 = Slot 'i17'; Commit $l17 @{ 'docs/d17.md' = 'd17' } 'i17'
  Set-Green (OwnTree $l17 @('docs/d17.md')) 'push'
  $o = LandFrom $l17.path @('-Branch', 'i17', '-Purpose', 'land i17 docs local verdict')
  Check '17 a docs land whose own-tree verdict no cloud run recorded runs the gate' ((GateRuns 'i17') -eq 1 -and -not @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i17' }).Count) "gate runs $(GateRuns 'i17') :: $o"
  Check '17 journal land-gate-owntree-miss says why' (@(Ev 'land-gate-owntree-miss' | Where-Object { "$($_.branch)" -eq 'i17' -and "$($_.why)" -match 'not by a cloud run' }).Count -eq 1)
  # 18. docs only, no verdict at all: the gate runs
  $l18 = Slot 'i18'; Commit $l18 @{ 'plan/p18.md' = 'p18' } 'i18'
  $o = LandFrom $l18.path @('-Branch', 'i18', '-Purpose', 'land i18 docs no verdict')
  Check '18 a docs land with no own-tree verdict runs the gate' ((GateRuns 'i18') -eq 1 -and -not @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i18' }).Count -and @(Ev 'land-gate-owntree-miss' | Where-Object { "$($_.branch)" -eq 'i18' -and "$($_.why)" -match 'no fresh verdict' }).Count -eq 1) "gate runs $(GateRuns 'i18') :: $o"
  # 19. root *.csv / *.txt with a cloud verdict for their own tree: cloud-land-gate.ps1's rule keeps them out, so the gate runs
  $l19 = Slot 'i19'; Commit $l19 @{ 'r19.csv' = 'id,v'; 'r19.txt' = 't19' } 'i19'
  Set-Green (OwnTree $l19 @('r19.csv', 'r19.txt')) 'cloud-land-gate'
  $o = LandFrom $l19.path @('-Branch', 'i19', '-Purpose', 'land i19 root csv txt')
  Check '19 root *.csv / *.txt are not credited on an own-tree verdict: the gate runs' ((GateRuns 'i19') -eq 1 -and -not @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i19' }).Count) "gate runs $(GateRuns 'i19') :: $o"
  # 20. docs only + a cloud own-tree verdict, but the ledger cannot be read: a miss, never a credit - the gate runs
  $l20 = Slot 'i20'; Commit $l20 @{ 'docs/d20.md' = 'd20' } 'i20'
  Set-Green (OwnTree $l20 @('docs/d20.md')) 'cloud-land-gate'
  $gf = Join-Path $env:AGENTQ_HOME "green\$repoName.json"; $keep = [IO.File]::ReadAllText($gf)
  [IO.File]::WriteAllText($gf, $keep.Substring(0, [int]($keep.Length / 2)))
  $o = LandFrom $l20.path @('-Branch', 'i20', '-Purpose', 'land i20 ledger unreadable')
  Check '20 an unreadable ledger is a miss, never a credit: the gate runs' ((GateRuns 'i20') -eq 1 -and -not @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i20' }).Count) "gate runs $(GateRuns 'i20') :: $o"
  [IO.File]::WriteAllText($gf, $keep)
  # 21. docs only, but it DELETES a doc (an own tree holds no deletion): the gate runs, the miss says so
  $l21 = Slot 'i21'
  Set-Content (Join-Path $l21.path 'n16.md') 'n21'; git -C $l21.path rm -q 'docs/d16.md'
  git -C $l21.path add -A; git -C $l21.path commit -qm 'topic i21'; git -C $l21.path push -q origin i21 2>$null
  Set-Green (OwnTree $l21 @('n16.md')) 'cloud-land-gate'
  $o = LandFrom $l21.path @('-Branch', 'i21', '-Purpose', 'land i21 docs deletion')
  Check '21 a docs land that deletes a path runs the gate' ((GateRuns 'i21') -eq 1 -and -not @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i21' }).Count -and @(Ev 'land-gate-owntree-miss' | Where-Object { "$($_.branch)" -eq 'i21' -and "$($_.why)" -match 'deletes' }).Count -eq 1) "gate runs $(GateRuns 'i21') :: $o"
  # 22. the lane OFF (no landOwnTreeLane): a docs land with a cloud own-tree verdict gates exactly as before
  Set-Cfg -ExactTree
  $l22 = Slot 'i22'; Commit $l22 @{ 'docs/d22.md' = 'd22' } 'i22'
  Set-Green (OwnTree $l22 @('docs/d22.md')) 'cloud-land-gate'
  $o = LandFrom $l22.path @('-Branch', 'i22', '-Purpose', 'land i22 lane off')
  Check '22 lane off: the gate runs and no lane line is written' ((GateRuns 'i22') -eq 1 -and -not @(Ev 'land-gate-owntree-credit' | Where-Object { "$($_.branch)" -eq 'i22' }).Count -and -not @(Ev 'land-gate-owntree-miss' | Where-Object { "$($_.branch)" -eq 'i22' }).Count) "gate runs $(GateRuns 'i22') :: $o"
  Set-Cfg
  Remove-Item Env:FAKE_GATE_LOG -ErrorAction SilentlyContinue

  if ($fail) { Write-Host "FAIL land install suite ($fail)" -ForegroundColor Red; exit 1 }
  Write-Host "PASS land install suite"
  exit 0
} finally {
  Remove-Item Env:FAKE_PNPM_FAIL, Env:FAKE_PNPM_448, Env:FAKE_GATE_ATTEST, Env:FAKE_GATE_REUSE, Env:AGENTQ_NO_LAND_INSTALL -ErrorAction SilentlyContinue
  if (-not $env:AGENTQ_KEEP_TMP) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
