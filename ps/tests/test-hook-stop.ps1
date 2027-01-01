<#
.SYNOPSIS
  Tests hook-stop.ps1 - the SINGLE Stop entry the whole Stop chain was folded into (2026-12-01).

.DESCRIPTION
  The fusion replaced five registered Stop hooks with one powershell.exe that reads stdin once,
  feeds the children through CODAI_HOOK_PAYLOAD, runs the blockers first and stops early if one
  answers, then runs the observers. The law it must keep: EXACTLY ONE JSON object on stdout, and
  only when the turn is blocked. This suite also owns the registration assertions the
  config-integrity check ("registered hooks with no test") would otherwise miss:
  hook-stop.ps1 under Stop, and user-prompt-resume.ps1 (which carries the fleet notice) as the only
  fleet notice under userPromptSubmitted.

  Run: pwsh -NoProfile -File test-hook-stop.ps1
#>
[CmdletBinding()]
param([switch]$Quiet, [string]$HookRoot)
if (-not $HookRoot) { $HookRoot = $PSScriptRoot }
$ErrorActionPreference = 'Stop'

$hook = Join-Path $HookRoot 'hook-stop.ps1'
if (-not (Test-Path $hook)) { Write-Host "FAIL  missing $hook" -ForegroundColor Red; exit 1 }

$script:Pass = 0; $script:Fail = 0
$prevState = $env:CODAI_STOP_STATE_DIR
$stateDir = Join-Path ([IO.Path]::GetTempPath()) "hookstop-$PID"
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
$env:CODAI_STOP_STATE_DIR = $stateDir
# The coord tree too: the hook writes its Stop row to <AGENTQ_HOME>\hooks\stage-*.jsonl and the fleet gate reads the
# fleet-stop latch there, so without this the suite wrote its rows into the machine's record and a real STOP FLEET in
# force would have turned case 2 red.
$prevHome = $env:AGENTQ_HOME
$env:AGENTQ_HOME = Join-Path $stateDir 'coord'
function Read-StageRow([string]$Session) {
    $d = Join-Path $env:AGENTQ_HOME 'hooks'
    if (-not (Test-Path -LiteralPath $d)) { return $null }
    @(Get-ChildItem -LiteralPath $d -Filter 'stage-*.jsonl' | ForEach-Object { Get-Content -LiteralPath $_.FullName } |
        ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | Where-Object { $_.session -eq $Session }) | Select-Object -Last 1
}

function Add-Pass([string]$Name) { $script:Pass++; if (-not $Quiet) { Write-Host "  PASS  $Name" -ForegroundColor DarkGreen } }
function Add-Fail([string]$Name, [string]$Why) { $script:Fail++; Write-Host "  FAIL  $Name ($Why)" -ForegroundColor Red }
function Invoke-Stop([hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Compress -Depth 8
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $o = $json | pwsh -NoProfile -File $hook 2>$null } finally { $ErrorActionPreference = $prev }
    return @("$o" -split "`n" | Where-Object { $_.Trim() })
}

# 1. A blocking ending: exactly ONE JSON object, decision=block.
$sid = "hookstop-$([guid]::NewGuid())"
$blocking = 'Am reparat validarea si testele trec. Vrei sa continui cu restul modulelor?'
$out = @(Invoke-Stop @{ hook_event_name = 'Stop'; session_id = $sid; assistant_response = $blocking })
$okOne = $false
if ($out.Count -eq 1) {
  try { $okOne = (($out[0] | ConvertFrom-Json).decision -eq 'block') } catch { $okOne = $false }
}
if ($okOne) { Add-Pass 'blocking ending emits exactly one JSON object with decision=block' }
else { Add-Fail 'blocking ending emits exactly one JSON object with decision=block' "got $($out.Count) line(s): $out" }
# The Stop row times each child that ran and names the one that answered (2027-01-01): the total alone could not say
# which of the five cost what.
$row = Read-StageRow $sid
$ran = if ($row -and $row.parts) { @($row.parts.PSObject.Properties.Name) } else { @() }
if ($row -and $row.kind -eq 'stop' -and $row.blockedBy -eq 'no-permission-stop' -and $ran -contains 'no-permission-stop' -and $ran -notcontains 'nudge-parallel' -and "$($row.parts.'no-permission-stop')" -match '^\d+$') { Add-Pass 'a blocked Stop row times the children that ran and names the blocker' }
else { Add-Fail 'a blocked Stop row times the children that ran and names the blocker' "row: $($row | ConvertTo-Json -Compress -Depth 4)" }

# 2. A clean ending: NO output at all.
$cleanSid = "hookstop-clean-$([guid]::NewGuid())"
$out = @(Invoke-Stop @{ hook_event_name = 'Stop'; session_id = $cleanSid; assistant_response = 'Am reparat importurile si am rulat testele. Toate cele 14 teste trec.' })
if ($out.Count -eq 0) { Add-Pass 'clean ending emits nothing' } else { Add-Fail 'clean ending emits nothing' "got: $out" }
$row = Read-StageRow $cleanSid
$ran = if ($row -and $row.parts) { @($row.parts.PSObject.Properties.Name) } else { @() }
$want = @('no-permission-stop', 'fleet-stop-gate', 'copilot-signal', 'capture-handoff', 'nudge-parallel' | Where-Object { Test-Path -LiteralPath (Join-Path $HookRoot "$_.ps1") })
if ($row -and -not $row.blockedBy -and $want.Count -and -not @($want | Where-Object { $ran -notcontains $_ }).Count) { Add-Pass 'a clean Stop row times every child present, and names no blocker' }
else { Add-Fail 'a clean Stop row times every child present, and names no blocker' "want $($want -join ',') row: $($row | ConvertTo-Json -Compress -Depth 4)" }

# 3. A subagent stop is never blocked.
$out = @(Invoke-Stop @{ hook_event_name = 'SubagentStop'; session_id = "hookstop-sub-$([guid]::NewGuid())"; assistant_response = $blocking })
if ($out.Count -eq 0) { Add-Pass 'SubagentStop emits nothing' } else { Add-Fail 'SubagentStop emits nothing' "got: $out" }

# 4. Empty payload fails open.
$out = @(Invoke-Stop @{ })
if ($out.Count -eq 0) { Add-Pass 'empty payload emits nothing' } else { Add-Fail 'empty payload emits nothing' "got: $out" }

# 6. The fleet-stop latch is READ under Windows PowerShell 5.1, the host VS Code runs hooks in. FleetStop.ps1
#    parsed it with ConvertFrom-Json -AsHashtable (PowerShell 6+ only), so on 5.1 an ARMED latch read as "no
#    stop" and its broadcast could not be closed (2026-12-31).
$ps51 = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
$fleetLib = Join-Path $HookRoot 'lib\FleetStop.ps1'
if ($ps51 -and (Test-Path -LiteralPath $fleetLib)) {
    $fsHome = Join-Path $stateDir 'fleet-home'
    New-Item -ItemType Directory -Force -Path (Join-Path $fsHome 'msgs') | Out-Null
    [IO.File]::WriteAllText((Join-Path $fsHome 'fleet-stop.json'), '{"v":1,"armed":true,"at":"2026-12-31T22:00:00Z","by":"test","reason":"suite"}')
    [IO.File]::WriteAllText((Join-Path $fsHome 'msgs\abcd1234.json'), '{"id":"abcd1234","to":"any","state":"open","message":"[STOP FLEET] suite stop"}')
    $probe = "`$env:AGENTQ_HOME = '$fsHome'; . '$fleetLib'; `$fs = Get-FleetStop; 'latched=' + [bool](`$fs -and `$fs['latched']) + ';close=' + (Close-FleetStopMessage -Id 'abcd1234')"
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $o = "$(& $ps51 -NoProfile -ExecutionPolicy Bypass -Command $probe 2>$null)" } finally { $ErrorActionPreference = $prev }
    if ($o -match 'latched=True' -and $o -match 'close=closed 1') { Add-Pass 'Windows PowerShell 5.1 reads an armed fleet-stop latch and closes its broadcast' }
    else { Add-Fail 'Windows PowerShell 5.1 reads an armed fleet-stop latch and closes its broadcast' "got: $o" }
}
else { Write-Host '  SKIP  fleet-stop 5.1 case (no powershell.exe, or no lib\FleetStop.ps1 beside the hooks)' }

# 5. Registration: the fused entry is the ONLY Stop entry, and the fleet notice reaches a prompt ONCE.
# user-prompt-resume.ps1 carries it (the same Get-FleetStop -> Format-FleetStopNotice -> ack clear as
# fleet-stop-notice.ps1), so a second prompt hook printed the notice twice while a stop was in force and
# cost ~0.8 s on every prompt while none was (2027-01-01, the owner approved dropping it).
$cfg = Join-Path $HookRoot 'codai-hooks.json'
if (Test-Path $cfg) {
    try { $c = Get-Content $cfg -Raw | ConvertFrom-Json } catch { Add-Fail 'codai-hooks.json parses' $_.Exception.Message; $c = $null }
    if ($c) {
        $stopEntries = @($c.hooks.Stop)
        $names = @($stopEntries | ForEach-Object { [IO.Path]::GetFileName("$($_.powershell)") })
        if ($stopEntries.Count -eq 1 -and $names[0] -eq 'hook-stop.ps1') { Add-Pass 'Stop has exactly ONE entry: hook-stop.ps1' }
        else { Add-Fail 'Stop has exactly ONE entry: hook-stop.ps1' "got $($stopEntries.Count): $($names -join ', ')" }
        $ups = @($c.hooks.userPromptSubmitted | ForEach-Object { [IO.Path]::GetFileName("$($_.powershell)") })
        if ($ups -contains 'user-prompt-resume.ps1' -and $ups -notcontains 'fleet-stop-notice.ps1') { Add-Pass 'userPromptSubmitted: user-prompt-resume.ps1 carries the fleet notice, no duplicate notice hook' }
        else { Add-Fail 'userPromptSubmitted: user-prompt-resume.ps1 carries the fleet notice, no duplicate notice hook' "got: $($ups -join ', ')" }
    }
}
else { Add-Fail 'codai-hooks.json exists' "missing $cfg" }

Remove-Item $stateDir -Recurse -Force -ErrorAction SilentlyContinue
if ($prevState) { $env:CODAI_STOP_STATE_DIR = $prevState } else { Remove-Item Env:CODAI_STOP_STATE_DIR -ErrorAction SilentlyContinue }
if ($prevHome) { $env:AGENTQ_HOME = $prevHome } else { Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue }
Write-Host "PASS $script:Pass   FAIL $script:Fail" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $(if ($script:Fail) { 1 } else { 0 })
