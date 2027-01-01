# Tests for hooks\app-stop.ps1 - the Copilot app's agentStop hook (2027-01-01, owner decision D3): a turn that ends on
# a question LEFT FOR THE USER in prose gets one more turn, told to ask it through ask_user.
#
# What must hold:
#   - a question in the final message's prose -> {"decision":"block","reason":...}, the reason from the classifier's
#     Get-StopBlockReason with -AskTool ask_user and the question, Romanian intact as UTF-8 on the wire; one line in
#     app-blocked.jsonl;
#   - silent (exit 0, no output) for: no question; a question only inside a fenced block; stop_hook_active (at most
#     one forced turn per natural stop); a subagent's stop (parentAgentId); a stopReason other than end_turn; the
#     turn's last ask_user round dismissed with no tool after it; a session whose tool baseline offers no ask_user; a
#     missing transcript, a missing classifier, a classifier without Get-ProseUserQuestion (an older codai install);
#     an empty or malformed payload;
#   - the turn is the events after the LAST user.message: a dismissed round from an earlier turn exempts nothing, and
#     a tool run after the dismissal ends the exemption;
#   - with the REAL installed codai classifier (when it already exports Get-ProseUserQuestion) the verbatim ending of
#     chat 89237617 blocks.
# The rule itself is codai's and is tested there (scripts/ops/vscode-hooks/test-no-permission-stop.ps1); here a STUB
# classifier (CODAI_STOP_CLASSIFIER) isolates the plumbing. Non-vacuous: a MUTATION that drops the classifier call
# must turn the first block case silent. Hermetic: CODAI_STOP_STATE_DIR and every fixture live under one %TEMP% dir.
# Run: pwsh -NoProfile -File test-app-stop.ps1 [-HookRoot <dir with app-stop.ps1>]
param([string]$HookRoot)
if (-not $HookRoot) {
  $HookRoot = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'app-stop.ps1')) { $PSScriptRoot } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'hooks' }
}
$HookRoot = (Resolve-Path -LiteralPath $HookRoot).Path
$hook = Join-Path $HookRoot 'app-stop.ps1'
$fail = 0
function Ok([bool]$c, [string]$name, [string]$detail = '') {
  if ($c) { Write-Host "  ok    $name" } else { Write-Host "  FAIL  $name  $detail" -ForegroundColor Red; $script:fail++ }
}
if (-not (Test-Path -LiteralPath $hook)) { Write-Host "FAIL  missing $hook"; exit 1 }
Write-Host "  hook: $hook"

$utf8 = New-Object Text.UTF8Encoding $false
$root = Join-Path ([IO.Path]::GetTempPath()) ("appstop-{0}" -f [guid]::NewGuid().ToString('N').Substring(0, 10))
$null = New-Item -ItemType Directory -Force -Path $root
$saved = @{}
foreach ($k in 'CODAI_STOP_CLASSIFIER', 'CODAI_STOP_STATE_DIR') { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
$env:CODAI_STOP_STATE_DIR = Join-Path $root 'state'

# Romanian built by CODE POINT so this file stays ASCII: "Ai rotit tu cheia de staging azi-diminea<t-comma><a-breve>?"
$question = 'Ai rotit tu cheia de staging azi-diminea' + [char]0x021B + [char]0x0103 + '?'
$fence = [string]::new([char]96, 3)

# The stub classifier: a line ending in '?' is the question; the reason names the kind, the tool and the question.
$stub = Join-Path $root 'StubClassifier.psm1'
[IO.File]::WriteAllText($stub, @'
function Get-ProseUserQuestion { param([string]$Prose) foreach ($l in ($Prose -split "`r?`n")) { if ($l.Trim().EndsWith('?')) { return $l.Trim() } }; return '' }
function Get-StopBlockReason { param([string]$Kind, [string]$AskTool, [string]$Question) return "STUB $Kind via $AskTool :: $Question" }
Export-ModuleMember -Function Get-ProseUserQuestion, Get-StopBlockReason
'@, $utf8)
$oldStub = Join-Path $root 'OldClassifier.psm1'
[IO.File]::WriteAllText($oldStub, "function Test-TurnEndsBadly { param([string]`$Text) }`nExport-ModuleMember -Function Test-TurnEndsBadly`n", $utf8)

function New-Events([object[]]$Events) {
  $p = Join-Path $root ("events-{0}.jsonl" -f [guid]::NewGuid().ToString('N').Substring(0, 8))
  [IO.File]::WriteAllText($p, ((@($Events | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 8 }) -join "`n") + "`n"), $utf8)
  $p
}
function Ev-User([string]$t = 'go on') { [ordered]@{ type = 'user.message'; data = @{ content = $t } } }
function Ev-Say([string]$t) { [ordered]@{ type = 'assistant.message'; data = [ordered]@{ messageId = [guid]::NewGuid().ToString(); content = $t } } }
function Ev-Start([string]$id, [string]$tool) { [ordered]@{ type = 'tool.execution_start'; data = [ordered]@{ toolCallId = $id; toolName = $tool; arguments = @{ question = 'Which one?' } } } }
function Ev-Done([string]$id, [bool]$ok) { [ordered]@{ type = 'tool.execution_complete'; data = [ordered]@{ toolCallId = $id; success = $ok } } }
# The runtime's record of the session's tools (the first lines of events.jsonl, measured 2027-01-01).
function Ev-Baseline([string[]]$tools) { [ordered]@{ type = 'session.tool_baseline'; data = [ordered]@{ model = 'm'; surface = 'code-tab'; tools = @($tools | ForEach-Object { [ordered]@{ name = $_ } }) } } }

# Runs the hook under Windows PowerShell 5.1 (the engine the registrar names) with the payload on stdin; stdout is
# read as raw UTF-8 bytes, which is what the runtime receives.
function Invoke-AppStop([hashtable]$Payload, [string]$Script = $hook, [string]$Raw) {
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = 'powershell.exe'
  $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Script`""
  $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $p = [Diagnostics.Process]::Start($psi)
  $body = if ($PSBoundParameters.ContainsKey('Raw')) { $Raw } else { $Payload | ConvertTo-Json -Compress -Depth 6 }
  $bytes = $utf8.GetBytes($body)
  $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close()
  $ms = New-Object IO.MemoryStream
  $p.StandardOutput.BaseStream.CopyTo($ms)
  $null = $p.StandardError.ReadToEnd()
  $p.WaitForExit()
  [pscustomobject]@{ Rc = $p.ExitCode; Out = $utf8.GetString($ms.ToArray()) }
}
function New-Payload([string]$Path, [hashtable]$Extra = @{}) {
  $h = @{ sessionId = 'appstop-test'; transcriptPath = $Path; stopReason = 'end_turn'; stop_hook_active = $false; timestamp = 1; cwd = 'e:\' }
  foreach ($k in $Extra.Keys) { $h[$k] = $Extra[$k] }
  $h
}
function Test-Blocks($r) { $r.Rc -eq 0 -and $r.Out -match '"decision":"block"' }
function Test-Silent($r) { $r.Rc -eq 0 -and -not $r.Out.Trim() }

try {
  $env:CODAI_STOP_CLASSIFIER = $stub
  $ending = "Am terminat migrarea pe staging.`n`n$question"
  $asks = New-Events @((Ev-User), (Ev-Start 'c1' 'powershell'), (Ev-Done 'c1' $true), (Ev-Say $ending))

  # ---- 1. a question left in prose blocks, through the classifier, UTF-8 intact ---------------------------------
  $r = Invoke-AppStop (New-Payload $asks)
  $j = $null; try { $j = $r.Out | ConvertFrom-Json } catch { }
  Ok ((Test-Blocks $r) -and $j -and "$($j.reason)" -eq "STUB question via ask_user :: $question") '1a a question left in prose blocks; the reason is the classifier''s, for ask_user, with the question' "rc=$($r.Rc) out=$($r.Out)"
  $log = Join-Path $env:CODAI_STOP_STATE_DIR 'app-blocked.jsonl'
  $note = $null; try { $note = @(Get-Content -LiteralPath $log -Encoding UTF8)[-1] | ConvertFrom-Json } catch { }
  Ok ($note -and $note.kind -eq 'question' -and $note.host -eq 'copilot-app' -and $note.question -eq $question) '1b one line in app-blocked.jsonl names the question' "$note"

  # ---- 2. silent endings ----------------------------------------------------------------------------------------
  Ok (Test-Silent (Invoke-AppStop (New-Payload (New-Events @((Ev-User), (Ev-Say 'Am terminat migrarea. Toate testele trec.')))))) '2a no question: silent'
  $fenced = "Status: DONE.`n`n${fence}text`nGoal: $question`n$fence"
  Ok (Test-Silent (Invoke-AppStop (New-Payload (New-Events @((Ev-User), (Ev-Say $fenced)))))) '2b a question only inside a fenced block: silent'
  Ok (Test-Silent (Invoke-AppStop (New-Payload $asks @{ stop_hook_active = $true }))) '2c stop_hook_active: silent (one forced turn per natural stop)'
  Ok (Test-Silent (Invoke-AppStop (New-Payload $asks @{ parentAgentId = 'parent-1'; agentType = 'explore' }))) '2d a subagent''s stop: silent'
  Ok (Test-Silent (Invoke-AppStop (New-Payload $asks @{ stopReason = 'user_cancelled' }))) '2e a stopReason other than end_turn: silent'
  Ok (Test-Blocks (Invoke-AppStop (New-Payload $asks @{ stopReason = '' }))) '2f no stopReason at all still applies the rule'
  $noAsk = New-Events @((Ev-Baseline @('powershell', 'view', 'edit')), (Ev-User), (Ev-Say $ending))
  Ok (Test-Silent (Invoke-AppStop (New-Payload $noAsk))) '2g a session whose tool baseline offers no ask_user: silent (a forced turn could never ask)'
  $withAsk = New-Events @((Ev-Baseline @('powershell', 'ask_user', 'view')), (Ev-User), (Ev-Say $ending))
  Ok (Test-Blocks (Invoke-AppStop (New-Payload $withAsk))) '2h a baseline that offers ask_user: the rule applies'

  # ---- 3. the last ask round of the turn -------------------------------------------------------------------------
  $dismissed = New-Events @((Ev-User), (Ev-Start 'q1' 'ask_user'), (Ev-Done 'q1' $false), (Ev-Say $ending))
  Ok (Test-Silent (Invoke-AppStop (New-Payload $dismissed))) '3a the last ask_user round dismissed, nothing after: silent'
  $dismissedThenWork = New-Events @((Ev-User), (Ev-Start 'q1' 'ask_user'), (Ev-Done 'q1' $false), (Ev-Start 'w1' 'powershell'), (Ev-Done 'w1' $true), (Ev-Say $ending))
  Ok (Test-Blocks (Invoke-AppStop (New-Payload $dismissedThenWork))) '3b a dismissed round, then a tool, then a question: blocks'
  $answered = New-Events @((Ev-User), (Ev-Start 'q1' 'ask_user'), (Ev-Done 'q1' $true), (Ev-Say $ending))
  Ok (Test-Blocks (Invoke-AppStop (New-Payload $answered))) '3c an answered round, then a new question in prose: blocks'
  $earlierTurn = New-Events @((Ev-User), (Ev-Start 'q1' 'ask_user'), (Ev-Done 'q1' $false), (Ev-Say 'Bine.'), (Ev-User 'continua'), (Ev-Say $ending))
  Ok (Test-Blocks (Invoke-AppStop (New-Payload $earlierTurn))) '3d a dismissal in an EARLIER turn exempts nothing'

  # ---- 4. fail open ---------------------------------------------------------------------------------------------
  Ok (Test-Silent (Invoke-AppStop (New-Payload (Join-Path $root 'no-such-events.jsonl')))) '4a a missing transcript: silent'
  $env:CODAI_STOP_CLASSIFIER = Join-Path $root 'no-such-classifier.psm1'
  Ok (Test-Silent (Invoke-AppStop (New-Payload $asks))) '4b a missing classifier: silent'
  $env:CODAI_STOP_CLASSIFIER = $oldStub
  Ok (Test-Silent (Invoke-AppStop (New-Payload $asks))) '4c a classifier without Get-ProseUserQuestion (older codai): silent'
  $env:CODAI_STOP_CLASSIFIER = $stub
  $rEmpty = Invoke-AppStop @{} -Raw ''
  $rBad = Invoke-AppStop @{} -Raw '{ not json'
  Ok ((Test-Silent $rEmpty) -and (Test-Silent $rBad)) '4d an empty or malformed payload: silent, exit 0' "empty=$($rEmpty.Rc)/$($rEmpty.Out) bad=$($rBad.Rc)/$($rBad.Out)"

  # ---- 5. non-vacuous: without the classifier call, case 1a goes silent -----------------------------------------
  $mutant = Join-Path $root 'app-stop-mutant.ps1'
  $src = [IO.File]::ReadAllText($hook)
  $cut = $src.Replace('$question = Get-ProseUserQuestion -Prose', '$question = '''' # -Prose')
  [IO.File]::WriteAllText($mutant, $cut, $utf8)
  Ok (($cut -ne $src) -and (Test-Silent (Invoke-AppStop (New-Payload $asks) -Script $mutant))) '5 MUTATION (the classifier call dropped) turns 1a silent'

  # ---- 6. the REAL installed classifier, when it already carries the rule ------------------------------------------
  $real = Join-Path $env:USERPROFILE '.copilot\hooks\lib\StopClassifier.psm1'
  $hasRule = (Test-Path -LiteralPath $real) -and ([IO.File]::ReadAllText($real) -match 'function Get-ProseUserQuestion')
  if (-not $hasRule) { Write-Host '  skip  6 the installed codai classifier does not export Get-ProseUserQuestion yet' }
  else {
    $env:CODAI_STOP_CLASSIFIER = $real
    # Chat 89237617, 2027-01-01 09:19Z, verbatim but for the times: the question closed six endings in a row.
    $ab = [char]0x0103; $ic = [char]0x00EE; $tc = [char]0x021B; $ac = [char]0x00E2
    $live = "R$($ac)m$($ac)ne deschis$ab $($ic)ntrebarea mea de siguran$($tc)$($ab): cele trei aprob$($ab)ri de azi sunt ale tale?`n`nStare: BLOCAT - suita agentq $($ic)mi $($tc)ine slotul."
    $r = Invoke-AppStop (New-Payload (New-Events @((Ev-User), (Ev-Say $live))))
    $j = $null; try { $j = $r.Out | ConvertFrom-Json } catch { }
    Ok ((Test-Blocks $r) -and "$($j.reason)" -match 'ask_user' -and "$($j.reason)" -match 'sunt ale tale\?') '6 the installed codai rule blocks the verbatim 89237617 ending, for ask_user' "out=$($r.Out)"
  }
}
finally {
  foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "app stop: $fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'app stop: all passed'
exit 0
