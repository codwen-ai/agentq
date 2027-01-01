# agentq ask/reply/inbox (agentq-msgs.ps1): a directed channel between live agents. Synthetic state in
# %TEMP%; asserts addressing (session / slot / repo / any), that "asked nobody" is reported as such, the
# thread lifecycle (open -> answered -> reopened by the asker), the throttled delivery notice, that an
# unreadable -To fails with a message an agent can act on instead of silently writing a dead message, and
# that `inbox --watch` delivers a message written DURING its window and says which path it used - both the
# poll fallback (no daemon reachable) and the daemon wake path (a real daemon, sub-second).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqmsg-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'
$env:AGENTQ_SESSION = 'asker'
$cfg = Join-Path $tmp 'cfg.json'
'{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
$H = $env:AGENTQ_HOME
function Put([string]$rel, $obj) {
  $p = Join-Path $H $rel
  New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
  $text = if ($obj -is [string]) { $obj } else { $obj | ConvertTo-Json -Compress -Depth 6 }
  [IO.File]::WriteAllText($p, $text, [Text.UTF8Encoding]::new($false))
  $p
}
$jf = Join-Path $H 'journal.jsonl'
function JournalHas([string]$pat) { (Test-Path -LiteralPath $jf) -and (@(Get-Content -LiteralPath $jf) -join "`n") -match [regex]::Escape($pat) }
function InboxOf([string]$session, [string[]]$extra) {
  $env:AGENTQ_SESSION = $session
  $out = AQ inbox @extra
  $env:AGENTQ_SESSION = 'asker'
  $out
}

try {
  # ---- 1. ask to a session that is NOT live: kept, and the sender is told it reached nobody -----------
  $out = AQ ask -To session:nobody-here -Message 'are you editing the shared file?'
  $id1 = if ($out -match 'asked ([0-9a-f]{8}) to') { $Matches[1] } else { '' }
  Check 'ask prints a message id' ($id1.Length -eq 8) $out
  Check 'ask says reachable: 0 live agent' ($out -match 'reachable: 0 live agents') $out
  Check 'ask warns that nothing is live' ($out -match 'nothing live at session:nobody-here') $out
  Check 'ask is journaled' (JournalHas '"event":"ask"') ''
  Check 'the message file exists' (Test-Path -LiteralPath (Join-Path $H "msgs\$id1.json"))
  Check 'ask exit 0' ($script:code -eq 0) "exit=$($script:code)"

  # ---- 2. a live agent in the registry makes the count honest ----------------------------------------
  $null = Put 'agents\term-1.json' @{ v = 1; session = 'term-1'; repo = 'vitals'; lastSeen = ([DateTime]::UtcNow.ToString('o')) }
  $out = AQ ask -To repo:vitals -Message 'plumbing question about the runner-agent'
  $id2 = if ($out -match 'asked ([0-9a-f]{8}) to') { $Matches[1] } else { '' }
  Check 'repo address counts the live agent' ($out -match 'reachable: 1 live agent\b') $out
  Check 'repo message is addressed as repo:vitals' (Select-String -Path (Join-Path $H "msgs\$id2.json") -Pattern '"to":"repo:vitals"' -Quiet) ''

  # ---- 3. the addressee sees it and nobody else does -------------------------------------------------
  Check 'the session addressee sees it' ((InboxOf 'nobody-here') -match $id1) ''
  # The age column: ConvertFrom-Json -AsHashtable reads askedAt back as a [datetime], and re-stringifying
  # it to local time made every row one UTC offset too old ("2h" for a message asked this second, 2026-11-29).
  Check 'a just-asked message does not read hours old' ((InboxOf 'nobody-here') -match "$id1\s+\d{1,2}m\s") ((InboxOf 'nobody-here'))
  Check 'an unrelated session sees nothing' ((InboxOf 'term-1') -notmatch $id1) ''
  Check 'the repo agent sees the repo message' ((InboxOf 'term-1') -match $id2) ''
  Check 'the asker does not see its own ask' ((InboxOf 'asker') -notmatch $id1) ''

  # ---- 4. a lease address (slot:<repo>:<slot>) reaches the holder ------------------------------------
  $null = Put 'leases\graph-existence\task-1.json' @{ leaseId = 'aa11bb22'; repo = 'graph-existence'; slot = 'task-1'; role = 'task'; session = 'holder1'; pid = 1; procStart = ([DateTime]::UtcNow.ToString('o')) }
  $out = AQ ask -To slot:graph-existence:task-1 -Message 'may I rebase your branch before landing?'
  $id3 = if ($out -match 'asked ([0-9a-f]{8}) to') { $Matches[1] } else { '' }
  Check 'slot address accepted' ($id3.Length -eq 8) $out
  Check 'the lease holder sees it' ((InboxOf 'holder1') -match $id3) ''
  Check 'the lease repo is also an address' ((InboxOf 'holder1' @('-Id', $id3)) -match 'to slot:graph-existence:task-1') ''

  # ---- 5. -To any reaches every live agent except the asker -----------------------------------------
  $out = AQ ask -To any -Message 'freezing deploy:brivio:release for 10 minutes, speak now'
  Check 'any is counted across the registry' ($out -match 'reachable: 1 live agent') $out
  Check 'any is seen by another session' ((InboxOf 'term-1') -match 'freezing deploy') ''

  # ---- 6. thread lifecycle -------------------------------------------------------------------------
  $env:AGENTQ_SESSION = 'nobody-here'
  $out = AQ reply -Id $id1 -Message 'yes, but I will be done in 5 minutes'
  Check 'reply accepted' ($out -match "replied to $id1") $out
  $env:AGENTQ_SESSION = 'asker'
  Check 'reply is journaled' (JournalHas '"event":"reply"') ''
  Check 'the thread shows both messages' ((AQ inbox -Id $id1) -match 'yes, but I will be done in 5 minutes') ''
  Check 'answered is out of the default inbox' ((InboxOf 'nobody-here') -notmatch $id1) ''
  Check '-All still shows it' ((InboxOf 'nobody-here' @('-All')) -match $id1) ''
  # the asker replying reopens the thread (it is a follow-up, not an answer)
  $out = AQ reply -Id $id1 -Message 'thanks - one more: does that touch the tracker csv?'
  Check 'the asker replying reopens the thread' ($out -match 'now open for session:nobody-here') $out
  Check 'the reopened thread is back in the inbox' ((InboxOf 'nobody-here') -match $id1) ''

  # ---- 7. delivery notice, throttled ---------------------------------------------------------------
  # noticeMsgMin 0 = show on every call; 30 = the window that must suppress the repeat.
  $env:AGENTQ_SESSION = 'nobody-here'
  '{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0,"noticeMsgMin":0}' | Set-Content $cfg
  $o1 = AQ note -Message 'a working verb as the addressee'
  Check 'a working verb prints the inbox notice' ($o1 -match 'INBOX \d+ open message\(s\) for you') $o1
  '{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0,"noticeMsgMin":30}' | Set-Content $cfg
  $o2 = AQ note -Message 'again, inside the throttle window'
  Check 'the notice is throttled' ($o2 -notmatch 'INBOX \d+ open message\(s\)') $o2
  $env:AGENTQ_SESSION = 'asker'
  $o3 = AQ note -Message 'the asker has no open messages'
  Check 'no notice when nothing is addressed to me' ($o3 -notmatch 'INBOX \d+ open message\(s\)') $o3
  # an explicit inbox is never throttled and never consumed by the notice
  Check 'inbox is never throttled' ((InboxOf 'nobody-here') -match $id1) ''

  # ---- 7b. a process-scoped session gets no notice and leaves no stamp (2027-01-01) ------------------
  # job-start jobs and scheduled tasks run as nostable-<pid>-<start>, a new session on every agentq call: the stamp
  # was never found again, so each call read the whole store, printed the line and left one more .notice-* file.
  # The `any` message of section 5 is open and addressed to it, so the old code announced it here.
  '{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0,"noticeMsgMin":0}' | Set-Content $cfg
  $env:AGENTQ_SESSION = 'nostable-4242-1798700000'
  $o4 = AQ note -Message 'a job-start job acting on its own'
  $env:AGENTQ_SESSION = 'asker'
  Check 'a process-scoped session gets no inbox notice' ($o4 -notmatch 'INBOX \d+ open message\(s\)') $o4
  Check 'a process-scoped session leaves no notice stamp' (-not (Test-Path -LiteralPath (Join-Path $H 'msgs\.notice-nostable-4242-1798700000'))) ''

  # ---- 7c. the notice counts threads that moved in the last noticeMsgMaxAgeHours (48) ----------------
  # 'asker' has nothing else open (7 above), so the old thread alone decides whether a line is printed.
  $oldAt = [DateTime]::UtcNow.AddDays(-5)
  $oldRec = @{ v = 1; id = 'd0000old'; to = 'session:asker'; from = @{ session = 'old-sender' }; state = 'open'; message = 'a five-day-old question'; askedAt = $oldAt.ToString('o'); answers = @() }
  $oldFile = Put 'msgs\d0000old.json' $oldRec
  [IO.File]::SetLastWriteTimeUtc($oldFile, $oldAt)
  $o5 = AQ note -Message 'the asker acts while only a five-day-old thread is open'
  Check 'a thread older than noticeMsgMaxAgeHours is not announced' ($o5 -notmatch 'INBOX \d+ open message\(s\)') $o5
  Check 'inbox still lists the old open thread' ((InboxOf 'asker') -match 'd0000old') ''
  '{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0,"noticeMsgMin":0,"noticeMsgMaxAgeHours":0}' | Set-Content $cfg
  $o6 = AQ note -Message 'the same, with the age limit off'
  Check 'noticeMsgMaxAgeHours 0 announces it (every open thread, the old behaviour)' ($o6 -match 'INBOX 1 open message\(s\) for you - agentq inbox - d0000old') $o6
  '{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0,"noticeMsgMin":0}' | Set-Content $cfg
  # A follow-up today moves the thread: its age is its latest reply, not the ask.
  $oldRec['answers'] = @(@{ session = 'asker'; at = $oldAt.AddHours(1).ToString('o'); message = 'looking' }, @{ session = 'old-sender'; at = [DateTime]::UtcNow.ToString('o'); message = 'still need it' })
  $null = Put 'msgs\d0000old.json' $oldRec
  $o7 = AQ note -Message 'the asker acts after a follow-up today'
  Check 'an old thread with a reply today is announced' ($o7 -match 'INBOX 1 open message\(s\) for you - agentq inbox - d0000old') $o7
  $oldRec['state'] = 'answered'
  $null = Put 'msgs\d0000old.json' $oldRec
  '{"machineCap":2,"quickBurst":0,"agingMin":0,"idleYieldMin":0,"minFreeCommitGB":0,"noticeMsgMin":30}' | Set-Content $cfg

  # ---- 8. unreadable input fails loudly ------------------------------------------------------------
  $out = AQ ask -To 'session one two' -Message 'a message that cannot be addressed'
  Check 'a malformed -To exits 2' ($script:code -eq 2) "exit=$($script:code) $out"
  Check 'a malformed -To is explained' ($out -match 'must be repo:<name> \| session:<term-id>') $out
  $out = AQ ask -To repo:vitals -Message 'short'
  Check 'a too-short message exits 2' ($script:code -eq 2) "exit=$($script:code) $out"
  $out = AQ reply -Id deadbeef -Message 'answering nothing'
  Check 'replying to an unknown id exits 2' ($script:code -eq 2) "exit=$($script:code) $out"
  $out = AQ inbox -Id deadbeef
  Check 'reading an unknown thread exits 2' ($script:code -eq 2) "exit=$($script:code) $out"
  $out = AQ ask -To repo:vitals
  Check 'ask without a message exits 2' ($script:code -eq 2) "exit=$($script:code) $out"

  # ---- 9. machine-readable -------------------------------------------------------------------------
  $env:AGENTQ_SESSION = 'nobody-here'
  $js = AQ inbox -Json
  $env:AGENTQ_SESSION = 'asker'
  $ok = $false; try { $arr = $js | ConvertFrom-Json; $ok = @($arr).Count -ge 1 -and $arr[0].id } catch {}
  Check 'inbox -Json parses and carries ids' $ok $js

  # ---- 11. the store is read in ONE batch (2026-12-29) ---------------------------------------------
  # Show-MessageNotices reads every message on EVERY acting verb of a session with nothing open: one Read-MsgJson per
  # file cost 1.5 s for 822 messages; one batch costs 0.24 s. COUNTED, not timed, in a probe process that shadows
  # ConvertFrom-Json with a counting function (a function wins the command lookup): one parse per FILE before, now one
  # per batch plus one per file strict JSON rejects. Damaged files (NUL bytes left by a hard reset, a trailing comma)
  # must cost nothing and hide nothing. The bulk is addressed to a session no other check reads.
  for ($i = 1; $i -le 20; $i++) {
    $bulkId = 'b{0:d7}' -f $i
    $null = Put "msgs\$bulkId.json" @{ v = 1; id = $bulkId; to = 'session:bulk-only'; from = @{ session = 'asker' }; state = 'open'; message = "bulk message $i"; askedAt = ([DateTime]::UtcNow.ToString('o')); answers = @() }
  }
  [IO.File]::WriteAllBytes((Join-Path $H 'msgs\c0000nul.json'), [byte[]]::new(48))
  $null = Put 'msgs\c000comma.json' '{"v":1,"id":"c000comma","to":"session:nobody-here","state":"open","message":"never read"},'
  $msgFiles = @(Get-ChildItem -LiteralPath (Join-Path $H 'msgs') -Filter '*.json' -File)
  $oracle = @($msgFiles | ForEach-Object { try { $mo = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json -AsHashtable; if ($mo -is [hashtable] -and $mo['id']) { "$($mo['id'])" } } catch { } } | Sort-Object)
  $probe = Join-Path $tmp 'msgs-probe.ps1'
  Set-Content -LiteralPath $probe -Value @'
param([string]$Msgs, [string]$Store)
$ErrorActionPreference = 'Stop'
$Root = $Store
. $Msgs
$script:n = 0
function ConvertFrom-Json { $script:n++; if ($MyInvocation.ExpectingInput) { $input | Microsoft.PowerShell.Utility\ConvertFrom-Json @args } else { Microsoft.PowerShell.Utility\ConvertFrom-Json @args } }
$ids = @(Get-AllMsgs | ForEach-Object { "$($_['id'])" } | Sort-Object)
"$($script:n)|$($ids -join ',')"
'@
  $pr = "$(& pwsh -NoProfile -File $probe -Msgs (Join-Path (Split-Path -Parent $Aq) 'agentq-msgs.ps1') -Store $H 2>&1)".Trim()
  $calls = if ($pr -match '^(\d+)\|') { [int]$Matches[1] } else { -1 }
  $got = if ($pr -match '^\d+\|(.*)$') { $Matches[1] } else { '' }
  Check 'the store read returns exactly the messages a per-file read returns' ($oracle.Count -ge 21 -and $got -eq ($oracle -join ',')) "probe=$pr oracle=$($oracle -join ',')"
  Check "$($msgFiles.Count) message files cost one batch parse plus one per strict-JSON reject (<= 3), not one per file" ($calls -ge 1 -and $calls -le 3) "ConvertFrom-Json calls=$calls ($pr)"
  $env:AGENTQ_SESSION = 'nobody-here'
  $js2 = AQ inbox -Json
  $env:AGENTQ_SESSION = 'asker'
  Check 'damaged message files hide no open message' ($js2 -match $id1 -and $js2 -notmatch 'c000comma') $js2

  # ---- 10. inbox --watch: delivers during the window, and says which path ran ----------------------
  # `--watch` cannot be spelled before the verb: agentq.ps1's parser refuses an unknown flag (exit 2)
  # before the verb runs, so the flags travel on the '--' channel. Verified live 2026-11-29.
  $out = AQ inbox --watch
  Check 'a bare --watch is refused by the parser' ($script:code -ne 0) "exit=$($script:code) $out"
  # A decoy discovery file pointing at a closed port: the daemon is unreachable, so the watcher MUST fall
  # back to polling. That is the documented contract (a broken daemon costs punctuality, never a message),
  # and it makes 'via=poll' a real assertion instead of a guess about whether a daemon happens to be up.
  $null = Put 'daemon.json' @{ v = 1; url = 'http://127.0.0.1:1/'; token = 'decoy'; pid = 1; protocol = 'acp-lock/0.1' }
  $env:AGENTQ_SESSION = 'watcher'
  $watchOut = Join-Path $tmp 'watch.out'
  $watchErr = Join-Path $tmp 'watch.err'
  $wp = Start-Process -PassThru -NoNewWindow -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $Aq, 'inbox', '--', '--watch', '--timeout', '20') -RedirectStandardOutput $watchOut -RedirectStandardError $watchErr
  # The watcher prints the backlog BEFORE it waits, so a fixed sleep cannot prove it is armed. Its own
  # armed line on stderr is the only honest signal.
  $armed = $false
  for ($i = 0; $i -lt 120; $i++) {
    Start-Sleep -Milliseconds 100
    if ((Test-Path -LiteralPath $watchErr) -and ((Get-Content -LiteralPath $watchErr -Raw) -match 'inbox --watch: waiting')) { $armed = $true; break }
  }
  Check 'the watcher arms and announces its window' $armed ''
  $env:AGENTQ_SESSION = 'asker'
  $pre = AQ ask -To session:watcher -Message 'watch probe: are you free to take the landing?'
  $preId = if ($pre -match 'asked ([0-9a-f]{8}) to') { $Matches[1] } else { '' }
  Check 'the probe ask was delivered' ($script:code -eq 0) "exit=$($script:code)"
  if (-not $wp.HasExited) { $null = $wp.WaitForExit(20000) }
  $wp.Refresh()
  $wout = if (Test-Path -LiteralPath $watchOut) { Get-Content -LiteralPath $watchOut -Raw } else { '' }
  Check 'the watcher returned the message sent inside its window' ($wout -match 'are you free to take the landing') $wout
  Check 'the watcher names the path it used' ($wout -match '# agentq inbox --watch: via=(daemon|poll)') $wout
  Check 'with no usable daemon the poll fallback ran' ($wout -match 'via=poll') $wout
  Check 'the watcher exits 0' ($wp.ExitCode -eq 0) "exit=$($wp.ExitCode) $wout"
  # A window that expires with nothing to deliver must end by itself, not hang or fail.
  $env:AGENTQ_SESSION = 'watcher-empty'
  $q = AQ inbox '--' '--watch' '--timeout' '1'
  $env:AGENTQ_SESSION = 'asker'
  Check 'an empty window ends by itself' ($q -match 'no new message in 1s') $q
  Check 'the empty window reports its path too' ($q -match 'via=poll') $q
  Check 'an empty watch exits 0' ($script:code -eq 0) "exit=$($script:code) $q"
  # The arm nobody types: AGENTQ_MSG_WATCH (+ _TIMEOUT / _PURPOSE) turns the same watch on for a caller that
  # cannot pass an unknown flag at all. Cleared at once so the daemon leg below keeps its own 20 s window.
  $env:AGENTQ_MSG_WATCH = '1'; $env:AGENTQ_MSG_WATCH_TIMEOUT = '1'
  $env:AGENTQ_SESSION = 'watcher'
  $ev = AQ inbox
  Remove-Item Env:\AGENTQ_MSG_WATCH -ErrorAction SilentlyContinue
  Remove-Item Env:\AGENTQ_MSG_WATCH_TIMEOUT -ErrorAction SilentlyContinue
  $env:AGENTQ_SESSION = 'asker'
  Check 'AGENTQ_MSG_WATCH arms the same watch with no flag' ($ev -match 'inbox --watch: waiting 1s') $ev
  Check 'the env-armed watch exits 0' ($script:code -eq 0) "exit=$($script:code) $ev"

  # ---- 11. inbox --watch over a REAL daemon: the instant path --------------------------------------
  # The claim is SUB-SECOND delivery. The load-bearing evidence is CAUSAL, not a wall-clock number:
  # `via=daemon` says the long-poll woke on the daemon's notification (the fallback cannot do better than
  # one 300 ms sleep), and `subscribers >= 1` says the daemon really had a waiter armed when the message
  # arrived. The latency bound below is deliberately loose (3 s vs the 101-168 ms measured over four runs
  # on 2026-11-29) so that a machine running 20+ peer agents cannot turn this suite red - it only catches a
  # pathologically slow wake. The fallback being slower is NOT what this pins; `via` is.
  $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
  $cli = Join-Path $repoRoot 'dist\cli.mjs'
  $dProc = $null; $w = $null
  try {
    if (-not (Test-Path -LiteralPath $cli)) {
      Write-Host 'SKIP  the daemon leg needs a build (dist/cli.mjs); run pnpm build'
    } else {
      # Replace the section-10 decoy so the watcher finds the REAL daemon through $AGENTQ_HOME\daemon.json.
      Remove-Item -Force -LiteralPath (Join-Path $H 'daemon.json') -ErrorAction SilentlyContinue
      try {
        $dProc = Start-Process -PassThru -NoNewWindow -FilePath 'node' -WorkingDirectory $repoRoot `
          -ArgumentList @($cli, 'daemon') `
          -RedirectStandardOutput (Join-Path $tmp 'daemon.out') -RedirectStandardError (Join-Path $tmp 'daemon.err')
      } catch { Write-Host "SKIP  no node to start the daemon: $($_.Exception.Message)" }
      $up = $false
      if ($dProc) {
        for ($i = 0; $i -lt 150; $i++) {
          Start-Sleep -Milliseconds 100
          if (Test-Path -LiteralPath (Join-Path $H 'daemon.json')) { $up = $true; break }
          if ($dProc.HasExited) { break }
        }
      }
      Check 'the daemon publishes its discovery file' $up ((Get-Content -LiteralPath (Join-Path $tmp 'daemon.err') -Raw -ErrorAction SilentlyContinue))
      if ($up) {
        $idw = 'cccc' + (Get-Random -Minimum 100000 -Maximum 999999)
        $env:AGENTQ_SESSION = 'watcher'
        $wo = Join-Path $tmp 'daemon-w.out'; $we = Join-Path $tmp 'daemon-w.err'
        $w = Start-Process -PassThru -NoNewWindow -FilePath 'pwsh' `
          -ArgumentList @('-NoProfile', '-File', $Aq, 'inbox', '--', '--watch', '--timeout', '20') `
          -RedirectStandardOutput $wo -RedirectStandardError $we
        $armed = $false
        for ($i = 0; $i -lt 200; $i++) {
          Start-Sleep -Milliseconds 50
          if ((Get-Content -LiteralPath $we -Raw -ErrorAction SilentlyContinue) -match 'inbox --watch: waiting') { $armed = $true; break }
        }
        Check 'the daemon leg arms a watcher' $armed ''
        # The SENDER is the real CLI verb through the suite's own AQ helper (a Start-Process argv would split
        # the message on its spaces), from a different session, so the whole agent-facing path is exercised:
        # ask writes the durable file and then notifies the daemon. The measured window starts before the
        # call, so it includes pwsh startup - which is why the number below is reported, not asserted tightly.
        $env:AGENTQ_SESSION = 'asker'
        $msgw = "daemon wake $idw"
        $t0 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        $null = AQ ask -To session:watcher -Message $msgw
        Check 'the daemon-leg ask was accepted' ($script:code -eq 0) "exit=$($script:code)"
        $t1 = -1
        for ($i = 0; $i -lt 600; $i++) {
          if ((Get-Content -LiteralPath $wo -Raw -ErrorAction SilentlyContinue) -match $msgw) { $t1 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); break }
          Start-Sleep -Milliseconds 5
        }
        if (-not $w.HasExited) { $null = $w.WaitForExit(15000) }
        $w.Refresh()
        $wout = Get-Content -LiteralPath $wo -Raw -ErrorAction SilentlyContinue
        $werr = Get-Content -LiteralPath $we -Raw -ErrorAction SilentlyContinue
        $lat = if ($t1 -gt 0) { $t1 - $t0 } else { -1 }
        Check 'the watcher woke on the daemon path, not on a poll' ($wout -match 'via=daemon') ($wout + '|ERR|' + $werr)
        Check 'the watcher returned the message sent inside its window' ($wout -match $msgw) ($wout + '|ERR|' + $werr)
        # The regression that hid here: the known-message filter was written as one `-and -not` expression, was
        # parsed in argument mode, emitted two values, and Where-Object read the non-empty array as $true. Every
        # message already in the inbox then counted as new, so the watcher handed back the backlog and returned
        # instead of waiting. Only a watcher armed on a NON-EMPTY store can see it, which is this one. The
        # backlog is printed at arm time by design, so only the NEW section may be free of an already-known id.
        $newPart = [regex]::Match($wout, '(?s)(== NEW message.*)').Groups[1].Value
        Check 'an already-known message is not re-delivered as new' ($preId -and $newPart -notmatch $preId) "known=$preId new=[$newPart]"
        Check 'the message is durable on disk on the ask path too' (@(Get-ChildItem -LiteralPath (Join-Path $H 'msgs') -Filter '*.json').Count -ge 1) ''
        Write-Host "INFO  the daemon leg took ${lat} ms end to end from launching ask (includes pwsh startup; 815-865 ms measured 2026-11-29)"
        Check 'the daemon leg is not stalled' ($lat -ge 0 -and $lat -lt 6000) "lat=$lat"
        Check 'the daemon-leg watcher exits 0' ($w.ExitCode -eq 0) "exit=$($w.ExitCode)"
      }
    }
  } finally {
    # A surviving daemon or watcher would keep run-all's pipe open and hang the whole gate.
    foreach ($p in @($w, $dProc)) { try { if ($p -and -not $p.HasExited) { $p.Kill($true) } } catch {} }
  }
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail -gt 0) { Write-Host "`n$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host "`nall asks delivered, answered and throttled correctly"
