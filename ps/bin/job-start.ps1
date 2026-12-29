<#
job-start — launch a long command as a REGISTERED background job, isolated from the calling terminal,
then keep working: a running job is not a pause. Check progress with jobs.ps1 list (instant, never
blocks); wait-job.ps1 is the LAST resort, only when nothing else is left (bounded, stall detection).

  job-start.ps1 -Label 'web typecheck' -Command 'pnpm --filter web typecheck' [-Cwd <dir>] [-ExpectedMin 8] [-Repo <name>]
  job-start.ps1 -Label gate -File .copilot-tmp\gate.ps1 [-Cwd <dir>] [-ExpectedMin 20] [script args...]
  (anything after the named parameters is passed to the -File script; in-process: -ArgList @('a','b c'))

Isolation: ShellExecute + Hidden = its OWN (hidden) console and no inherited handles, so a Ctrl+C typed
or sent into a shared VS Code terminal can never reach it (the "Terminate batch job (Y/N)?" hang) and a
caller capturing our output never waits for the job; the command gets an empty stdin (no prompt blocks).
Log: <cwd>\.copilot-tmp\jobs\<id>.log (combined output, then `EXIT=<code>` and `DONE`).
Registry: <AGENTQ_HOME or ~/.codai/coord>\jobs\<id>.json (mirrored to the hub by agentq-sync).
Placement (-Placement, default local): where the job actually runs - `local`, or `cloud:<workspace>`
when the caller already knows it delegates. A cloud run corrects its OWN record from inside the job
(the workspace is only resolved there), so this parameter is for the cases that know it up front.
Priority (-Priority, default BelowNormal): the runner lowers its own priority class before starting
the command, so the whole tree inherits it. Background builds/tests then yield to interactive work -
VS Code terminals took 2-7 s (up to tens of seconds) to start while 32 cores were saturated by jobs
at Normal (2026-10-19). Use Normal for a job the user is actively waiting on, Idle for overnight work.
Survive (-SurviveRestart, ADR 0041, OPT-IN per job): by default a job lives inside its agent host's
kill-on-close job object and dies when the app restarts or closes the session (ADR 0026). With
-SurviveRestart the runner is created through WMI (wscript + hidden-run.vbs --wait, the caller's own
environment passed verbatim), outside that job object, so an app restart does not stop it. It is still
bounded: a hard max-run (-MaxMin, default max(30, 3 x ExpectedMin), at most 1440) after which the runner
stops the job tree itself and records `killed` (killReason max-run); the runner holds the tree in its
own kill-on-close job object, so a killed runner takes the tree with it. `jobs.ps1 kill <id>` stops one,
`jobs.ps1 kill -SurviveRestart` stops every running one. When the escape is unavailable (WMI refused,
not Windows, AGENTQ_JOB_NO_ESCAPE=1) the job runs the ordinary way, with a warning and the reason
recorded in `escape`. -MaxMin also bounds an ordinary job when it is given.
Prints: id, pid, log, and the wait-job / jobs command lines.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
  [Parameter(Mandatory)][string]$Label,
  [string]$Command, [string]$File,
  [Parameter(ValueFromRemainingArguments)][Alias('Args')][string[]]$ArgList = @(),
  [string]$Cwd, [double]$ExpectedMin = 10, [string]$Repo, [string]$Placement = 'local',
  [ValidateSet('Idle', 'BelowNormal', 'Normal')][string]$Priority = 'BelowNormal', [switch]$Json,
  [switch]$SurviveRestart, [double]$MaxMin = 0
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'agentq-jobs-lib.ps1')

if (-not $Command -and -not $File) { [Console]::Error.WriteLine('job-start: -Command "<pwsh command>" or -File <script.ps1> is required'); exit 2 }
if ($Command -and $File) { [Console]::Error.WriteLine('job-start: pass -Command OR -File, not both'); exit 2 }
if ($MaxMin -lt 0 -or $MaxMin -gt 1440) { [Console]::Error.WriteLine("job-start: -MaxMin must be between 0 (none) and 1440 (24 h), got $MaxMin"); exit 2 }
$Cwd = if ($Cwd) { (Resolve-Path -LiteralPath $Cwd).Path } else { (Get-Location).Path }
if ($File) { $File = (Resolve-Path -LiteralPath $(if ([IO.Path]::IsPathRooted($File)) { $File } else { Join-Path $Cwd $File })).Path }
if (-not $Repo) {
  $common = (& git -C $Cwd rev-parse --path-format=absolute --git-common-dir 2>$null)
  if ($LASTEXITCODE -eq 0 -and $common) { $Repo = (Split-Path (Split-Path $common -Parent) -Leaf).ToLowerInvariant() } else { $Repo = '' }
}

$id = New-JobId
$logDir = Join-Path $Cwd '.copilot-tmp\jobs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir "$id.log"
[IO.File]::WriteAllText($log, '', [Text.UTF8Encoding]::new($false))

# Owner = the agent's shell (our parent pwsh), so `jobs orphans` can tell when the owner is gone.
$owner = $PID
try { $pp = (Get-Process -Id $PID).Parent; if ($pp -and $pp.ProcessName -match '^(pwsh|powershell)$') { $owner = $pp.Id } } catch { }
# ADR 0026: the evidence a later reader needs to name WHY the job died - the agent host it lives under (the runner
# inherits this process's job object, so it dies when that host closes the job), the job-object scope, the boot time.
$hostInfo = Get-JobHostInfo $PID
# ADR 0041: the hard max-run. Given explicitly it bounds any job; -SurviveRestart without it gets max(30, 3 x ExpectedMin) -
# a job outside the app's job object is never unbounded. job-run enforces it (its watchdog stops the tree at deadlineAt).
$maxRun = if ($MaxMin -gt 0) { $MaxMin } elseif ($SurviveRestart) { [Math]::Min(1440, [Math]::Max(30, [Math]::Ceiling(3 * $ExpectedMin))) } else { 0 }
$startedUtc = [DateTime]::UtcNow
$deadlineAt = if ($maxRun -gt 0) { Get-JobIso ($startedUtc.AddMinutes($maxRun)) } else { $null }
$escape = $null
if ($SurviveRestart) {
  if ($env:AGENTQ_JOB_NO_ESCAPE -eq '1') { $escape = 'disabled (AGENTQ_JOB_NO_ESCAPE=1)' }
  elseif (-not $IsWindows) { $escape = 'unsupported (not Windows)' }
}

$display = if ($File) { (@("-File `"$File`"") + @($ArgList | ForEach-Object { "$_" })) -join ' ' } else { $Command }
Save-Job @{
  id = $id; label = $Label; command = $display; file = $(if ($File) { $File } else { $null }); args = @($ArgList)
  cwd = $Cwd; repo = $Repo; placement = $Placement; pid = 0; pidStart = $null; log = $log; expectedMin = $ExpectedMin
  startedAt = (Get-JobIso $startedUtc); state = 'running'; ownerPid = $owner; host = $env:COMPUTERNAME
  exitCode = $null; endedAt = $null; priority = $Priority
  hostPid = $hostInfo.hostPid; hostStart = $hostInfo.hostStart; hostName = $hostInfo.hostName; jobScope = $hostInfo.jobScope; bootAt = $hostInfo.bootAt
  surviveRequested = [bool]$SurviveRestart; survive = $false; escape = $escape
  maxMin = $(if ($maxRun -gt 0) { $maxRun } else { $null }); deadlineAt = $deadlineAt
}
$runner = Join-Path $PSScriptRoot 'job-run.ps1'
# ADR 0041: -SurviveRestart creates the runner OUTSIDE the caller's job object. WMI makes it a child of the WMI provider
# host, in no job of ours (CREATE_BREAKAWAY_FROM_JOB is refused by the app's job, ADR 0008). It goes through wscript +
# hidden-run.vbs --wait: a console program created by WMI gets a new VISIBLE window, the WSH runner starts it hidden and
# lives exactly as long as it. WMI hands a new process the user's LOGON environment, so the caller's own block is passed
# verbatim (measured 2026-12-29: 81 of 81 variables arrived unchanged, none added) - AGENTQ_HOME, the session and PATH
# stay the job's. -Escaped tells the runner to record its own pid and hold its tree in a kill-on-close job of its own.
function Start-JobRunnerEscaped([string]$Runner, [string]$JobId, [string]$Dir) {
  $vbs = Join-Path $PSScriptRoot 'hidden-run.vbs'
  if (-not (Test-Path -LiteralPath $vbs)) { throw "hidden-run.vbs is missing next to job-start ($vbs)" }
  $wscript = Join-Path ([Environment]::SystemDirectory) 'wscript.exe'
  $cl = '"{0}" "{1}" --wait "{2}" -NoProfile -ExecutionPolicy Bypass -File "{3}" -Id {4} -Escaped' -f $wscript, $vbs, (Get-Command pwsh).Source, $Runner, $JobId
  $envBlock = [string[]]@(foreach ($e in [Environment]::GetEnvironmentVariables().GetEnumerator()) { "$($e.Key)=$($e.Value)" })
  $su = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0; EnvironmentVariables = $envBlock }
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl; CurrentDirectory = $Dir; ProcessStartupInformation = $su } -OperationTimeoutSec 30 -ErrorAction Stop
  if ([int]$r.ReturnValue -ne 0) { throw "Win32_Process.Create returned $($r.ReturnValue)" }
  if (-not ([int]$r.ProcessId -gt 0)) { throw 'Win32_Process.Create returned no process id' }
  [int]$r.ProcessId
}
$launcher = $null
if ($SurviveRestart -and -not $escape) {
  try {
    $wpid = Start-JobRunnerEscaped $runner $id $Cwd
    $wticks = try { (Get-Process -Id $wpid -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch { $null }
    $launcher = @{ pid = $wpid; ticks = $wticks }
    $escape = 'wmi'
  } catch { $em = "$($_.Exception.Message)".Trim(); $escape = "failed: $($em.Substring(0, [Math]::Min(300, $em.Length)))" }
}
if ($launcher) {
  Invoke-JobLocked $id {
    $j = Read-Job $id
    if (-not $j) { return }
    $j['survive'] = $true; $j['escape'] = 'wmi'; $j['launcherPid'] = $launcher.pid; $j['launcherStart'] = $launcher.ticks
    # The runner records its OWN pid as soon as it starts; until then the launcher, which lives exactly as long as the
    # runner, stands in for it - never over a pid the runner already wrote.
    if (-not ([int]$j['pid'] -gt 0)) { $j['pid'] = $launcher.pid; $j['pidStart'] = $launcher.ticks }
    Write-JobRaw $j
  }
  $shownPid = $launcher.pid
} else {
  # ShellExecute + Hidden: the runner gets its OWN hidden console and inherits NO handles. Inheriting our
  # stdout (Start-Process with any -Redirect* uses CreateProcess with inheritance) made a caller that
  # captures job-start's output block until the job ENDED (measured: 10 s job -> 10 s job-start). With
  # no shared console a foreign Ctrl+C cannot reach it; job-run gives its child an empty stdin.
  $psi = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh).Source)
  $psi.UseShellExecute = $true; $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden; $psi.WorkingDirectory = $Cwd
  foreach ($a in '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner, '-Id', $id) { $psi.ArgumentList.Add($a) }
  $p = [Diagnostics.Process]::Start($psi)
  $ticks = try { $p.StartTime.ToUniversalTime().Ticks } catch { $null }
  $set = @{ pid = $p.Id; pidStart = $ticks }
  if ($SurviveRestart) { $set['escape'] = $escape }
  Update-Job $id $set
  $shownPid = $p.Id
}
if ($SurviveRestart) {
  $null = Write-JobJournalEvent ([ordered]@{
      event = 'job-survive'; resource = "job:$id"; job = $id; label = $Label; repo = $Repo; survive = ($escape -eq 'wmi'); escape = $escape
      maxMin = $maxRun; deadlineAt = $deadlineAt; launcherPid = $(if ($launcher) { $launcher.pid } else { $null })
    })
  if ($escape -ne 'wmi') {
    [Console]::Error.WriteLine("job-start: -SurviveRestart NOT applied ($escape): this job runs inside the caller's job object and dies with its agent host (ADR 0026); its max-run of $maxRun min still applies.")
  }
}

$wait = Join-Path $PSScriptRoot 'wait-job.ps1'
$jobs = Join-Path $PSScriptRoot 'jobs.ps1'
if ($Json) { [ordered]@{ id = $id; pid = $shownPid; log = $log; survive = ($escape -eq 'wmi'); deadlineAt = $deadlineAt } | ConvertTo-Json -Compress; exit 0 }
"job   $id  ($Label)"
"pid   $shownPid$(if ($launcher) { ' (the WSH launcher; the runner records its own pid when it starts)' })"
"log   $log"
if ($maxRun -gt 0) { "max   $maxRun min: the runner stops the job tree itself at $deadlineAt (killReason max-run)" }
if ($escape -eq 'wmi') { "survive  outside the app's job object - an app restart does not stop it. Stop it: jobs.ps1 kill $id   (every one: jobs.ps1 kill -SurviveRestart)" }
elseif ($SurviveRestart) { "survive  NOT applied ($escape) - it dies with its agent host" }
"wait  pwsh -NoProfile -File `"$wait`" -JobId $id      # LAST resort (<=30 min, default 10)"
"list  pwsh -NoProfile -File `"$jobs`" list"
'Keep working on independent items now - a running job is not a pause. Check progress with: jobs.ps1 list (instant). wait-job.ps1 is the LAST resort: only when nothing else is left.'
