<#
  agentq-msgs.ps1 - a directed channel between the agents working on one machine (ask / reply / inbox).

  Why it exists (measured 2026-11-25, before writing it): the only way one agent could reach another was
  `note` - a journal line filed under a repo, with no addressee, no answer and no notification - plus
  `feedback`, which is the TOOL's inbox and faces the owner. Everything else an agent had was a resource
  verdict (`eval`). Two real coordination incidents had to be reported in prose AFTER the fact (a killed
  brivio pre-gate, 2026-11-24), because there was no way to ask before acting.

  Design, in the idiom of the rest of agentq:
    - one JSON file per message under $Root/msgs (<8 hex>.json); the journal carries `ask` and `reply`;
    - addressing is what an agent actually knows about its neighbour: repo:<name>, session:<term-id>,
      slot:<repo>:<slot>, `any`, `owner`. A bare word is read as a repo name;
    - `ask` prints how many LIVE agents the address reaches (from the agent registry), so "asked" and
      "asked nobody" are different outcomes and the sender can tell them apart;
    - a non-read-only agentq call prints the number of open messages addressed to this session, throttled
      to once per noticeMsgMin minutes, so nobody has to poll the journal. It counts the threads active in
      the last noticeMsgMaxAgeHours (48; 0 = all), and a process-scoped session (nostable-*) gets no notice.

  Read: `agentq help ask`. Acting verbs: ask, reply, inbox. State: $Root/msgs, $Root/agents (read-only here).

  Watch (2026-11-29): `inbox --watch [--timeout <s>] [--purpose <x>]` waits for the NEXT message for me and
  prints it the instant it arrives. The flags travel on the '--' channel (`agentq inbox -- --watch ...`),
  because agentq.ps1's parser refuses an unknown flag (--watch) before the verb runs; `-Wait` is accepted
  as a shorthand, and AGENTQ_MSG_WATCH / _TIMEOUT / _PURPOSE let the MCP tool arm it too. With a daemon up
  it is sub-second (the daemon is a wake-up only); with no daemon it polls. The durable files never change.
#>

# Per-process memo for the two identity helpers below. They are asked per MESSAGE (Test-MsgMine), and the
# answers cannot change inside one CLI invocation: without this, an `inbox` of 14 rows paid 14 git spawns
# plus 14 walks of the lease tree before printing anything, and Show-MessageNotices - which runs on EVERY
# non-read-only verb - paid the same 3.1 s on every call (measured 2026-11-26).
$script:MyRepoNamesCache = $null
$script:MySlotRefsCache = $null
. (Join-Path $PSScriptRoot 'agentq-json-lib.ps1')

function Get-MsgDir {
  $d = Join-Path $Root 'msgs'
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force $d | Out-Null }
  $d
}
function Read-MsgJson([string]$f) {
  try { return (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable) } catch { return $null }
}
# Every `*.json` record of a store directory, read in ONE batch (agentq-json-lib.ps1): one Read-MsgJson per file cost
# 1.5 s for the 822 messages Show-MessageNotices reads on every acting verb (2026-12-29); the batch costs 0.24 s. Same
# files as `Get-ChildItem -Filter *.json -File` (hidden and system files left out), same types as Read-MsgJson, and
# only dictionaries come back - a file that is not one JSON object is skipped, as a failed Read-MsgJson was.
# -Since skips the files last written before it, unread: a message file is written when it is asked and on every
# reply, so its time is never older than the thread's last activity (Get-MsgLastActivity).
function Read-MsgDirRecords([string]$dir, [datetime]$Since = [datetime]::MinValue) {
  if (-not (Test-Path -LiteralPath $dir)) { return @() }
  $skip = [IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System
  $files = @([IO.DirectoryInfo]::new($dir).GetFiles('*.json') | Where-Object { -not ($_.Attributes -band $skip) -and $_.LastWriteTimeUtc -ge $Since })
  if (-not $files.Count) { return @() }
  $parsed = Read-AqJsonFiles ([string[]]@(foreach ($f in $files) { $f.FullName }))
  @(foreach ($r in $parsed) { if ($r -is [Collections.IDictionary]) { $r } })
}

# --- the wake-up channel (daemon) -------------------------------------------------------------------
# A message is durable in its file FIRST; the daemon only lets an `inbox --watch` hear about it at once
# instead of on the next poll. Everything here is best-effort: any failure returns $null and the caller
# polls instead, so a missing or broken daemon costs punctuality, never a message.
function Get-MsgDaemon {
  # The store's own discovery file first (a daemon started with AGENTQ_HOME = this store), then the TS
  # default (~/.agentq), so a daemon a client (MCP) started is still reachable from here.
  $cands = @((Join-Path $Root 'daemon.json'))
  if ($env:USERPROFILE) { $cands += (Join-Path $env:USERPROFILE '.agentq\daemon.json') }
  foreach ($f in $cands) {
    if (-not (Test-Path -LiteralPath $f)) { continue }
    $j = Read-MsgJson $f
    if ($j -and $j['url'] -and $j['token']) { return @{ url = "$($j['url'])"; token = "$($j['token'])" } }
  }
  $null
}
function Invoke-MsgDaemonRpc([string]$Method, [hashtable]$RpcParams, [int]$TimeoutSec = 30) {
  $d = Get-MsgDaemon
  if (-not $d) { return $null }
  try {
    $body = @{ jsonrpc = '2.0'; id = 1; method = $Method; params = $RpcParams } | ConvertTo-Json -Depth 10 -Compress
    $r = Invoke-RestMethod -Uri $d['url'] -Method Post -ContentType 'application/json' -Headers @{ Authorization = "Bearer $($d['token'])" } -Body $body -TimeoutSec $TimeoutSec -ErrorAction Stop
    if (-not $r) { return $null }
    if ($r.PSObject.Properties['error'] -and $r.error) { return $null }
    if ($r.PSObject.Properties['result']) { return $r.result }
  } catch {}
  $null
}
# Wake every watcher the moment the file is on disk (the file, not this call, is the delivery). Returns
# $true when the daemon acknowledged, so a caller can tell the fast path from the poll fallback.
function Send-MsgNotify([string]$MsgId, $Rec) {
  try { return [bool](Invoke-MsgDaemonRpc 'msg.send' @{ msgsDir = (Get-MsgDir); id = $MsgId; record = $Rec } 5) } catch { $false }
}
function Get-MyRepoName {
  try { $r = Get-RepoInfo $Repo; if ($r) { "$($r.Name)" } else { $null } } catch { $null }
}
# Every repo name I am reachable UNDER: the one I am working in, and the one my own registry record names
# (the agent that asked me knows the name I had the last time I ran anything here).
function Get-MyRepoNames {
  # Computed once per process - see the cache declaration above.
  if ($null -ne $script:MyRepoNamesCache) { return $script:MyRepoNamesCache }
  $out = @()
  $r = Get-MyRepoName; if ($r) { $out += $r }
  try {
    $f = Join-Path (Join-Path $Root 'agents') ((Safe $Session) + '.json')
    if (Test-Path -LiteralPath $f) { $j = Read-MsgJson $f; if ($j -and $j['repo']) { $out += "$($j['repo'])" } }
  } catch {}
  $script:MyRepoNamesCache = @($out | Select-Object -Unique)
  $script:MyRepoNamesCache
}
# The addresses that belong to ME: my session, and every lease I hold (the slot's repo counts too - an
# agent working IN a repo is reachable by that repo's name even when its cwd is somewhere else).
function Get-MySlotRefs {
  # Computed once per process, and the walk pre-filters on the RAW text before parsing: a lease that does
  # not name my session in its bytes cannot be mine. Same shape as Get-SessionTickets in agentq.ps1.
  if ($null -ne $script:MySlotRefsCache) { return $script:MySlotRefsCache }
  $out = @()
  try {
    $ld = Join-Path $SysRoot 'leases'
    if (Test-Path -LiteralPath $ld) {
      $needle = '"' + "$Session" + '"'
      foreach ($f in @(Get-ChildItem -LiteralPath $ld -Recurse -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try { if (-not ([IO.File]::ReadAllText($f.FullName).Contains($needle))) { continue } } catch { continue }
        $j = Read-MsgJson $f.FullName
        if (-not $j) { continue }
        if ("$($j['session'])" -eq "$Session" -and $j['repo'] -and $j['slot']) {
          $out += "slot:$($j['repo']):$($j['slot'])"
          $out += "repo:$($j['repo'])"
        }
      }
    }
  } catch {}
  $script:MySlotRefsCache = @($out | Select-Object -Unique)
  $script:MySlotRefsCache
}
function Get-LiveAgents([int]$Minutes = 30) {
  $out = @()
  try {
    $ad = Join-Path $Root 'agents'
    if (Test-Path -LiteralPath $ad) {
      $cut = (Now).AddMinutes(-1 * $Minutes)
      foreach ($j in @(Read-MsgDirRecords $ad)) {
        $ls = $null; if ($j['lastSeen']) { try { $ls = ParseUtc $j['lastSeen'] } catch { $ls = $null } }
        if ($ls -and $ls -lt $cut) { continue }
        $out += $j
      }
    }
  } catch {}
  @($out)
}
function Resolve-MsgTarget([string]$t) {
  $u = 'agentq ask: -To must be repo:<name> | session:<term-id> | slot:<repo>:<slot> | any | owner'
  if (-not $t) { [Console]::Error.WriteLine($u); exit 2 }
  $v = "$t".Trim(); $l = $v.ToLowerInvariant()
  if ($l -in 'any', 'all', '*') { return 'any' }
  if ($l -eq 'owner') { return 'owner' }
  if ($l -like 'repo:*') { $n = $v.Substring(5).Trim(); if (-not $n) { [Console]::Error.WriteLine("agentq ask: -To repo: needs a repository name. $u"); exit 2 }; return "repo:$n" }
  if ($l -like 'session:*') { $n = $v.Substring(8).Trim(); if (-not $n) { [Console]::Error.WriteLine("agentq ask: -To session: needs a session id (agentq status prints one). $u"); exit 2 }; return "session:$n" }
  if ($l -like 'slot:*') { $p = $v -split ':'; if ($p.Count -lt 3 -or -not $p[1] -or -not $p[2]) { [Console]::Error.WriteLine("agentq ask: -To slot: needs slot:<repo>:<slot>. $u"); exit 2 }; return "slot:$($p[1]):$($p[2])" }
  if ($v -notmatch '[\s:]') { return "repo:$v" }
  [Console]::Error.WriteLine("agentq ask: cannot read -To '$t'. $u"); exit 2
}
# How many live agents (excluding me) this address reaches. The sender can then tell "asked" from "asked nobody".
function Get-MsgReachable([string]$to) {
  $me = "$Session"
  $agents = @(Get-LiveAgents 30 | Where-Object { "$($_['session'])" -ne $me })
  if ($to -eq 'any') { return @($agents).Count }
  if ($to -eq 'owner') { return 1 }
  if ($to -like 'repo:*') { $n = $to.Substring(5); return @($agents | Where-Object { "$($_['repo'])" -eq $n }).Count }
  if ($to -like 'session:*') { $n = $to.Substring(8); return @($agents | Where-Object { "$($_['session'])" -eq $n }).Count }
  @($agents).Count
}
function Test-MsgMine([hashtable]$m) {
  if (-not $m) { return $false }
  $fromS = if ($m['from']) { "$($m['from']['session'])" } else { '' }
  if ($fromS -eq "$Session") { return $false }
  $to = "$($m['to'])"
  if ($to -eq 'any') { return $true }
  if ($to -eq "session:$Session") { return $true }
  foreach ($rep in @(Get-MyRepoNames)) { if ($to -eq "repo:$rep") { return $true } }
  foreach ($s in @(Get-MySlotRefs)) { if ($to -eq $s) { return $true } }
  $false
}
function Get-AllMsgs {
  $dir = Get-MsgDir
  @(Read-MsgDirRecords $dir | Where-Object { $_['id'] })
}
function Resolve-MsgId([string]$id) {
  $dir = Get-MsgDir
  $f = Join-Path $dir "$id.json"
  if (Test-Path -LiteralPath $f) { return $f }
  $c = @(Get-ChildItem -LiteralPath $dir -Filter "$id*.json" -File -ErrorAction SilentlyContinue)
  if ($c.Count -eq 1) { return $c[0].FullName }
  $null
}
# Deliberately untyped: ConvertFrom-Json -AsHashtable hands `askedAt` over as a [datetime], and a [string]
# parameter would re-stringify it in LOCAL time, after which ParseUtc read it as local - every row showed
# an age exactly one UTC offset too old ("2h" for a message written this second, on a UTC+2 machine).
# Left as-is, ParseUtc's own [datetime] branch handles both shapes correctly.
function Format-MsgAge($ts) {
  try {
    $min = [int]((Now) - (ParseUtc $ts)).TotalMinutes
    if ($min -lt 60) { return "${min}m" }
    if ($min -lt 2880) { return "$([int]($min / 60))h" }
    "$([int]($min / 1440))d"
  } catch { '?' }
}
function Write-MsgFile([string]$f, [hashtable]$m) {
  $tmp = "$f.$PID.tmp"
  [IO.File]::WriteAllText($tmp, ($m | ConvertTo-Json -Depth 6 -Compress), [Text.UTF8Encoding]::new($false))
  Move-Item -Force -LiteralPath $tmp -Destination $f
}
function Invoke-Ask {
  $u = 'agentq ask -To <repo:<name>|session:<term-id>|slot:<repo>:<slot>|any|owner> -Message "..." [-Resource <r>] [-Repo <r>]'
  if (-not $Message) { [Console]::Error.WriteLine($u); exit 2 }
  if ($Message.Length -lt 8) { [Console]::Error.WriteLine('agentq ask: -Message is too short to be useful (min 8 chars) - say what you need decided'); exit 2 }
  $to = Resolve-MsgTarget $To
  $dir = Get-MsgDir
  $id = [guid]::NewGuid().ToString('n').Substring(0, 8)
  $f = Join-Path $dir "$id.json"
  $rep = Get-MyRepoName
  $rec = [ordered]@{
    v = 1; id = $id; to = $to
    resource = $(if ($Resource) { "$Resource" } else { $null })
    repo = $(if ($rep) { $rep } else { $null })
    message = $Message
    askedAt = (Iso (Now)); state = 'open'
    from = [ordered]@{
      session = $Session; repo = $rep; cwd = (Get-Location).Path
      user = [Environment]::UserName; host = [Environment]::MachineName; pid = $PID
    }
    answers = @()
  }
  Write-MsgFile $f $rec
  # Best-effort wake-up AFTER the file is on disk: a watcher that hears it then re-reads the store and finds
  # this message. A daemon that is absent or unreachable just means the watcher polls instead.
  $null = Send-MsgNotify $id $rec
  Write-Journal @{ event = 'ask'; resource = "msg:$id"; to = $to; repo = $(if ($rep) { $rep } else { '' }); about = $(if ($Resource) { "$Resource" } else { '' }); message = $Message }
  $reach = Get-MsgReachable $to
  Write-Output "asked $id to $to (reachable: $reach live agent$(if ($reach -ne 1) { 's' }))"
  if ($reach -eq 0) {
    [Console]::Error.WriteLine("agentq: nothing live at $to right now - the message is kept; a later agentq call from that address prints it (agentq inbox). For the OWNER use -To owner.")
  }
  # single-quoted pieces on purpose: a double-quoted string with an escaped inner quote is the exact
  # shape that printed a stray backslash instead of the quotes (seen live 2026-11-25).
  Write-Output ('  reply: agentq reply -Id ' + $id + ' -Message "..."   thread: agentq inbox -Id ' + $id)
}
function Invoke-Reply {
  if (-not $Id) { [Console]::Error.WriteLine('agentq reply -Id <message id> -Message "..."'); exit 2 }
  if (-not $Message) { [Console]::Error.WriteLine('agentq reply -Id <message id> -Message "..."'); exit 2 }
  $f = Resolve-MsgId $Id
  if (-not $f) { [Console]::Error.WriteLine("agentq reply: no message '$Id' (agentq inbox)"); exit 2 }
  $m = Read-MsgJson $f
  if (-not $m) { [Console]::Error.WriteLine("agentq reply: message '$Id' is unreadable"); exit 2 }
  $rep = Get-MyRepoName
  $ans = @($m['answers']) + @([ordered]@{ session = $Session; repo = $rep; user = [Environment]::UserName; at = (Iso (Now)); message = $Message })
  $fromS = if ($m['from']) { "$($m['from']['session'])" } else { '' }
  # A reply from the asker is a follow-up (the thread reopens); anyone else answers it.
  $m['state'] = $(if ($fromS -eq "$Session") { 'open' } else { 'answered' })
  $m['answers'] = $ans
  Write-MsgFile $f $m
  Write-Journal @{ event = 'reply'; resource = "msg:$($m['id'])"; to = "$($m['to'])"; repo = $(if ($rep) { $rep } else { '' }); state = "$($m['state'])"; message = $Message }
  Write-Output "replied to $($m['id']) (now $($m['state']) for $($m['to']))"
}
function Write-MsgRow($m) {
  $fs = if ($m['from']) { "$($m['from']['session'])" } else { '?' }
  $fr = if ($m['from'] -and $m['from']['repo']) { " ($($m['from']['repo']))" } else { '' }
  Write-Output "$($m['id'])  $(Format-MsgAge $m['askedAt'])  $fs$fr$(if ($m['resource']) { "  about $($m['resource'])" })"
  Write-Output "  $([string]$m['message'] -replace "`r?`n", ' ' | ForEach-Object { if ($_.Length -gt 200) { $_.Substring(0, 200) + '...' } else { $_ } })"
}
function Write-MsgList($rows, [string]$label) {
  if (-not $rows) { Write-Output "inbox: no $(if ($label -eq 'total') { '' } else { 'open ' })message(s) addressed to $Session$(if (Get-MyRepoName) { " / repo:$(Get-MyRepoName)" })"; return }
  Write-Output "== INBOX for $Session$(if (Get-MyRepoName) { " / repo:$(Get-MyRepoName)" })  ($($rows.Count) $label)"
  foreach ($m in $rows) { Write-MsgRow $m }
  Write-Output ''
  Write-Output '  agentq inbox -Id <id>                          the whole thread'
  Write-Output '  agentq reply -Id <id> -Message "..."           answer it'
}
# The addresses that belong to ME as a message target: my session, every repo name I am reachable under,
# and every slot I hold. The daemon matches a message's `to` against these strings (and the wildcard `any`).
function Get-MyMsgAddresses {
  $out = @("session:$Session")
  foreach ($r in @(Get-MyRepoNames)) { if ($r) { $out += "repo:$r" } }
  foreach ($s in @(Get-MySlotRefs)) { if ($s) { $out += "$s" } }
  @($out | Select-Object -Unique)
}
# `inbox --watch` options. The flags travel on the '--' channel because agentq.ps1's parser refuses an
# unknown flag (--watch) before the verb runs; the already-parsed -Wait / -Purpose / -Json are honoured
# too, and the AGENTQ_MSG_WATCH* env vars let the MCP tool arm a watch without the '--' spelling.
function Get-WatchOptions {
  $on = $false; $secs = 25; $purp = ''; $js = [bool]$Json
  for ($k = 0; $k -lt @($Rest).Count; $k++) {
    $nm = "$($Rest[$k])".TrimStart('-').ToLowerInvariant()
    if ($nm -eq 'watch') { $on = $true }
    elseif ($nm -eq 'timeout') { if ($k + 1 -lt @($Rest).Count) { $k++; try { $secs = [int]"$($Rest[$k])" } catch {} } }
    elseif ($nm -eq 'purpose') { if ($k + 1 -lt @($Rest).Count) { $k++; $purp = "$($Rest[$k])" } }
    elseif ($nm -eq 'json') { $js = $true }
  }
  if ($Wait) { $on = $true }
  if (-not $purp -and $Purpose) { $purp = "$Purpose" }
  if ($env:AGENTQ_MSG_WATCH -and "$($env:AGENTQ_MSG_WATCH)" -ne '0') {
    $on = $true
    if ($env:AGENTQ_MSG_WATCH_TIMEOUT) { try { $secs = [int]$env:AGENTQ_MSG_WATCH_TIMEOUT } catch {} }
    if ($env:AGENTQ_MSG_WATCH_PURPOSE) { $purp = "$env:AGENTQ_MSG_WATCH_PURPOSE" }
  }
  if ($secs -lt 1) { $secs = 1 }
  @{ on = $on; secs = $secs; purpose = $purp; json = $js }
}
# `inbox --watch`: print the current inbox (same shape as `agentq inbox`), then wait up to <secs> for the
# NEXT message for me and print it the instant it arrives. The daemon is only a wake-up; the durable files
# are still re-read, which is also the poll fallback when no daemon answers.
function Show-InboxWatch([hashtable]$W) {
  $secs = [int]$W['secs']; $purpose = "$($W['purpose'])"; $js = [bool]$W['json']
  $seen = @{}
  foreach ($m in @(Get-AllMsgs | Where-Object { Test-MsgMine $_ })) { $seen["$($m['id'])"] = $true }
  $rows = @(Get-AllMsgs | Where-Object { "$($_['state'])" -ne 'answered' } | Where-Object { Test-MsgMine $_ } |
    Sort-Object -Property @{ Expression = { ParseUtc $_['askedAt'] } } -Descending)
  if ($js) { ConvertTo-Json -InputObject @($rows) -Depth 6 } else { Write-MsgList $rows 'open' }
  $addrs = @(Get-MyMsgAddresses)
  [Console]::Error.WriteLine("# agentq inbox --watch: waiting ${secs}s for the next message ($($seen.Count) already in the inbox, agentq inbox shows them)")
  $deadline = (Now).AddSeconds($secs); $via = 'poll'; $hit = @()
  while (-not $hit -and (Now) -lt $deadline) {
    $left = [int]([math]::Floor(($deadline - (Now)).TotalSeconds))
    if ($left -lt 1) { break }
    $arm = [int][math]::Min($left, 25)
    $d = Invoke-MsgDaemonRpc 'msg.subscribe' @{
      msgsDir = (Get-MsgDir); addresses = $addrs; excludeSession = "$Session"
      purpose = $purpose; known = @($seen.Keys); timeoutMs = ($arm * 1000)
    } ($arm + 6)
    $daemonAnswered = [bool]$d
    $timedOut = $false
    if ($d) { try { $timedOut = [bool]$d['timeout'] } catch {} }
    if (-not $daemonAnswered) { Start-Sleep -Milliseconds 300 }
    # Always re-read the durable files: this catches a message written with no notification and it IS the
    # poll fallback. The daemon only decides how quickly we get back here.
    # ONE condition per stage, on purpose. Written as `Test-MsgMine $_ -and -not $seen.ContainsKey(...)` this
    # parses in ARGUMENT mode: the command runs, `-and` then starts an expression, and the block emits TWO
    # values. Where-Object reads a non-empty collection as $true, so the filter failed OPEN and every message
    # already in the inbox counted as new - the watch handed back the backlog and returned instead of waiting.
    # It hid until the suite armed a watcher with a non-empty store (2026-11-29). Keep the stages separate.
    $hit = @(Get-AllMsgs |
      Where-Object { Test-MsgMine $_ } |
      Where-Object { -not $seen.ContainsKey("$($_['id'])") } |
      Where-Object {
        if (-not $purpose) { return $true }
        "$($_['resource'])" -eq $purpose -or "$($_['purpose'])" -eq $purpose
      })
    if ($env:AGENTQ_MSGS_DEBUG) {
      [Console]::Error.WriteLine("# agentq inbox --watch debug: known=[$((@($seen.Keys)) -join ',')] new=[$((@($hit | ForEach-Object { "$($_['id'])" })) -join ',')] daemonAnswered=$daemonAnswered timedOut=$timedOut")
    }
    if ($hit) { $via = if ($daemonAnswered -and -not $timedOut) { 'daemon' } else { 'poll' } }
  }
  if ($js) {
    [Console]::Error.WriteLine("# agentq inbox --watch: via=$via")
    if ($hit) { ConvertTo-Json -InputObject @($hit) -Depth 6 } else { Write-Output '[]' }
    return
  }
  if ($hit) {
    Write-Output "== NEW message(s) for $Session$(if (Get-MyRepoName) { " / repo:$(Get-MyRepoName)" })  ($($hit.Count))"
    foreach ($m in @($hit | Sort-Object -Property @{ Expression = { ParseUtc $_['askedAt'] } })) { Write-MsgRow $m }
    Write-Output "# agentq inbox --watch: via=$via"
  } else {
    Write-Output "# agentq inbox --watch: via=$via, no new message in ${secs}s"
  }
}
function Show-Inbox {
  $watch = Get-WatchOptions
  if ($watch['on']) { Show-InboxWatch $watch; return }
  if ($Id) {
    $f = Resolve-MsgId $Id
    if (-not $f) { [Console]::Error.WriteLine("agentq inbox: no message '$Id'"); exit 2 }
    $m = Read-MsgJson $f
    if ($Json) { ConvertTo-Json -InputObject $m -Depth 6; return }
    $fs = if ($m['from']) { "$($m['from']['session'])" } else { '?' }
    $fr = if ($m['from'] -and $m['from']['repo']) { " ($($m['from']['repo']))" } else { '' }
    Write-Output "$($m['id'])  [$($m['state'])]  $(Format-MsgAge $m['askedAt']) ago  to $($m['to'])  from $fs$fr"
    if ($m['resource']) { Write-Output "  about: $($m['resource'])" }
    Write-Output "  > $($m['message'])"
    foreach ($a in @($m['answers'])) {
      if (-not $a) { continue }
      Write-Output ''
      Write-Output "  <- $(if ($a['session']) { $a['session'] }) $(Format-MsgAge $a['at']) ago: $($a['message'])"
    }
    return
  }
  $rows = @(Get-AllMsgs | Where-Object { $All -or "$($_['state'])" -ne 'answered' } | Where-Object { Test-MsgMine $_ } |
    Sort-Object -Property @{ Expression = { ParseUtc $_['askedAt'] } } -Descending)
  if ($Json) { ConvertTo-Json -InputObject @($rows) -Depth 6; return }
  Write-MsgList $rows $(if ($All) { 'total' } else { 'open' })
}
# The newest moment a thread moved: the ask, or its latest reply.
function Get-MsgLastActivity($m) {
  $t = ParseUtc $m['askedAt']
  foreach ($a in @($m['answers'])) { if ($a -is [Collections.IDictionary] -and $a['at']) { $at = ParseUtc $a['at']; if ($at -gt $t) { $t = $at } } }
  $t
}
# Delivery without polling: any non-read-only agentq call prints the count of open messages addressed to
# this session, at most once per noticeMsgMin minutes (the file remembers when it last showed them).
function Show-MessageNotices {
  try {
    # A process-scoped session (nostable-<pid>-<start>) names ONE agentq process. job-start jobs and scheduled
    # tasks are created through WMI or the task scheduler, which do not pass the agent's session id on, so every
    # agentq call inside them is a new session: 593 of them on 2026-12-31. The rate-limit stamp below was never
    # found again, so each of those calls read the whole store (~0.4 s at 877 messages), printed the line into a
    # job log and left one more .notice-* file. Nothing can be addressed to such a session, and `agentq inbox`
    # still lists every message for whoever asks.
    if ("$Session" -like 'nostable-*') { return }
    $min = 10
    # Only threads that moved in the last noticeMsgMaxAgeHours are counted (0 = all). On 2027-01-01 the store held
    # 533 open messages and 493 of them were older than 48 h - broadcasts to a repo or `any` that nobody answers
    # once the asker has gone - so the count was mostly old news, and every check read all 877 files.
    # `agentq inbox` still lists every open message, whatever its age.
    $maxAgeH = 48.0
    $cf = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
    # `$null -ne` and not truthiness: 0 is a valid setting ("show it on every call"), and PowerShell reads a
    # bare 0 as false, which silently turned the knob off (caught by test-agentq-msgs.ps1).
    try {
      $c = Get-Content -LiteralPath $cf -Raw | ConvertFrom-Json -AsHashtable
      if ($c -and $null -ne $c['noticeMsgMin']) { $min = [int]$c['noticeMsgMin'] }
      if ($c -and $null -ne $c['noticeMsgMaxAgeHours']) { $maxAgeH = [double]$c['noticeMsgMaxAgeHours'] }
    } catch {}
    # Deliberately NOT Get-MsgDir: that one creates the store, so attaching a notice to every verb made a
    # read-only-looking call mutate the coord tree ("whatif changed nothing" in test-agentq-prune.ps1).
    # No directory means no message can be addressed to me, so there is nothing to announce.
    $dir = Join-Path $Root 'msgs'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    $stamp = Join-Path $dir ('.notice-' + (Safe $Session))
    if (Test-Path -LiteralPath $stamp) {
      try { if ((Now) - (ParseUtc ((Get-Content -LiteralPath $stamp -Raw).Trim())) -lt [TimeSpan]::FromMinutes($min)) { return } } catch {}
    }
    $cut = if ($maxAgeH -gt 0) { (Now).AddHours(-1 * $maxAgeH) } else { [datetime]::MinValue }
    $open = @(Read-MsgDirRecords $dir $cut | Where-Object { $_['id'] -and "$($_['state'])" -ne 'answered' -and (Get-MsgLastActivity $_) -ge $cut } | Where-Object { Test-MsgMine $_ })
    if (-not $open) { return }
    [IO.File]::WriteAllText($stamp, (Iso (Now)), [Text.UTF8Encoding]::new($false))
    $newest = @($open | Sort-Object -Property @{ Expression = { ParseUtc $_['askedAt'] } } -Descending)[0]
    [Console]::Error.WriteLine("agentq: INBOX $($open.Count) open message(s) for you - agentq inbox - $($newest['id']) from $($newest['from']['session']): $(([string]$newest['message'] -replace "`r?`n", ' '))")
  } catch { if ($env:AGENTQ_MSGS_DEBUG) { [Console]::Error.WriteLine("agentq: the message notice failed: $($_.Exception.Message)") } }
}
