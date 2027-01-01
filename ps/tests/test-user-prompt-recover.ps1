# Tests for ps/hooks/user-prompt-recover.ps1 (the UserPromptSubmit crash-recovery hook), spawned EXACTLY as
# VS Code does: powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command <script>.
#
# The hook rebuilds the PREVIOUS turn of a chat when VS Code lost it - the extension host died while the
# turn ran, so the chat store closed that request with {"errorDetails":{"message":"Canceled"}} and no
# metadata - from the chat's own transcript, and injects it as additionalContext. It must stay SILENT when
# the previous turn is intact (a normal end, a user Stop, a transport error answered by Copilot's own Try
# Again) and on every malformed input: a recovery hook that injects into an intact turn is worse than none.
#
# Fixtures are synthetic and follow both writers' exact key order, read off the real files of 2026-12-31:
# GitHub.copilot-chat\transcripts\<sid>.jsonl (the Copilot extension) and chatSessions\<sid>.jsonl (VS Code).
# Hermetic: everything lives under one throwaway %TEMP% directory, AGENTQ_HOME included.
#
# Non-vacuous by construction: nine MUTATIONS run the hook from a temp copy with one check removed - the
# metadata verdict, the subagent exclusion, the chat-store gate on earlier turns, the size budget, the lone
# surrogate filter, the ASCII output, the fleet-stop latch, the subagent-prompt check, the time budget - and
# each must turn the assertion that depends on it red.
# Exit 1 on any failure.
param([string]$Hook)
$fail = 0
$installed = Join-Path $PSScriptRoot 'user-prompt-recover.ps1'
if (-not $Hook) {
  if (Test-Path -LiteralPath $installed) { $Hook = $installed }
  else { $Hook = Join-Path $PSScriptRoot '..\hooks\user-prompt-recover.ps1' }
}
$Hook = (Resolve-Path -LiteralPath $Hook).Path
Write-Host "  hook: $Hook"

function Ok([bool]$c, [string]$name, [string]$detail = '') {
  if ($c) { Write-Host "  ok    $name" } else { Write-Host "  FAIL  $name  $detail" -ForegroundColor Red; $script:fail++ }
}

$root = Join-Path $env:TEMP ("upc-{0}" -f [guid]::NewGuid().ToString('N'))
$wsEntry = Join-Path $root ([guid]::NewGuid().ToString('N'))
$transcripts = Join-Path $wsEntry 'GitHub.copilot-chat\transcripts'
$chatSessions = Join-Path $wsEntry 'chatSessions'
$null = New-Item -ItemType Directory -Force -Path $transcripts, $chatSessions
$aqHome = Join-Path $root 'agentq-state'
$oldAqHome = $env:AGENTQ_HOME
$env:AGENTQ_HOME = $aqHome
# The decision log (lib\Decisions.ps1) prefers CODAI_DECISIONS_DIR: pin it inside the throwaway home too.
$oldDecDir = $env:CODAI_DECISIONS_DIR
$env:CODAI_DECISIONS_DIR = Join-Path $aqHome 'decisions'
$oldNoCost = $env:AGENTQ_NO_HOOK_COST
Remove-Item Env:AGENTQ_NO_HOOK_COST -ErrorAction SilentlyContinue
$oldMax = $env:AGENTQ_RECOVER_MAX_CHARS
Remove-Item Env:AGENTQ_RECOVER_MAX_CHARS -ErrorAction SilentlyContinue
$utf8 = New-Object Text.UTF8Encoding $false

# --- fixture writers: the transcript (Copilot) and the chat store (VS Code), in their key order ---
$script:t0 = [DateTimeOffset]::new(2026, 12, 31, 4, 0, 0, [TimeSpan]::Zero)
$script:seq = 0
function Ts([double]$sec) { $script:t0.AddSeconds($sec).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture) }
function Ms([double]$sec) { $script:t0.AddSeconds($sec).ToUnixTimeMilliseconds() }
function J($o) { ConvertTo-Json -InputObject $o -Compress -Depth 20 }
function Ev([string]$type, $data, [double]$sec) {
  $script:seq++
  J ([ordered]@{ type = $type; data = $data; id = ('ev-{0:d5}' -f $script:seq); timestamp = (Ts $sec); parentId = ('ev-{0:d5}' -f ($script:seq - 1)) })
}
function EvSession([string]$sid, [double]$sec) { Ev 'session.start' ([ordered]@{ sessionId = $sid; version = 1; producer = 'copilot-agent'; copilotVersion = '0.80.0'; vscodeVersion = '1.152.0-insider'; startTime = (Ts $sec) }) $sec }
function EvUser([string]$text, [double]$sec) { Ev 'user.message' ([ordered]@{ content = $text; attachments = @() }) $sec }
function EvStart([double]$sec) { Ev 'assistant.turn_start' ([ordered]@{ turnId = '0' }) $sec }
function EvEnd([double]$sec) { Ev 'assistant.turn_end' ([ordered]@{ turnId = '0' }) $sec }
function NewCall([string]$id, [string]$name, $argsObj) { [ordered]@{ id = $id; name = $name; args = $argsObj } }
function EvSay([string]$text, [object[]]$calls, [double]$sec, [string]$reasoning = '') {
  $reqs = New-Object System.Collections.ArrayList
  foreach ($c in @($calls)) { if ($null -ne $c) { [void]$reqs.Add([ordered]@{ toolCallId = $c.id; name = $c.name; arguments = (J $c.args); type = 'function' }) } }
  $d = [ordered]@{ messageId = [guid]::NewGuid().ToString(); content = $text; toolRequests = $reqs }
  if ($reasoning) { $d.reasoningText = $reasoning }
  Ev 'assistant.message' $d $sec
}
function EvRun([string]$id, [string]$name, $argsObj, [double]$sec) { Ev 'tool.execution_start' ([ordered]@{ toolCallId = $id; toolName = $name; arguments = $argsObj }) $sec }
function EvDone([string]$id, [bool]$ok, [double]$sec) { Ev 'tool.execution_complete' ([ordered]@{ toolCallId = $id; success = $ok }) $sec }
# One main-loop round: the model's message with its tool requests, the turn boundary, then the tool runs.
# $fate per call: ok | fail | cut (started, never finished) | none (requested, never started).
function Round([double]$sec, [string]$text, [object[]]$calls, [string[]]$fate, [string]$reasoning = '') {
  EvSay $text $calls $sec $reasoning
  EvEnd $sec
  EvStart ($sec + 0.1)
  $list = @($calls)
  for ($i = 0; $i -lt $list.Count; $i++) {
    $c = $list[$i]; $f = @($fate)[$i]
    if ($f -eq 'none') { continue }
    EvRun $c.id $c.name $c.args ($sec + 0.2)
    if ($f -eq 'ok') { EvDone $c.id $true ($sec + 0.5) }
    if ($f -eq 'fail') { EvDone $c.id $false ($sec + 0.5) }
  }
}
function StoreHead([string]$sid) { J ([ordered]@{ kind = 0; v = [ordered]@{ version = 3; creationDate = (Ms 0); initialLocation = 'panel'; responderUsername = 'GitHub Copilot'; sessionId = $sid; requests = @() } }) }
function StoreRequest([int]$n, [string]$text, [double]$sec) { J ([ordered]@{ kind = 2; k = @('requests'); v = @([ordered]@{ requestId = "request_$n"; timestamp = (Ms $sec); message = [ordered]@{ text = $text } }) }) }
function StoreLost([int]$n) { J ([ordered]@{ kind = 1; k = @('requests', $n, 'result'); v = [ordered]@{ errorDetails = [ordered]@{ message = 'Canceled' } } }) }
function StoreIntact([int]$n) { J ([ordered]@{ kind = 1; k = @('requests', $n, 'result'); v = [ordered]@{ timings = [ordered]@{ firstProgress = 900; totalElapsed = 5000 }; metadata = [ordered]@{ codeBlocks = @(); toolCallRounds = @() } } }) }
function StoreDone([int]$n, [int]$value, [double]$sec) { J ([ordered]@{ kind = 1; k = @('requests', $n, 'modelState'); v = [ordered]@{ value = $value; completedAt = (Ms $sec) } }) }
function StoreTerminal([int]$n, [string]$callId, [int]$exit, [string]$text, [double]$sec) {
  $part = [ordered]@{
    kind = 'toolInvocationSerialized'; invocationMessage = [ordered]@{ value = 'Running command' }; isConfirmed = [ordered]@{ type = 1 }; isComplete = $true
    source = [ordered]@{ type = 'internal'; label = 'Built-In' }
    toolSpecificData = [ordered]@{
      kind = 'terminal'; terminalToolSessionId = [guid]::NewGuid().ToString(); language = 'pwsh'
      terminalCommandState = [ordered]@{ exitCode = $exit; timestamp = (Ms $sec); duration = 1200 }
      terminalCommandOutput = [ordered]@{ text = $text; lineCount = 3 }
      terminalTheme = [ordered]@{ background = '#000000'; foreground = '#cccccc' }
    }
    toolCallId = $callId; toolId = 'run_in_terminal'; startedAt = (Ms ($sec - 1)); completedAt = (Ms $sec)
  }
  J ([ordered]@{ kind = 2; k = @('requests', $n, 'response'); v = @($part) })
}

function New-Sid { [guid]::NewGuid().ToString() }
function Write-Case([string]$sid, [string[]]$transcript, [string[]]$store) {
  [IO.File]::WriteAllText((Join-Path $transcripts "$sid.jsonl"), (($transcript -join "`n") + "`n"), $utf8)
  if ($store) { [IO.File]::WriteAllText((Join-Path $chatSessions "$sid.jsonl"), (($store -join "`n") + "`n"), $utf8) }
}
function Payload([string]$sid, [string]$prompt = 'Try Again', [string]$event = 'UserPromptSubmit') {
  J ([ordered]@{ timestamp = (Ts 100); hook_event_name = $event; session_id = $sid; transcript_path = (Join-Path $transcripts "$sid.jsonl"); prompt = $prompt; cwd = $root })
}

function Invoke-HookFile([string]$hookPath, [string]$stdin) {
  $tmp = Join-Path $root ("in-{0}.json" -f [guid]::NewGuid().ToString('N'))
  $text = if ($null -eq $stdin) { '' } else { $stdin }
  [IO.File]::WriteAllText($tmp, $text, $utf8)
  # stdout is read as raw UTF-8 bytes: that is what the extension host receives.
  $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', "/d /c `"powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command $hookPath < `"$tmp`" 2>NUL`"")
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = $utf8
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $pr = [Diagnostics.Process]::Start($psi); $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  [pscustomobject]@{ Out = $o; Rc = $pr.ExitCode; Ms = $sw.ElapsedMilliseconds }
}
function Invoke-Hook([string]$stdin) { Invoke-HookFile $Hook $stdin }
# The mutation harness: run the hook from a temp copy with ONE exact replacement. Fail-closed: a missing
# or non-unique anchor is a test failure, not a skip.
function Invoke-MutatedHook([string]$from, [string]$to, [string]$stdin, [string]$extra = '') {
  $src = [IO.File]::ReadAllText($Hook)
  $hits = ([regex]::Matches($src, [regex]::Escape($from))).Count
  if ($hits -ne 1) { Ok $false 'mutation anchor is unique' "found $hits occurrence(s) of [$from]"; return $null }
  $mut = $src.Replace($from, $to)
  $file = Join-Path $root ("mut-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($file, $mut, $utf8)
  $r = Invoke-HookFile ("$file $extra").Trim() $stdin
  Remove-Item $file -Force -ErrorAction SilentlyContinue
  return $r
}

function Get-Ctx($r) {
  if ($null -eq $r) { return '' }
  try {
    $o = ConvertFrom-Json -InputObject "$($r.Out)"
    if ("$($o.hookSpecificOutput.hookEventName)" -ne 'UserPromptSubmit') { return '' }
    return "$($o.hookSpecificOutput.additionalContext)"
  } catch { return '' }
}
function Get-Clip([string]$s) { $t = "$s".Trim(); if ($t.Length -gt 300) { return $t.Substring(0, 300) + '...' } return $t }
function Silent([string]$name, $r) { Ok (($r.Rc -eq 0) -and (-not "$($r.Out)".Trim())) $name "rc=$($r.Rc) out=$(Get-Clip $r.Out)" }
function Has([string]$name, [string]$ctx, [string[]]$must, [string[]]$mustNot = @()) {
  $bad = New-Object System.Collections.ArrayList
  if (-not $ctx) { [void]$bad.Add('no additionalContext') }
  foreach ($m in $must) { if (-not $ctx.Contains($m)) { [void]$bad.Add("missing [$m]") } }
  foreach ($m in $mustNot) { if ($m -and $ctx.Contains($m)) { [void]$bad.Add("unexpected [$m]") } }
  Ok ($bad.Count -eq 0) $name ($bad -join '; ')
}
function Like([string]$name, [string]$ctx, [string]$pattern) { Ok ($ctx -match $pattern) $name "no match for /$pattern/" }
# A lone surrogate is checked on the RAW JSON: pwsh's ConvertFrom-Json turns a lone \uD83D into U+FFFD on
# decode, which would hide it, while the extension host's JSON.parse keeps it and the model API then 400s.
$loneEscRx = '\\u[dD][89abAB][0-9a-fA-F]{2}(?!\\u[dD][c-fC-F][0-9a-fA-F]{2})|(?<!\\u[dD][89abAB][0-9a-fA-F]{2})\\u[dD][c-fC-F][0-9a-fA-F]{2}'

$intro1 = '[Recovered turn] The previous turn of this chat did not finish'
$outro = 'Continue that request from where it stopped.'
# Romanian with every diacritic the code page mangles, built by CODE POINT so this file stays ASCII.
$ro = 'Continu' + [char]0x0103 + ' testele: ' + [char]0x0219 + 'i ' + [char]0x021B + 'esut ' + [char]0x00EE + 'nc' + [char]0x0103
$emoji = [char]::ConvertFromUtf32(0x1F600)

try {
  # ================= A: a lost turn with every call state, terminal output, reasoning, diacritics =========
  $readParser = NewCall 'call_a1' 'read_file' ([ordered]@{ filePath = 'E:\x\parser.ts'; startLine = 1; endLine = 80 })
  $test = NewCall 'call_a2' 'run_in_terminal' ([ordered]@{ command = 'pnpm test'; mode = 'sync' })
  $build = NewCall 'call_a3' 'run_in_terminal' ([ordered]@{ command = 'pnpm build'; mode = 'sync' })
  $grep = NewCall 'call_a4' 'grep_search' ([ordered]@{ query = 'TODO-PARSER'; isRegexp = $false })
  $readLexer = NewCall 'call_a5' 'read_file' ([ordered]@{ filePath = 'E:\x\lexer.ts'; startLine = 1; endLine = 40 })
  $sidA = New-Sid
  $linesA = @(
    EvSession $sidA 0
    EvUser 'ORIGINAL-REQUEST-SENTINEL: fix the parser and run the tests' 1
    EvStart 2
    Round 3 "R1-SAID-SENTINEL I read the parser first. $ro" @($readParser) @('ok')
    Round 6 'R2 running the tests' @($test) @('ok')
    Round 9 'R3 building' @($build) @('fail')
    Round 12 'LAST-ROUND-SENTINEL searching, then reading the lexer' @($grep, $readLexer) @('cut', 'none') 'REASONING-SENTINEL: next I fix the lexer'
    EvUser 'Try Again' 100
  )
  Write-Case $sidA $linesA @(
    StoreHead $sidA
    StoreRequest 0 'ORIGINAL-REQUEST-SENTINEL: fix the parser and run the tests' 1
    StoreTerminal 0 'call_a2' 0 "running 12 tests`nall green`nTERM-TAIL-SENTINEL" 8
    StoreTerminal 0 'call_a3' 1 "error TS2304: cannot find name`nFAIL-TAIL-SENTINEL" 11
    StoreLost 0
    StoreDone 0 3 20
    StoreRequest 1 'Try Again' 100
  )
  $rA = Invoke-Hook (Payload $sidA)
  $ctxA = Get-Ctx $rA
  Write-Host "  (lost turn rebuilt in $($rA.Ms) ms, $($ctxA.Length) chars)"
  Has 'a lost turn is rebuilt: intro, request, first round, reasoning, instructions' $ctxA @($intro1, 'Request of that turn: "ORIGINAL-REQUEST-SENTINEL', 'R1-SAID-SENTINEL', 'REASONING-SENTINEL', $outro)
  Like 'a finished call is marked ok' $ctxA 'read_file [^\n]*parser\.ts[^\n]*-> ok'
  Like 'a call that returned failure is marked FAILED' $ctxA 'run_in_terminal [^\n]*pnpm build[^\n]*-> FAILED'
  Like 'the call running at the crash is marked INTERRUPTED' $ctxA 'grep_search [^\n]*TODO-PARSER[^\n]*-> INTERRUPTED \(was running when the turn died\)'
  Like 'a requested call that never started is marked NOT RUN' $ctxA 'read_file [^\n]*lexer\.ts[^\n]*-> NOT RUN \(requested, never started\)'
  Has 'terminal output tails come from the chat store, with the exit code' $ctxA @('(exit 0): ', 'TERM-TAIL-SENTINEL', '(exit 1): ', 'FAIL-TAIL-SENTINEL')
  Ok ($ctxA.IndexOf('R1-SAID-SENTINEL') -lt $ctxA.IndexOf('LAST-ROUND-SENTINEL')) 'rounds are listed oldest first' ''
  Ok ("$($rA.Out)" -notmatch '[^\x00-\x7F]') 'stdout is pure ASCII (no console code page can damage it)' (Get-Clip $rA.Out)
  Has 'Romanian diacritics arrive intact' $ctxA @($ro)

  # ================= B: the same cut-looking transcript, but the request KEPT its metadata ==============
  # (a user Stop, a tool-call limit, a transport error with Copilot's own Try Again): history is intact.
  $sidB = New-Sid
  Write-Case $sidB $linesA @(
    StoreHead $sidB
    StoreRequest 0 'ORIGINAL-REQUEST-SENTINEL: fix the parser and run the tests' 1
    StoreIntact 0
    StoreDone 0 1 20
    StoreRequest 1 'Try Again' 100
  )
  Silent 'an intact previous turn (result with metadata) is silent' (Invoke-Hook (Payload $sidB))

  # ================= C: a previous turn that ended normally (fast path) ================================
  $sidC = New-Sid
  Write-Case $sidC @(
    EvSession $sidC 0
    EvUser 'REQUEST-C' 1
    EvStart 2
    Round 3 'reading' @(NewCall 'call_c1' 'read_file' ([ordered]@{ filePath = 'E:\x\c.ts' })) @('ok')
    EvSay 'NORMAL-END-SENTINEL all done' @() 6
    EvEnd 6
    EvUser 'and now the next thing' 100
  ) $null
  Silent 'a previous turn that ended normally is silent' (Invoke-Hook (Payload $sidC 'and now the next thing'))

  # ================= D: no chat store at all: the transcript alone decides =============================
  $sidD = New-Sid
  Write-Case $sidD $linesA $null
  $ctxD = Get-Ctx (Invoke-Hook (Payload $sidD))
  Has 'with no chat store a cut transcript is still rebuilt' $ctxD @($intro1, 'R1-SAID-SENTINEL', 'INTERRUPTED (was running when the turn died)') @('TERM-TAIL-SENTINEL')

  # ================= E: subagents - their own events never count as the main turn's =====================
  $delegateArgs = [ordered]@{ description = 'scan'; prompt = 'DELEGATE-PROMPT-SENTINEL scan the logs and report the errors' }
  $subArgs = [ordered]@{ agentName = 'Fixer'; description = 'fix'; prompt = 'SUBAGENT-PROMPT-SENTINEL fix the three errors' }
  $sidE = New-Sid
  Write-Case $sidE @(
    EvSession $sidE 0
    EvUser 'MAIN-REQUEST-SENTINEL: audit the repo' 1
    EvStart 2
    # round 1: a subagent tool WITHOUT "subagent" in its name, recognised by its prompt; it finishes
    EvSay 'R1 delegating the scan' @(NewCall 'call_d1' 'delegate_task' $delegateArgs) 3
    EvEnd 3
    EvStart 3.1
    EvRun 'call_d1' 'delegate_task' $delegateArgs 3.2
    EvUser 'DELEGATE-PROMPT-SENTINEL scan the logs and report the errors' 3.3
    EvStart 3.4
    EvSay 'SUB1-INTERNAL-SENTINEL scanning' @(NewCall 'call_x1' 'grep_search' ([ordered]@{ query = 'ERROR' })) 3.5
    EvEnd 3.5
    EvStart 3.6
    EvRun 'call_x1' 'grep_search' ([ordered]@{ query = 'ERROR' }) 3.7
    EvDone 'call_x1' $true 3.8
    EvSay 'SUB1-FINAL-SENTINEL found three errors' @() 4
    EvEnd 4
    EvDone 'call_d1' $true 4.1
    # round 2: runSubagent, cut while its subagent works
    EvSay 'R2 dispatching the fixer' @(NewCall 'call_s1' 'runSubagent' $subArgs) 5
    EvEnd 5
    EvStart 5.1
    EvRun 'call_s1' 'runSubagent' $subArgs 5.2
    EvUser 'SUBAGENT-PROMPT-SENTINEL fix the three errors' 5.3
    EvStart 5.4
    EvSay 'SUB2-INTERNAL-SENTINEL editing' @(NewCall 'call_x2' 'replace_string_in_file' ([ordered]@{ filePath = 'E:\x\a.ts' })) 6
    EvEnd 6
    EvStart 6.1
    EvRun 'call_x2' 'replace_string_in_file' ([ordered]@{ filePath = 'E:\x\a.ts' }) 6.2
    EvDone 'call_x2' $true 6.3
    EvUser 'Try Again' 100
  ) @(StoreHead $sidE; StoreRequest 0 'MAIN-REQUEST-SENTINEL: audit the repo' 1; StoreLost 0; StoreDone 0 3 20)
  $ctxE = Get-Ctx (Invoke-Hook (Payload $sidE))
  Has 'a subagent prompt is not taken for the user request' $ctxE @('Request of that turn: "MAIN-REQUEST-SENTINEL')
  Like 'a subagent recognised by its prompt is reported as a subagent' $ctxE 'subagent delegate_task [^\n]*-> ok'
  Like 'a subagent cut while running is reported INTERRUPTED' $ctxE 'subagent runSubagent [^\n]*-> INTERRUPTED'
  Has 'a subagent own messages and tool calls are left out' $ctxE @('R2 dispatching the fixer') @('SUB1-INTERNAL-SENTINEL', 'SUB1-FINAL-SENTINEL', 'SUB2-INTERNAL-SENTINEL', 'replace_string_in_file')

  # ================= F: walk-back stops at an earlier turn that kept its metadata ======================
  # Turn A looks cut in the transcript (a transport error) but its request kept its metadata; Copilot's own
  # Try Again (turn B) then died 1 s after it started, so B's request completes inside A's +2 s slack:
  # the completion INSIDE A's window must win.
  $sidF = New-Sid
  $linesF = @(
    EvSession $sidF 0
    EvUser 'TURN-A-REQUEST' 1
    EvStart 2
    Round 3 'TURN-A-SAID-SENTINEL reading' @(NewCall 'call_fa' 'read_file' ([ordered]@{ filePath = 'E:\x\a.ts' })) @('cut')
    EvUser 'Try Again' 30
    EvStart 30.1
    Round 30.3 'TURN-B-SAID-SENTINEL building' @(NewCall 'call_fb' 'run_in_terminal' ([ordered]@{ command = 'pnpm build' })) @('cut')
    EvUser 'continua' 100
  )
  Write-Case $sidF $linesF @(
    StoreHead $sidF
    StoreRequest 0 'TURN-A-REQUEST' 1; StoreIntact 0; StoreDone 0 1 29
    StoreRequest 1 'Try Again' 30; StoreLost 1; StoreDone 1 3 31
    StoreRequest 2 'continua' 100
  )
  $ctxF = Get-Ctx (Invoke-Hook (Payload $sidF 'continua'))
  Has 'only the lost turn is rebuilt, not the intact turn before it' $ctxF @($intro1, 'TURN-B-SAID-SENTINEL') @('TURN-A-SAID-SENTINEL', 'lost turn 1 of')

  # ================= G: two consecutive lost turns are both rebuilt, oldest first =======================
  $sidG = New-Sid
  Write-Case $sidG $linesF @(
    StoreHead $sidG
    StoreRequest 0 'TURN-A-REQUEST' 1; StoreLost 0; StoreDone 0 3 10
    StoreRequest 1 'Try Again' 30; StoreLost 1; StoreDone 1 3 40
    StoreRequest 2 'continua' 100
  )
  $ctxG = Get-Ctx (Invoke-Hook (Payload $sidG 'continua'))
  Has 'two consecutive lost turns are both rebuilt' $ctxG @('[Recovered turn] The last 2 turns of this chat did not finish', '--- lost turn 1 of 2 ---', '--- lost turn 2 of 2 ---', 'TURN-A-SAID-SENTINEL', 'TURN-B-SAID-SENTINEL')
  Ok ($ctxG.IndexOf('TURN-A-SAID-SENTINEL') -lt $ctxG.IndexOf('TURN-B-SAID-SENTINEL')) 'lost turns are listed oldest first' ''

  # ================= H: the size budget keeps the newest rounds, the intro and the instructions ==========
  $sidH = New-Sid
  $linesH = New-Object System.Collections.ArrayList
  [void]$linesH.Add((EvSession $sidH 0)); [void]$linesH.Add((EvUser 'BUDGET-REQUEST' 1)); [void]$linesH.Add((EvStart 2))
  $filler = ('lorem ipsum dolor sit amet ' * 18).Trim()
  for ($i = 1; $i -le 40; $i++) {
    $fate = 'ok'; if ($i -eq 40) { $fate = 'cut' }
    foreach ($l in @(Round (3 * $i) ("ROUND-{0:d3}-SENTINEL {1}" -f $i, $filler) @(NewCall "call_h$i" 'read_file' ([ordered]@{ filePath = "E:\x\f$i.ts" })) @($fate))) { [void]$linesH.Add($l) }
  }
  [void]$linesH.Add((EvUser 'Try Again' 500))
  Write-Case $sidH ([string[]]$linesH.ToArray()) @(StoreHead $sidH; StoreRequest 0 'BUDGET-REQUEST' 1; StoreLost 0; StoreDone 0 3 200)
  $env:AGENTQ_RECOVER_MAX_CHARS = '4000'
  $ctxH = Get-Ctx (Invoke-Hook (Payload $sidH))
  Ok ($ctxH.Length -gt 0 -and $ctxH.Length -le 4000) 'the context stays within AGENTQ_RECOVER_MAX_CHARS' "length=$($ctxH.Length)"
  Has 'the budget keeps the intro, the newest round and the instructions, and drops the oldest' $ctxH @($intro1, 'ROUND-040-SENTINEL', '(rounds 1-', $outro) @('ROUND-001-SENTINEL')
  Remove-Item Env:AGENTQ_RECOVER_MAX_CHARS -ErrorAction SilentlyContinue

  # ================= I: a clip never leaves half a surrogate pair; whole pairs survive ===================
  $sidI = New-Sid
  Write-Case $sidI @(
    EvSession $sidI 0
    EvUser 'SURROGATE-REQUEST' 1
    EvStart 2
    Round 3 (('x' * 599) + $emoji + ' after the clip') @(NewCall 'call_i1' 'read_file' ([ordered]@{ filePath = 'E:\x\i.ts' })) @('ok')
    Round 6 "EMOJI-SENTINEL $emoji kept" @(NewCall 'call_i2' 'grep_search' ([ordered]@{ query = 'q' })) @('cut')
    EvUser 'Try Again' 100
  ) @(StoreHead $sidI; StoreRequest 0 'SURROGATE-REQUEST' 1; StoreLost 0; StoreDone 0 3 20)
  $rI = Invoke-Hook (Payload $sidI)
  $ctxI = Get-Ctx $rI
  Has 'a whole surrogate pair survives the ASCII escaping' $ctxI @("EMOJI-SENTINEL $emoji kept")
  Ok ($ctxI -and -not [regex]::IsMatch("$($rI.Out)", $loneEscRx)) 'no lone surrogate reaches the model (the API rejects one)' (Get-Clip $rI.Out)

  # ================= J: an armed fleet stop turns "continue" into "do not resume" ========================
  # (the owner's latch; the resume hook's fleet notice tells the same chat to stop on the same prompt)
  $latch = Join-Path $aqHome 'fleet-stop.json'
  $null = New-Item -ItemType Directory -Force -Path $aqHome
  [IO.File]::WriteAllText($latch, '{"armed":true,"at":"2026-12-31T04:00:00Z","reason":"test"}', $utf8)
  $ctxJ = Get-Ctx (Invoke-Hook (Payload $sidA))
  Has 'under an armed fleet stop the record is kept but resuming is forbidden' $ctxJ @('R1-SAID-SENTINEL', 'A FLEET STOP IS IN FORCE', 'do NOT resume') @($outro)
  [IO.File]::WriteAllText($latch, '{ not json', $utf8)
  Has 'an unreadable latch counts as armed (fail closed)' (Get-Ctx (Invoke-Hook (Payload $sidA))) @('A FLEET STOP IS IN FORCE') @($outro)
  [IO.File]::WriteAllText($latch, '{"armed":false}', $utf8)
  Has 'a disarmed latch leaves the normal instructions' (Get-Ctx (Invoke-Hook (Payload $sidA))) @($outro) @('FLEET STOP')
  [IO.File]::WriteAllText($latch, '{"armed":true}', $utf8)
  $m7 = Get-Ctx (Invoke-MutatedHook 'if (Test-FleetStopArmed) {' 'if ($false) {' (Payload $sidA))
  Ok ($m7.Contains($outro)) 'MUTATION 7 (no fleet-stop check) tells the agent to continue during a fleet stop' ''
  Remove-Item -LiteralPath $latch -Force -ErrorAction SilentlyContinue

  # ================= K: a SUBAGENT's prompt in the turn that resumed a lost one ==========================
  # Measured 2026-12-31: a subagent's first prompt fires UserPromptSubmit under the PARENT chat's id and
  # transcript while the parent's own request has no result yet, so the chat store still says the turn before
  # it was lost. Injecting there would hand the parent's lost turn to the subagent: silent.
  $subPrompt = 'SUBAGENT-K-SENTINEL fix the failing parser test and report back to the parent'
  $subCall = NewCall 'call_k2' 'runSubagent' ([ordered]@{ agentName = 'Fixer'; description = 'fix'; prompt = $subPrompt })
  $sidK = New-Sid
  $linesK = @(
    EvSession $sidK 0
    EvUser 'TURN-K-REQUEST' 1
    EvStart 2
    Round 3 'TURN-K-SAID-SENTINEL reading' @(NewCall 'call_k1' 'read_file' ([ordered]@{ filePath = 'E:\x\k.ts' })) @('cut')
    EvUser 'Try Again' 30
    EvStart 30.1
    EvSay 'RESUMED-K dispatching the fixer' @($subCall) 31
    EvEnd 31
    EvStart 31.1
    EvRun 'call_k2' 'runSubagent' $subCall.args 31.2
    EvUser $subPrompt 31.3
  )
  $storeK = @(StoreHead $sidK; StoreRequest 0 'TURN-K-REQUEST' 1; StoreLost 0; StoreDone 0 3 20; StoreRequest 1 'Try Again' 30)
  Write-Case $sidK $linesK $storeK
  Silent 'a subagent prompt in the resumed turn is silent (parent id, chat store still says lost)' (Invoke-Hook (Payload $sidK $subPrompt))
  Write-Case $sidK ([string[]]$linesK[0..($linesK.Count - 2)]) $storeK
  Silent 'a subagent prompt whose own user.message is not flushed yet is silent too' (Invoke-Hook (Payload $sidK $subPrompt))
  Write-Case $sidK $linesK $storeK

  # ================= Q: an askQuestions step shows the answers the user gave (2027-01-01) ==================
  # The transcript logs the call as success:true only; capture-decisions.ps1 wrote the answers to this chat's
  # decision log (lib\Decisions.ps1) before the model saw them, keyed by the transcript's call id.
  $askArgs = [ordered]@{ questions = @([ordered]@{ header = 'Scope'; question = 'How do I run it?'; options = @([ordered]@{ label = 'All in parallel' }, [ordered]@{ label = 'One after another' }) }) }
  $ask = NewCall 'call_q1' 'vscode_askQuestions' $askArgs
  $readQ = NewCall 'call_q2' 'read_file' ([ordered]@{ filePath = 'E:\x\plan.md' })
  function LinesQ([string]$sid) {
    @(
      EvSession $sid 0
      EvUser 'ASK-REQUEST-SENTINEL: plan the rollout' 1
      EvStart 2
      Round 3 'asking the owner' @($ask) @('ok')
      Round 60 'ASK-AFTER-SENTINEL acting on the answer' @($readQ) @('cut')
      EvUser 'continua' 100
    )
  }
  function StoreQ([string]$sid) { @((StoreHead $sid), (StoreRequest 0 'ASK-REQUEST-SENTINEL: plan the rollout' 1), (StoreLost 0), (StoreDone 0 3 70), (StoreRequest 1 'continua' 100)) }
  $sidQ = New-Sid
  Write-Case $sidQ (LinesQ $sidQ) (StoreQ $sidQ)
  $null = New-Item -ItemType Directory -Force -Path $env:CODAI_DECISIONS_DIR
  $decLine = J ([ordered]@{ v = 1; id = 'D1'; ts = (Ts 5); harness = 'vscode'; session = $sidQ; cwd = $root; tool = 'vscode_askQuestions'; toolCallId = 'call_q1'; source = 'user'
      items = @([ordered]@{ header = 'Scope'; question = 'How do I run it?'; options = @('All in parallel', 'One after another'); selected = @('All in parallel'); freeText = $ro; skipped = $false }) })
  [IO.File]::WriteAllText((Join-Path $env:CODAI_DECISIONS_DIR "$sidQ.jsonl"), $decLine + "`n", $utf8)
  $ctxQ = Get-Ctx (Invoke-Hook (Payload $sidQ 'continua'))
  Has 'an askQuestions step of the lost turn shows the recorded answers' $ctxQ @('vscode_askQuestions', 'the user answered (decision D1): Scope: All in parallel', $ro, 'A question step that shows')
  Like 'the answer sits right under its askQuestions step' $ctxQ 'vscode_askQuestions [^\n]*-> ok\n\s+the user answered \(decision D1\)'
  $sidQ2 = New-Sid
  Write-Case $sidQ2 (LinesQ $sidQ2) (StoreQ $sidQ2)
  Has 'with no decision on file the step is listed and no answer is invented' (Get-Ctx (Invoke-Hook (Payload $sidQ2 'continua'))) @('vscode_askQuestions', 'ASK-AFTER-SENTINEL') @('the user answered', 'A question step that shows')

  # ================= L: the caller's time budget (the resume hook passes what is left of its timeout) =====
  Silent 'over its -BudgetMs the hook stops and says nothing' (Invoke-HookFile "$Hook -BudgetMs 1" (Payload $sidA))
  Has 'within its -BudgetMs it answers as usual' (Get-Ctx (Invoke-HookFile "$Hook -BudgetMs 120000" (Payload $sidA))) @($intro1, 'R1-SAID-SENTINEL', $outro)

  # ================= silent on every malformed or foreign input ==========================================
  Silent 'empty stdin is silent' (Invoke-Hook '')
  Silent 'malformed JSON on stdin is silent' (Invoke-Hook '{ this is not json')
  Silent 'another hook event is silent' (Invoke-Hook (Payload $sidA 'Try Again' 'Stop'))
  Silent 'a missing transcript is silent' (Invoke-Hook (Payload (New-Sid)))
  Silent 'a payload with no session id is silent' (Invoke-Hook (J ([ordered]@{ hook_event_name = 'UserPromptSubmit'; transcript_path = (Join-Path $transcripts "$sidA.jsonl"); prompt = 'x' })))
  Silent 'a payload with no transcript path is silent' (Invoke-Hook (J ([ordered]@{ hook_event_name = 'UserPromptSubmit'; session_id = $sidA; prompt = 'x' })))

  # ================= the stage-cost line names what the hook decided ======================================
  $stage = New-Object System.Collections.ArrayList
  foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $aqHome 'hooks') -Filter 'stage-*.jsonl' -ErrorAction SilentlyContinue)) { foreach ($l in [IO.File]::ReadAllLines($f.FullName)) { [void]$stage.Add($l) } }
  Ok (@($stage | Where-Object { $_.Contains('"kind":"recover-inject"') -and $_.Contains($sidA) }).Count -ge 1) 'an injection is recorded as recover-inject' ''
  Ok (@($stage | Where-Object { $_.Contains('"kind":"recover-intact"') -and $_.Contains($sidB) }).Count -ge 1) 'an intact verdict is recorded as recover-intact' ''
  Ok (@($stage | Where-Object { $_.Contains('"kind":"recover-subagent"') -and $_.Contains($sidK) }).Count -ge 1) 'a subagent prompt is recorded as recover-subagent' ''
  Ok (@($stage | Where-Object { $_.Contains('"kind":"recover-timeout"') -and $_.Contains($sidA) }).Count -ge 1) 'a run over its budget is recorded as recover-timeout' ''

  # ================= MUTATIONS: each removed check must turn its assertion red ============================
  $m1 = Get-Ctx (Invoke-MutatedHook "if (`$l.Contains('`"metadata`":')) { `$e.Verdict = 'intact' }" "if (`$false) { `$e.Verdict = 'intact' }" (Payload $sidB))
  Ok ($m1.Contains('R1-SAID-SENTINEL')) 'MUTATION 1 (no metadata verdict) injects into the intact turn' ''
  $m2 = Get-Ctx (Invoke-MutatedHook '$inSub = ($openSub.Count -gt 0)' '$inSub = $false' (Payload $sidE))
  Ok ($m2.Contains('SUB2-INTERNAL-SENTINEL') -or $m2.Contains('SUB1-INTERNAL-SENTINEL')) 'MUTATION 2 (no subagent exclusion) leaks the subagent own rounds' ''
  $m3 = Get-Ctx (Invoke-MutatedHook "`$lost = ((Get-SegmentVerdict `$store (ConvertTo-EpochMs `$m.Ts) (ConvertTo-EpochMs `$boundaryTs)) -eq 'lost')" '$lost = $seg.Cut' (Payload $sidF 'continua'))
  Ok ($m3.Contains('TURN-A-SAID-SENTINEL')) 'MUTATION 3 (no chat-store gate on earlier turns) repeats the intact turn' ''
  $env:AGENTQ_RECOVER_MAX_CHARS = '4000'
  $m4 = Get-Ctx (Invoke-MutatedHook '$bodyMax = $max - $intro.Length - $outro.Length - 16' '$bodyMax = $max' (Payload $sidH))
  Remove-Item Env:AGENTQ_RECOVER_MAX_CHARS -ErrorAction SilentlyContinue
  Ok ($m4.Length -gt 4000) 'MUTATION 4 (intro and instructions outside the budget) overflows the bound' "length=$($m4.Length)"
  $r5 = Invoke-MutatedHook '$ctx = Remove-LoneSurrogates (' '$ctx = (' (Payload $sidI)
  Ok ([regex]::IsMatch("$($r5.Out)", $loneEscRx)) 'MUTATION 5 (no surrogate filter) lets a lone surrogate through' ''
  $r6 = Invoke-MutatedHook 'ConvertTo-AsciiJson (@{ hookSpecificOutput' '(@{ hookSpecificOutput' (Payload $sidA)
  $m6 = Get-Ctx $r6
  Ok (("$($r6.Out)" -match '[^\x00-\x7F]') -or -not $m6.Contains($ro)) 'MUTATION 6 (raw stdout) is no longer ASCII-safe' ''
  $m8 = Get-Ctx (Invoke-MutatedHook 'if ($k -ge 20 -and $a.Substring(0, $k) -eq $key.Substring(0, $k)) { return $true }' 'if ($false) { return $true }' (Payload $sidK $subPrompt))
  Ok ($m8.Contains('[Recovered turn]')) 'MUTATION 8 (no subagent check) hands the parent turn to the subagent' ''
  $m9 = Get-Ctx (Invoke-MutatedHook '  return $script:overBudget' '  return $false' (Payload $sidA) '-BudgetMs 1')
  Ok ($m9.Contains('R1-SAID-SENTINEL')) 'MUTATION 9 (no budget check) still answers past its -BudgetMs' ''
}
finally {
  if ($null -eq $oldAqHome) { Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue } else { $env:AGENTQ_HOME = $oldAqHome }
  if ($null -eq $oldDecDir) { Remove-Item Env:CODAI_DECISIONS_DIR -ErrorAction SilentlyContinue } else { $env:CODAI_DECISIONS_DIR = $oldDecDir }
  if ($null -eq $oldNoCost) { Remove-Item Env:AGENTQ_NO_HOOK_COST -ErrorAction SilentlyContinue } else { $env:AGENTQ_NO_HOOK_COST = $oldNoCost }
  if ($null -eq $oldMax) { Remove-Item Env:AGENTQ_RECOVER_MAX_CHARS -ErrorAction SilentlyContinue } else { $env:AGENTQ_RECOVER_MAX_CHARS = $oldMax }
  Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($fail) { Write-Host "$fail failure(s)"; exit 1 }
Write-Host 'all user-prompt-recover cases passed'
exit 0
