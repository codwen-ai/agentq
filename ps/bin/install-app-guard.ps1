<#
  install-app-guard.ps1 - register the agentq preToolUse guard for Copilot app sessions (owner item A18, 2027-01-01).

  Why a separate registration. The Copilot app runs the Copilot CLI runtime with its OWN COPILOT_HOME
  (%LOCALAPPDATA%\Microsoft\Copilot\User Data\CopilotCodingHome\<id>) and loads only <COPILOT_HOME>\hooks\*.json and
  <git root>\.github\hooks, so ~\.copilot\hooks\codai-hooks.json never reaches an app session (ADR 0020).

  This script writes ONE file there, codai-guard.json, and touches nothing else in that directory:
    preToolUse -> cmd.exe /d /s /v:on /c "<hookc.exe> & if !errorlevel! equ 2 (exit /b 2) else (exit /b 0)"
  hookc.exe is the resident client VS Code and the standalone CLI already use (resident host -> hook-pre.ps1 ->
  guard-tooluse.ps1 and the other guards). The cmd.exe wrapper is the fail-open layer: that runtime DENIES a call when
  a preToolUse hook errors, so a missing, crashed or half-installed client would stop every app session at once -
  and a running session keeps the hooks it started with, so the rollback could not rescue it. cmd.exe keeps exit 2
  (a deliberate deny) and turns every other non-zero exit into 0. Measured with copilot 1.0.120-1 and a scratch
  COPILOT_HOME: a JSON deny and exit 2 still deny, exit 3 and a missing client are allowed, a hook timeout allows.
  A deny reaches the model as the JSON answer hook-pre.ps1 writes for this runtime.

  usage: pwsh -NoProfile -File install-app-guard.ps1 [-CopilotHome <dir>[,<dir>]] [-Check] [-Remove] [-Hookc <exe>]
                                                     [-TimeoutSec <n>]
    (no -CopilotHome)  every CopilotCodingHome\<id> that has a session-state\ directory
    -Check             report only: exit 0 in sync, 1 missing or different; nothing is written
    -Remove            delete codai-guard.json from the targets (the one-file rollback)
    -Hookc             the client to register (default ~\.copilot\hooks\resident\hookc.exe, the installed one)
  Refuses ~/.copilot as a target: VS Code and the standalone CLI already run the guard from codai-hooks.json there.
  Refuses a client path cmd.exe would have to quote (a space or a cmd metacharacter): the runtime escapes embedded
  quotes in a way cmd.exe does not read, so such a path would silently never run - a guard that is never there.
  A new registration reaches NEW app sessions only; a running session keeps the hooks it started with (measured),
  so after -Remove a running session still runs the guard until it is restarted.
  exit: 0 ok, 1 drift (-Check), 2 refused, 3 nothing to do (no app home, or the client is missing).
#>
param([string[]]$CopilotHome, [switch]$Check, [switch]$Remove, [string]$Hookc, [int]$TimeoutSec = 20)
$ErrorActionPreference = 'Stop'
$fileName = 'codai-guard.json'

if (-not $Hookc) { $Hookc = Join-Path $env:USERPROFILE '.copilot\hooks\resident\hookc.exe' }
$cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
if (-not $Remove) {
  if ($Hookc -match '[\s&|<>^()%!"]') {
    [Console]::Error.WriteLine("install-app-guard: REFUSED client path '$Hookc' - cmd.exe would need quotes the runtime cannot pass.")
    exit 2
  }
  if (-not (Test-Path -LiteralPath $Hookc)) { [Console]::Error.WriteLine("install-app-guard: missing $Hookc - install agentq first (ps/install.ps1)."); exit 3 }
}

$targets = @()
if ($CopilotHome) { $targets = @($CopilotHome | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
else {
  $root = Join-Path $env:LOCALAPPDATA 'Microsoft\Copilot\User Data\CopilotCodingHome'
  if (Test-Path -LiteralPath $root) {
    $targets = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'session-state') } | ForEach-Object { $_.FullName })
  }
}
if ($targets.Count -eq 0) { 'install-app-guard: no Copilot app home found - nothing to register.'; exit 3 }

$userCopilot = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE '.copilot')).TrimEnd('\')
foreach ($t in $targets) {
  if ([IO.Path]::GetFullPath($t).TrimEnd('\') -ieq $userCopilot) {
    [Console]::Error.WriteLine("install-app-guard: REFUSED $t - VS Code and the standalone CLI already run the guard from codai-hooks.json there.")
    exit 2
  }
}

$want = ''
if (-not $Remove) {
  $entry = [ordered]@{
    type       = 'command'
    exec       = $cmdExe
    args       = @('/d', '/s', '/v:on', '/c', ($Hookc + ' & if !errorlevel! equ 2 (exit /b 2) else (exit /b 0)'))
    timeoutSec = $TimeoutSec
  }
  $config = [ordered]@{ version = 1; hooks = [ordered]@{ preToolUse = @($entry) } }
  $want = (($config | ConvertTo-Json -Depth 8) -replace "`r`n", "`n").Trim()
}

$drift = 0
foreach ($t in $targets) {
  $dir = Join-Path $t 'hooks'
  $file = Join-Path $dir $fileName
  $have = $null
  if (Test-Path -LiteralPath $file) { $have = ([IO.File]::ReadAllText($file) -replace "`r`n", "`n").Trim() }
  if ($Remove) {
    if ($null -ne $have) { Remove-Item -LiteralPath $file -Force; "removed   $file (new sessions start without it; running ones keep it until restarted)" } else { "absent    $file" }
    continue
  }
  $same = ($null -ne $have) -and ($have -ceq $want)
  if ($Check) {
    if ($same) { "in sync   $file" } elseif ($null -eq $have) { "MISSING   $file"; $drift++ } else { "DRIFT     $file"; $drift++ }
    continue
  }
  if ($same) { "in sync   $file"; continue }
  [void](New-Item -ItemType Directory -Force -Path $dir)
  $tmp = "$file.tmp-$PID"
  [IO.File]::WriteAllText($tmp, $want + "`n", (New-Object Text.UTF8Encoding $false))
  Move-Item -LiteralPath $tmp -Destination $file -Force
  "written   $file (new app sessions load it at start)"
}
if ($Check -and $drift) { exit 1 }
exit 0
