<#
.SYNOPSIS
  (Re)register the codai-stray-reaper scheduled task.

.WHY THIS EXISTS
  stray-reaper.ps1 lives only in ~/.copilot/bin, which is NOT a git repo and is not backed up, so a
  lost task definition had no way back: the original registration was a hand-typed schtasks command
  and the task body (the hidden-run.vbs wrapper) is not recoverable from the script itself. This file
  is that missing half. Run it after restoring the script, or to change the schedule.

.NOTES
  The console EXE must be launched through wscript + hidden-run.vbs: a scheduled task whose action is
  pwsh.exe directly flashes a console window on every run under an Interactive logon, even with
  -WindowStyle Hidden and the task's own Hidden flag.
  The launcher is passed `--wait`, and the task gets a 2-hour execution limit with IgnoreNew (2026-12-28).
  Without --wait the launcher returns at once, so neither the limit nor IgnoreNew reaches the reaper: the
  04:50 run of 2026-12-28 walked pnpm junctions for 8.6 h (4-5 M handles, ~1 core) under a PT72H limit
  until it was killed by hand. With --wait the task owns the run: IgnoreNew skips a tick while it runs, and
  LastTaskResult is the reaper's exit code. The limit stops wscript, not the reaper under it, so the reaper
  ends itself first (stray-reaper.ps1 -RunBudgetMin, default 100).
#>
[CmdletBinding()]
param(
  [string]$Time = '04:50',
  [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'

$reaper = Join-Path $env:USERPROFILE '.copilot\bin\stray-reaper.ps1'
$helper = Join-Path $env:USERPROFILE '.copilot\bin\scratch-dir.ps1'
$vbs = @((Join-Path $PSScriptRoot 'hidden-run.vbs'), 'E:\gh\vmui\scripts\hidden-run.vbs') | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
$pwsh = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pwsh) { $pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe' }

foreach ($p in @($reaper, $helper)) {
  if (-not (Test-Path -LiteralPath $p)) { throw "missing: $p" }
}
if (-not (Test-Path -LiteralPath $vbs)) { throw "missing launcher: $vbs (the console-flash wrapper)" }
if (-not (Test-Path -LiteralPath $pwsh)) { throw "missing pwsh: $pwsh" }

$tr = 'wscript.exe "{0}" --wait "{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}"' -f $vbs, $pwsh, $reaper
Write-Host "task to run:`n  $tr"

if ($WhatIf) { Write-Host '(WhatIf: not registering)'; return }

& schtasks.exe /Create /TN codai-stray-reaper /SC DAILY /ST $Time /RU $env:USERNAME /F /TR $tr | Out-String | Write-Host

# `schtasks /Create` stores PT72H and inherits the instance policy. State both: a bounded run and no overlap.
# `Set-ScheduledTask -InputObject` alone carries the name (with -TaskName too it is a parameter-set conflict,
# see install-tracker-scan-task.ps1).
$set = Get-ScheduledTask -TaskName codai-stray-reaper -ErrorAction Stop
$set.Settings.ExecutionTimeLimit = 'PT2H'
$set.Settings.MultipleInstances = 'IgnoreNew'
Set-ScheduledTask -InputObject $set | Out-Null
$chk = Get-ScheduledTask -TaskName codai-stray-reaper
if ($chk.Settings.ExecutionTimeLimit -ne 'PT2H') { throw "execution time limit did not apply (got '$($chk.Settings.ExecutionTimeLimit)')" }
if ("$($chk.Settings.MultipleInstances)" -ne 'IgnoreNew') { throw "instance policy did not apply (got '$($chk.Settings.MultipleInstances)')" }

# Read the definition back: /Create reporting SUCCESS says nothing about what was stored.
$back = (& schtasks.exe /query /tn codai-stray-reaper /v /fo list 2>&1) -join "`n"
foreach ($k in 'Task To Run', 'Schedule Type', 'Start Time', 'Run As User', 'Status') {
  $line = ($back -split "`r?`n" | Where-Object { $_ -match "^\s*$([regex]::Escape($k))" } | Select-Object -First 1)
  if ($line) { Write-Host $line.Trim() }
}
if ($back -notmatch [regex]::Escape($reaper)) { throw 'read-back does not name the reaper script - registration did not land' }
if ($back -notmatch '--wait') { throw 'read-back does not carry --wait - the time limit and IgnoreNew would not reach the reaper' }
Write-Host 'OK: codai-stray-reaper registered and read back (--wait, PT2H, IgnoreNew).'
