<#
.SYNOPSIS
  postToolUse: record the user's answers to an ask-the-user tool call in the DECISION LOG before the model sees
  them (2027-01-01, owner request).

.DESCRIPTION
  Owner report: agents ask a decision with askQuestions / ask_user, start working at once without writing the
  answer down, and when the chat is interrupted right after the answer a "continua" resumes WITHOUT it - the
  last part of the conversation, questions and answers included, is gone. Measured the same day:
    - VS Code's transcript logs the askQuestions call's arguments and `tool.execution_complete {success:true}`,
      never the answers, so user-prompt-recover.ps1 rebuilt a lost turn with the questions and no decisions.
    - the postToolUse payload DOES carry them: VS Code `tool_response` = {"answers":{"<header>":{"selected":[..],
      "freeText":..,"skipped":..}}} (+ appended <PreToolUse-context> blocks); Copilot CLI / app `toolResult`
      = "User selected: X" | "User responded: X" with the raw answer in toolTelemetry.
  So this hook writes one record per answered round to <decisions dir>\<session>.jsonl (written through to disk)
  and re-renders <session>.md, the block the resume paths inject (lib\Decisions.ps1 has the format and the store).
  The harness runs it after the tool completed and before the result goes back to the model, so the decision is
  on disk before the agent can act on it.

  Where it runs:
    - VS Code and the Copilot CLI that share ~/.copilot/hooks: as a CHILD of hook-post.ps1, the one postToolUse
      dispatcher (resident host, pwsh 7; classic fallback powershell.exe 5.1). hookc-post.exe forwards the ask
      tools to it (hookc4.c post_wanted). The payload arrives in $global:CodaiHookPayload.
    - the Copilot app (Code tab, its own COPILOT_HOME): registered directly by bin\install-app-hooks.ps1 with
      matcher `ask_user`, `-Harness copilot-app`; the payload arrives on stdin.
  Answer shape: VS Code (hook_event_name present) -> hookSpecificOutput.additionalContext; Copilot CLI / app
  (camelCase payload) -> a top-level additionalContext, appended to the tool result the model sees.

  Fails OPEN and silent: not an ask tool, nothing answered, a malformed payload, a missing lib or any error ->
  exit 0 with no output (an error also leaves one line in <decisions dir>\capture-errors.jsonl).
  PowerShell 5.1 compatible, ASCII only.
#>
param([string]$Harness = '')
$ErrorActionPreference = 'SilentlyContinue'

$raw = ''
if ($global:CodaiHookPayload) { $raw = "$global:CodaiHookPayload" }
elseif ($env:CODAI_HOOK_RESIDENT -eq '1') { try { $raw = [Console]::In.ReadToEnd() } catch { $raw = '' } }
else {
  # Raw UTF-8 bytes: Windows PowerShell decodes a redirected [Console]::In with the console code page, which
  # would mangle every Romanian answer before it is written down.
  try {
    $in = [Console]::OpenStandardInput()
    $ms = New-Object System.IO.MemoryStream
    $in.CopyTo($ms)
    $raw = (New-Object Text.UTF8Encoding $false).GetString($ms.ToArray())
  } catch { $raw = '' }
}
if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
if (-not $raw) { exit 0 }
# Cheap reject before the lib is even loaded: this child also sees every edit and big-output call hookc-post forwards.
if ($raw -notmatch '(?i)"(tool_name|toolName)"\s*:\s*"[^"]*ask') { exit 0 }

$lib = Join-Path $PSScriptRoot 'lib\Decisions.ps1'
if (-not [IO.File]::Exists($lib)) { exit 0 }
try { . $lib } catch { exit 0 }

try {
  $p = ConvertFrom-DecJson $raw
  if (-not ($p -is [System.Collections.IDictionary])) { exit 0 }
  $rec = ConvertTo-DecisionRecord $p $Harness
  if (-not $rec) { exit 0 }
  $res = Add-DecisionRecord $rec
  if (-not $res -or $res.Duplicate) { exit 0 }
  $ctx = "Recorded as decision $($res.Id) in this chat's decision log ($($res.Md)) before you saw the answer: it is re-injected if this chat is interrupted, restarted or resumed, so you do not need to save it again. Treat it as binding and keep it verbatim in any summary or handoff."
  if (Get-DecF $p 'hook_event_name') {
    $obj = @{ hookSpecificOutput = @{ hookEventName = 'PostToolUse'; additionalContext = $ctx } }
  } else {
    $obj = @{ additionalContext = $ctx }
  }
  Write-Output (ConvertTo-DecAsciiJson ($obj | ConvertTo-Json -Compress -Depth 4))
} catch {
  try { Write-DecisionsError 'capture-decisions' $_.Exception.Message } catch { }
}
exit 0
