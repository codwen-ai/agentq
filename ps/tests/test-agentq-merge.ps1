# `agentq merge` (2026-12-30): a REAL two-parent merge recorded in a slot without `git merge`.
# `agentq commit` cannot write a second parent and `agentq land` rebases/picks, so a topic could not take an
# integration branch through the tool. Contract pinned here, each case on a throwaway repo:
#   a  clean merge        -> two parents, work tree updated, an untracked file left alone
#   b  already merged     -> exit 0, nothing created
#   c  conflict, no -Reconciled -> exit 5, HEAD and tree unchanged
#   d  conflict, HEAD holds the integrated content, conflicted path named -> two parents, HEAD's own tree,
#      `Reconciled:` line
#   e  a changed path neither integrated nor named -> exit 5 naming it
#   f  -Reconciled names a path the other side did not change -> refused (a typo must not hide)
#   g  modified tracked file / staged change / operation in progress / bad ref / frozen -> refused, nothing created
#   p  with an origin the push runs the repo's real pre-push hook
#   h  MUTATION: with the reconcile verification or the dirty-tree guard removed, e and g are no longer refused
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqmg-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_ADMISSION = '1'
$env:AGENTQ_SESSION = 'merge-test'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"minFreeCommitGB":0,"sharedCloneMode":"off"}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function W([string]$path, [string]$text) { [IO.File]::WriteAllText($path, $text) }
function Run([string]$exe, [string]$dir, [string[]]$a) {
  Push-Location $dir
  try {
    $o = @(& pwsh -NoProfile -File $exe @a 2>&1 | ForEach-Object { "$_" }) -join "`n"
    [pscustomobject]@{ code = $LASTEXITCODE; out = $o }
  } finally { Pop-Location }
}
function Head([string]$r) { "$(git -C $r rev-parse HEAD)".Trim() }
function Tree([string]$r) { "$(git -C $r rev-parse 'HEAD^{tree}')".Trim() }
function Dirty([string]$r) { @(git -C $r status --porcelain | Where-Object { $_ }) -join ' | ' }

# main changed a.txt; `other` changed b.txt and added new.txt: a clean merge.
function New-CleanRepo([string]$name) {
  $r = Join-Path $tmp $name
  git init -q -b main $r; git -C $r config core.autocrlf false
  W "$r\a.txt" "a`n"; W "$r\b.txt" "b`n"
  git -C $r add -A; git -C $r commit -qm base
  git -C $r checkout -q -b other
  W "$r\b.txt" "b-other`n"; W "$r\new.txt" "new`n"
  git -C $r add -A; git -C $r commit -qm 'other: b + new'
  git -C $r checkout -q main
  W "$r\a.txt" "a-main`n"
  git -C $r add -A; git -C $r commit -qm 'main: a'
  $r
}
# shared.txt conflicts; multi.txt merges cleanly (both sides, far apart); b.txt changed by `other` only.
function New-ConflictRepo([string]$name) {
  $r = Join-Path $tmp $name
  git init -q -b main $r; git -C $r config core.autocrlf false
  W "$r\a.txt" "a`n"; W "$r\b.txt" "b`n"; W "$r\shared.txt" "one`ntwo`nthree`n"; W "$r\multi.txt" "l1`nl2`nl3`nl4`nl5`n"
  git -C $r add -A; git -C $r commit -qm base
  git -C $r checkout -q -b other
  W "$r\b.txt" "b-other`n"; W "$r\shared.txt" "one`nOTHER`nthree`n"; W "$r\multi.txt" "l1`nl2`nl3`nl4`nL5-other`n"
  git -C $r add -A; git -C $r commit -qm 'other: b + shared + multi'
  git -C $r checkout -q main
  W "$r\shared.txt" "one`nMAIN`nthree`n"; W "$r\multi.txt" "L1-main`nl2`nl3`nl4`nl5`n"
  git -C $r add -A; git -C $r commit -qm 'main: shared + multi'
  $r
}
# The hand integration of shared.txt (resolved by hand) and multi.txt (exactly the merged content). b.txt is NOT taken.
function Add-HandIntegration([string]$r) {
  W "$r\shared.txt" "one`nMAIN+OTHER`nthree`n"; W "$r\multi.txt" "L1-main`nl2`nl3`nl4`nL5-other`n"
  git -C $r add shared.txt multi.txt; git -C $r commit -qm 'reconcile: shared + multi'
}

try {
  # ---- a: clean merge ---------------------------------------------------------------------------------
  $ra = New-CleanRepo 'cleana'
  $other = "$(git -C $ra rev-parse other)".Trim(); $h0 = Head $ra
  W "$ra\scratch.tmp" "mine`n"
  $r = Run $Aq $ra @('merge', '-Ref', 'other', '-Purpose', 'clean merge', '-NoPush')
  Check 'a clean merge exits 0' ($r.code -eq 0) "exit=$($r.code)`n$($r.out)"
  Check 'a it reports the commit, both parents and the mode' ($r.out -match '(?m)^merged [0-9a-f]{7,} \(parents [0-9a-f]{7,} [0-9a-f]{7,}; mode clean; 0 path\(s\) reconciled\)') $r.out
  $par = "$(git -C $ra log -1 --format=%P)".Trim()
  Check 'a the commit has two parents: the old HEAD, then the ref' ($par -eq "$h0 $other") "parents=$par want=$h0 $other"
  Check 'a the work tree holds the other side''s files' ((Test-Path "$ra\new.txt") -and ([IO.File]::ReadAllText("$ra\b.txt") -eq "b-other`n") -and ([IO.File]::ReadAllText("$ra\a.txt") -eq "a-main`n"))
  Check 'a index and work tree match the merge commit; the untracked file is untouched' ((Dirty $ra) -eq '?? scratch.tmp' -and ([IO.File]::ReadAllText("$ra\scratch.tmp") -eq "mine`n")) (Dirty $ra)
  $body = @(git -C $ra log -1 --format=%B) -join "`n"
  Check 'a default message and the usual trailers' ($body -match '(?m)^merge: other into main$' -and $body -match '(?m)^Agent-Session: merge-test$' -and $body -match '(?m)^Agent-Purpose: clean merge$' -and $body -notmatch 'Reconciled:') $body
  Check 'a still on the branch' ("$(git -C $ra symbolic-ref --short HEAD)".Trim() -eq 'main')
  $jr = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ })
  $jm = @($jr | Where-Object { $_.event -eq 'merge' -and $_.resource -eq 'commit:cleana' })
  Check 'a journalled as merge under commit:<repo>, with mode and parents' ($jm.Count -eq 1 -and $jm[0].mode -eq 'clean' -and @($jm[0].parents).Count -eq 2) ($jm | ConvertTo-Json -Depth 4 -Compress)
  Check 'a the commit ticket was given back' (@(Get-ChildItem -LiteralPath (Join-Path $env:AGENTQ_HOME 'queues\commit_cleana') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count -eq 0)

  # ---- b: already merged ------------------------------------------------------------------------------
  $h1 = Head $ra
  $r = Run $Aq $ra @('merge', '-Ref', 'other', '-Purpose', 'again', '-NoPush')
  Check 'b an already merged ref exits 0 and says so' ($r.code -eq 0 -and $r.out -match 'already merged') "exit=$($r.code)`n$($r.out)"
  Check 'b no new commit' ((Head $ra) -eq $h1)

  # ---- c: conflict without -Reconciled ----------------------------------------------------------------
  $rc = New-ConflictRepo 'confc'
  $otherC = "$(git -C $rc rev-parse other)".Trim(); $h0 = Head $rc; $t0 = Tree $rc
  $r = Run $Aq $rc @('merge', '-Ref', 'other', '-Purpose', 'conflict', '-NoPush')
  Check 'c a conflicting merge exits 5' ($r.code -eq 5) "exit=$($r.code)`n$($r.out)"
  Check 'c it names the conflicted path and the unintegrated ones' ($r.out -match '(?m)^\s+shared\.txt \(conflict\)' -and $r.out -match '(?m)^\s+b\.txt ' -and $r.out -match '(?m)^\s+multi\.txt ') $r.out
  Check 'c HEAD, tree, index and work tree are unchanged' ((Head $rc) -eq $h0 -and (Tree $rc) -eq $t0 -and (Dirty $rc) -eq '') "head=$(Head $rc) dirty=$(Dirty $rc)"

  # ---- e: reconciled, one changed path neither integrated nor named ------------------------------------
  Add-HandIntegration $rc
  $h0 = Head $rc; $t0 = Tree $rc
  $r = Run $Aq $rc @('merge', '-Ref', 'other', '-Purpose', 'half reconciled', '-Reconciled', 'shared.txt', '-NoPush')
  Check 'e an unintegrated path exits 5' ($r.code -eq 5) "exit=$($r.code)`n$($r.out)"
  Check 'e it names exactly that path' ($r.out -match '(?m)^\s+b\.txt ' -and $r.out -notmatch '(?m)^\s+shared\.txt ' -and $r.out -notmatch '(?m)^\s+multi\.txt ') $r.out
  Check 'e nothing was created' ((Head $rc) -eq $h0 -and (Dirty $rc) -eq '')
  # the conflicted path itself must be named even when everything else is integrated
  $r = Run $Aq $rc @('merge', '-Ref', 'other', '-Purpose', 'unnamed conflict', '-Reconciled', 'b.txt', '-NoPush')
  Check 'e a conflicted path that is not named exits 5 naming it' ($r.code -eq 5 -and $r.out -match '(?m)^\s+shared\.txt \(conflict\)') "exit=$($r.code)`n$($r.out)"

  # ---- f: -Reconciled names a path the other side did not change ---------------------------------------
  $r = Run $Aq $rc @('merge', '-Ref', 'other', '-Purpose', 'typo', '-Reconciled', 'shared.txt,a.txt', '-NoPush')
  Check 'f a -Reconciled path the ref did not change is refused (exit 2)' ($r.code -eq 2 -and $r.out -match 'did not change' -and $r.out -match 'a\.txt') "exit=$($r.code)`n$($r.out)"
  Check 'f nothing was created' ((Head $rc) -eq $h0 -and (Dirty $rc) -eq '')

  # ---- d: reconciled, everything integrated ------------------------------------------------------------
  git -C $rc checkout -q other -- b.txt; git -C $rc commit -qm 'reconcile: take b from other'
  $h0 = Head $rc; $t0 = Tree $rc
  $r = Run $Aq $rc @('merge', '-Ref', 'other', '-Purpose', 'reconciled merge', '-Message', 'merge: other (hand reconciled)', '-Reconciled', 'shared.txt', '-NoPush')
  Check 'd a reconciled merge exits 0' ($r.code -eq 0) "exit=$($r.code)`n$($r.out)"
  Check 'd it reports mode reconciled and the count' ($r.out -match 'mode reconciled; 1 path\(s\) reconciled\)') $r.out
  $par = "$(git -C $rc log -1 --format=%P)".Trim()
  Check 'd two parents: the old HEAD, then the ref' ($par -eq "$h0 $otherC") "parents=$par"
  Check 'd the tree is the previous HEAD tree; nothing on disk changed' ((Tree $rc) -eq $t0 -and (Dirty $rc) -eq '' -and ([IO.File]::ReadAllText("$rc\shared.txt") -eq "one`nMAIN+OTHER`nthree`n")) "tree=$(Tree $rc) want=$t0 dirty=$(Dirty $rc)"
  $body = @(git -C $rc log -1 --format=%B) -join "`n"
  Check 'd the message carries -Message, the trailers and one Reconciled line' ($body -match '(?m)^merge: other \(hand reconciled\)$' -and $body -match '(?m)^Agent-Purpose: reconciled merge$' -and @([regex]::Matches($body, '(?m)^Reconciled: (.+)$') | ForEach-Object { $_.Groups[1].Value.Trim() }) -join ',' -eq 'shared.txt') $body
  $r = Run $Aq $rc @('merge', '-Ref', 'other', '-Purpose', 'again', '-NoPush')
  Check 'd the ref now reads as already merged' ($r.code -eq 0 -and $r.out -match 'already merged') "exit=$($r.code)`n$($r.out)"

  # ---- g: refusals that must create nothing ------------------------------------------------------------
  $rg = New-CleanRepo 'cleang'
  $h0 = Head $rg
  W "$rg\a.txt" "a-dirty`n"
  $r = Run $Aq $rg @('merge', '-Ref', 'other', '-Purpose', 'dirty', '-NoPush')
  Check 'g a modified tracked file is refused (exit 2)' ($r.code -eq 2 -and $r.out -match 'modified tracked files' -and $r.out -match 'a\.txt') "exit=$($r.code)`n$($r.out)"
  Check 'g nothing created, the edit is still there' ((Head $rg) -eq $h0 -and ([IO.File]::ReadAllText("$rg\a.txt") -eq "a-dirty`n"))
  git -C $rg add a.txt
  $r = Run $Aq $rg @('merge', '-Ref', 'other', '-Purpose', 'staged', '-NoPush')
  Check 'g a staged change is refused (exit 2)' ($r.code -eq 2 -and $r.out -match 'something is staged') "exit=$($r.code)`n$($r.out)"
  Check 'g nothing created, the change is still staged' ((Head $rg) -eq $h0 -and (Dirty $rg) -eq 'M  a.txt') (Dirty $rg)
  git -C $rg reset -q --hard HEAD
  W "$rg\.git\MERGE_HEAD" "$(git -C $rg rev-parse other)`n"
  $r = Run $Aq $rg @('merge', '-Ref', 'other', '-Purpose', 'in progress', '-NoPush')
  Check 'g an operation in progress is refused (exit 2)' ($r.code -eq 2 -and $r.out -match 'in progress') "exit=$($r.code)`n$($r.out)"
  Remove-Item -LiteralPath "$rg\.git\MERGE_HEAD" -Force
  $r = Run $Aq $rg @('merge', '-Ref', 'no-such-ref', '-Purpose', 'bad ref', '-NoPush')
  Check 'g a ref that does not resolve is refused (exit 2)' ($r.code -eq 2 -and $r.out -match 'does not resolve') "exit=$($r.code)`n$($r.out)"
  $r = Run $Aq $rg @('merge', '-Purpose', 'no ref', '-NoPush')
  Check 'g a missing -Ref is a usage error (exit 2)' ($r.code -eq 2 -and $r.out -match '-Ref <ref> is required') "exit=$($r.code)`n$($r.out)"
  $r = Run $Aq $rg @('merge', '-Ref', 'other', '-Bogus', 'x')
  Check 'g an unknown flag is refused like for every verb (exit 2, points at help merge)' ($r.code -eq 2 -and $r.out -match 'agentq help merge') "exit=$($r.code)`n$($r.out)"
  $nowhere = Join-Path $tmp 'not-a-repo'; New-Item -ItemType Directory -Force $nowhere | Out-Null
  $r = Run $Aq $nowhere @('merge', '-Ref', 'other', '-Purpose', 'nowhere', '-NoPush')
  Check 'g outside a git work tree is refused (exit 2)' ($r.code -eq 2 -and $r.out -match 'not inside a git work tree') "exit=$($r.code)`n$($r.out)"
  $null = Run $Aq $rg @('mark', '-Resource', 'commit:cleang', '-State', 'frozen', '-Reason', 'merge suite: frozen resource')
  $r = Run $Aq $rg @('merge', '-Ref', 'other', '-Purpose', 'frozen', '-NoPush')
  Check 'g a frozen commit:<repo> refuses the merge like it refuses a commit (exit 3)' ($r.code -eq 3 -and $r.out -match 'FROZEN') "exit=$($r.code)`n$($r.out)"
  $null = Run $Aq $rg @('mark', '-Resource', 'commit:cleang', '-State', 'clear', '-Reason', 'merge suite: done')
  Check 'g after every refusal HEAD is where it was and the tree is clean' ((Head $rg) -eq $h0 -and (Dirty $rg) -eq '') "head=$(Head $rg) dirty=$(Dirty $rg)"
  $r = Run $Aq $rg @('help', 'merge')
  Check 'g help merge prints the usage and an example' ($r.code -eq 0 -and $r.out -match 'usage:\s+agentq merge -Ref <ref> -Purpose' -and $r.out -match 'example: agentq merge -Ref') "exit=$($r.code)`n$($r.out)"

  # ---- p: the push is commit's own routine: the repo's real pre-push hook runs -------------------------
  $rp = New-CleanRepo 'pushp'
  $bare = Join-Path $tmp 'origin.git'
  git init -q --bare -b main $bare
  git -C $rp remote add origin $bare; git -C $rp push -q -u origin main 2>$null
  $ran = ($tmp -replace '\\', '/')
  W "$rp\.git\hooks\pre-push" "#!/bin/sh`necho ran >> '$ran/pre-push.ran'`nexit 0`n"
  $r = Run $Aq $rp @('merge', '-Ref', 'other', '-Purpose', 'merge and push')
  Check 'p merge without -NoPush pushes' ($r.code -eq 0 -and $r.out -match '(?m)^merged ' -and $r.out -match 'pushed [0-9a-f]+ -> origin/main') "exit=$($r.code)`n$($r.out)"
  Check 'p origin holds the merge commit' ("$(git --git-dir=$bare rev-parse main)".Trim() -eq (Head $rp))
  Check 'p the pre-push hook ran' (Test-Path -LiteralPath (Join-Path $tmp 'pre-push.ran'))
  Check 'p both tickets were given back' ((@(Get-ChildItem -LiteralPath (Join-Path $env:AGENTQ_HOME 'queues\commit_pushp') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count + @(Get-ChildItem -LiteralPath (Join-Path $env:AGENTQ_HOME 'queues\push_pushp') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count) -eq 0)

  # ---- h: MUTATION - the two guards are what refuses e and g (the checks above are not vacuous) --------
  $mutBin = Join-Path $tmp 'mut\bin'
  New-Item -ItemType Directory -Force $mutBin | Out-Null
  Get-ChildItem -LiteralPath (Split-Path -Parent $Aq) -File | Copy-Item -Destination $mutBin
  $mutAq = Join-Path $mutBin 'agentq.ps1'; $mutLib = Join-Path $mutBin 'agentq-merge.ps1'
  $src = [IO.File]::ReadAllText($mutLib)
  $m1 = $src.Replace('if ($mgBad.Count -gt 0) {', 'if ($false) {')
  Check 'h mutation 1 applies (reconcile verification removed)' ($m1 -cne $src)
  [IO.File]::WriteAllText($mutLib, $m1)
  $rm = New-ConflictRepo 'mutm'
  Add-HandIntegration $rm
  $h0 = Head $rm
  $r = Run $mutAq $rm @('merge', '-Ref', 'other', '-Purpose', 'mutant 1', '-Reconciled', 'shared.txt', '-NoPush')
  Check 'h MUTATION without the verification the unintegrated path is merged away (so case e depends on it)' ($r.code -eq 0 -and (Head $rm) -ne $h0) "exit=$($r.code)`n$($r.out)"
  $m2 = $src.Replace('Stop-Merge 2 "the work tree has modified tracked files', 'Write-Output "the work tree has modified tracked files')
  Check 'h mutation 2 applies (dirty-tree guard removed)' ($m2 -cne $src)
  [IO.File]::WriteAllText($mutLib, $m2)
  $rn = New-CleanRepo 'mutn'
  $h0 = Head $rn
  W "$rn\a.txt" "a-dirty`n"
  $r = Run $mutAq $rn @('merge', '-Ref', 'other', '-Purpose', 'mutant 2', '-NoPush')
  Check 'h MUTATION without the dirty-tree guard a merge is recorded over a modified tree (so case g depends on it)' ($r.code -eq 0 -and (Head $rn) -ne $h0) "exit=$($r.code)`n$($r.out)"
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
