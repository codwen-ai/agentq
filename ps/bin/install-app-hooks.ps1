<#
  install-app-hooks.ps1 - register the DECISION LOG hooks for the Copilot app (the Code tab), and its stop rule: a
  question left for the user in prose goes through ask_user. 2027-01-01.

  Why a separate registration. The Copilot app runs the Copilot CLI runtime with its OWN COPILOT_HOME
  (%LOCALAPPDATA%\Microsoft\Copilot\User Data\CopilotCodingHome\<id>), so it never reads ~/.copilot/hooks: measured
  2027-01-01, no app session ever reached hook-pre.ps1's cost log. It DOES load <COPILOT_HOME>\hooks\*.json when a
  session starts (not mid-session): probe session 0cf46535 the same day saw a sessionStart additionalContext, a
  userPromptTransformed modifiedTransformedPrompt and a postToolUse additionalContext all reach the model.

  This script writes ONE file there, codai-decisions.json, and touches nothing else in that directory:
    postToolUse (matcher ask_user|askQuestions|...) -> powershell.exe capture-decisions.ps1 -Harness copilot-app
        records the answers before the model sees them (rare: only ask tools reach it, so the 1-2 s
        powershell start is paid once per answered question)
    sessionStart / userPromptTransformed / preCompact -> node decisions-hook.mjs <event>
        puts this session's decision block back on resume, on a resume word, and on the first prompt after a
        compaction. Node, because userPromptTransformed runs on EVERY prompt (~0.1 s vs 0.8-2.2 s for PowerShell).
    agentStop -> powershell.exe app-stop.ps1
        a turn that ends on a question left for the user in prose gets one more turn, told to ask it through ask_user
        (owner decision D3, 2027-01-01; the rule is codai's installed StopClassifier.psm1). Once per turn end.
  No preToolUse entry: the runtime turns a preToolUse hook ERROR into a deny; every event used here fails open.

  usage: pwsh -NoProfile -File install-app-hooks.ps1 [-CopilotHome <dir>[,<dir>]] [-Check] [-Remove] [-IfRegistered]
                                                    [-HooksDir <dir>] [-Node <node.exe>]
    (no -CopilotHome)  every CopilotCodingHome\<id> that has a session-state\ directory
    -Check             report only: exit 0 in sync, 1 missing or different; nothing is written
    -Remove            delete codai-decisions.json from the targets
    -IfRegistered      rewrite only targets that already have the file: ps/install.ps1 runs this after an install so
                       the paths stay current, and never registers anything the owner did not
    -HooksDir          where capture-decisions.ps1, decisions-hook.mjs, app-stop.ps1 and lib\Decisions.ps1 are (default
                       ~\.copilot\hooks, the installed copy)
  Refuses ~/.copilot as a target: VS Code AND the standalone Copilot CLI read every *.json in ~/.copilot/hooks, and
  VS Code already captures through hook-post.ps1, so a second registration there would run twice.
  A new registration reaches NEW app sessions only; a running session keeps the hooks it started with.
  exit: 0 ok, 1 drift (-Check), 2 refused, 3 nothing to do (no app home, a hook file or node missing).
#>
param([string[]]$CopilotHome, [switch]$Check, [switch]$Remove, [switch]$IfRegistered, [string]$HooksDir, [string]$Node)
$ErrorActionPreference = 'Stop'
$fileName = 'codai-decisions.json'

if (-not $HooksDir) { $HooksDir = Join-Path $env:USERPROFILE '.copilot\hooks' }
$capture = Join-Path $HooksDir 'capture-decisions.ps1'
$nodeHook = Join-Path $HooksDir 'decisions-hook.mjs'
$appStop = Join-Path $HooksDir 'app-stop.ps1'
if (-not $Remove) {
  foreach ($f in @($capture, $nodeHook, $appStop, (Join-Path $HooksDir 'lib\Decisions.ps1'))) {
    if (-not (Test-Path -LiteralPath $f)) { [Console]::Error.WriteLine("install-app-hooks: missing $f - install agentq first (ps/install.ps1)."); exit 3 }
  }
  if (-not $Node) { $cmd = Get-Command node -ErrorAction SilentlyContinue; if ($cmd) { $Node = $cmd.Source } }
  if (-not $Node) { [Console]::Error.WriteLine('install-app-hooks: node not found on PATH (pass -Node <node.exe>).'); exit 3 }
}

$targets = @()
if ($CopilotHome) { $targets = @($CopilotHome | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
else {
  $root = Join-Path $env:LOCALAPPDATA 'Microsoft\Copilot\User Data\CopilotCodingHome'
  if (Test-Path -LiteralPath $root) {
    $targets = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'session-state') } | ForEach-Object { $_.FullName })
  }
}
if ($targets.Count -eq 0) { 'install-app-hooks: no Copilot app home found - nothing to register.'; exit 3 }

$userCopilot = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.copilot')).TrimEnd('\')
foreach ($t in $targets) {
  if ([IO.Path]::GetFullPath($t).TrimEnd('\') -ieq $userCopilot) {
    [Console]::Error.WriteLine("install-app-hooks: REFUSED $t - VS Code and the standalone Copilot CLI read every *.json in its hooks dir, and VS Code already captures through hook-post.ps1.")
    exit 2
  }
}

function New-Entry([string]$Exec, [string[]]$Arguments, [int]$Timeout, [string]$Matcher = '') {
  $e = [ordered]@{ type = 'command' }
  if ($Matcher) { $e.matcher = $Matcher }
  $e.exec = $Exec
  $e.args = @($Arguments)
  $e.timeoutSec = $Timeout
  return $e
}
$want = ''
if (-not $Remove) {
  $psArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $capture, '-Harness', 'copilot-app')
  $config = [ordered]@{
    version = 1
    hooks   = [ordered]@{
      postToolUse           = @(New-Entry 'powershell.exe' $psArgs 20 'ask_user|askQuestions|vscode_askQuestions|AskUserQuestion')
      sessionStart          = @(New-Entry $Node @($nodeHook, 'sessionStart') 10)
      userPromptTransformed = @(New-Entry $Node @($nodeHook, 'userPromptTransformed') 10)
      preCompact            = @(New-Entry $Node @($nodeHook, 'preCompact') 10)
      agentStop             = @(New-Entry 'powershell.exe' @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $appStop) 20)
    }
  }
  $want = (($config | ConvertTo-Json -Depth 8) -replace "`r`n", "`n").Trim()
}

$drift = 0
foreach ($t in $targets) {
  $dir = Join-Path $t 'hooks'
  $file = Join-Path $dir $fileName
  $have = $null
  if (Test-Path -LiteralPath $file) { $have = ([IO.File]::ReadAllText($file) -replace "`r`n", "`n").Trim() }
  if ($Remove) {
    if ($null -ne $have) { Remove-Item -LiteralPath $file -Force; "removed   $file" } else { "absent    $file" }
    continue
  }
  $same = ($null -ne $have) -and ($have -ceq $want)
  if ($Check) {
    if ($same) { "in sync   $file" } elseif ($null -eq $have) { "MISSING   $file"; $drift++ } else { "DRIFT     $file"; $drift++ }
    continue
  }
  if ($IfRegistered -and $null -eq $have) { "skipped   $file (not registered; run without -IfRegistered to register)"; continue }
  if ($same) { "in sync   $file"; continue }
  [void](New-Item -ItemType Directory -Force -Path $dir)
  $tmp = "$file.tmp-$PID"
  [IO.File]::WriteAllText($tmp, $want + "`n", (New-Object Text.UTF8Encoding $false))
  Move-Item -LiteralPath $tmp -Destination $file -Force
  "written   $file (new app sessions load it at start)"
}
if ($Check -and $drift) { exit 1 }
exit 0
