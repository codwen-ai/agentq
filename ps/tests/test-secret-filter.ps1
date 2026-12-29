# SECURITY P0 (2026-12-28, WS10 / coordinator 2b67e1b5): agentq's own unlease backup committed an untracked
# root.env.local.bak (a copy of a live .env.local) and pushed it to origin as refs/backup/wt/codai/task-5/<ts>.
# Every tool that snapshots a working tree INCLUDING untracked files and sends it off the machine now applies ONE
# filter (ps/bin/agentq-secret-filter.ps1). This suite proves it per writer, on real git fixtures:
#   1. Backup-Slot (`agentq backup`, the incident path): a secret-shaped untracked file never enters the pushed ref, a
#      verified copy is held outside the repo, the journal names it (never its content); a non-secret file stays in.
#   2. A token in a NON-secret-named file: gitleaks keeps the backup LOCAL (ref + verified bundle), journals
#      backup-push-blocked with the rule id, and no output or journal line carries the token.
#   3. gitleaks unavailable (AGENTQ_GITLEAKS=none) = fail closed: not pushed, kept local, journalled.
#   4. agentq-cloud's delta patch (uploaded to the jobs bucket and applied on the VM): the secret file is in neither the
#      patch nor expectTree, the real index is untouched, gitleaks flags a token patch, and the submit path scans the
#      patch BEFORE it uploads it.
#   5. The name rule: the coordinator's patterns, and the source files that merely look close (id_helpers.ts, env.d.ts).
#   6. gitleaks `git` mode sees a MERGE commit's content (it reads `git log -p`, which prints no diff for a merge unless
#      told to - a planted token scanned clean, 2026-12-28).
#   7. wip-snapshot.ps1 -Push, 8. git-wip-snapshot.ps1 (its snapshot is a two-parent commit), 9. worktree.ps1's park
#      backup (the slot is removed after it, so the held copy must be proven), 10. git-autosync's pre-move and park
#      snapshots: same filter, same gitleaks gate.
# Names only: the fixtures carry fake values built at run time, and the suite asserts none of them is ever echoed.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$Bin = Split-Path $Aq -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqsf-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_HELD_SECRETS = Join-Path $tmp 'held'
$env:AGENTQ_PARK_ROOT = Join-Path $tmp 'parked'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'
Remove-Item Env:AGENTQ_GITLEAKS, Env:AGENTQ_SYSTEM_HOME -ErrorAction SilentlyContinue
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function JournalText { $f = Join-Path $env:AGENTQ_HOME 'journal.jsonl'; if (Test-Path -LiteralPath $f) { [IO.File]::ReadAllText($f) } else { '' } }
function Journal([string]$event) { @((JournalText) -split "`n" | Where-Object { $_ } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $event }) }
function Write-File([string]$path, [string]$text) { New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null; [IO.File]::WriteAllText($path, $text) }
function Tree([string]$repo, [string]$ref) { @(git -C $repo ls-tree -r --name-only $ref 2>$null | ForEach-Object { "$_" }) }
# Bare repositories are read with --git-dir: with safe.bareRepository=explicit (set on this host) `git -C <bare>` finds no
# repository and a read-back silently returns nothing.
function BareRev([string]$bare, [string]$ref) { "$(git --git-dir=$bare rev-parse --verify -q $ref 2>$null)".Trim() }
function BareTree([string]$bare, [string]$ref) { if (-not $ref) { return @() }; @(git --git-dir=$bare ls-tree -r --name-only $ref 2>$null | ForEach-Object { "$_" }) }
function Sha256([string]$p) { (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }
function Held([string]$repoName, [string]$slot, [string]$rel) { Join-Path (Join-Path (Join-Path $env:AGENTQ_HELD_SECRETS $repoName) $slot) ($rel -replace '/', '\') }
# A GitHub-token-shaped fake, assembled at run time so no literal token is ever stored in this file.
function New-FakeToken { $c = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'; ('gh' + 'p_') + (-join (1..36 | ForEach-Object { $c[(Get-Random -Maximum $c.Length)] })) }
function New-Repo([string]$name) {
  $bare = Join-Path $tmp "$name-origin.git"; $r = Join-Path $tmp $name
  git init -q --bare -b main $bare
  git init -q -b main $r
  [IO.File]::WriteAllText("$r\a.txt", "a`n"); git -C $r add -A; git -C $r commit -qm init
  git -C $r remote add origin $bare; git -C $r push -q -u origin main 2>$null
  [pscustomobject]@{ repo = $r; bare = $bare }
}
function Get-AstFunctions([string]$file, [string[]]$names) {
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
  @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $names }, $true))
}
$fixture = 'FIXTURE-' + [guid]::NewGuid().ToString('N')   # the content of every secret-named fixture file
$filter = Join-Path $Bin 'agentq-secret-filter.ps1'
$hasFilter = Test-Path -LiteralPath $filter
Check '0 the shared filter module exists next to agentq.ps1' $hasFilter $filter
if ($hasFilter) { . $filter }
$haveScanner = $hasFilter -and [bool](Find-AqGitleaks)
Check '0 a runnable gitleaks is found (a host without one keeps every backup local)' $haveScanner

$main = New-Repo 'repo'
try {
  # ---- 1. Backup-Slot: the incident shape -------------------------------------------------------------------------
  $wt1 = Join-Path $tmp 'wt1'
  git -C $main.repo worktree add -q --detach $wt1 main 2>$null
  Write-File "$wt1\root.env.local.bak" "DATABASE_URL=$fixture`n"
  Write-File "$wt1\keys\id_rsa" "$fixture`n"
  Write-File "$wt1\notes.txt" "notes`n"
  Write-File "$wt1\src\id_helpers.ts" "export const idHelpers = 1`n"
  [IO.File]::WriteAllText("$wt1\a.txt", "a changed`n")
  $o1 = AQ backup -Path $wt1 -Slot s1 -Reason 'p0 case 1'
  $ref1 = ([regex]::Match($o1, 'refs/backup/wt/\S+')).Value
  Check '1a agentq backup succeeds and names its ref' ($script:code -eq 0 -and [bool]$ref1) "exit=$($script:code) $o1"
  $local1 = "$(git -C $main.repo rev-parse --verify -q $ref1 2>$null)".Trim()
  $remote1 = "$(git -C $main.repo ls-remote $main.bare $ref1 2>$null)".Split("`t")[0].Trim()
  Check '1b a clean backup is still pushed to origin' ([bool]$local1 -and $remote1 -eq $local1) "local=$local1 remote=$remote1"
  $t1 = Tree $main.repo $ref1
  Check '1c the pushed ref has NO secret-shaped file' ($t1 -notcontains 'root.env.local.bak' -and $t1 -notcontains 'keys/id_rsa') ($t1 -join ',')
  Check '1d the rest of the work is in it (notes.txt, src/id_helpers.ts, the tracked edit)' ($t1 -contains 'notes.txt' -and $t1 -contains 'src/id_helpers.ts' -and "$(git -C $main.repo show "${ref1}:a.txt" 2>$null)" -eq 'a changed') ($t1 -join ',')
  $h1a = Held 'repo' 's1' 'root.env.local.bak'; $h1b = Held 'repo' 's1' 'keys/id_rsa'
  Check '1e each file left out is held, byte-identical, outside the repo' ((Test-Path -LiteralPath $h1a) -and (Test-Path -LiteralPath $h1b) -and (Sha256 $h1a) -eq (Sha256 "$wt1\root.env.local.bak") -and (Sha256 $h1b) -eq (Sha256 "$wt1\keys\id_rsa")) "$h1a | $h1b"
  $jh = @(Journal 'backup-secret-held')
  Check '1f journalled backup-secret-held naming both paths' ($jh.Count -ge 1 -and @($jh[-1].paths) -contains 'root.env.local.bak' -and @($jh[-1].paths) -contains 'keys/id_rsa') ($jh | ConvertTo-Json -Depth 4 -Compress)
  Check '1g the working tree is untouched' ((Test-Path -LiteralPath "$wt1\root.env.local.bak") -and (Test-Path -LiteralPath "$wt1\keys\id_rsa"))
  Check '1h no file content reaches the journal or the output' (-not (JournalText).Contains($fixture) -and -not $o1.Contains($fixture))

  # ---- 2. a token in a file whose NAME is harmless: gitleaks keeps the backup local ------------------------------------
  $tok = New-FakeToken
  $wt2 = Join-Path $tmp 'wt2'
  git -C $main.repo worktree add -q --detach $wt2 main 2>$null
  Write-File "$wt2\config\settings.txt" "token = $tok`n"
  $o2 = AQ backup -Path $wt2 -Slot s2 -Reason 'p0 case 2'
  $ref2 = ([regex]::Match($o2, 'refs/backup/wt/\S+')).Value
  $bundle2 = ([regex]::Match($o2, '\(bundle ([^)]+)\)')).Groups[1].Value
  $remote2 = @(git -C $main.repo ls-remote $main.bare $ref2 2>$null)
  Check '2a a backup carrying a token is NOT pushed' ([bool]$ref2 -and $remote2.Count -eq 0) "ref=$ref2 remote=$($remote2 -join ',') exit=$($script:code)"
  Check '2b it stays on this machine: the local ref plus a verified bundle' ([bool]"$(git -C $main.repo rev-parse --verify -q $ref2 2>$null)" -and $bundle2 -and (Test-Path -LiteralPath $bundle2) -and $(git -C $main.repo bundle verify -q $bundle2 2>$null | Out-Null; $LASTEXITCODE -eq 0)) "bundle=$bundle2"
  $jb = @(Journal 'backup-push-blocked' | Where-Object { "$($_.ref)" -eq $ref2 })
  Check '2c journalled backup-push-blocked with the gitleaks rule id' ($jb.Count -eq 1 -and @($jb[0].rules) -contains 'github-pat') ($jb | ConvertTo-Json -Depth 4 -Compress)
  Check '2d the caller is told (SECURITY)' ($o2 -match 'SECURITY') $o2
  Check '2e the token itself is never echoed (output, journal)' (-not $o2.Contains($tok) -and -not (JournalText).Contains($tok))

  # ---- 3. gitleaks unavailable = fail closed ---------------------------------------------------------------------------
  $wt3 = Join-Path $tmp 'wt3'
  git -C $main.repo worktree add -q --detach $wt3 main 2>$null
  Write-File "$wt3\plain.txt" "nothing secret`n"
  $env:AGENTQ_GITLEAKS = 'none'
  try { $o3 = AQ backup -Path $wt3 -Slot s3 -Reason 'p0 case 3' } finally { Remove-Item Env:AGENTQ_GITLEAKS -ErrorAction SilentlyContinue }
  $ref3 = ([regex]::Match($o3, 'refs/backup/wt/\S+')).Value
  $jb3 = @(Journal 'backup-push-blocked' | Where-Object { "$($_.ref)" -eq $ref3 })
  Check '3a without gitleaks nothing is pushed' ([bool]$ref3 -and @(git -C $main.repo ls-remote $main.bare $ref3 2>$null).Count -eq 0) "ref=$ref3 $o3"
  Check '3b ... it is kept local and journalled as not available' ($jb3.Count -eq 1 -and "$($jb3[0].reason)" -match 'not available' -and $o3 -match '\(bundle ') ($jb3 | ConvertTo-Json -Depth 4 -Compress)

  # ---- 4. agentq-cloud's working-tree delta patch ----------------------------------------------------------------------
  $cloud = Join-Path $Bin 'agentq-cloud.ps1'
  $fn4 = @(Get-AstFunctions $cloud @('New-CloudDeltaPatch'))
  Check '4a the delta build is one function (New-CloudDeltaPatch) the suite can drive' ($fn4.Count -eq 1)
  if ($fn4.Count -eq 1 -and $hasFilter) {
    . ([scriptblock]::Create($fn4[0].Extent.Text))
    $c = New-Repo 'crepo'
    Write-File "$($c.repo)\.env.local" "STRIPE_KEY=$fixture`n"
    Write-File "$($c.repo)\new.txt" "new`n"
    [IO.File]::WriteAllText("$($c.repo)\a.txt", "a edited`n")
    $headC = "$(git -C $c.repo rev-parse HEAD)".Trim()
    $pf = Join-Path $tmp 'c.patch'
    $before = @(git -C $c.repo status --porcelain)
    $r4 = New-CloudDeltaPatch -top $c.repo -head $headC -Index (Join-Path $tmp 'c.idx') -pf $pf
    $ptxt = if (Test-Path -LiteralPath $pf) { [IO.File]::ReadAllText($pf) } else { '' }
    Check '4b the patch carries the work and NOT the secret-shaped file' ($r4.rc -eq 0 -and $ptxt -match 'new\.txt' -and $ptxt -match 'a edited' -and $ptxt -notmatch '\.env\.local' -and -not $ptxt.Contains($fixture)) "rc=$($r4.rc)"
    Check '4c expectTree matches the patch (no secret file in it)' ((Tree $c.repo $r4.expectTree) -contains 'new.txt' -and (Tree $c.repo $r4.expectTree) -notcontains '.env.local') "tree=$($r4.expectTree)"
    Check '4d the names left out come back to the caller' (@($r4.secret) -contains '.env.local') (@($r4.secret) -join ',')
    Check '4e the real index and GIT_INDEX_FILE are untouched' (-not $env:GIT_INDEX_FILE -and @(git -C $c.repo diff --cached --name-only).Count -eq 0 -and ((@(git -C $c.repo status --porcelain)) -join '|') -eq ($before -join '|'))
    $scanClean = Invoke-AqGitleaks -File $pf
    Write-File "$($c.repo)\tok.txt" "token = $tok`n"
    $pf2 = Join-Path $tmp 'c2.patch'
    [void](New-CloudDeltaPatch -top $c.repo -head $headC -Index (Join-Path $tmp 'c2.idx') -pf $pf2)
    $scanTok = Invoke-AqGitleaks -File $pf2
    Check '4f gitleaks passes the clean patch and stops the token patch' ($scanClean.ok -and -not $scanTok.ok -and @($scanTok.rules) -contains 'github-pat') "clean=$($scanClean.why) tok=$($scanTok.why)"
  }
  $ctxt = [IO.File]::ReadAllText($cloud)
  $iBuild = $ctxt.IndexOf('New-CloudDeltaPatch -top $top -head $head'); $iScan = $ctxt.IndexOf('Invoke-AqGitleaks -File $pf'); $iUp = $ctxt.IndexOf('Write-Obj "jobs/$id/patch"')
  Check '4g the submit path builds through it ON the sha read once ($head) and scans the patch BEFORE uploading it' ($iBuild -gt 0 -and $iScan -gt $iBuild -and $iUp -gt $iScan) "build=$iBuild scan=$iScan upload=$iUp"

  # ---- 5. the name rule ------------------------------------------------------------------------------------------------
  if ($hasFilter) {
    $pos = @('.env', '.env.local', 'apps/web/.env.production', 'root.env.local.bak', 'prod.env.json', 'env.bak', '.envrc', 'secrets/.env.prod.enc',
      'tls/server.pem', 'certs/tls.key', 'keys/id_rsa', 'id_ed25519', 'id_ecdsa.pub', 'gcp-credentials.json', 'ops/my-service-account-key.json', 'cert.p12', 'cert.pfx')
    $neg = @('src/id_helpers.ts', 'env.d.ts', 'apps/web/next-env.d.ts', 'src/environment.ts', 'src/env.ts', 'README.md', 'keyboard.ts', 'credentials.ts', 'notes.txt', 'config.json', 'monkey.json', 'tokens.md')
    $badPos = @($pos | Where-Object { -not (Test-AqSecretShapedPath $_) }); $badNeg = @($neg | Where-Object { Test-AqSecretShapedPath $_ })
    Check '5a every pattern the coordinator named is caught' ($badPos.Count -eq 0) ($badPos -join ',')
    Check '5b ordinary source files are not' ($badNeg.Count -eq 0) ($badNeg -join ',')
  } else { Check '5 the name rule exists' $false }

  # ---- 6. a merge commit's content is scanned --------------------------------------------------------------------------
  if ($hasFilter) {
    $m = New-Repo 'mrepo'
    $A = "$(git -C $m.repo rev-parse HEAD)".Trim()
    [IO.File]::WriteAllText("$($m.repo)\b.txt", "b`n"); git -C $m.repo add b.txt; git -C $m.repo commit -qm B
    $B = "$(git -C $m.repo rev-parse HEAD)".Trim()
    git -C $m.repo reset -q --hard $A
    Write-File "$($m.repo)\notes.txt" "token = $tok`n"
    $env:GIT_INDEX_FILE = Join-Path $tmp 'm.idx'
    try { git -C $m.repo read-tree HEAD; git -C $m.repo add -A; $mt = "$(git -C $m.repo write-tree)".Trim() } finally { Remove-Item Env:GIT_INDEX_FILE }
    $C = "$(git -C $m.repo commit-tree $mt -p $A -p $B -m wip)".Trim()
    $s6 = Invoke-AqGitleaks -RepoPath $m.repo -LogOpts "$C --not $A $B"
    Check '6 a token inside a two-parent snapshot commit is found (no fail-open on merges)' (-not $s6.ok -and @($s6.rules) -contains 'github-pat') "ok=$($s6.ok) $($s6.why)"
  }

  # ---- 7. wip-snapshot.ps1 -Push -------------------------------------------------------------------------------------
  $w = New-Repo 'wrepo'
  $wbk = Join-Path $tmp 'w-backup.git'; git init -q --bare $wbk
  Write-File "$($w.repo)\root.env.local.bak" "X=$fixture`n"
  Write-File "$($w.repo)\n.txt" "n`n"
  $wargs = @('-NoProfile', '-File', (Join-Path $Bin 'wip-snapshot.ps1'), '-Repo', $w.repo, '-Push', '-BackupUrl', $wbk, '-NoLock', '-Quiet',
    '-IndexRoot', (Join-Path $tmp 'wsi'), '-Jsonl', (Join-Path $tmp 'snap.jsonl'), '-LogPath', (Join-Path $tmp 'wip.log'), '-ConfigPath', (Join-Path $tmp 'none.json'))
  $o7 = (& pwsh @wargs 2>&1 | Out-String)
  $lat = 'refs/heads/backup/snapshot/wrepo/latest'
  $w1 = BareRev $wbk $lat
  $t7 = BareTree $wbk $w1
  Check '7a wip-snapshot pushes the work without the secret-shaped file' ([bool]$w1 -and $t7 -contains 'n.txt' -and $t7 -notcontains 'root.env.local.bak') "latest=$w1 tree=$($t7 -join ',') $o7"
  Write-File "$($w.repo)\t.txt" "token = $tok`n"
  $o7b = (& pwsh @wargs 2>&1 | Out-String)
  $w2 = BareRev $wbk $lat
  $jb7 = @(Journal 'backup-push-blocked' | Where-Object { "$($_.session)" -eq 'wip-snapshot' })
  Check '7b a snapshot carrying a token is not pushed and is journalled' ($w2 -eq $w1 -and $jb7.Count -ge 1 -and @($jb7[-1].rules) -contains 'github-pat') "before=$w1 after=$w2 $o7b"
  Check '7c no fixture content or token in the snapshot log or record' (-not ([IO.File]::ReadAllText((Join-Path $tmp 'snap.jsonl'))).Contains($tok) -and -not ([IO.File]::ReadAllText((Join-Path $tmp 'wip.log'))).Contains($fixture))

  # ---- 8. git-wip-snapshot.ps1 (two-parent snapshot commits) ----------------------------------------------------------
  $g = New-Repo 'grepo'
  Write-File "$($g.repo)\root.env.local.bak" "X=$fixture`n"
  Write-File "$($g.repo)\g.txt" "g`n"
  $gargs = @('-NoProfile', '-File', (Join-Path $Bin 'git-wip-snapshot.ps1'), '-Repo', $g.repo, '-HostName', 'testhost', '-AgeKeyFile', (Join-Path $tmp 'nokey.txt'), '-WtRoot', (Join-Path $tmp 'nowt'))
  $o8 = (& pwsh @gargs 2>&1 | Out-String)
  $wref = 'refs/wip/testhost/main/latest'
  $g1 = BareRev $g.bare $wref
  $t8 = BareTree $g.bare $g1
  Check '8a git-wip-snapshot pushes the work without the plaintext secret-shaped file' ([bool]$g1 -and $t8 -contains 'g.txt' -and $t8 -notcontains 'root.env.local.bak') "ref=$g1 tree=$($t8 -join ',') $o8"
  Write-File "$($g.repo)\tok.txt" "token = $tok`n"
  $o8b = (& pwsh @gargs 2>&1 | Out-String)
  $g2 = BareRev $g.bare $wref
  Check '8b the next (two-parent) snapshot with a token is PUSH-BLOCKED, the remote ref unchanged' ($g2 -eq $g1 -and $o8b -match 'PUSH-BLOCKED' -and -not $o8b.Contains($tok)) "before=$g1 after=$g2 $o8b"

  # ---- 9. worktree.ps1's park backup (the slot is removed right after it) ----------------------------------------------
  $fn9 = @(Get-AstFunctions (Join-Path $Bin 'worktree.ps1') @('Save-ParkedSlot'))
  if ($fn9.Count -eq 1) {
    . ([scriptblock]::Create($fn9[0].Extent.Text))
    $wt9 = Join-Path $tmp 'wt9'
    git -C $main.repo worktree add -q --detach $wt9 main 2>$null
    Write-File "$wt9\root.env.local.bak" "X=$fixture`n"
    Write-File "$wt9\keys\id_ed25519" "$fixture`n"
    Write-File "$wt9\p.txt" "p`n"
    $r9 = Save-ParkedSlot $wt9 'repo' 's9'
    $t9 = if ($r9.Ref) { Tree $main.repo $r9.Ref } else { @() }
    Check '9a the park backup is proven and carries the work' ($r9.Ok -and $t9 -contains 'p.txt') "ok=$($r9.Ok) why=$($r9.Why)"
    Check '9b ... without the secret-shaped files' ($t9 -notcontains 'root.env.local.bak' -and $t9 -notcontains 'keys/id_ed25519') ($t9 -join ',')
    $h9 = Held 'repo' 's9' 'keys/id_ed25519'
    Check '9c ... which are held, byte-identical, before the slot can be removed' ((Test-Path -LiteralPath $h9) -and (Sha256 $h9) -eq (Sha256 "$wt9\keys\id_ed25519") -and (Test-Path -LiteralPath (Held 'repo' 's9' 'root.env.local.bak'))) $h9
  } else { Check '9 worktree.ps1 has Save-ParkedSlot' $false }

  # ---- 10. git-autosync's pre-move snapshot (Save-LocalSnapshot) and park snapshot (Save-Snapshot) ---------------------
  $fn10 = @(Get-AstFunctions (Join-Path $Bin 'git-autosync.ps1') @('G', 'Invoke-GitBounded', 'Iso', 'Write-DaemonJournal', 'Save-LocalSnapshot', 'Save-Snapshot'))
  Check '10a git-autosync snapshot functions are extractable' ($fn10.Count -eq 6) "found $($fn10.Count) of 6"
  if ($fn10.Count -eq 6) {
    foreach ($f in $fn10) { . ([scriptblock]::Create($f.Extent.Text)) }
    function Write-Log([string]$repo, [string]$msg) { }
    function Get-Visibility { 'private' }
    $CoordRoot = $env:AGENTQ_HOME; $ParkRoot = Join-Path $tmp 'gas-park'; $BackupUrl = ''
    $a = New-Repo 'arepo'
    Write-File "$($a.repo)\.env.production" "X=$fixture`n"
    Write-File "$($a.repo)\keep.txt" "k`n"
    $s10 = Save-LocalSnapshot $a.repo 'arepo' 'origin'
    $t10 = if ($s10) { Tree $a.repo $s10.ref } else { @() }
    Check '10b the pre-move snapshot is pushed with the work and without the secret file' ($s10 -and $s10.pushed -and $t10 -contains 'keep.txt' -and $t10 -notcontains '.env.production') "snap=$($s10 | ConvertTo-Json -Compress) tree=$($t10 -join ',')"
    Check '10c the file left out is held before the move' ((Test-Path -LiteralPath (Held 'arepo' 'shared-clone' '.env.production')) -and (Sha256 (Held 'arepo' 'shared-clone' '.env.production')) -eq (Sha256 "$($a.repo)\.env.production"))
    Write-File "$($a.repo)\tok.txt" "token = $tok`n"
    $s10b = Save-Snapshot $a.repo 'arepo' 'origin'
    $pushedPark = @(git -C $a.repo ls-remote $a.bare 'refs/heads/backup/shared-clone/*' 2>$null)
    Check '10d a park snapshot carrying a token returns nothing (nothing parked or moved) and is never pushed' ($null -eq $s10b -and $pushedPark.Count -eq 0) "snap=$s10b pushed=$($pushedPark -join ',')"
  }
  Check '11 no fixture content or token anywhere in the journal' (-not (JournalText).Contains($fixture) -and -not (JournalText).Contains($tok))
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL OK'
