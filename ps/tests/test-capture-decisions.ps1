# Tests for the DECISION LOG (2027-01-01, owner request): hooks\capture-decisions.ps1 (postToolUse), its store and
# renderer hooks\lib\Decisions.ps1, the Copilot app's hooks\decisions-hook.mjs and bin\install-app-hooks.ps1.
#
# What must hold - the owner's report was that a chat cut right after he answered askQuestions resumed WITHOUT his
# decisions, because VS Code's transcript keeps only `success:true` for that call:
#   - every answered round is written to <dir>\<session>.jsonl before the hook returns, once per tool call (a
#     repeated report is not a second decision), numbered D1, D2, ... per chat, Romanian text intact;
#   - the VS Code shape (tool_response = answers JSON + appended <PreToolUse-context>) and the Copilot CLI / app
#     shape (ask_user, "User selected: X" / "User responded: X" + telemetry) both parse; the answer goes back in the
#     shape each harness reads (hookSpecificOutput vs top-level additionalContext), pure ASCII;
#   - a non-ask tool, a cancelled round, a malformed or empty payload: silent, nothing written;
#   - the rendered block keeps the newest 20 records within 6000 characters and names the older ones;
#   - the record has the agent-core shape (no `options` when none were offered, no `freeText` when none was typed)
#     and the block is agent-core's `decision_log.block` byte for byte: the spec's 9 normative samples render the
#     same under Windows PowerShell 5.1 and PowerShell 7 (case 13);
#   - under PowerShell 7 (the resident host) an ISO ts and a date-like answer stay strings: no local-time shift, no
#     "01/15/2027" rewrite (cases 10c, 14);
#   - through the REAL dispatcher (hook-post.ps1 under Windows PowerShell 5.1, the client's fallback engine) the
#     child records and its context reaches the one JSON answer;
#   - decisions-hook.mjs gives the block back on sessionStart, on a resume word (inside the app's <tag> wrappers,
#     diacritics folded; the block AHEAD of the prompt) and on the first prompt after a preCompact, is silent
#     otherwise and for a VS Code payload;
#   - install-app-hooks.ps1 writes exactly codai-decisions.json with the capture + node entries and the agentStop entry
#     (app-stop.ps1, its own suite test-app-stop.ps1), -Check sees drift,
#     -IfRegistered never registers, -Remove deletes, and ~/.copilot is refused.
# Non-vacuous: a MUTATION drops the write (`$res = Add-DecisionRecord $rec`) and the first capture assertion must
# then turn red. Hermetic: CODAI_DECISIONS_DIR points into a throwaway %TEMP% directory.
# Run: pwsh -NoProfile -File test-capture-decisions.ps1 [-HookRoot <dir with capture-decisions.ps1>]
param([string]$HookRoot)
if (-not $HookRoot) {
  $HookRoot = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'capture-decisions.ps1')) { $PSScriptRoot } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'hooks' }
}
$HookRoot = (Resolve-Path -LiteralPath $HookRoot).Path
$capture = Join-Path $HookRoot 'capture-decisions.ps1'
$lib = Join-Path $HookRoot 'lib\Decisions.ps1'
$mjs = Join-Path $HookRoot 'decisions-hook.mjs'
$dispatcher = Join-Path $HookRoot 'hook-post.ps1'
$registrar = @((Join-Path (Split-Path -Parent $HookRoot) 'bin\install-app-hooks.ps1'), (Join-Path $HookRoot '..\bin\install-app-hooks.ps1')) |
  Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
$fail = 0
function Ok([bool]$c, [string]$name, [string]$detail = '') {
  if ($c) { Write-Host "  ok    $name" } else { Write-Host "  FAIL  $name  $detail" -ForegroundColor Red; $script:fail++ }
}
foreach ($f in @($capture, $lib)) { if (-not (Test-Path -LiteralPath $f)) { Write-Host "FAIL  missing $f"; exit 1 } }
Write-Host "  hooks: $HookRoot"

$utf8 = New-Object Text.UTF8Encoding $false
$root = Join-Path ([IO.Path]::GetTempPath()) ("capdec-{0}" -f [guid]::NewGuid().ToString('N').Substring(0, 10))
$store = Join-Path $root 'decisions'
$null = New-Item -ItemType Directory -Force -Path $store
$saved = @{}
foreach ($k in 'CODAI_DECISIONS_DIR', 'AGENTQ_NO_HOOK_COST', 'CODAI_HOOK_RESIDENT') { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
$env:CODAI_DECISIONS_DIR = $store
$env:AGENTQ_NO_HOOK_COST = '1'
Remove-Item Env:CODAI_HOOK_RESIDENT -ErrorAction SilentlyContinue

# Romanian built by CODE POINT so this file stays ASCII: s-comma, t-comma, a-breve, i-circumflex.
$ro = 'Vreau ' + [char]0x0219 + 'i teste ' + [char]0x021B + 'inute ' + [char]0x00EE + 'n ordine, f' + [char]0x0103 + 'r' + [char]0x0103 + ' pauze'

# Runs a hook script under Windows PowerShell 5.1 - the engine hookc's classic fallback and VS Code use - with the
# payload on stdin; stdout is read as raw UTF-8 bytes, which is what the harness receives.
function Invoke-Ps51([string]$Script, [string]$Stdin, [string[]]$Arguments = @()) {
  $in = Join-Path $root ("in-{0}.json" -f [guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($in, "$Stdin", $utf8)
  $argText = ($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
  $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', "/d /c `"powershell.exe -NoProfile -NoLogo -ExecutionPolicy Bypass -File `"$Script`" $argText < `"$in`" 2>NUL`"")
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = $utf8
  $pr = [Diagnostics.Process]::Start($psi); $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
  Remove-Item -LiteralPath $in -Force -ErrorAction SilentlyContinue
  [pscustomobject]@{ Out = "$o".Trim(); Rc = $pr.ExitCode }
}
function Read-Records([string]$sid) {
  $f = Join-Path $store "$sid.jsonl"
  if (-not (Test-Path -LiteralPath $f)) { return @() }
  @(Get-Content -LiteralPath $f -Encoding UTF8 | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
}
function Get-Context($r) {
  try { $j = $r.Out | ConvertFrom-Json } catch { return '' }
  if ($j.hookSpecificOutput) { return "$($j.hookSpecificOutput.additionalContext)" }
  return "$($j.additionalContext)"
}
function VsPayload([string]$sid, [string]$callId, [string]$response) {
  [ordered]@{
    timestamp = '2027-01-01T05:00:00.000Z'; hook_event_name = 'PostToolUse'; session_id = $sid; transcript_path = 'x.jsonl'
    tool_name = 'vscode_askQuestions'
    tool_input = [ordered]@{ questions = @(
        [ordered]@{ header = 'Scope'; question = 'How do I run it?'; options = @([ordered]@{ label = 'All in parallel'; recommended = $true }, [ordered]@{ label = 'One after another' }) },
        [ordered]@{ header = 'Details'; question = 'Anything to add?' }
      ) }
    tool_response = $response; tool_use_id = "${callId}__vscode-1798716579161"; cwd = 'e:\gh\codai'
  } | ConvertTo-Json -Depth 10 -Compress
}
$answers = '{"answers":{"Scope":{"selected":["All in parallel"],"freeText":null,"skipped":false},"Details":{"selected":[],"freeText":"' + $ro + '","skipped":false}}}' + "`n`n<PreToolUse-context>`nWARNING closing step`n</PreToolUse-context>"

try {
  # ---- 1. VS Code round: recorded, answered in the VS Code shape, ASCII, Romanian intact ------------------------
  $sidA = 'aaaa1111-2222-4333-8444-555566667777'
  $r = Invoke-Ps51 $capture (VsPayload $sidA 'call_a1' $answers)
  $recs = @(Read-Records $sidA)
  Ok ($r.Rc -eq 0 -and $recs.Count -eq 1) '1a a VS Code askQuestions round is written to the log' "rc=$($r.Rc) records=$($recs.Count) out=$($r.Out)"
  $ctx = Get-Context $r
  Ok ($r.Out -match '"hookEventName":"PostToolUse"' -and $ctx -match 'decision D1') '1b the answer is a PostToolUse hookSpecificOutput naming D1' "out=$($r.Out)"
  Ok ($r.Out -notmatch '[^\x00-\x7F]') '1c stdout is pure ASCII' $r.Out
  if ($recs.Count -ge 1) {
    $a = $recs[0]
    Ok ("$($a.id)" -eq 'D1' -and "$($a.harness)" -eq 'vscode' -and "$($a.toolCallId)" -eq 'call_a1') '1d id D1, harness vscode, the transcript''s call id (no __vscode suffix)' (($a | ConvertTo-Json -Compress -Depth 6))
    Ok ("$($a.items[0].question)" -eq 'How do I run it?' -and (@($a.items[0].selected) -join '|') -eq 'All in parallel' -and (@($a.items[0].options) -join '|') -eq 'All in parallel|One after another') '1e the answer is matched to its question and options' (($a.items[0] | ConvertTo-Json -Compress))
    Ok ("$($a.items[1].freeText)" -ceq $ro) '1f free text keeps every Romanian diacritic' "got=$($a.items[1].freeText)"
  }
  $md = Join-Path $store "$sidA.md"
  $mdText = if (Test-Path -LiteralPath $md) { [IO.File]::ReadAllText($md, $utf8) } else { '' }
  Ok ($mdText -match 'D1 \d{4}-\d\d-\d\d \d\d:\d\dZ - Scope: How do I run it\?' -and $mdText.Contains('-> All in parallel') -and $mdText.Contains($ro)) '1g the rendered block names D1, the question and both answers' $mdText
  if ($recs.Count -ge 1) {
    $n0 = @($recs[0].items[0].PSObject.Properties.Name); $n1 = @($recs[0].items[1].PSObject.Properties.Name)
    Ok (($n0 -contains 'options') -and -not ($n0 -contains 'freeText') -and -not ($n1 -contains 'options') -and ($n1 -contains 'freeText') -and $mdText.StartsWith('Decisions the user made in this session (binding; recorded when answered):')) '1h agent-core shape: options / freeText only when present, the spec block header' "item0=$($n0 -join ',') item1=$($n1 -join ',')"
  }

  # ---- 2. the same tool call reported again: no second decision ---------------------------------------------------
  $r = Invoke-Ps51 $capture (VsPayload $sidA 'call_a1' $answers)
  Ok ($r.Rc -eq 0 -and -not $r.Out -and @(Read-Records $sidA).Count -eq 1) '2 a repeated report of one call is not recorded twice' "out=$($r.Out) records=$(@(Read-Records $sidA).Count)"

  # ---- 3. the next round of the same chat is D2, listed after D1 -------------------------------------------------
  $r = Invoke-Ps51 $capture (VsPayload $sidA 'call_a2' ('{"answers":{"Scope":{"selected":["One after another"],"freeText":null,"skipped":false}}}'))
  $recs = @(Read-Records $sidA)
  $mdText = [IO.File]::ReadAllText($md, $utf8)
  Ok ($recs.Count -eq 2 -and "$($recs[1].id)" -eq 'D2' -and (Get-Context $r) -match 'decision D2') '3a the next round is D2' "records=$($recs.Count)"
  Ok ($mdText.IndexOf('D1 ') -ge 0 -and $mdText.IndexOf('D1 ') -lt $mdText.IndexOf('D2 ')) '3b the block lists D1 before D2' $mdText

  # ---- 4. Copilot app ask_user: telemetry answer, top-level additionalContext -----------------------------------
  $sidB = 'bbbb1111-2222-4333-8444-555566667777'
  $cli = [ordered]@{ sessionId = $sidB; timestamp = 1798779000000; cwd = 'E:\gh\codai'; toolCallId = 'toolu_01B'; toolName = 'ask_user'
    toolArgs = [ordered]@{ question = 'Commit now?'; choices = @('Commit only my files (Recommended)', 'Leave it') }
    toolResult = [ordered]@{ textResultForLlm = 'User selected: Commit only my files (Recommended)'; resultType = 'success'
      toolTelemetry = [ordered]@{ properties = [ordered]@{ outcome = 'answered'; had_choices = $true; was_freeform = $false }; restrictedProperties = [ordered]@{ question = 'Commit now?'; answer = 'Commit only my files (Recommended)' } } } } | ConvertTo-Json -Depth 10 -Compress
  $r = Invoke-Ps51 $capture $cli @('-Harness', 'copilot-app')
  $recs = @(Read-Records $sidB)
  Ok ($recs.Count -eq 1 -and "$($recs[0].harness)" -eq 'copilot-app' -and (@($recs[0].items[0].selected) -join '|') -eq 'Commit only my files (Recommended)' -and "$($recs[0].items[0].question)" -eq 'Commit now?') '4a a Copilot app ask_user choice is recorded as selected' "records=$($recs.Count) out=$($r.Out)"
  Ok ($r.Out -match '^\{"additionalContext":' -and $r.Out -notmatch 'hookSpecificOutput') '4b the Copilot answer is a top-level additionalContext' "out=$($r.Out)"

  # ---- 5. Copilot free-form answer with no telemetry: parsed from the text result --------------------------------
  $sidC = 'cccc1111-2222-4333-8444-555566667777'
  $free = [ordered]@{ sessionId = $sidC; toolCallId = 'toolu_01C'; toolName = 'ask_user'; toolArgs = [ordered]@{ question = 'Which region?'; choices = @('a', 'b') }
    toolResult = [ordered]@{ textResultForLlm = "User responded: $ro"; resultType = 'success' } } | ConvertTo-Json -Depth 10 -Compress
  $null = Invoke-Ps51 $capture $free
  $recs = @(Read-Records $sidC)
  Ok ($recs.Count -eq 1 -and "$($recs[0].items[0].freeText)" -ceq $ro -and @($recs[0].items[0].selected).Count -eq 0) '5 a free-form Copilot answer is recorded as free text' "records=$($recs.Count)"

  # ---- 6-8. silence: a non-ask tool, a cancelled round, a malformed or empty payload ------------------------------
  $sidD = 'dddd1111-2222-4333-8444-555566667777'
  $read = [ordered]@{ hook_event_name = 'PostToolUse'; session_id = $sidD; tool_name = 'read_file'; tool_input = @{ filePath = 'x' }; tool_response = 'answers'; tool_use_id = 'c1' } | ConvertTo-Json -Compress
  $r = Invoke-Ps51 $capture $read
  Ok ($r.Rc -eq 0 -and -not $r.Out -and -not (Test-Path (Join-Path $store "$sidD.jsonl"))) '6 a non-ask tool is silent and writes nothing' "out=$($r.Out)"
  $r = Invoke-Ps51 $capture (VsPayload $sidD 'call_d1' '{"answers":{"Scope":{"selected":[],"freeText":null,"skipped":true},"Details":{"selected":[],"freeText":null,"skipped":true}}}')
  Ok ($r.Rc -eq 0 -and -not $r.Out -and -not (Test-Path (Join-Path $store "$sidD.jsonl"))) '7 a cancelled (fully skipped) round records nothing' "out=$($r.Out)"
  $r1 = Invoke-Ps51 $capture '{"tool_name":"vscode_askQuestions", broken'
  $r2 = Invoke-Ps51 $capture ''
  Ok ($r1.Rc -eq 0 -and -not $r1.Out -and $r2.Rc -eq 0 -and -not $r2.Out) '8 a malformed or empty payload is silent, exit 0' "r1=$($r1.Out) r2=$($r2.Out)"

  # ---- 9. the block's bounds: newest 20 records, 6000 characters, the older ones named ----------------------------
  . $lib
  $sidE = 'eeee1111-2222-4333-8444-555566667777'
  for ($i = 1; $i -le 25; $i++) {
    $rec = [ordered]@{ v = 1; id = ''; ts = '2027-01-01T05:00:00.000Z'; harness = 'test'; session = $sidE; cwd = ''; tool = 'ask_user'; toolCallId = "call_e$i"; source = 'user'
      items = @([ordered]@{ header = "H$i"; question = "Q$i"; options = @(); selected = @("answer-$i"); freeText = $null; skipped = $false }) }
    $null = Add-DecisionRecord $rec
  }
  $block = Get-DecisionsBlockText $sidE
  Ok ($block.Contains('D25 ') -and $block.Contains('D6 ') -and -not $block.Contains("`nD5 ") -and $block.Contains('D1-D5: older decisions')) '9a the block keeps the newest 20 and names D1-D5' $block.Substring(0, [Math]::Min(300, $block.Length))
  $big = @(1..40 | ForEach-Object { [ordered]@{ id = "D$_"; ts = '2027-01-01T05:00:00.000Z'; items = @([ordered]@{ header = "H$_"; question = ('q' * 250); selected = @(('a' * 280)); freeText = $null; skipped = $false }) } })
  $capped = Format-DecisionsBlock $big 20 6000
  Ok ($capped.Length -le 6000 -and $capped.Contains('D40 ') -and $capped -match 'D1-D\d+: older decisions, see the session decision log') '9b the block stays inside 6000 characters, newest kept' "len=$($capped.Length)"

  # ---- 10. through the REAL dispatcher under Windows PowerShell 5.1 ----------------------------------------------
  if (Test-Path -LiteralPath $dispatcher) {
    $rig = Join-Path $root 'rig'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $rig 'lib')
    Copy-Item -LiteralPath $dispatcher, $capture -Destination $rig
    Copy-Item -LiteralPath $lib -Destination (Join-Path $rig 'lib')
    $sidF = 'ffff1111-2222-4333-8444-555566667777'
    $r = Invoke-Ps51 (Join-Path $rig 'hook-post.ps1') (VsPayload $sidF 'call_f1' $answers)
    Ok ($r.Rc -eq 0 -and (Get-Context $r) -match 'decision D1' -and @(Read-Records $sidF).Count -eq 1) '10a hook-post.ps1 (Windows PowerShell 5.1) runs capture-decisions.ps1 and returns its context' "rc=$($r.Rc) out=$($r.Out)"

    # 10b. the same through PowerShell 7 - the RESIDENT host's engine, where a call normally lands. Under pwsh 7
    # JavaScriptSerializer constructs and then fails every parse; an early version picked it and captured nothing.
    $sidG = '77771111-2222-4333-8444-555566667777'
    $in7 = Join-Path $root 'in7.json'
    [IO.File]::WriteAllText($in7, (VsPayload $sidG 'call_g1' $answers), $utf8)
    $o7 = cmd /d /c "pwsh -NoProfile -NoLogo -ExecutionPolicy Bypass -File `"$(Join-Path $rig 'hook-post.ps1')`" < `"$in7`" 2>NUL"
    $r7 = [pscustomobject]@{ Out = (@($o7) -join "`n").Trim(); Rc = $LASTEXITCODE }
    Ok ($r7.Rc -eq 0 -and (Get-Context $r7) -match 'decision D1' -and @(Read-Records $sidG).Count -eq 1) '10b the same under PowerShell 7 (the resident host engine)' "rc=$($r7.Rc) out=$($r7.Out)"

    # 10c. a date-like answer through the PowerShell 7 dispatcher is written as typed (ConvertFrom-Json there turns
    # ISO-looking strings into [DateTime] unless -DateKind String). The raw line is read: a reader could convert it.
    $sidH = '88881111-2222-4333-8444-555566667777'
    $in7d = Join-Path $root 'in7d.json'
    [IO.File]::WriteAllText($in7d, (VsPayload $sidH 'call_h1' '{"answers":{"Scope":{"selected":["All in parallel"],"freeText":null,"skipped":false},"Details":{"selected":[],"freeText":"2027-01-15T10:00:00","skipped":false}}}'), $utf8)
    $null = cmd /d /c "pwsh -NoProfile -NoLogo -ExecutionPolicy Bypass -File `"$(Join-Path $rig 'hook-post.ps1')`" < `"$in7d`" 2>NUL"
    $lineH = ''; $fH = Join-Path $store "$sidH.jsonl"; if (Test-Path -LiteralPath $fH) { $lineH = [IO.File]::ReadAllText($fH, $utf8) }
    Ok ($lineH.Contains('"freeText":"2027-01-15T10:00:00"')) '10c under PowerShell 7 a date-like answer is recorded as typed' $lineH

    # MUTATION: no write -> the capture assertion must turn red (the suite is not vacuous).
    $src = [IO.File]::ReadAllText($capture)
    $anchor = '$res = Add-DecisionRecord $rec'
    if (([regex]::Matches($src, [regex]::Escape($anchor))).Count -ne 1) { Ok $false 'mutation anchor is unique' $anchor }
    else {
      [IO.File]::WriteAllText((Join-Path $rig 'capture-decisions.ps1'), $src.Replace($anchor, '$res = $null'), $utf8)
      $sidM = '99991111-2222-4333-8444-555566667777'
      $null = Invoke-Ps51 (Join-Path $rig 'capture-decisions.ps1') (VsPayload $sidM 'call_m1' $answers)
      Ok (@(Read-Records $sidM).Count -eq 0) 'M the mutant that drops the write records nothing (assertion 1a would fail)' ''
    }
  } else { Write-Host "  skip  10 hook-post.ps1 not beside the hook" }

  # ---- 11. decisions-hook.mjs (Copilot app): sessionStart, resume word, preCompact, silence ----------------------
  $node = (Get-Command node -ErrorAction SilentlyContinue).Source
  if (-not $node -or -not (Test-Path -LiteralPath $mjs)) { Write-Host "  skip  11 node or decisions-hook.mjs missing" }
  else {
    function Invoke-Node([string]$Event, $Obj) {
      $in = Join-Path $root ("n-{0}.json" -f [guid]::NewGuid().ToString('N'))
      [IO.File]::WriteAllText($in, ($Obj | ConvertTo-Json -Depth 6 -Compress), $utf8)
      $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', "/d /c `"`"$node`" `"$mjs`" $Event < `"$in`"`"")
      $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = $utf8
      $pr = [Diagnostics.Process]::Start($psi); $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
      Remove-Item -LiteralPath $in -Force -ErrorAction SilentlyContinue
      [pscustomobject]@{ Out = "$o".Trim(); Rc = $pr.ExitCode }
    }
    $r = Invoke-Node 'sessionStart' @{ sessionId = $sidA; timestamp = 1; cwd = 'e:\'; source = 'resume' }
    $j = $null; try { $j = $r.Out | ConvertFrom-Json } catch { }
    Ok ($j -and "$($j.additionalContext)".Contains('<recorded_decisions>') -and "$($j.additionalContext)".Contains($ro) -and $r.Out -notmatch '[^\x00-\x7F]') '11a sessionStart gives the block back, ASCII on the wire, Romanian intact' "out=$($r.Out)"
    $r = Invoke-Node 'sessionStart' @{ sessionId = 'no-such-session-0000'; source = 'resume' }
    Ok ($r.Rc -eq 0 -and -not $r.Out) '11b a session without decisions is silent' "out=$($r.Out)"
    $continua = '<browser_selection>' + "`nkeep the canvas`n" + '</browser_selection>' + "`n`n" + 'Continu' + [char]0x0103
    $r = Invoke-Node 'userPromptTransformed' @{ sessionId = $sidA; prompt = $continua; transformedPrompt = 'TRANSFORMED-BASE' }
    $j = $null; try { $j = $r.Out | ConvertFrom-Json } catch { }
    $mtp = "$($j.modifiedTransformedPrompt)"
    Ok ($j -and $mtp.EndsWith('TRANSFORMED-BASE') -and $mtp.Contains('D2 ') -and $mtp.IndexOf('<recorded_decisions>') -ge 0 -and $mtp.IndexOf('<recorded_decisions>') -lt $mtp.IndexOf('TRANSFORMED-BASE')) '11c a resume word (in the app''s tag wrappers, diacritic) puts the block ahead of the prompt' "out=$($r.Out)"
    $r = Invoke-Node 'userPromptTransformed' @{ sessionId = $sidA; prompt = 'fix the parser'; transformedPrompt = 'X' }
    Ok ($r.Rc -eq 0 -and -not $r.Out) '11d any other prompt is left alone' "out=$($r.Out)"
    $null = Invoke-Node 'preCompact' @{ sessionId = $sidA; trigger = 'auto' }
    $r1 = Invoke-Node 'userPromptTransformed' @{ sessionId = $sidA; prompt = 'fix the parser'; transformedPrompt = 'Y' }
    $r2 = Invoke-Node 'userPromptTransformed' @{ sessionId = $sidA; prompt = 'fix the parser'; transformedPrompt = 'Y' }
    Ok ($r1.Out -match 'modifiedTransformedPrompt' -and -not $r2.Out) '11e after a preCompact the next prompt gets the block, once' "r1=$($r1.Out.Length) r2=$($r2.Out)"
    $r = Invoke-Node 'userPromptTransformed' @{ hook_event_name = 'UserPromptTransformed'; session_id = $sidA; prompt = 'continue'; transformedPrompt = 'Z' }
    Ok ($r.Rc -eq 0 -and -not $r.Out) '11f a VS Code payload is ignored (user-prompt-resume.ps1 serves VS Code)' "out=$($r.Out)"
  }

  # ---- 12. install-app-hooks.ps1 --------------------------------------------------------------------------------
  if (-not $registrar) { Write-Host "  skip  12 bin\install-app-hooks.ps1 not found" }
  else {
    $app = Join-Path $root 'CopilotCodingHome\abc123'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $app 'session-state')
    $fakeNode = if ($node) { $node } else { 'C:\node\node.exe' }
    $reg = @('-NoProfile', '-File', $registrar, '-CopilotHome', $app, '-HooksDir', $HookRoot, '-Node', $fakeNode)
    $out = & pwsh @reg 2>&1; $rc = $LASTEXITCODE
    $file = Join-Path $app 'hooks\codai-decisions.json'
    $cfg = $null; try { $cfg = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json } catch { }
    $post = @($cfg.hooks.postToolUse)[0]
    Ok ($rc -eq 0 -and $cfg -and "$($post.matcher)" -match 'ask_user' -and "$($post.exec)" -eq 'powershell.exe' -and (@($post.args) -contains $capture) -and (@($post.args) -join ' ') -match '-Harness copilot-app') '12a registers the capture hook for ask_user' "rc=$rc out=$out"
    $ss = @($cfg.hooks.sessionStart)[0]; $upt = @($cfg.hooks.userPromptTransformed)[0]; $pc = @($cfg.hooks.preCompact)[0]
    Ok ("$($ss.exec)" -eq $fakeNode -and @($ss.args)[0] -eq $mjs -and @($upt.args)[1] -eq 'userPromptTransformed' -and @($pc.args)[1] -eq 'preCompact' -and -not $cfg.hooks.preToolUse) '12b node entries for sessionStart / userPromptTransformed / preCompact, no preToolUse' (Get-Content -LiteralPath $file -Raw)
    $as = @($cfg.hooks.agentStop)[0]
    Ok ("$($as.exec)" -eq 'powershell.exe' -and (@($as.args) -contains (Join-Path $HookRoot 'app-stop.ps1'))) '12g agentStop runs app-stop.ps1 (a question left in prose goes through ask_user)' (Get-Content -LiteralPath $file -Raw)
    $null = & pwsh @reg -Check 2>&1; $rcCheck = $LASTEXITCODE
    Add-Content -LiteralPath $file -Value ' '
    [IO.File]::WriteAllText($file, ([IO.File]::ReadAllText($file)).Replace('"timeoutSec": 10', '"timeoutSec": 11'))
    $null = & pwsh @reg -Check 2>&1; $rcDrift = $LASTEXITCODE
    Ok ($rcCheck -eq 0 -and $rcDrift -eq 1) '12c -Check: 0 in sync, 1 after an edit' "check=$rcCheck drift=$rcDrift"
    $app2 = Join-Path $root 'CopilotCodingHome\def456'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $app2 'session-state')
    $null = & pwsh -NoProfile -File $registrar -CopilotHome $app2 -HooksDir $HookRoot -Node $fakeNode -IfRegistered 2>&1
    Ok (-not (Test-Path -LiteralPath (Join-Path $app2 'hooks\codai-decisions.json'))) '12d -IfRegistered never registers a new home' ''
    $null = & pwsh @reg -Remove 2>&1
    Ok (-not (Test-Path -LiteralPath $file)) '12e -Remove deletes the registration' ''
    $fakeProfile = Join-Path $root 'profile'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $fakeProfile '.copilot\session-state')
    $oldProfile = $env:USERPROFILE
    try {
      $env:USERPROFILE = $fakeProfile
      $null = & pwsh -NoProfile -File $registrar -CopilotHome (Join-Path $fakeProfile '.copilot') -HooksDir $HookRoot -Node $fakeNode 2>&1
      $rcRefuse = $LASTEXITCODE
    } finally { $env:USERPROFILE = $oldProfile }
    Ok ($rcRefuse -eq 2 -and -not (Test-Path -LiteralPath (Join-Path $fakeProfile '.copilot\hooks\codai-decisions.json'))) '12f ~/.copilot is refused (VS Code and the CLI would run it twice)' "rc=$rcRefuse"
  }

  # ---- 13. agent-core parity: the spec's normative block samples, byte for byte, under both engines -------------
  # Copied verbatim (non-ASCII as \u escapes) from codai packages/agent-core/spec/agent-core.json
  # decision_log.samples.cases, spec version 1, codai 9477832032. A text field given as an array is the concatenation
  # of its parts, a part being a string or {"repeat": s, "times": n}. When the spec's version moves, copy them again.
  $samplesText = @'
{"name":"one pick","records":[{"v":1,"id":"D1","ts":"2027-01-01T04:45:12.345Z","toolCallId":"call_1","source":"user","items":[{"header":"Database","question":"Which database should the service use?","options":["PostgreSQL","SQLite"],"selected":["PostgreSQL"],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1 2027-01-01 04:45Z - Database: Which database should the service use?\n   -> PostgreSQL"}
{"name":"two rounds: several picks with free text, a skipped question, the closing step hidden","records":[{"v":1,"id":"D1","ts":"2027-01-01T04:45:12.345Z","toolCallId":"call_1","source":"user","items":[{"header":"Database","question":"Which database should the service use?","options":["PostgreSQL","SQLite"],"selected":["PostgreSQL"],"skipped":false}]},{"v":1,"id":"D2","ts":"2027-01-01T05:00:59Z","toolCallId":"call_7","source":"remote","items":[{"header":"Scope","question":"What is in scope?","options":["web","mobile","desktop"],"selected":["web","desktop"],"freeText":"no  payments\nyet","skipped":false},{"header":"Tests","question":"Which tests?","options":["unit","e2e"],"selected":[],"skipped":true},{"header":"Anything else","question":"Anything to add or correct, or anything I have misunderstood?","options":["Nothing to add \u2014 continue","Finish everything and stop after this turn"],"selected":["Nothing to add \u2014 continue"],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1 2027-01-01 04:45Z - Database: Which database should the service use?\n   -> PostgreSQL\nD2 2027-01-01 05:00Z - Scope: What is in scope?\n   -> web; desktop | free text: \"no payments yet\"\nD2 2027-01-01 05:00Z - Tests: Which tests?\n   -> (skipped)","checkpoint":["D1 2027-01-01 04:45Z - Database: PostgreSQL","D2 2027-01-01 05:00Z - Scope: web; desktop | free text: \"no payments yet\" / Tests: (skipped) / Anything else: Nothing to add \u2014 continue"]}
{"name":"header left out, free text only, no answer, a UTC offset, the closing step skipped","records":[{"v":1,"id":"D1","ts":"2027-01-01T06:30:00+02:00","toolCallId":"call_2","source":"timeout","items":[{"header":"Which DB?","question":"Which DB?","selected":[],"freeText":"whatever is cheapest","skipped":false},{"header":"","question":"Deadline?","selected":[],"skipped":false},{"header":"Anything else","question":"Anything to add or correct, or anything I have misunderstood?","selected":[],"skipped":true}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1 2027-01-01 04:30Z - Which DB?\n   -> free text: \"whatever is cheapest\"\nD1 2027-01-01 04:30Z - Deadline?\n   -> (no answer)"}
{"name":"clipping: a long question, a long free text cut before a surrogate pair","records":[{"v":1,"id":"D1","ts":"2027-01-01T07:00:00.000Z","toolCallId":"call_3","source":"user","items":[{"header":"Plan","question":[{"repeat":"q","times":320}],"selected":[],"freeText":[{"repeat":"x","times":598},"\ud83d\ude00",{"repeat":"y","times":100}],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1 2027-01-01 07:00Z - Plan: qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq\u2026\n   -> free text: \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\u2026\""}
{"name":"window by count: the older ids on one line","limits":{"max_records":2},"records":[{"v":1,"id":"D1","ts":"2027-01-01T08:00:00Z","toolCallId":"c1","source":"user","items":[{"header":"Step 1","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D2","ts":"2027-01-01T08:01:00Z","toolCallId":"c2","source":"user","items":[{"header":"Step 2","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D3","ts":"2027-01-01T08:02:00Z","toolCallId":"c3","source":"user","items":[{"header":"Step 3","question":"Go on?","options":["yes","no"],"selected":["no"],"skipped":false}]},{"v":1,"id":"D4","ts":"2027-01-01T08:03:00Z","toolCallId":"c4","source":"user","items":[{"header":"Step 4","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1-D2: older decisions, see the session decision log\nD3 2027-01-01 08:02Z - Step 3: Go on?\n   -> no\nD4 2027-01-01 08:03Z - Step 4: Go on?\n   -> yes"}
{"name":"window by count: one older id","limits":{"max_records":2},"records":[{"v":1,"id":"D1","ts":"2027-01-01T08:00:00Z","toolCallId":"c1","source":"user","items":[{"header":"Step 1","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D2","ts":"2027-01-01T08:01:00Z","toolCallId":"c2","source":"user","items":[{"header":"Step 2","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D3","ts":"2027-01-01T08:02:00Z","toolCallId":"c3","source":"user","items":[{"header":"Step 3","question":"Go on?","options":["yes","no"],"selected":["no"],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1: older decisions, see the session decision log\nD2 2027-01-01 08:01Z - Step 2: Go on?\n   -> yes\nD3 2027-01-01 08:02Z - Step 3: Go on?\n   -> no"}
{"name":"window by size: exactly at the limit nothing is dropped","limits":{"max_chars":293},"records":[{"v":1,"id":"D1","ts":"2027-01-01T08:00:00Z","toolCallId":"c1","source":"user","items":[{"header":"Step 1","question":"Go on?","options":["yes","no"],"selected":["yes"],"freeText":"but only after the migration has run on the staging database","skipped":false}]},{"v":1,"id":"D2","ts":"2027-01-01T08:01:00Z","toolCallId":"c2","source":"user","items":[{"header":"Step 2","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D3","ts":"2027-01-01T08:02:00Z","toolCallId":"c3","source":"user","items":[{"header":"Step 3","question":"Go on?","options":["yes","no"],"selected":["no"],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1 2027-01-01 08:00Z - Step 1: Go on?\n   -> yes | free text: \"but only after the migration has run on the staging database\"\nD2 2027-01-01 08:01Z - Step 2: Go on?\n   -> yes\nD3 2027-01-01 08:02Z - Step 3: Go on?\n   -> no"}
{"name":"window by size: the oldest dropped until it fits","limits":{"max_chars":292},"records":[{"v":1,"id":"D1","ts":"2027-01-01T08:00:00Z","toolCallId":"c1","source":"user","items":[{"header":"Step 1","question":"Go on?","options":["yes","no"],"selected":["yes"],"freeText":"but only after the migration has run on the staging database","skipped":false}]},{"v":1,"id":"D2","ts":"2027-01-01T08:01:00Z","toolCallId":"c2","source":"user","items":[{"header":"Step 2","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D3","ts":"2027-01-01T08:02:00Z","toolCallId":"c3","source":"user","items":[{"header":"Step 3","question":"Go on?","options":["yes","no"],"selected":["no"],"skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1: older decisions, see the session decision log\nD2 2027-01-01 08:01Z - Step 2: Go on?\n   -> yes\nD3 2027-01-01 08:02Z - Step 3: Go on?\n   -> no"}
{"name":"window by size: the oldest candidates dropped, the newest always kept","limits":{"max_chars":200},"records":[{"v":1,"id":"D1","ts":"2027-01-01T08:00:00Z","toolCallId":"c1","source":"user","items":[{"header":"Step 1","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D2","ts":"2027-01-01T08:01:00Z","toolCallId":"c2","source":"user","items":[{"header":"Step 2","question":"Go on?","options":["yes","no"],"selected":["yes"],"skipped":false}]},{"v":1,"id":"D3","ts":"2027-01-01T08:02:00Z","toolCallId":"c3","source":"user","items":[{"header":"Step 3","question":"Which of the long options?","options":["the first long option","the second long option"],"selected":["the first long option","the second long option"],"freeText":"both, in this order","skipped":false}]}],"block":"Decisions the user made in this session (binding; recorded when answered):\nD1-D2: older decisions, see the session decision log\nD3 2027-01-01 08:02Z - Step 3: Which of the long options?\n   -> the first long option; the second long option | free text: \"both, in this order\""}
'@
  $samplesFile = Join-Path $root 'decision-samples.jsonl'
  [IO.File]::WriteAllText($samplesFile, $samplesText, $utf8)
  $render = Join-Path $root 'render-samples.ps1'
  [IO.File]::WriteAllText($render, @'
param([string]$Lib, [string]$Samples)
. $Lib
function Expand-SampleText($v) {
  if ($null -eq $v -or $v -is [string]) { return $v }
  $sb = New-Object System.Text.StringBuilder
  foreach ($part in @($v)) {
    if ($part -is [string]) { [void]$sb.Append($part) }
    elseif ($part -is [System.Collections.IDictionary]) { [void]$sb.Append(([string]$part['repeat']) * [int]$part['times']) }
  }
  return $sb.ToString()
}
$blocks = New-Object System.Collections.ArrayList
foreach ($line in [IO.File]::ReadAllLines($Samples)) {
  if (-not $line.Trim()) { continue }
  $c = ConvertFrom-DecJson $line
  $recs = New-Object System.Collections.ArrayList
  foreach ($r in @(Get-DecF $c 'records')) {
    foreach ($it in @(Get-DecF $r 'items')) {
      foreach ($k in @('header', 'question', 'freeText')) { if ($null -ne (Get-DecF $it $k)) { $it[$k] = Expand-SampleText $it[$k] } }
    }
    [void]$recs.Add($r)
  }
  $maxR = 20; $maxC = 6000
  $lim = Get-DecF $c 'limits'
  if ($null -ne (Get-DecF $lim 'max_records')) { $maxR = [int](Get-DecF $lim 'max_records') }
  if ($null -ne (Get-DecF $lim 'max_chars')) { $maxC = [int](Get-DecF $lim 'max_chars') }
  [void]$blocks.Add((Format-DecisionsBlock @($recs) $maxR $maxC))
}
[Console]::Out.Write((ConvertTo-DecAsciiJson (ConvertTo-Json -InputObject @($blocks) -Compress)))
'@, $utf8)
  $expected = @($samplesText -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
  foreach ($eng in @(@('Windows PowerShell 5.1', 'powershell.exe'), @('PowerShell 7', 'pwsh'))) {
    $o = & $eng[1] -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $render -Lib $lib -Samples $samplesFile 2>&1
    $got = @(); try { $got = @((@($o) -join '') | ConvertFrom-Json) } catch { }
    $bad = @(for ($i = 0; $i -lt $expected.Count; $i++) { if ($i -ge $got.Count -or -not ("$($got[$i])" -ceq "$($expected[$i].block)")) { $i } })
    $first = ''
    if ($bad.Count -and $bad[0] -lt $got.Count) { $first = " | want: $($expected[$bad[0]].block) | got: $($got[$bad[0]])" }
    Ok ($expected.Count -eq 9 -and $got.Count -eq $expected.Count -and $bad.Count -eq 0) "13 $($eng[0]) renders the 9 agent-core samples byte for byte" "cases=$($got.Count)/$($expected.Count) differ: $(@($bad | ForEach-Object { $expected[$_].name }) -join '; ')$first"
  }

  # ---- 14. PowerShell 7 reads an ISO ts and a date-like answer as strings (no local-time shift) ----------------
  $r14 = ConvertFrom-DecJson '{"v":1,"id":"D1","ts":"2027-01-01T04:45:12.345Z","toolCallId":"c","source":"user","items":[{"header":"When","question":"Deadline?","selected":[],"freeText":"2027-01-15T10:00:00","skipped":false}]}'
  $b14 = Format-DecisionsBlock @($r14)
  Ok ($b14.Contains("D1 2027-01-01 04:45Z - When: Deadline?`n   -> free text: `"2027-01-15T10:00:00`"")) "14 $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion): the time is the record's UTC time and the answer is kept as typed" $b14
} finally {
  foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fail) { Write-Host "$fail FAILED"; exit 1 }
Write-Host 'all passed'
exit 0
