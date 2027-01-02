# Regression tests for `agentq land` on brivio (2026-10-15):
#  1. the CHANGELOG union must be BYTE-exact: the old resolver piped the stages through PowerShell
#     (native output decoded with the console code page, CP437) and re-wrote them as UTF-8, so every
#     non-ASCII byte became 2-3 bytes on each land (brivio CHANGELOG 24 MB -> 124 MB, GitHub GH001);
#  2. land refuses to push (exit 8) when a CHANGELOG blob grows past 1.5x its size on origin;
#  3. a backup whose push origin refuses falls back to a verified local bundle instead of throwing
#     "could not be verified (got '')" and wedging every later land/unlease.
# Isolated: AGENTQ_HOME, CODAI_WT_ROOT and AGENTQ_CONFIG point into %TEMP%; a bare repo = origin.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqland-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_SESSION = 'test-L'
$cfg = Join-Path $tmp 'cfg.json'
New-Item -ItemType Directory -Force $tmp | Out-Null
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
$utf8 = [Text.UTF8Encoding]::new($false)
$script:Line = '- intrare 11999: factură, ș ț ă î â — „ghilimele” și emoji 🚀 pentru contabilitate'
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
# $IsWindows is a PS7 automatic variable and is $null under 5.1 (Windows-only), so resolve it explicitly.
$isWinHost = if ($PSVersionTable.PSEdition -eq 'Core') { [bool]$IsWindows } else { $true }
function BlobSize([string]$rev) { [long]"$(git -C $repo cat-file -s $rev)".Trim() }
function BlobText([string]$rev) {
  # A shell redirection keeps the raw bytes (no PowerShell decoding of native output): cmd on Windows, sh on POSIX.
  $f = Join-Path $tmp ('blob-' + [guid]::NewGuid().ToString('N'))
  if ($isWinHost) { cmd /c "git -C `"$repo`" cat-file -p $rev > `"$f`"" }
  else { & sh -c "git -C '$repo' cat-file -p $rev > '$f'" }
  $t = $utf8.GetString([IO.File]::ReadAllBytes($f)); Remove-Item $f; $t
}
function Prepend([string]$dir, [string]$entry) {
  $p = Join-Path $dir 'CHANGELOG.md'; $t = [IO.File]::ReadAllText($p, $utf8)
  [IO.File]::WriteAllText($p, $t.Replace("# Changelog`n`n", "# Changelog`n`n$entry`n"), $utf8)
}
function NewTopic([string]$name) {
  git -C $tw fetch -q origin
  git -C $tw checkout -q -B $name origin/dev 2>$null
}

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config user.email t@t; git -C $repo config user.name t; git -C $repo config core.autocrlf false
# A big CHANGELOG full of Romanian diacritics + emoji (UTF-8 multi-byte), shaped like brivio's.
$sb = [Text.StringBuilder]::new("# Changelog`n`n## [0.1.0]`n")
for ($i = 0; $i -lt 12000; $i++) { [void]$sb.Append($script:Line.Replace('11999', "$i") + "`n") }
[IO.File]::WriteAllText((Join-Path $repo 'CHANGELOG.md'), $sb.ToString(), $utf8)
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add a.txt CHANGELOG.md; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$tw = Join-Path $tmp 'topic'
git -C $repo worktree add -q --detach $tw origin/dev 2>$null
git -C $tw config user.email t@t; git -C $tw config user.name t; git -C $tw config core.autocrlf false
Push-Location $repo
try {
  # --- 1. union on a big UTF-8 CHANGELOG is byte-exact ---------------------------------------
  NewTopic 'topic1'
  Prepend $tw '## [0.1.2] — topic: corecție „ș”'
  Set-Content (Join-Path $tw 't.txt') 't'; git -C $tw add CHANGELOG.md t.txt; git -C $tw commit -qm 'topic 0.1.2'
  git -C $tw push -q origin topic1 2>$null
  # dev moved past the topic's version with its own entry at the same spot -> CHANGELOG conflict
  Prepend $repo '## [0.1.1] — dev: îmbunătățire'
  git -C $repo add CHANGELOG.md; git -C $repo commit -qm 'dev 0.1.1'; git -C $repo push -q origin dev 2>$null
  $before = BlobSize 'origin/dev:CHANGELOG.md'
  $o = AQ land -Branch topic1 -Onto dev -Purpose 'land big changelog'
  Check 'land with CHANGELOG conflict exits 0' ($code -eq 0) $o
  git -C $repo fetch -q origin
  $after = BlobSize 'origin/dev:CHANGELOG.md'
  Check 'CHANGELOG did not blow up (< before + 1 KB)' ($after -lt $before + 1024) "before=$before after=$after"
  $txt = BlobText 'origin/dev:CHANGELOG.md'
  Check 'both entries kept, UTF-8 intact' ($txt.Contains('## [0.1.2] — topic: corecție „ș”') -and $txt.Contains('## [0.1.1] — dev: îmbunătățire')) $txt.Substring(0, [Math]::Min(300, $txt.Length))
  Check 'old lines byte-identical (diacritics + emoji)' ($txt.Contains($script:Line + "`n"))
  Check 'no conflict markers' (-not ($txt -match '(?m)^(<{7}|>{7}|={7})( |$)'))
  Check 'no mojibake (no U+2500 box-drawing chars)' (-not ($txt -match '[\u2500-\u257F]'))
  Check 'land slot lease released' (-not (Test-Path (Join-Path $env:AGENTQ_HOME 'leases\repo\land.json')))

  # --- 2. a CHANGELOG growing > 1.5x is refused, nothing pushed -------------------------------
  NewTopic 'topic2'
  $p = Join-Path $tw 'CHANGELOG.md'; $t = [IO.File]::ReadAllText($p, $utf8)
  [IO.File]::WriteAllText($p, $t + $t, $utf8)
  git -C $tw commit -qam 'doubled changelog'; git -C $tw push -q origin topic2 2>$null
  $tip = (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0]
  $o = AQ land -Branch topic2 -Onto dev -Purpose 'land doubled'
  $tip2 = (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0]
  Check 'oversized CHANGELOG -> exit 8' ($code -eq 8) $o
  Check 'oversized: message names the file and the 1.5x limit' ($o -match 'CHANGELOG\.md' -and $o -match '1\.5x') $o
  Check 'oversized: nothing pushed' ($tip -eq $tip2)
  $j = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'land-oversized' })
  Check 'oversized: journaled' ($j.Count -eq 1)
  $bk = @(git -C $repo --git-dir=$bare for-each-ref --format='%(objectname)' refs/backup/wt/repo/land)
  Check 'oversized: the bad result is not backed up to origin' (-not @($bk | Where-Object { (git --git-dir=$bare cat-file -s "${_}:CHANGELOG.md") -gt 1.5 * $before }).Count)

  # --- 2b. a SMALL per-package CHANGELOG may grow by one entry (the factor alone refused it) -----
  # github 2026-11-17: five kit packages of ~200 bytes could not land a one-line release entry, because
  # 1.5x of 200 bytes is 300 and any entry is bigger. The allowance is now max(1.5x, old + 4 KB).
  $pkg = Join-Path $repo 'packages\webhooks'
  New-Item -ItemType Directory -Force $pkg | Out-Null
  [IO.File]::WriteAllText((Join-Path $pkg 'CHANGELOG.md'), "# @codai/webhooks`n`n## 0.1.0`n`n- Initial release.`n", $utf8)
  # land moved dev on origin in the cases above, so start the fixture from what origin actually has
  git -C $repo fetch -q origin
  git -C $repo checkout -q -B dev origin/dev 2>$null
  $fixture = @()
  $fixture += @(& git -C $repo add packages 2>&1 | ForEach-Object { "$_" })
  $fixture += @(& git -C $repo commit -qm 'small package changelog on dev' 2>&1 | ForEach-Object { "$_" })
  $fixture += @(& git -C $repo push origin dev 2>&1 | ForEach-Object { "$_" })
  Check 'small CHANGELOG: the fixture commit reached origin' ((git --git-dir=$bare rev-parse dev) -eq (git -C $repo rev-parse HEAD)) ($fixture -join ' | ')
  git -C $tw fetch -q origin
  $co = @(& git -C $tw checkout -q -B topic4 origin/dev 2>&1 | ForEach-Object { "$_" }) -join ' '
  $sp = Join-Path $tw 'packages\webhooks\CHANGELOG.md'
  Check 'small CHANGELOG: fixture present in the topic worktree' (Test-Path $sp) $co
  $st = [IO.File]::ReadAllText($sp, $utf8)
  [IO.File]::WriteAllText($sp, $st.Replace("## 0.1.0", "## 0.1.1`n`n- Metadata release: no behaviour changes.`n`n## 0.1.0"), $utf8)
  git -C $tw commit -qam 'small changelog entry'; git -C $tw push -q origin topic4 2>$null
  $o = AQ land -Branch topic4 -Onto dev -Purpose 'land a small changelog entry'
  Check 'small CHANGELOG + one entry -> exit 0' ($code -eq 0) $o
  git -C $repo fetch -q origin
  Check 'small CHANGELOG: the entry is on dev' ((BlobText 'origin/dev:packages/webhooks/CHANGELOG.md').Contains('0.1.1'))

  # --- 2c. tracker CSVs merge row by row through the repo's declared driver (ADR 0038 L3b) -----------
  # Two lands that edit ADJACENT rows of one CSV conflict in git's text merge. The repo's .gitattributes names a
  # driver; with agentq's landMergeDrivers.<repo> declaring it, the land passes `-c merge.<n>.driver` (read from
  # origin/dev, never from the topic) and both rows land. Without the key git's text merge applies, as before.
  git -C $repo fetch -q origin
  git -C $repo checkout -q -B dev origin/dev 2>$null
  $drvText = @'
import { readFileSync, writeFileSync } from 'node:fs';
const [o, a, b] = process.argv.slice(2);
const rows = (p) => readFileSync(p, 'utf8').split('\n').filter((l) => l !== '');
const key = (l) => l.split(',')[0];
const O = new Map(rows(o).map((l) => [key(l), l]));
const B = new Map(rows(b).map((l) => [key(l), l]));
let conflict = false;
const out = rows(a).map((l) => {
  const k = key(l), lo = O.get(k), lb = B.get(k);
  if (lo === undefined || lb === undefined || lb === lo || lb === l) return l;
  if (l === lo) return lb;
  conflict = true;
  return l;
});
writeFileSync(a, out.join('\n') + '\n');
process.exit(conflict ? 1 : 0);
'@
  New-Item -ItemType Directory -Force (Join-Path $repo 'scripts\ci'), (Join-Path $repo 'plan') | Out-Null
  [IO.File]::WriteAllText((Join-Path $repo 'scripts\ci\row-merge.mjs'), $drvText.Replace("`r`n", "`n"), $utf8)
  [IO.File]::WriteAllText((Join-Path $repo '.gitattributes'), "plan/**/*.csv merge=csvrow`n", $utf8)
  [IO.File]::WriteAllText((Join-Path $repo 'plan\track.csv'), "id,status`nr1,todo`nr2,todo`nr3,todo`nr4,todo`nr5,todo`n", $utf8)
  git -C $repo add .gitattributes scripts plan; git -C $repo commit -qm 'tracker csv + its row driver'; git -C $repo push -q origin dev 2>$null
  function Set-Row([string]$dir, [string]$id, [string]$status, [string]$file = 'plan\track.csv') {
    $p = Join-Path $dir $file
    [IO.File]::WriteAllText($p, ([IO.File]::ReadAllText($p, $utf8) -replace "(?m)^$id,[^\n]*", "$id,$status"), $utf8)
  }
  NewTopic 'csv1'; Set-Row $tw 'r2' 'done-topic'; git -C $tw commit -qam 'csv1: r2'; git -C $tw push -q origin csv1 2>$null
  git -C $repo pull -q --no-rebase origin dev 2>$null; Set-Row $repo 'r3' 'done-dev'; git -C $repo commit -qam 'dev: r3'; git -C $repo push -q origin dev 2>$null
  $o = AQ land -Branch csv1 -Onto dev -Purpose 'csv adjacent rows, no driver declared'
  Check 'csv: without landMergeDrivers an adjacent-row edit conflicts (exit 5), as before' ($code -eq 5) "$code :: $o"
  $evNone = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'land-merge-drivers' })
  Check 'csv: a repo with no landMergeDrivers entry journals no driver (every land so far)' ($evNone.Count -eq 0) ($evNone | ConvertTo-Json -Compress -Depth 5)
  $cfgKeep = Get-Content $cfg -Raw
  $c2 = $cfgKeep | ConvertFrom-Json -AsHashtable
  $c2['landMergeDrivers'] = @{ repo = @{ csvrow = @{ name = 'row merge (test)'; script = 'scripts/ci/row-merge.mjs'; command = 'node {script} %O %A %B %P' } } }
  ($c2 | ConvertTo-Json -Depth 10) | Set-Content $cfg
  try {
    NewTopic 'csv2'; Set-Row $tw 'r4' 'done-topic'; git -C $tw commit -qam 'csv2: r4'; git -C $tw push -q origin csv2 2>$null
    git -C $repo pull -q --no-rebase origin dev 2>$null; Set-Row $repo 'r5' 'done-dev'; git -C $repo commit -qam 'dev: r5'; git -C $repo push -q origin dev 2>$null
    $o = AQ land -Branch csv2 -Onto dev -Purpose 'csv adjacent rows, driver declared'
    Check 'csv: with landMergeDrivers the adjacent-row land lands (exit 0)' ($code -eq 0) "$code :: $o"
    git -C $repo fetch -q origin
    $landed = BlobText 'origin/dev:plan/track.csv'
    Check 'csv: both rows are on dev, merged row by row, no markers' (($landed -match '(?m)^r4,done-topic$') -and ($landed -match '(?m)^r5,done-dev$') -and ($landed -notmatch '<<<<<<<')) $landed
    $blob = "$(git -C $repo rev-parse 'origin/dev:scripts/ci/row-merge.mjs')".Trim()
    $ev = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'land-merge-drivers' })
    Check 'csv: the land journals the driver it merged with, once, read from origin/dev (its blob id)' (($ev.Count -eq 1) -and ("$($ev[0].drivers)" -match [regex]::Escape($blob))) ($ev | ConvertTo-Json -Compress -Depth 5)
  } finally { Set-Content $cfg $cfgKeep }

  # --- 2d. the main clone's checkout may lag origin/dev: the merges read origin/dev's attributes -----------
  # The precheck, the pre-gate and the batch absorb run merge-tree in the main clone, whose worktree .gitattributes
  # can be older than origin/<onto>. With a driver declared, agentq passes --attr-source=origin/<onto> (git >= 2.42),
  # so they merge as the land slot will. Here origin/dev learns a new pattern that the main clone's checkout lacks.
  NewTopic 'attrs'
  [IO.File]::WriteAllText((Join-Path $tw '.gitattributes'), "plan/**/*.csv merge=csvrow`ndocs/**/*.csv merge=csvrow`n", $utf8)
  New-Item -ItemType Directory -Force (Join-Path $tw 'docs') | Out-Null
  [IO.File]::WriteAllText((Join-Path $tw 'docs\rows.csv'), "id,status`nd1,todo`nd2,todo`nd3,todo`n", $utf8)
  git -C $tw add .gitattributes docs; git -C $tw commit -qm 'docs csv + its pattern'; git -C $tw push -q origin HEAD:dev 2>$null
  Check 'attr: the main clone''s checkout lags origin/dev (no docs pattern in its .gitattributes)' (-not ([IO.File]::ReadAllText((Join-Path $repo '.gitattributes'), $utf8) -match 'docs/')) ''
  NewTopic 'csv3'; Set-Row $tw 'd2' 'done-topic' 'docs\rows.csv'; git -C $tw commit -qam 'csv3: d2'; git -C $tw push -q origin csv3 2>$null
  NewTopic 'attrsdev'; Set-Row $tw 'd3' 'done-dev' 'docs\rows.csv'; git -C $tw commit -qam 'dev: d3'; git -C $tw push -q origin HEAD:dev 2>$null
  ($c2 | ConvertTo-Json -Depth 10) | Set-Content $cfg
  try {
    $o = AQ land -Branch csv3 -Onto dev -Purpose 'csv adjacent rows, the pattern newer on origin than in the main clone'
    Check 'attr: the land merges with origin/dev''s attributes, not the main clone''s older ones (exit 0)' ($code -eq 0) "$code :: $o"
    git -C $repo fetch -q origin
    $landed = BlobText 'origin/dev:docs/rows.csv'
    Check 'attr: both docs rows are on dev' (($landed -match '(?m)^d2,done-topic$') -and ($landed -match '(?m)^d3,done-dev$')) $landed
  } finally { Set-Content $cfg $cfgKeep }

  # --- 3. backup refused by origin -> verified local bundle, nothing wedged -----------------
  $hook = Join-Path $bare 'hooks\pre-receive'
  $hookText = @'
#!/bin/sh
while read o n r; do
  case "$r" in refs/backup/*) echo "remote: error: GH001: Large files detected." >&2; exit 1;; esac
done
exit 0
'@
  [IO.File]::WriteAllText($hook, $hookText.Replace("`r`n", "`n"), $utf8)
  $o = AQ lease -Purpose 'bk' -Json; $l = $o | Select-Object -Last 1 | ConvertFrom-Json
  Set-Content (Join-Path $l.path 'a.txt') 'dirty'
  $o = AQ unlease -Repo $l.path -LeaseId $l.leaseId
  Check 'unlease with a refused backup push -> exit 0' ($code -eq 0) $o
  Check 'unlease names the bundle fallback' ($o -match 'bundle') $o
  $bundles = @(Get-ChildItem (Join-Path $env:CODAI_WT_ROOT '_bundles') -Filter 'repo-task-*.bundle' -ErrorAction SilentlyContinue)
  Check 'fallback bundle written' ($bundles.Count -ge 1)
  if ($bundles) {
    & git -C $repo bundle verify -q "$($bundles[0].FullName)" 2>$null
    Check 'fallback bundle verifies' ($LASTEXITCODE -eq 0)
    $heads = (& git bundle list-heads "$($bundles[0].FullName)") -join "`n"
    $sha = ("$heads" -split '\s+')[0]
    & git -C $repo fetch -q "$($bundles[0].FullName)" $sha 2>$null
    Check 'bundle holds the dirty edit' ((& git -C $repo show "${sha}:a.txt") -eq 'dirty')
  }
  $j = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'backup' } | Select-Object -Last 1)
  Check 'journal records the refused push + bundle' ("$($j.pushError)" -match 'GH001' -and "$($j.bundle)" -match '\.bundle$') ($j | ConvertTo-Json -Compress)

  # --- 4. the next land after all that still works -------------------------------------------
  NewTopic 'topic3'
  Prepend $tw '## [0.1.3] — după refuz'
  git -C $tw commit -qam 'topic 0.1.3'; git -C $tw push -q origin topic3 2>$null
  git -C $repo pull -q --no-rebase origin dev 2>$null
  Prepend $repo '## [0.1.2b] — dev iar'
  git -C $repo add CHANGELOG.md; git -C $repo commit -qm 'dev 0.1.2b'; git -C $repo push -q origin dev 2>$null
  $o = AQ land -Branch topic3 -Onto dev -Purpose 'land after refusal'
  Check 'land after a refused land + refused backup exits 0' ($code -eq 0) $o
  git -C $repo fetch -q origin
  $txt = BlobText 'origin/dev:CHANGELOG.md'
  Check 'third entry landed, still byte-exact' ($txt.Contains('## [0.1.3] — după refuz') -and $txt.Contains('## [0.1.2b] — dev iar') -and -not ($txt -match '[\u2500-\u257F]'))
} finally {
  Pop-Location
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
