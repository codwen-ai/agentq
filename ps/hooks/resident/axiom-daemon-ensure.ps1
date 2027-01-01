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
# AXIOM_DAEMON_ENSURE_WAIT_SEC shortens the start wait (default 15) and AXIOM_DAEMON_ENSURE_CONFIRM_SEC the second
# health probe (default 10) for the suite.
$ErrorActionPreference = 'SilentlyContinue'
# This process runs AboveNormal, like the daemon it judges (2027-01-01). The 'axiom-daemon' task started it at task
# priority 7 (BelowNormal) until that day (now 5, Normal), and on a saturated host a BelowNormal process runs only on the scheduler's
# anti-starvation boost (ADR 0038). Its 3 s health probe then measured its own wait for the CPU: at 04:53:38Z it
# replaced a daemon that had answered hook clients in 18-45 ms seven seconds earlier, and the task's 2-minute limit
# stopped 9 runs in three days before they finished.
try {
  $self = [Diagnostics.Process]::GetCurrentProcess()
  if ($self.PriorityClass -in @([Diagnostics.ProcessPriorityClass]::Idle, [Diagnostics.ProcessPriorityClass]::BelowNormal, [Diagnostics.ProcessPriorityClass]::Normal)) {
    $self.PriorityClass = [Diagnostics.ProcessPriorityClass]::AboveNormal
  }
} catch { }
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
function Get-Health($St, [int]$TimeoutSec = 3) {
  if (-not $St -or -not $St.pid -or -not $St.port) { return $null }
  try { return (Invoke-RestMethod -TimeoutSec $TimeoutSec "http://127.0.0.1:$([int]$St.port)/v1/health") } catch { return $null }
}
# AboveNormal priority (2027-01-01). The machine runs at 100 % CPU for hours (load probes 2026-12-31: busy p50 100 %
# in 12 of 16 active hours), and a Normal-priority daemon - ONE thread serving every agent's gate - then waits for
# the CPU: fast median, tail past hook-pre's 1.5 s timeout. Measured on a sandbox daemon under 40 Normal busy loops
# on 32 cores: Normal p90 100-594 ms, max 1213 ms; AboveNormal p90 7-14 ms, max 22 ms (p50 ~5 ms both). It costs
# nothing to the rest: ~3.4 ms of CPU per request (18 000 requests, 60 s of CPU). Set on every run, because a
# daemon started any other way (by hand, an older keeper) starts at Normal.
# What this keeper no longer does: replace a daemon whose calls time out. That rule (2027-01-01 early) assumed the
# daemon degrades with use; a soak of 18 000 requests showed a flat p50 of ~6 ms and flat memory, and the five
# replacements it made that night did not lower the timeout share in the next ten minutes (20 -> 79 %,
# 17 -> 11 %, 20 -> 31 %, 24 -> 38 %, 51 -> 42 %): every restart only added a cold start.
function Set-AboveNormal([int]$ProcId) {
  try {
    $p = [Diagnostics.Process]::GetProcessById($ProcId)
    if ($p.PriorityClass -in @([Diagnostics.ProcessPriorityClass]::Idle, [Diagnostics.ProcessPriorityClass]::BelowNormal, [Diagnostics.ProcessPriorityClass]::Normal)) {
      $p.PriorityClass = [Diagnostics.ProcessPriorityClass]::AboveNormal
    }
  } catch { }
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
  # One missed probe is not proof of a hung daemon: a GC pause or a busy second is enough. Stopping it costs every
  # agent a cold start, so a live process is asked once more, with a longer budget, before anything is stopped.
  if (-not ($h -and $h.pid -eq $cur.pid) -and (Get-Process -Id ([int]$cur.pid) -ErrorAction SilentlyContinue)) {
    $confirmSec = 10
    if ("$env:AXIOM_DAEMON_ENSURE_CONFIRM_SEC" -match '^\d+$') { $confirmSec = [int]$env:AXIOM_DAEMON_ENSURE_CONFIRM_SEC }
    $h = Get-Health $cur $confirmSec
  }
  if ($h -and $h.pid -eq $cur.pid) {
    if (-not $want -or $h.version -eq $want) { Set-AboveNormal ([int]$cur.pid); Done }
    # Alive but stale (the global install was upgraded): replace it so the native client stops
    # getting 409 version mismatches and falling back to the slow path.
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
    if ($h -and $h.pid -eq $proc.Id -and (-not $want -or $h.version -eq $want)) { Set-AboveNormal $proc.Id; Done }
  }
  if ($proc.HasExited) { Fail 5 "the daemon exited (code $($proc.ExitCode)) right after it was started; see $log.err" }
} while ([DateTime]::UtcNow -lt $deadline)
Fail 5 "the daemon was started (pid $($proc.Id)) and did not answer /v1/health within $waitSec s; see $log.err"
