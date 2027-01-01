<#
  app-stop.ps1 - the Copilot app's agentStop hook: a question LEFT FOR THE USER in the prose of the agent's final
  message goes through ask_user. 2027-01-01 (owner, decision D3: "Peste tot").

  The owner's rule: every question to him goes through the ask tool, which answers inside the same turn (and, with the
  decision log, is recorded the moment he answers). A turn that ends on a question written in prose makes him type a
  new prompt, and a chat cut right there loses the question. VS Code enforces the rule in its Stop chain (codai
  scripts/ops/vscode-hooks/no-permission-stop.ps1). The Copilot app runs its own runtime and never reads
  ~/.copilot/hooks (see bin/install-app-hooks.ps1), so the same rule is registered there as its agentStop entry.

  The rule is codai's, not a copy: Get-ProseUserQuestion and the block reason come from the installed classifier
  ~/.copilot/hooks/lib/StopClassifier.psm1 (CODAI_STOP_CLASSIFIER overrides the path; the suite points it at a stub).
  One rule and one wording on both hosts.

  Input (the runtime's hook.start, measured 2027-01-01): {sessionId, transcriptPath, stopReason, stop_hook_active,
  timestamp, cwd[, agentId, agentType, parentAgentId]}; transcriptPath is the session's events.jsonl, the same typed
  events as a VS Code transcript (user.message, assistant.message, tool.execution_start / _complete).
  Silent - the stop stands - when:
    - stop_hook_active is true: this stop follows a block, so the hook forces at most ONE extra turn per natural stop
      (the runtime's own cap is 8 consecutive blocks);
    - the stop is a subagent's (parentAgentId): its final message goes to its parent, not to the user;
    - stopReason is set and is not end_turn (a cancel, an error);
    - the turn's last ask round was dismissed and no tool ran after it: he declined to answer in the tool;
    - the session was started without ask_user (its session.tool_baseline lists no such tool): a forced turn could
      never ask. Measured 2027-01-01: the baseline lists ask_user in interactive AND autopilot sessions alike, so
      autopilot alone is not a reason to stay silent. No baseline found = unknown = the rule applies;
    - the classifier is missing or predates Get-ProseUserQuestion, the transcript is gone, anything throws.
  Output: {"decision":"block","reason":"..."}; the reason is the next prompt. Each block appends one line to
  ~/.codai/stop-state/app-blocked.jsonl (CODAI_STOP_STATE_DIR overrides), the evidence for tuning the rule.
  PS 5.1 compatible, ASCII only.
#>
$ErrorActionPreference = 'Stop'
# A span of the transcript read raw, shared with its writer. Get-Content is not an option: measured 2027-01-01 under
# Windows PowerShell 5.1 on a 15 MB events.jsonl, -Tail 4000 took 26.5 s (the runtime allows 20); reading the last
# 4 MB raw took 129 ms.
function Read-Span([string]$Path, [int]$Max, [switch]$FromEnd) {
  $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete')
  try {
    $whole = $fs.Length
    $take = [int][Math]::Min($whole, $Max)
    if ($FromEnd) { [void]$fs.Seek(-$take, 'End') }
    $buf = New-Object byte[] $take
    $got = 0
    while ($got -lt $take) { $n = $fs.Read($buf, $got, $take - $got); if ($n -le 0) { break }; $got += $n }
    return [pscustomobject]@{ Lines = @([Text.UTF8Encoding]::new($false).GetString($buf, 0, $got) -split "`r?`n"); Partial = ($take -lt $whole) }
  }
  finally { $fs.Dispose() }
}
try {
  $inBuf = [IO.MemoryStream]::new()
  [Console]::OpenStandardInput().CopyTo($inBuf)
  $raw = [Text.UTF8Encoding]::new($false).GetString($inBuf.ToArray())
  if ($raw.Length -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  if (-not $raw.Trim()) { exit 0 }
  $payload = $raw | ConvertFrom-Json
  $names = @($payload.PSObject.Properties.Name)
  if ($names -contains 'stop_hook_active' -and $payload.stop_hook_active -eq $true) { exit 0 }
  if ($names -contains 'parentAgentId' -and "$($payload.parentAgentId)") { exit 0 }
  if ($names -contains 'stopReason' -and "$($payload.stopReason)" -and "$($payload.stopReason)" -ne 'end_turn') { exit 0 }
  $path = if ($names -contains 'transcriptPath') { "$($payload.transcriptPath)" } else { '' }
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { exit 0 }
  # The ask tool must be on offer: the runtime records the session's tools once, in session.tool_baseline near the
  # top of events.jsonl (~3 KB, within the first lines). Only a whole line is trusted.
  $head = Read-Span -Path $path -Max 256KB
  $baseline = @($head.Lines | Where-Object { $_.StartsWith('{"type":"session.tool_baseline"') -and $_.TrimEnd().EndsWith('}') }) | Select-Object -First 1
  if ($baseline -and -not $baseline.Contains('"ask_user"')) { exit 0 }
  $module = if ($env:CODAI_STOP_CLASSIFIER) { $env:CODAI_STOP_CLASSIFIER } else { Join-Path $env:USERPROFILE '.copilot\hooks\lib\StopClassifier.psm1' }
  if (-not (Test-Path -LiteralPath $module)) { exit 0 }
  Import-Module $module -Force -DisableNameChecking
  if (-not (Get-Command Get-ProseUserQuestion -ErrorAction SilentlyContinue)) { exit 0 }

  # The turn: the events after the last user.message, from the last 4 MB. A window that starts mid-line drops that
  # first, partial line. Only the lines the rule needs are parsed - a tool.execution_complete carries the whole tool
  # result.
  $tail = Read-Span -Path $path -Max 4MB -FromEnd
  $lines = @($tail.Lines)
  if ($tail.Partial -and $lines.Count -gt 1) { $lines = @($lines | Select-Object -Skip 1) }
  $start = 0
  for ($i = $lines.Count - 1; $i -ge 0; $i--) { if ($lines[$i].StartsWith('{"type":"user.message"')) { $start = $i + 1; break } }
  $ending = ''
  for ($i = $lines.Count - 1; $i -ge $start; $i--) {
    if (-not $lines[$i].StartsWith('{"type":"assistant.message"')) { continue }
    $content = "$(($lines[$i] | ConvertFrom-Json).data.content)"
    if ($content.Trim()) { $ending = $content; break }
  }
  if (-not $ending) { exit 0 }

  # The last ask round of the turn: dismissed (success=false) with no tool started after it exempts the ending.
  $askIds = @{}; $dismissedAt = -1
  for ($i = $start; $i -lt $lines.Count; $i++) {
    $l = $lines[$i]
    if ($l.StartsWith('{"type":"tool.execution_start"')) {
      $dismissedAt = -1
      if ($l -match '"toolName":"(?:ask_user|askQuestions|vscode_askQuestions)"' -and $l -match '"toolCallId":"([^"]+)"') { $askIds[$Matches[1]] = $true }
    }
    elseif ($l.StartsWith('{"type":"tool.execution_complete"') -and $l -match '"toolCallId":"([^"]+)"' -and $askIds.ContainsKey($Matches[1])) {
      $dismissedAt = if (($l | ConvertFrom-Json).data.success -eq $false) { $i } else { -1 }
    }
  }
  if ($dismissedAt -ge 0) { exit 0 }

  # Fenced blocks are not prose (a next-chat prompt may hold a question for ITS reader); the window is the classifier's.
  $prose = [regex]::Replace($ending, '(?s)```.*?```', '')
  $question = Get-ProseUserQuestion -Prose ($prose.Substring([Math]::Max(0, $prose.Length - 1600)))
  if (-not $question) { exit 0 }
  $reason = Get-StopBlockReason -Kind question -AskTool 'ask_user' -Question $question

  try {
    $stateDir = if ($env:CODAI_STOP_STATE_DIR) { $env:CODAI_STOP_STATE_DIR } else { Join-Path $env:USERPROFILE '.codai\stop-state' }
    [void](New-Item -ItemType Directory -Force -Path $stateDir)
    $note = [ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); session = "$($payload.sessionId)"; host = 'copilot-app'; kind = 'question'; question = $question } | ConvertTo-Json -Compress
    [IO.File]::AppendAllText((Join-Path $stateDir 'app-blocked.jsonl'), $note + "`n", [Text.UTF8Encoding]::new($false))
  } catch { }

  $json = [ordered]@{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress
  $out = [IO.StreamWriter]::new([Console]::OpenStandardOutput(), [Text.UTF8Encoding]::new($false))
  $out.Write($json); $out.Flush()
  exit 0
}
catch { exit 0 }
