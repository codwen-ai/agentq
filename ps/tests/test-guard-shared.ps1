# Shared-clone writes: advisory in warn mode, HARD deny in refuse mode (ADR 0004 §4, wired 2026-11-18 -
# the D-40 soft path had silently turned the documented deny into a warning), silent for slots/scratch.
# 2026-11-22: a raw `git commit` typed into a shell (Rule A) got a rule of its own (a HARD deny since
# 2026-12-15), and a plan/*.csv written in place got a warning (Rule B).
# 2027-01-01 (owner): docs, plans, markdown and tracker CSVs are no longer exempt in a refuse clone - they
# are denied like source, which retired Rule B. They stay silent in warn mode, in slots and without slots.
# The same day, multi_replace_string_in_file's replacements[].filePath and the CLI's `create` reach the rule too.
param([string]$Guard = (Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1'))
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('gsc-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
# Rule A resolves the repo with `git rev-parse`, so `repo` must be a REAL main worktree and the slot a
# REAL linked worktree - a bare `.git` folder is not a worktree. The slot is created by git itself,
# because `git worktree add` refuses a directory that already has anything in it.
New-Item -ItemType Directory "$root\repo\src", "$root\other\.git", "$root\other\src" -Force | Out-Null
Push-Location "$root\repo"
try {
  git init -q .
  git -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
  git worktree add -q -b task-1 "$root\.wt\repo\task-1"
} finally { Pop-Location }
New-Item -ItemType Directory "$root\.wt\repo\task-1\src" -Force | Out-Null
$env:CODAI_GH_ROOT = $root; $env:CODAI_WT_ROOT = "$root\.wt"; $env:AGENTQ_HOME = "$root\coord"
# A persisted (User/Machine scope) CODAI_SHARED_CLONE_WRITE_OK is inherited by every process, so it
# used to disarm the shared-clone advisory and the codai/brivio `refuse` deny for EVERY agent on the
# machine (2026-11-20: HKCU:\Environment held '1'). The guard now reports it and ignores it - which
# means the two assertions that exercise the DELIBERATE one-off cannot be tested honestly on such a
# machine. They are skipped with this named reason instead of failing with two mysteries.
$scPersisted = "$([Environment]::GetEnvironmentVariable('CODAI_SHARED_CLONE_WRITE_OK','User'))$([Environment]::GetEnvironmentVariable('CODAI_SHARED_CLONE_WRITE_OK','Machine'))"
if ($scPersisted) {
  "WARN CODAI_SHARED_CLONE_WRITE_OK is set PERSISTENTLY (value '$scPersisted'): the guard ignores it, and the 2 one-off assertions below are SKIPPED."
  "     Until it is cleared, no agent can use the one-off on this machine. Clear it: [Environment]::SetEnvironmentVariable('CODAI_SHARED_CLONE_WRITE_OK', `$null, 'User')"
}
$fail = 0
function Ok([bool]$c, [string]$m) { if ($c) { "PASS $m" } else { "FAIL $m"; $script:fail++ } }
function Call([string]$tool, $ti, [string]$Exe = 'pwsh', [string]$Sid = '') {
  $p = @{ hook_event_name = 'PreToolUse'; tool_name = $tool; tool_input = $ti }
  if ($Sid) { $p.session_id = $Sid }
  $j = $p | ConvertTo-Json -Compress -Depth 5
  $out = $j | & $Exe -NoProfile -ExecutionPolicy Bypass -File $Guard 2>$null
  [pscustomobject]@{ code = $LASTEXITCODE; out = ($out -join "`n") }
}
# The Copilot CLI runtime's shape as hook-pre.ps1 hands it on: toolName, the toolArgs string and the parsed toolInput.
# No hook_event_name, so a deny is exit 2 with its reason on stderr (captured here).
function CallCli([string]$tool, $ti) {
  $ErrorActionPreference = 'Continue'
  $j = @{ toolName = $tool; toolArgs = ($ti | ConvertTo-Json -Compress); toolInput = $ti; sessionId = 'cli-test' } | ConvertTo-Json -Compress -Depth 5
  $out = $j | & pwsh -NoProfile -ExecutionPolicy Bypass -File $Guard 2>&1
  [pscustomobject]@{ code = $LASTEXITCODE; out = (@($out | ForEach-Object { "$_" }) -join "`n") }
}
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.code -eq 0) 'shared source: allowed (exit 0)'; Ok ($r.out -match 'additionalContext' -and $r.out -match 'SHARED clone') 'shared source: advisory'
Ok ($r.out -notmatch '"deny"') 'shared source: not denied'
$r = Call 'apply_patch' @{ input = "*** Begin Patch`n*** Update File: $root\repo\src\b.ts`n@@`n-a`n+b`n*** End Patch"; explanation = 'x' }
Ok ($r.out -match 'SHARED clone') 'apply_patch path parsed'
$r = Call 'replace_string_in_file' @{ filePath = "$root\.wt\repo\task-1\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.code -eq 0 -and $r.out -notmatch 'SHARED clone') 'slot: silent'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\docs\x.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch 'SHARED clone') 'docs/: silent'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\README.md"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch 'SHARED clone') 'markdown: silent'
$r = Call 'create_file' @{ filePath = "$root\repo\.copilot-tmp\s.ps1"; content = 'x' }
Ok ($r.out -notmatch 'SHARED clone') 'scratch: silent'
$env:CODAI_SHARED_CLONE_WRITE_OK = '1'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
if ($scPersisted) { "SKIP opt-out env: silent (a persisted override is present - see WARN)" } else { Ok ($r.out -notmatch 'SHARED clone') 'opt-out env: silent' }
Remove-Item Env:CODAI_SHARED_CLONE_WRITE_OK
# ADR 0004 (W4-1): journal line in warn mode, deny in refuse mode, per-repo override, opt-out journaled.
$jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
New-Item -ItemType Directory -Force $env:AGENTQ_HOME | Out-Null
$cfg = Join-Path $root 'cfg.json'; $env:AGENTQ_CONFIG = $cfg
function Lines { if (Test-Path $jf) { @(Get-Content $jf | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object event -eq 'shared-write') } else { @() } }
'{"sharedCloneMode":"warn"}' | Set-Content $cfg
$n0 = (Lines).Count
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
$l = Lines
Ok ($r.out -notmatch '"deny"' -and $l.Count -eq $n0 + 1 -and $l[-1].mode -eq 'warn' -and $l[-1].repo -eq 'repo' -and "$($l[-1].paths)" -eq 'src/a.ts') 'warn: allowed + shared-write journaled'
'{"sharedCloneMode":"refuse"}' | Set-Content $cfg
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
# 2026-11-18: refuse denies. The soft path let 710 journaled shared-write events through for codai
# between 11-12 and 11-18, which is exactly why the shared clone kept drifting.
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'ADR 0004') 'refuse: denied (ADR 0004 recipe in the reason)'
Ok ($r.out -notmatch 'WARNING \(allowed\)') 'refuse: no longer downgraded to a warning'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y'; explanation = 'axiom-override: I want to edit the shared clone anyway' }
Ok ($r.out -match '"permissionDecision":"deny"') 'refuse: an axiom-override does NOT lift a hard refusal'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\docs\x.md"; oldString = 'x'; newString = 'y' }
# 2027-01-01 (owner): a doc is no longer exempt here. Agents left two untracked docs in E:\gh\codai that only
# ever reached publish/* topics; the exemption is how they got there. Denied and journaled like source.
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'docs\\\\x\.md' -and (Lines)[-1].mode -eq 'refuse' -and "$((Lines)[-1].paths)" -eq 'docs/x.md') 'refuse: a doc is denied and journaled like source'
$r = Call 'create_file' @{ filePath = "$root\repo\docs\s.md"; content = 'x' } 'pwsh' 'vs-test'
Ok ($r.out -match '"permissionDecision":"deny"' -and (Lines)[-1].session -eq 'vs-test') 'refuse: a VS Code shared-write line names its session (session_id)'
$r = Call 'create_file' @{ filePath = "$root\repo\README.md"; content = 'x' }
Ok ($r.out -match '"permissionDecision":"deny"') 'refuse: root markdown denied'
$r = Call 'create_file' @{ filePath = "$root\repo\.copilot-tmp\note.md"; content = 'x' }
Ok ($r.code -eq 0 -and $r.out -notmatch 'SHARED clone') 'refuse: gitignored scratch (.copilot-tmp) stays writable and silent'
$r = Call 'create_file' @{ filePath = "$root\.wt\repo\task-1\docs\x.md"; content = 'x' }
Ok ($r.out -notmatch 'SHARED clone') 'refuse: a doc in a leased slot stays writable'
$r = Call 'replace_string_in_file' @{ filePath = "$root\.wt\repo\task-1\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch '"deny"') 'refuse: slot writable'
# 2027-01-01: two edit shapes never reached this rule, for source as much as for docs. multi_replace_string_in_file
# keeps its paths in replacements[].filePath (one stranded doc was edited in place with it), and the CLI runtime's
# `create` was not an edit tool at all.
$rep = { param($p) @{ filePath = $p; oldString = 'x'; newString = 'y'; explanation = 'x' } }
$r = Call 'multi_replace_string_in_file' @{ explanation = 'x'; replacements = @(& $rep "$root\repo\docs\m.md") }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'docs\\\\m\.md') 'refuse: multi_replace_string_in_file of a doc is denied (replacements[].filePath)'
$r = Call 'multi_replace_string_in_file' @{ explanation = 'x'; replacements = @((& $rep "$root\.wt\repo\task-1\src\a.ts"), (& $rep "$root\repo\src\a.ts")) }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'repo\\\\src\\\\a\.ts') 'refuse: one shared-clone replacement refuses the whole multi_replace call'
$r = Call 'multi_replace_string_in_file' @{ explanation = 'x'; replacements = @(& $rep "$root\.wt\repo\task-1\docs\m.md") }
Ok ($r.code -eq 0 -and $r.out -notmatch 'SHARED clone') 'refuse: multi_replace inside a slot stays writable'
$r = CallCli 'create' @{ path = "$root\repo\docs\c.md"; file_text = 'x' }
Ok ($r.code -eq 2 -and $r.out -match 'docs\\c\.md' -and $r.out -match 'sharedCloneMode=refuse') 'refuse: a CLI create of a doc is denied (exit 2)'
# The CLI and app runtime name their session sessionId. The line used to read session_id alone, so every CLI/app
# shared-write line carried an empty session and the offending agent could not be named (A18 live probe).
Ok ((Lines)[-1].session -eq 'cli-test') 'refuse: a CLI/app shared-write line names its session (sessionId)'
$r = CallCli 'create' @{ path = "$root\repo\src\c.ts"; file_text = 'x' }
Ok ($r.code -eq 2 -and $r.out -match 'src\\c\.ts') 'refuse: a CLI create of source is denied (exit 2)'
$r = CallCli 'create' @{ path = "$root\.wt\repo\task-1\docs\c.md"; file_text = 'x' }
Ok ($r.code -eq 0 -and $r.out -notmatch 'SHARED clone') 'refuse: a CLI create in a slot stays writable'
$env:CODAI_SHARED_CLONE_WRITE_OK = '1'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
if ($scPersisted) { "SKIP refuse + opt-out env: allowed, journaled as override (persisted override present)" } else { Ok ($r.out -notmatch '"deny"' -and (Lines)[-1].override -eq $true) 'refuse + opt-out env: allowed, journaled as override' }
Remove-Item Env:CODAI_SHARED_CLONE_WRITE_OK
'{"sharedCloneMode":"refuse","sharedCloneModeRepos":{"repo":"warn"}}' | Set-Content $cfg
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch '"deny"' -and $r.out -match 'SHARED clone') 'per-repo warn beats global refuse'
# ADR 0009 stage 0 (OQ-008): refuse only for the repos that have slots; every other repo keeps the advisory.
'{"sharedCloneMode":"warn","sharedCloneModeRepos":{"repo":"refuse"}}' | Set-Content $cfg
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'sharedCloneMode=refuse' -and (Lines)[-1].mode -eq 'refuse' -and (Lines)[-1].repo -eq 'repo') 'per-repo refuse: denied, journaled as refuse'
$r = Call 'replace_string_in_file' @{ filePath = "$root\other\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -match 'SHARED clone' -and $r.out -notmatch 'sharedCloneMode=refuse' -and (Lines)[-1].mode -eq 'warn' -and (Lines)[-1].repo -eq 'other') 'per-repo refuse: another repo keeps the advisory'
# The editor starts this hook with Windows PowerShell 5.1. The mode was read with ConvertFrom-Json
# -AsHashtable, which 5.1 does not have: the read failed silently and every repo stayed on "warn".
$ps51 = if ($IsWindows) { (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source } else { $null }
if ($ps51) {
  $r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' } $ps51
  Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'sharedCloneMode=refuse' -and (Lines)[-1].mode -eq 'refuse') 'per-repo refuse denies under Windows PowerShell 5.1 too'
  $r = Call 'replace_string_in_file' @{ filePath = "$root\other\src\a.ts"; oldString = 'x'; newString = 'y' } $ps51
  Ok ($r.out -match 'SHARED clone' -and (Lines)[-1].mode -eq 'warn') 'Windows PowerShell 5.1: another repo keeps the advisory'
  $r = Call 'create_file' @{ filePath = "$root\repo\docs\y.md"; content = 'x' } $ps51
  Ok ($r.out -match '"permissionDecision":"deny"') 'Windows PowerShell 5.1: a doc in a refuse clone is denied too'
} else { 'PASS (Windows PowerShell 5.1 not on this machine: the 5.1 cases did not run)' }
'{"sharedCloneModeRepos":{"repo":"off"}}' | Set-Content $cfg
$n1 = (Lines).Count
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch 'SHARED clone' -and (Lines).Count -eq $n1) 'off: silent, not journaled'

# 2026-11-18: a `git commit` run from a SHELL in the shared clone of a refuse repo. The edit-tool rule
# above cannot see a command, and this is the path that wedged codai (15 unpushed commits, autosync
# refusing for days). A slot and a non-commit git command stay allowed.
function CallCmd([string]$command) {
  $j = @{ hook_event_name = 'PreToolUse'; tool_name = 'run_in_terminal'; tool_input = @{ command = $command } } | ConvertTo-Json -Compress -Depth 5
  $out = $j | & pwsh -NoProfile -ExecutionPolicy Bypass -File $Guard 2>$null
  [pscustomobject]@{ code = $LASTEXITCODE; out = ($out -join "`n") }
}
'{"sharedCloneModeRepos":{"repo":"refuse"}}' | Set-Content $cfg
# Rule A. Every case passes a pathspec: `git commit` with NO `--` is caught by the older pathspec-less
# rule, which is still a HARD block, and a hard block would exit before Rule A ever printed.
$r = CallCmd "Set-Location $root\repo; git commit -m x -- a.ts"
Ok ($r.code -eq 0 -and $r.out -match 'SHARED clone' -and $r.out -match 'agentq.ps1' -and $r.out -match '"permissionDecision":"deny"') 'shell: a raw commit in the shared clone DENIES (HARD, ADR 0004)'
$r = CallCmd "git -C $root\repo commit -m x -- a.ts"
Ok ($r.out -match 'SHARED clone' -and $r.out -match '"deny"') 'shell: git -C <shared clone> commit denies'
$r = CallCmd "Set-Location $root\.wt\repo\task-1; git commit -m x -- a.ts"
Ok ($r.code -eq 0 -and $r.out -notmatch 'SHARED clone') 'shell: a commit in a leased slot is silent'
$r = CallCmd "Set-Location $root\repo; git log --grep commit"
Ok ($r.out -notmatch 'SHARED clone') 'shell: another git command (log) is silent'
$r = CallCmd "Set-Location $root\other; git commit -m x -- a.ts"
Ok ($r.out -notmatch 'SHARED clone') 'shell: a repo that is not refuse is silent'
$env:AGENTQ_SHARED_CLONE_COMMIT_OK = '1'
$r = CallCmd "Set-Location $root\repo; git commit -m x -- a.ts"
Ok ($r.out -notmatch 'SHARED clone') 'shell: the journaled one-off (AGENTQ_SHARED_CLONE_COMMIT_OK) silences it'
Remove-Item Env:AGENTQ_SHARED_CLONE_COMMIT_OK
# Rule A3 (2026-12-15, owner): the escape is the OWNER's manual one-off; an AGENT setting it from a
# tool call is the shared-clone drift the guard stops, so it is a HARD deny.
$r = CallCmd "`$env:AGENTQ_SHARED_CLONE_COMMIT_OK='1'; git commit -m x -- a.ts"
Ok ($r.out -match 'owner' -and $r.out -match 'permissionDecision":"deny') 'shell: an agent setting the owner-only shared-clone escape is DENIED'
# 2027-01-01 (owner): Rule B's plan/*.csv WARNING is gone - a tracker CSV (or any doc) in a refuse clone is
# DENIED by the edit rule, nested or not; it stays silent in a slot and outside refuse mode.
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\plan\dev-cloud-CANONICAL.csv"; oldString = 'x'; newString = 'y' }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'dev-cloud-CANONICAL') 'plan CSV in the shared clone: DENIED (a warning until 2027-01-01)'
$r = Call 'create_file' @{ filePath = "$root\repo\notes\plan\b.csv"; content = 'a' }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'b\.csv') 'nested */plan/*.csv: denied'
$r = Call 'replace_string_in_file' @{ filePath = "$root\.wt\repo\task-1\plan\a.csv"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch 'SHARED clone') 'plan CSV in a leased slot: silent'
$r = Call 'replace_string_in_file' @{ filePath = "$root\repo\plan\notes.md"; oldString = 'x'; newString = 'y' }
Ok ($r.out -match '"permissionDecision":"deny"') 'a non-CSV under plan/: denied too'
$r = Call 'replace_string_in_file' @{ filePath = "$root\other\plan\a.csv"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch 'SHARED clone') 'plan CSV outside a refuse clone: silent'

# 2026-11-25 (owner-ticked I1): a MULTI-FILE call is judged as a WHOLE. Only the FIRST `*** File:`
# header of a patch used to be read, so a patch whose first hunk was legitimate got source INTO the
# read-only shared clone through its later hunks (measured live: hunks 1-2 in a leased slot, hunk 3
# in E:\gh\codai, verdict = allowed). One refused path now refuses the whole call, and the reason
# names every path, so the reader can see which hunk was the refused one and that the others were
# not written either. The `repo` fixture here is refuse-mode and does have a slot.
$mix = "*** Begin Patch`n*** Update File: $root\.wt\repo\task-1\src\ok.ts`n@@`n-a`n+b`n*** Update File: $root\repo\src\bad.ts`n@@`n-a`n+b`n*** End Patch"
$r = Call 'apply_patch' @{ input = $mix; explanation = 'x' }
# The verdict is read as JSON, so a Windows separator arrives as `\\` in the text: match the ESCAPED
# form (4 backslashes in a single-quoted pattern = 2 literal ones). The first version of these
# assertions looked for `src\bad.ts` and failed against a guard that was behaving correctly.
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'src\\\\bad\.ts') 'multi-file patch: a shared-clone hunk refuses the WHOLE call'
Ok ($r.out -match 'task-1\\\\src\\\\ok\.ts') 'multi-file patch: the refusal names every path, the slot hunk included'
$bothSlot = "*** Begin Patch`n*** Update File: $root\.wt\repo\task-1\src\a.ts`n@@`n-a`n+b`n*** Update File: $root\.wt\repo\task-1\src\b.ts`n@@`n-a`n+b`n*** End Patch"
$r = Call 'apply_patch' @{ input = $bothSlot; explanation = 'x' }
Ok ($r.code -eq 0 -and $r.out -notmatch '"deny"') 'multi-file patch wholly inside the slot: allowed'
$bothShared = "*** Begin Patch`n*** Update File: $root\repo\src\a.ts`n@@`n-a`n+b`n*** Update File: $root\repo\src\b.ts`n@@`n-a`n+b`n*** End Patch"
$r = Call 'apply_patch' @{ input = $bothShared; explanation = 'x' }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'src\\\\a\.ts' -and $r.out -match 'src\\\\b\.ts') 'multi-file patch wholly in the shared clone: denied, both paths named'

# 2026-11-25: a NESTED clone (E:\gh\frontiers\<repo>) has NO sibling `.wt` - the fleet keeps every slot
# in the ONE managed root (`CODAI_WT_ROOT`, else E:\gh\.wt)\<repo>. The predicate read only the sibling,
# so on every nested clone it concluded "no slots" and the deny could not fire at all, while agentq's own
# guard refused the commit: the editor half of the policy was dead exactly where it was needed (the
# sibling form is right only for a clone directly under the fleet root). Both roots now, per repo.
foreach ($nr in 'nested', 'nested2') {
  New-Item -ItemType Directory "$root\frontiers\$nr\src" -Force | Out-Null
  Push-Location "$root\frontiers\$nr"
  try {
    git init -q .
    git -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
  } finally { Pop-Location }
}
Ok (-not (Test-Path -LiteralPath "$root\frontiers\.wt")) 'nested setup: no sibling slots root (the shape of E:\gh\frontiers)'
'{"sharedCloneModeRepos":{"nested":"refuse","nested2":"refuse"}}' | Set-Content $cfg
$r = Call 'replace_string_in_file' @{ filePath = "$root\frontiers\nested\src\a.ts"; oldString = 'x'; newString = 'y' }
# `refuse` in the config, but no slots anywhere for this repo: the ADVISORY, never a deny - otherwise
# the agent has nowhere to work (and the deny would be the reason it stayed in the shared clone).
Ok ($r.out -match 'SHARED clone' -and $r.out -notmatch '"deny"') 'nested clone, unprovisioned: advisory only (ADR 0009 stage 0 / OQ-008)'
New-Item -ItemType Directory "$root\.wt\nested" -Force | Out-Null    # the shape `agentq lease` leaves behind
$r = Call 'replace_string_in_file' @{ filePath = "$root\frontiers\nested\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'sharedCloneMode=refuse' -and $r.out -match 'ADR 0004') 'nested clone refused via the MANAGED slot dir'
Ok ((Lines)[-1].repo -eq 'nested') 'nested clone: journaled under the nested repo name'
$r = Call 'replace_string_in_file' @{ filePath = "$root\frontiers\nested2\src\a.ts"; oldString = 'x'; newString = 'y' }
Ok ($r.out -notmatch '"deny"') 'nested clone without a slot of its own keeps the advisory'
# 2027-01-01: docs follow the same two halves - denied where a slot exists, silent where none does.
$r = Call 'create_file' @{ filePath = "$root\frontiers\nested\docs\x.md"; content = 'x' }
Ok ($r.out -match '"permissionDecision":"deny"') 'nested clone with managed slots: a doc is denied too'
$r = Call 'create_file' @{ filePath = "$root\frontiers\nested2\docs\x.md"; content = 'x' }
Ok ($r.out -notmatch '"deny"' -and $r.out -notmatch 'SHARED clone') 'nested clone without slots: a doc stays silent (nowhere else to work)'
if ($ps51) {
  $r = Call 'replace_string_in_file' @{ filePath = "$root\frontiers\nested\src\a.ts"; oldString = 'x'; newString = 'y' } $ps51
  Ok ($r.out -match '"permissionDecision":"deny"') 'nested clone refused under Windows PowerShell 5.1 too'
  # 2026-12-31: with CODAI_WT_ROOT UNSET the managed root fell back on `$IsWindows`, which is $null on 5.1, so
  # it became /work/.wt and a nested refuse clone whose slots live only under the default E:\gh\.wt was never
  # denied on hookc's classic fallback. Needs a repo that really has slots there, i.e. a fleet machine.
  $defRepo = 'agentq'
  if (Test-Path -LiteralPath "E:\gh\.wt\$defRepo") {
    New-Item -ItemType Directory "$root\frontiers\$defRepo\src" -Force | Out-Null
    Push-Location "$root\frontiers\$defRepo"
    try {
      git init -q .
      git -c user.email=t@t -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m init
    } finally { Pop-Location }
    "{`"sharedCloneModeRepos`":{`"$defRepo`":`"refuse`"}}" | Set-Content $cfg
    $savedWt = $env:CODAI_WT_ROOT; Remove-Item Env:CODAI_WT_ROOT
    try { $r = Call 'replace_string_in_file' @{ filePath = "$root\frontiers\$defRepo\src\a.ts"; oldString = 'x'; newString = 'y' } $ps51 } finally { $env:CODAI_WT_ROOT = $savedWt }
    Ok ($r.out -match '"permissionDecision":"deny"' -and $r.out -match 'sharedCloneMode=refuse') 'nested clone refused under 5.1 via the DEFAULT managed root (CODAI_WT_ROOT unset)'
  } else { "SKIP 5.1 default-root case (no E:\gh\.wt\$defRepo on this machine)" }
}
Remove-Item Env:AGENTQ_CONFIG
Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
