<#
job-run — the runner job-start.ps1 launches (hidden, own console, no inherited handles). Not for
direct use. Reads the registry entry, runs its command in a child pwsh with an EMPTY stdin (EOF at
once, so no prompt can block it), appends combined
stdout+stderr to the job log line by line (open/close per line, so readers never hit a lock), then
appends `EXIT=<code>` and `DONE` and records state done|failed, exitCode, endedAt.
-Escaped (ADR 0041, job-start -SurviveRestart): this runner was created outside the caller's job object. It records
its own pid and holds the job tree in a kill-on-close job object of its own, so whatever kills the runner kills the
tree. A deadline (deadlineAt: job-start -MaxMin, or the -SurviveRestart default) is enforced by a watchdog thread:
at the deadline it stops the runner's child trees (Stop-ProcessTree, console hosts spared) and the record says
killed, exitCode 124, killReason max-run. A runner that cannot arm its bound refuses to run the command.
#>
param([Parameter(Mandatory)][string]$Id, [switch]$Escaped)
$ErrorActionPreference = 'Continue'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'agentq-jobs-lib.ps1')

$job = Read-Job $Id
if (-not $job) { exit 2 }
$log = "$($job['log'])"
$utf8 = [Text.UTF8Encoding]::new($false)
function Out-Log([string]$s) {
  for ($i = 0; $i -lt 20; $i++) { try { [IO.File]::AppendAllText($log, $s + "`n", $utf8); return } catch { Start-Sleep -Milliseconds 25 } }
}
Out-Log "=== job $Id ($($job['label'])) started $(Get-JobIso ([DateTime]::UtcNow)) pid $PID"
Out-Log "=== cwd $($job['cwd'])"
# ADR 0041: a bound that cannot be armed refuses the run - a job outside the app's job object is never unbounded.
$refuse = $null
if ($Escaped) {
  $scope = Get-JobObjectScope
  $set = @{ pid = $PID; pidStart = $(try { (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks } catch { $null }); runnerScope = $scope }
  $own = $null
  $jl = Join-Path $PSScriptRoot 'agentq-jobobject-lib.ps1'
  if (Test-Path -LiteralPath $jl) { . $jl; $own = Enter-AgentqJob 0 }
  $set['runnerJob'] = if ($own -and -not $own.error) { 'kill-on-close' } else { "none: $(if ($own) { $own.error } else { 'agentq-jobobject-lib.ps1 is missing' })" }
  Update-Job $Id $set
  Out-Log "=== survive (ADR 0041): created outside the caller's job object (runner scope $scope); the job tree is held in $($set['runnerJob'])"
  if ($scope -ne 'none') { Out-Log "=== WARNING: the runner is still inside a job object (scope $scope) - an app restart may stop it" }
  if ($set['runnerJob'] -ne 'kill-on-close') { $refuse = "the escaped runner could not hold its tree in a job object of its own ($($set['runnerJob']))" }
}
# ADR 0041: the max-run watchdog, a thread of this process independent of the pipeline below. At the deadline it stops
# every child tree of this runner (repeating for 15 s, so a child that starts late is caught too). If the pipeline has
# not ended by then, a process outside those trees still holds the job's output: the watchdog records the kill itself
# and ends this runner, whose own kill-on-close job (an escaped runner) takes whatever is left with it.
$watchdog = {
  param($RunnerPid, $DeadlineUtc, $Ended, $State, $Bin, $JobId, $LogPath, $MaxMin)
  $ms = ($DeadlineUtc - [DateTime]::UtcNow).TotalMilliseconds
  if ($ms -gt 0 -and $Ended.Wait([TimeSpan]::FromMilliseconds($ms))) { return }
  if ($Ended.IsSet) { return }
  $State.fired = $true
  . (Join-Path $Bin 'agentq-proctree-lib.ps1')
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt 15) {
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$RunnerPid" -ErrorAction SilentlyContinue)) {
      if ("$($c.Name)" -in 'conhost.exe', 'OpenConsole.exe') { continue }
      foreach ($l in @(Stop-ProcessTree -Id ([int]$c.ProcessId))) { $State.lines.Add("$l"); if ("$l" -like 'killed *') { $State.killed++ } }
    }
    if ($Ended.Wait(500)) { return }
  }
  [Threading.Monitor]::Enter($State.SyncRoot)
  try { if ($State.finalizer) { return }; $State.finalizer = 'watchdog' } finally { [Threading.Monitor]::Exit($State.SyncRoot) }
  . (Join-Path $Bin 'agentq-jobs-lib.ps1')
  $text = @("job-run: max-run of $MaxMin min reached at $($DeadlineUtc.ToString('o')) - stopped the job tree ($($State.killed) process(es))") +
    @($State.lines | ForEach-Object { "  $_" }) +
    @('job-run: the job''s output did not end 15 s after the kill (a process outside the stopped trees held it) - the runner ends itself', 'EXIT=124', 'DONE')
  try { [IO.File]::AppendAllText($LogPath, ($text -join "`n") + "`n", [Text.UTF8Encoding]::new($false)) } catch { }
  Update-Job $JobId @{ state = 'killed'; exitCode = 124; endedAt = (Get-JobIso ([DateTime]::UtcNow)); killReason = 'max-run' }
  [Diagnostics.Process]::GetCurrentProcess().Kill()
}
$wd = $null
$deadline = ConvertTo-JobUtc $job['deadlineAt']
if ($deadline -and -not $refuse) {
  try {
    $wd = @{
      ended = [Threading.ManualResetEventSlim]::new($false)
      state = [hashtable]::Synchronized(@{ fired = $false; killed = 0; finalizer = $null; lines = [Collections.Generic.List[string]]::new() })
      ps    = [powershell]::Create()
    }
    $null = $wd.ps.AddScript($watchdog).AddArgument($PID).AddArgument($deadline).AddArgument($wd.ended).AddArgument($wd.state).AddArgument($PSScriptRoot).AddArgument($Id).AddArgument($log).AddArgument($job['maxMin'])
    $wd.handle = $wd.ps.BeginInvoke()
    Out-Log "=== max-run $($job['maxMin']) min: the job tree is stopped at $($job['deadlineAt'])"
  } catch { $refuse = "the max-run watchdog could not be armed: $($_.Exception.Message)"; $wd = $null }
}
if ($refuse) {
  Out-Log "job-run: REFUSED - $refuse"
  Out-Log 'EXIT=1'
  Out-Log 'DONE'
  Update-Job $Id @{ state = 'failed'; exitCode = 1; endedAt = (Get-JobIso ([DateTime]::UtcNow)); refused = $refuse }
  exit 1
}
# Children inherit the creator's priority class, so lowering ours lowers the whole job tree.
$prio = if ($job['priority']) { "$($job['priority'])" } else { 'BelowNormal' }
# Tell the child which job record it is. A job that delegates to the cloud resolves its workspace in
# the child, so the child is the only place that can correct `placement` - and the record says 'local'
# for work that ran on a workspace until it does (the blindness the ops page was fixed for, 2026-11-25).
$env:AGENTQ_JOB_ID = $Id
try { (Get-Process -Id $PID).PriorityClass = [Diagnostics.ProcessPriorityClass]$prio } catch { Out-Log "job-run: priority $prio not applied: $($_.Exception.Message)" }
$code = 1
try {
  if ($job['cwd']) { Set-Location -LiteralPath "$($job['cwd'])" }
  if ($job['file']) {
    $jobArgs = @($job['args'] | Where-Object { $null -ne $_ } | ForEach-Object { "$_" })
    @() | & pwsh -NoProfile -ExecutionPolicy Bypass -File "$($job['file'])" @jobArgs 2>&1 | ForEach-Object { Out-Log "$_" }
  } else {
    # -EncodedCommand: no quoting layer between the registry string and the child parser.
    # -OutputFormat Text: a non-interactive pwsh started with an ENCODED command and a redirected stderr writes its
    # error stream as CLIXML, and this process then parses every later stderr line as XML - plain text written to
    # the same handle (a [Console]::Error line, a native grandchild's stderr, an ANSI-coloured error) was dropped
    # as "Cannot process the XML from the 'Error' stream" (8 job logs in 7 days, 12-29; run-all.ps1 does the same).
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("$($job['command'])"))
    @() | & pwsh -NoProfile -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $enc 2>&1 | ForEach-Object { Out-Log "$_" }
  }
  $code = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
} catch {
  Out-Log "job-run: $($_.Exception.Message)"
  $code = 1
}
$maxRunHit = $false
if ($wd) {
  # Exactly one side writes the end of the record: here, or the watchdog when the job's output never ended.
  [Threading.Monitor]::Enter($wd.state.SyncRoot)
  try { $mine = -not $wd.state.finalizer; if ($mine) { $wd.state.finalizer = 'main' } } finally { [Threading.Monitor]::Exit($wd.state.SyncRoot) }
  if (-not $mine) { Start-Sleep -Seconds 30; exit 124 }
  $wd.ended.Set()
  try { $null = $wd.ps.EndInvoke($wd.handle) } catch { Out-Log "job-run: watchdog: $($_.Exception.Message)" }
  # fired but killed nothing = the job ended on its own at the deadline: its own exit code stands
  $maxRunHit = [bool]$wd.state.fired -and [int]$wd.state.killed -gt 0
  if ($maxRunHit) {
    Out-Log "job-run: max-run of $($job['maxMin']) min reached at $($job['deadlineAt']) - stopped the job tree ($($wd.state.killed) process(es))"
    foreach ($l in @($wd.state.lines)) { Out-Log "  $l" }
    $code = 124
  }
}
Out-Log "EXIT=$code"
Out-Log 'DONE'
$fin = @{ state = $(if ($maxRunHit) { 'killed' } elseif ($code -eq 0) { 'done' } else { 'failed' }); exitCode = $code; endedAt = (Get-JobIso ([DateTime]::UtcNow)) }
if ($maxRunHit) { $fin['killReason'] = 'max-run' }
Update-Job $Id $fin
exit $code
