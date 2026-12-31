# Keeps the AXIOM gate daemon (axiom serve --hook) alive so hook-pre.ps1's native client
# (~\.axiom\bin\axiom-hook.exe) answers in ~100 ms instead of a node cold start per tool call.
# Idempotent: exits when ~\.axiom\daemon.json names a live process that answers /v1/health with the
# installed axiom version. Run by the scheduled task 'axiom-daemon' (logon + every 10 min).
#
# Exit 0 means the daemon answers, either already or after this run started it. Any other exit means no
# daemon runs. The reason goes on stderr and as ONE line into daemon-ensure.err beside daemon.json, which
# the next successful run removes. The task's Last Run Result shows the code:
#   3  the AXIOM CLI is not installed (this includes a global package that is a link to a gone target)
#   4  node is not on PATH
#   5  the daemon was started and did not answer /v1/health in time (its stderr: daemon.log.err)
# Until 2026-12-19, 3 and 4 exited 0 in silence and 5 was never checked. The global package was a
# junction into a pruned worktree, so the daemon was dead for days: every gated call paid ~1.6 s for a gate
# that answered nothing, and nothing recorded it. That version also killed ANY live process whose pid
# daemon.json named when /v1/health did not answer, including an unrelated one that had reused the pid of
# a dead daemon. Now only a process that answers AS the daemon, or a node process running `serve --hook`,
# is stopped.
# AXIOM_DAEMON_STATE moves daemon.json and this script's files beside it, as it does for hook-pre.ps1;
# AXIOM_DAEMON_ENSURE_WAIT_SEC shortens the start wait (default 15) for the suite.
$ErrorActionPreference = 'SilentlyContinue'
$state = if ($env:AXIOM_DAEMON_STATE) { $env:AXIOM_DAEMON_STATE } else { Join-Path $HOME '.axiom\daemon.json' }
$axHome = Split-Path -Parent $state
$errMark = Join-Path $axHome 'daemon-ensure.err'
function Fail([int]$Code, [string]$Why) {
  try {
    [void][IO.Directory]::CreateDirectory($axHome)
    [IO.File]::WriteAllText($errMark, ('{0} exit={1} {2}' -f [DateTime]::UtcNow.ToString('o'), $Code, $Why) + "`n", (New-Object Text.UTF8Encoding $false))
  } catch { }
  [Console]::Error.WriteLine("axiom-daemon-ensure: $Why")
  exit $Code
}
function Done { Remove-Item -LiteralPath $errMark -Force -ErrorAction SilentlyContinue; exit 0 }
function Read-State { try { return ([IO.File]::ReadAllText($state) | ConvertFrom-Json) } catch { return $null } }
function Get-Health($St) {
  if (-not $St -or -not $St.pid -or -not $St.port) { return $null }
  try { return (Invoke-RestMethod -TimeoutSec 3 "http://127.0.0.1:$([int]$St.port)/v1/health") } catch { return $null }
}
function Write-EnsureLog([string]$Text) {
  try {
    $f = Join-Path $axHome 'daemon-ensure.log'
    if ([IO.File]::Exists($f) -and (Get-Item -LiteralPath $f).Length -gt 256KB) { Move-Item -LiteralPath $f "$f.old" -Force }
    [IO.File]::AppendAllText($f, ('{0} {1}' -f [DateTime]::UtcNow.ToString('o'), $Text) + "`n", (New-Object Text.UTF8Encoding $false))
  } catch { }
}
# 2027-01-01: /v1/health answering says nothing about how fast the GATE answers, and the daemon degrades with
# use. The 2026-12-31 cost log: at 14Z the gate p50 was 546 ms and 60 % of the calls waited out hook-pre's
# 1.5 s daemon timeout (each then paid the axiom.cmd fallback, ~3.4 s in all; 1 266 such calls that day),
# while the in-process guards of the same calls kept their usual p50 of 54 ms, so the box was not the cause.
# After a restart at 15:22Z: p50 15 ms, p90 19 ms. The verdict is read from hook-pre's own cost lines, i.e.
# real traffic: a `cmd` gate of >= 1.4 s is a call the daemon did not answer in time. Only calls made since
# THIS daemon started count, and only a daemon at least AXIOM_DAEMON_RESTART_MIN_AGE_SEC old (default 1200)
# is replaced, so a cause a restart cannot cure costs at most one restart per 20 minutes. The cause itself
# belongs to the axiom repo; this only bounds what it costs the fleet.
function Get-GateDegradation([int]$DaemonPid) {
  try {
    $minAge = 1200
    if ("$env:AXIOM_DAEMON_RESTART_MIN_AGE_SEC" -match '^\d+$') { $minAge = [int]$env:AXIOM_DAEMON_RESTART_MIN_AGE_SEC }
    $born = (Get-Process -Id $DaemonPid -ErrorAction Stop).StartTime.ToUniversalTime()
    $now = [DateTime]::UtcNow
    if (($now - $born).TotalSeconds -lt $minAge) { return '' }
    $since = $now.AddMinutes(-10)
    if ($born -gt $since) { $since = $born }
    $coord = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
    $lineRe = [regex]'"ts":"([^"]+)".*"gateMs":(\d+),"gateVia":"(daemon|cmd)"'
    $gated = 0; $slow = 0
    foreach ($day in @($since.Date, $now.Date) | Select-Object -Unique) {
      $file = Join-Path $coord ('hooks\cost-{0}.jsonl' -f $day.ToString('yyyyMMdd'))
      if (-not [IO.File]::Exists($file)) { continue }
      # hook-pre appends to this file concurrently; ten minutes at the busiest hour measured is ~40 KB.
      $fs = [IO.File]::Open($file, 'Open', 'Read', 'ReadWrite')
      try {
        $tail = $fs.Length -gt 1MB
        if ($tail) { [void]$fs.Seek(-1MB, 'End') }
        $text = (New-Object IO.StreamReader $fs).ReadToEnd()
      } finally { $fs.Dispose() }
      $lines = $text -split "`n"
      if ($tail) { $lines = @($lines | Select-Object -Skip 1) }
      foreach ($l in $lines) {
        $m = $lineRe.Match($l)
        if (-not $m.Success) { continue }
        if ([DateTime]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() -lt $since) { continue }
        $gated++
        if ($m.Groups[3].Value -eq 'cmd' -and [int]$m.Groups[2].Value -ge 1400) { $slow++ }
      }
    }
    if ($gated -ge 20 -and $slow -ge 5 -and ($slow * 10) -ge $gated) {
      return "$slow of $gated gated calls since $($since.ToString('HH:mm:ss'))Z waited out the 1.5 s daemon timeout"
    }
  } catch { }
  ''
}

# This task is also the keeper of the resident HOOK servers (hookc.exe's pipes, resident-ensure.ps1). It is the
# one periodic runner outside every client's process tree, so a server lost with a client is back within ten
# minutes instead of at the next install (2026-12-29/30: lost for two days). Not in a sandbox (AXIOM_DAEMON_STATE
# set): the machine's servers are not a test's business. resident-ensure.ps1 is silent and ~5 ms when all is up.
if (-not $env:AXIOM_DAEMON_STATE) {
  $residentEnsure = Join-Path $PSScriptRoot 'resident-ensure.ps1'
  if (Test-Path -LiteralPath $residentEnsure) { try { $null = & $residentEnsure 2>$null } catch { } }
}

$cli = Join-Path $env:APPDATA 'npm\node_modules\@codai\axiom-mcp\dist\cli.js'
if (-not (Test-Path -LiteralPath $cli)) {
  $pkg = Split-Path (Split-Path $cli)
  $why = "the AXIOM CLI is not installed: $cli is missing"
  $item = Get-Item -LiteralPath $pkg -Force -ErrorAction SilentlyContinue
  if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $why += "; $pkg is a link to '$(@($item.Target) -join ', ')', which no longer holds it" }
  Fail 3 "$why (reinstall: npm i -g @codai/axiom-mcp)"
}
$want = ''
try { $want = (Get-Content -Raw (Join-Path (Split-Path (Split-Path $cli)) 'package.json') | ConvertFrom-Json).version } catch { }

$cur = Read-State
if ($cur -and $cur.pid) {
  $h = Get-Health $cur
  if ($h -and $h.pid -eq $cur.pid) {
    if (-not $want -or $h.version -eq $want) {
      $slow = Get-GateDegradation ([int]$cur.pid)
      if (-not $slow) { Done }
      Write-EnsureLog "replacing daemon pid $($cur.pid): $slow"
    }
    # Alive but stale (the global install was upgraded: the native client would keep getting 409 version
    # mismatches and falling back to the slow path) or too slow (above): replace it.
    Stop-Process -Id $cur.pid -Force
    Start-Sleep -Milliseconds 500
  } else {
    # No answer. A hung daemon is still node running `serve --hook` (and may hold the port); any other
    # process has only reused a dead daemon's pid and is left alone.
    $p = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$cur.pid)"
    if ($p -and $p.Name -match '^node' -and $p.CommandLine -match '\bserve\b' -and $p.CommandLine -match '--hook') {
      Stop-Process -Id $cur.pid -Force
      Start-Sleep -Milliseconds 500
    }
  }
}
$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) { Fail 4 'node is not on PATH for this account, so the daemon cannot start' }
$log = Join-Path $axHome 'daemon.log'
$proc = Start-Process -FilePath $node -ArgumentList @("`"$cli`"", 'serve', '--hook', '--root', 'E:\gh') -WindowStyle Hidden `
  -RedirectStandardOutput $log -RedirectStandardError "$log.err" -PassThru
if (-not $proc) { Fail 5 "node could not be started: $node" }
$waitSec = 15
if ("$env:AXIOM_DAEMON_ENSURE_WAIT_SEC" -match '^\d+$') { $waitSec = [int]$env:AXIOM_DAEMON_ENSURE_WAIT_SEC }
$deadline = [DateTime]::UtcNow.AddSeconds($waitSec)
do {
  Start-Sleep -Milliseconds 200
  $st = Read-State
  if ($st -and $st.pid -eq $proc.Id) {
    $h = Get-Health $st
    if ($h -and $h.pid -eq $proc.Id -and (-not $want -or $h.version -eq $want)) { Done }
  }
  if ($proc.HasExited) { Fail 5 "the daemon exited (code $($proc.ExitCode)) right after it was started; see $log.err" }
} while ([DateTime]::UtcNow -lt $deadline)
Fail 5 "the daemon was started (pid $($proc.Id)) and did not answer /v1/health within $waitSec s; see $log.err"
