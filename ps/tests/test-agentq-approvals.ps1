#requires -Version 7
# Hermetic suite for `agentq approvals` (bin\agentq-approvals.ps1): a temporary AGENTQ_HOME holding one
# request of every state, then the listing, -All, -Json and -Prune are checked against it. Nothing of
# the real coordination state is read or written. Ends with a mutation control: the same checks run
# against a copy of the script whose expiry test is inverted, and must fail.
param(
    [string]$Script = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\agentq-approvals.ps1')
)
$ErrorActionPreference = 'Continue'
$script:pass = 0; $script:fail = 0
function Ok([string]$n) { $script:pass++; Write-Output "PASS $n" }
function Bad([string]$n, [string]$why) { $script:fail++; Write-Output "FAIL $n :: $why" }
function Check([string]$n, [bool]$cond, [string]$why = '') { if ($cond) { Ok $n } else { Bad $n $why } }

if (-not (Test-Path -LiteralPath $Script)) { Write-Output "FAIL the script under test is missing: $Script"; exit 1 }

$home0 = Join-Path ([IO.Path]::GetTempPath()) ("aq-approvals-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$oldHome = $env:AGENTQ_HOME

function Iso([datetime]$d) { $d.ToUniversalTime().ToString('o') }
function Put([string]$dir, [string]$name, $obj) { [IO.File]::WriteAllText((Join-Path $dir $name), ($obj | ConvertTo-Json -Depth 4 -Compress), [Text.UTF8Encoding]::new($false)) }
function ExactPattern([string]$c) { '(?-i)\A' + ([regex]::Escape($c) -replace ',', '\x2c') + '\z' }

# One request of every state. Times are relative to now, so the suite does not age.
function New-Fixture([string]$root) {
    $dir = Join-Path $root 'approvals'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $now = (Get-Date).ToUniversalTime()
    # pending edit ticket, asked 5 min ago, decidable for 55 more
    Put $dir 'p-edit.json' ([ordered]@{ id = 'p-edit'; at = (Iso $now.AddMinutes(-5)); scope = @('ps/hooks/**', 'AGENTS.md'); purpose = 'guard text'; hours = 2; session = 'term-1'; host = 'BOX'; repo = 'agentq'; expires_at = (Iso $now.AddMinutes(55)) })
    # unanswered and long expired (30 days)
    Put $dir 'x-old.json' ([ordered]@{ id = 'x-old'; at = (Iso $now.AddDays(-30)); scope = @('docs/**'); purpose = 'stale'; hours = 2; session = 'term-2'; host = 'BOX'; repo = 'codai'; expires_at = (Iso $now.AddDays(-30).AddHours(1)) })
    # unanswered, expired 2 hours ago (recent: must be listed, must NOT be pruned at 7 days)
    Put $dir 'x-new.json' ([ordered]@{ id = 'x-new'; at = (Iso $now.AddHours(-3)); scope = @('src/**'); purpose = 'missed'; hours = 2; session = 'term-2'; host = 'BOX'; repo = 'codai'; expires_at = (Iso $now.AddHours(-2)) })
    # approved exact-command ticket, answered 20 min ago, valid 1 h, used twice inside its window
    $cmd = 'gsutil rm gs://bucket/a,b'
    Put $dir 'a-cmd.json' ([ordered]@{ id = 'a-cmd'; at = (Iso $now.AddMinutes(-25)); scope = @(); purpose = 'dead object'; hours = 1; session = 'term-3'; host = 'BOX'; repo = 'codai'; expires_at = (Iso $now.AddMinutes(35)); kind = 'command'; match = @((ExactPattern $cmd)); wider = $false; command = $cmd })
    Put $dir 'a-cmd.verdict.json' ([ordered]@{ verdict = 'approved'; at = (Iso $now.AddMinutes(-20)); by = 'owner'; ticket_exit = 0; mint_ms = 900 })
    # approved WIDER pattern, ended 10 days ago
    Put $dir 'a-wide.json' ([ordered]@{ id = 'a-wide'; at = (Iso $now.AddDays(-11)); scope = @(); purpose = 'cleanup'; hours = 24; session = 'term-4'; host = 'BOX'; repo = 'codai'; expires_at = (Iso $now.AddDays(-11).AddHours(1)); kind = 'command'; match = @('gsutil rm gs://tmp-.*'); wider = $true })
    Put $dir 'a-wide.verdict.json' ([ordered]@{ verdict = 'approved'; at = (Iso $now.AddDays(-11).AddMinutes(2)); by = 'owner'; ticket_exit = 0; mint_ms = 800 })
    # denied 1 hour ago
    Put $dir 'd-den.json' ([ordered]@{ id = 'd-den'; at = (Iso $now.AddMinutes(-70)); scope = @('.github/**'); purpose = 'ci'; hours = 2; session = 'term-5'; host = 'BOX'; repo = 'axiom'; expires_at = (Iso $now.AddMinutes(-10)) })
    Put $dir 'd-den.verdict.json' ([ordered]@{ verdict = 'denied'; at = (Iso $now.AddMinutes(-60)); by = 'owner'; ticket_exit = -1; mint_ms = 0 })
    # approved but the mint failed, 30 min ago
    Put $dir 'm-fail.json' ([ordered]@{ id = 'm-fail'; at = (Iso $now.AddMinutes(-40)); scope = @('rules/**'); purpose = 'rule'; hours = 2; session = 'term-6'; host = 'BOX'; repo = 'codai'; expires_at = (Iso $now.AddMinutes(20)) })
    Put $dir 'm-fail.verdict.json' ([ordered]@{ verdict = 'approved'; at = (Iso $now.AddMinutes(-30)); by = 'owner'; ticket_exit = 98; mint_ms = 300 })
    # not a request at all
    [IO.File]::WriteAllText((Join-Path $dir 'junk.json'), 'not json {')
    # litter: a verdict with no request and a half-written tmp, both 30 days old; a fresh tmp
    Put $dir 'gone.verdict.json' ([ordered]@{ verdict = 'denied'; at = (Iso $now.AddDays(-30)) })
    [IO.File]::WriteAllText((Join-Path $dir 'half.json.tmp'), '{')
    [IO.File]::WriteAllText((Join-Path $dir 'fresh.json.tmp'), '{')
    foreach ($n in 'gone.verdict.json', 'half.json.tmp') { (Get-Item -LiteralPath (Join-Path $dir $n)).LastWriteTimeUtc = $now.AddDays(-30) }
    # the guard's record of refused commands lives in a sub-directory: it is not a request and stays
    New-Item -ItemType Directory -Force -Path (Join-Path $dir 'refused') | Out-Null
    Put (Join-Path $dir 'refused') '0123456789ab.json' ([ordered]@{ id = '0123456789ab'; cmd = $cmd; why = 'Object storage delete' })
    # the uses journal: two uses of the exact command inside the window, one BEFORE the ticket, one of
    # another command inside the window, one of a longer command inside the window
    $uses = @(
        [ordered]@{ cmd = $cmd; why = 'x'; ts = (Iso $now.AddMinutes(-15)); tool = 't'; session = 's' },
        [ordered]@{ cmd = $cmd; why = 'x'; ts = (Iso $now.AddMinutes(-5)); tool = 't'; session = 's' },
        [ordered]@{ cmd = $cmd; why = 'x'; ts = (Iso $now.AddDays(-2)); tool = 't'; session = 's' },
        [ordered]@{ cmd = 'gsutil rm gs://other/x'; why = 'x'; ts = (Iso $now.AddMinutes(-4)); tool = 't'; session = 's' },
        [ordered]@{ cmd = "$cmd --all"; why = 'x'; ts = (Iso $now.AddMinutes(-3)); tool = 't'; session = 's' }
    ) | ForEach-Object { $_ | ConvertTo-Json -Compress }
    [IO.File]::WriteAllLines((Join-Path $root 'command-ticket-uses.jsonl'), [string[]]$uses)
    return $dir
}

function Run([string]$scriptPath, [string[]]$argv) {
    $out = & pwsh -NoProfile -File $scriptPath @argv 2>&1
    [pscustomobject]@{ code = $LASTEXITCODE; lines = @($out | ForEach-Object { "$_" }); text = (@($out | ForEach-Object { "$_" }) -join "`n") }
}

# The checks, as a function of the script under test, so the mutation control can re-run them.
function Invoke-Checks([string]$scriptPath, [string]$tag) {
    $root = Join-Path $home0 $tag
    $dir = New-Fixture $root
    $env:AGENTQ_HOME = $root
    $before = @(Get-ChildItem -LiteralPath $dir -Recurse -File | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" })

    # --- 1. the default listing
    $r = Run $scriptPath @()
    Check "$tag 1a exit 0 and a summary line with the pending count" ($r.code -eq 0 -and $r.lines[0] -match '^approvals: 1 pending, ') $r.text
    $idx = { param($id) for ($i = 0; $i -lt $r.lines.Count; $i++) { if ($r.lines[$i] -match "\s$([regex]::Escape($id))\s") { return $i } }; -1 }
    Check "$tag 1b the pending request is the first row" ($r.lines[1] -match '^\s+PENDING\s+p-edit\s+edit\s+asked .* by term-1 in agentq$') ($r.lines[1])
    Check "$tag 1c its paths, purpose and how long it stays decidable are shown" ($r.text -match 'paths: ps/hooks/\*\*, AGENTS\.md' -and $r.text -match 'purpose: guard text' -and $r.text -match 'decidable for another 5\d min') $r.text
    Check "$tag 1d recent rows are listed, old ones are not" ((& $idx 'x-new') -gt 0 -and (& $idx 'a-cmd') -gt 0 -and (& $idx 'd-den') -gt 0 -and (& $idx 'm-fail') -gt 0 -and (& $idx 'x-old') -lt 0 -and (& $idx 'a-wide') -lt 0) $r.text
    Check "$tag 1e an unanswered request past its expiry is EXPIRED, not pending" ($r.text -match '(?m)^\s+EXPIRED\s+x-new\s') $r.text
    Check "$tag 1f the approved command ticket shows the command and 2 uses (not the earlier one, another command, or a longer one)" ($r.text -match 'command: gsutil rm gs://bucket/a,b' -and $r.text -match 'ticket valid until .* left\); let 2 guarded command\(s\) through') $r.text
    Check "$tag 1g denied and mint-failed say that nothing is valid" ($r.text -match '(?m)^\s+DENIED\s+d-den\s' -and $r.text -match 'nothing was minted' -and $r.text -match '(?m)^\s+MINT-FAILED\s+m-fail\s' -and $r.text -match 'no ticket is valid') $r.text
    Check "$tag 1h the guard's refused-command record is not listed as a request" ($r.text -notmatch '0123456789ab') $r.text

    # --- 2. -All
    $a = Run $scriptPath @('-All')
    Check "$tag 2a -All lists every request on record, the unreadable file included" ($a.text -match '(?m)^\s+EXPIRED\s+x-old\s' -and $a.text -match '(?m)^\s+APPROVED\s+a-wide\s+pattern\s' -and $a.text -match '(?m)^\s+UNREADABLE\s+junk\s' -and $a.lines[0] -match ' 8 on record$') $a.text
    Check "$tag 2b a pattern ticket is marked as wider than one command and as ended" ($a.text -match 'pattern \(WIDER than one command\): gsutil rm gs://tmp-\.\*' -and $a.text -match 'ticket ended ') $a.text

    # --- 3. -Json
    $j = Run $scriptPath @('-All', '-Json')
    $rows = $null
    try { $rows = @($j.text | ConvertFrom-Json -DateKind String) } catch { }
    $byId = @{}; foreach ($x in @($rows)) { $byId["$($x.id)"] = $x }
    Check "$tag 3a -Json is one array with a row per request" ($j.code -eq 0 -and @($rows).Count -eq 8) $j.text
    Check "$tag 3b states and uses in -Json" ("$($byId['p-edit'].status)" -ceq 'pending' -and "$($byId['x-old'].status)" -ceq 'expired' -and "$($byId['a-cmd'].status)" -ceq 'approved' -and $byId['a-cmd'].uses -eq 2 -and "$($byId['a-cmd'].kind)" -ceq 'command' -and "$($byId['a-wide'].kind)" -ceq 'pattern' -and "$($byId['m-fail'].status)" -ceq 'mint-failed' -and "$($byId['d-den'].status)" -ceq 'denied' -and "$($byId['junk'].status)" -ceq 'unreadable' -and $null -eq $byId['p-edit'].uses) $j.text

    # --- 4. listing wrote nothing
    $after = @(Get-ChildItem -LiteralPath $dir -Recurse -File | ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" })
    Check "$tag 4 three listings changed no file" ((Compare-Object $before $after).Count -eq 0) ((Compare-Object $before $after | Out-String))

    # --- 5. -Prune
    $p = Run $scriptPath @('-Prune')
    $left = @(Get-ChildItem -LiteralPath $dir -File | ForEach-Object Name | Sort-Object)
    $want = @('a-cmd.json', 'a-cmd.verdict.json', 'd-den.json', 'd-den.verdict.json', 'fresh.json.tmp', 'junk.json', 'm-fail.json', 'm-fail.verdict.json', 'p-edit.json', 'x-new.json') | Sort-Object
    Check "$tag 5a -Prune removes what ended more than 7 days ago (x-old, a-wide + verdict) and old litter, nothing else" ($p.code -eq 0 -and ($left -join ',') -ceq ($want -join ',')) "left=$($left -join ',') out=$($p.text)"
    Check "$tag 5b -Prune says what it removed" ($p.lines[0] -match '^approvals pruned: 2 request\(s\) .* 2 stray file\(s\); 6 kept$' -and $p.text -match 'removed x-old\s+expired' -and $p.text -match 'removed a-wide\s+approved') $p.text
    Check "$tag 5c the refused-command record and the uses journal are untouched" ((Test-Path -LiteralPath (Join-Path $dir 'refused\0123456789ab.json')) -and (Test-Path -LiteralPath (Join-Path $root 'command-ticket-uses.jsonl'))) ''
    $p0 = Run $scriptPath @('-Prune', '-Days', '0', '-Json')
    $left0 = @(Get-ChildItem -LiteralPath $dir -File -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' } | ForEach-Object Name | Sort-Object)
    $pj = $null; try { $pj = $p0.text | ConvertFrom-Json } catch { }
    Check "$tag 5d -Days 0 removes everything that has ended, and NEVER a pending request or a live ticket" (($left0 -join ',') -ceq 'a-cmd.json,p-edit.json' -and $pj -and @($pj.removed).Count -eq 4 -and (Test-Path -LiteralPath (Join-Path $dir 'a-cmd.verdict.json'))) "left=$($left0 -join ',') out=$($p0.text)"

    # --- 6. an empty store
    $env:AGENTQ_HOME = Join-Path $home0 "$tag-empty"
    $e = Run $scriptPath @()
    Check "$tag 6 no approvals directory: exit 0, 0 pending, nothing created" ($e.code -eq 0 -and $e.lines[0] -match '^approvals: 0 pending, 0 other shown, 0 on record$' -and -not (Test-Path -LiteralPath $env:AGENTQ_HOME)) $e.text
}

try {
    New-Item -ItemType Directory -Force -Path $home0 | Out-Null
    Invoke-Checks $Script 'real'
    $realFail = $script:fail

    # --- mutation control: with the expiry test inverted, an unanswered old request reads as pending,
    # so the checks above must fail (1a/1e/2a/3b/5a at least). The copy lives in the fixture.
    $src = [IO.File]::ReadAllText($Script)
    $needle = 'elseif ($expires -and $now -gt $expires) { $status = ''expired'' }'
    if (-not $src.Contains($needle)) { Bad 'M0 the mutation anchor exists in the script' 'the expiry line changed - update the mutation control' }
    else {
        $mut = Join-Path $home0 'agentq-approvals.mutant.ps1'
        [IO.File]::WriteAllText($mut, $src.Replace($needle, 'elseif ($expires -and $now -lt $expires) { $status = ''expired'' }'))
        $passBefore = $script:pass; $failBefore = $script:fail
        $mutOut = @(Invoke-Checks $mut 'mutant')
        $mutFails = $script:fail - $failBefore
        # the mutant's own PASS/FAIL lines are not this suite's verdict
        $script:pass = $passBefore; $script:fail = $failBefore
        Check 'M1 inverting the expiry test breaks the suite (the state checks are load-bearing)' ($mutFails -ge 3) "mutant failed only $mutFails checks: $(@($mutOut | Where-Object { $_ -match '^FAIL' }) -join ' / ')"
    }
}
finally {
    $env:AGENTQ_HOME = $oldHome
    Remove-Item -Recurse -Force -LiteralPath $home0 -ErrorAction SilentlyContinue
}

Write-Output "pass=$($script:pass) fail=$($script:fail)"
if ($script:fail) { exit 1 }
Write-Output 'ALL PASS'
exit 0
