<#
  lib\Decisions.ps1 - the machine-wide DECISION LOG (2027-01-01, owner request).

  Why. When an agent asks the user (VS Code askQuestions, Copilot CLI / app ask_user) the answer exists only as
  that tool's result. VS Code's transcript records `success:true` for the call and NOT the answers, so when the
  extension host dies the turn rebuilt by user-prompt-recover.ps1 had the questions and none of the decisions;
  a compaction summary can paraphrase them away; and a "continua" then resumed without them. The capture hook
  (capture-decisions.ps1, postToolUse) writes every answered round HERE before the model sees the result, and the
  resume paths (user-prompt-resume.ps1, user-prompt-recover.ps1, decisions-hook.mjs) put it back.

  Store. One directory per machine, two files per chat session:
    <dir>\<session>.jsonl   one record per answered round, the source of truth
    <dir>\<session>.md      the block the resume paths inject, re-rendered on every append
  <dir> = $env:CODAI_DECISIONS_DIR, else <AGENTQ_HOME>\decisions when AGENTQ_HOME is set (the test rigs), else
  ~\.codai\decisions. Outside ~\.codai\coord on purpose: the coord dir is mirrored to the hub, the answers stay local.

  Record (agent-core `decision_log.record`, codai packages/agent-core/spec/agent-core.json, plus where it came from):
    {"v":1,"id":"D3","ts":"<ISO-8601 UTC>","harness":"vscode|copilot-cli|copilot-app","session":"<id>","cwd":"..",
     "tool":"vscode_askQuestions","toolCallId":"call_..","source":"user",
     "items":[{"header":"..","question":"..","options":[".."],"selected":[".."],"freeText":"..","skipped":false}]}
  `options` is left out when none were offered and `freeText` when nothing was typed, as in the spec.
  toolCallId is the id the transcript uses: VS Code's hook id `call_x__vscode-<n>` loses its `__vscode-<n>` suffix.
  The block (<session>.md) is agent-core `decision_log.block`, byte for byte: see Format-DecisionsBlock.

  Dot-sourced by hooks that run under Windows PowerShell 5.1: no ternary, no ??, no -AsHashtable there, ASCII only.
  Every function fails SOFT ($null / @() / ''): a decision hook must never break the turn it serves.
  Two PowerShell traps this file was bitten by (2027-01-01, first smoke run): variable names are case-INSENSITIVE,
  so a local `$question` silently overwrote a `$Question` parameter; and a function that returns `,$array` to a
  caller that wraps it in `@()` yields ONE element (the array itself), which made the read-back look empty. So
  list-returning functions here emit their items plainly and every caller wraps the call in `@()`.
#>

function Get-DecisionsDir {
  if ($env:CODAI_DECISIONS_DIR) { return $env:CODAI_DECISIONS_DIR }
  if ($env:AGENTQ_HOME) { return (Join-Path $env:AGENTQ_HOME 'decisions') }
  $h = $env:USERPROFILE
  if (-not $h) { $h = $HOME }
  if (-not $h) { return $null }
  return (Join-Path $h '.codai\decisions')
}

# A file name from a session id: [A-Za-z0-9._-] only, at most 120 characters, '' when nothing usable is left.
# decisions-hook.mjs applies the same rule, so both sides find the same file.
function Get-DecisionsSessionKey([string]$SessionId) {
  if (-not $SessionId) { return '' }
  $k = [regex]::Replace($SessionId, '[^A-Za-z0-9._-]', '_').Trim('.')
  if ($k.Length -gt 120) { $k = $k.Substring(0, 120) }
  return $k
}

function Get-DecisionsPath([string]$SessionId, [string]$Extension) {
  $key = Get-DecisionsSessionKey $SessionId
  if (-not $key) { return $null }
  $dir = Get-DecisionsDir
  if (-not $dir) { return $null }
  return (Join-Path $dir ($key + $Extension))
}

# --- JSON: JavaScriptSerializer under Windows PowerShell 5.1 (dictionaries, case-sensitive keys, no 2 MB cap);
# ConvertFrom-Json -AsHashtable under PowerShell 7 (the resident hook host). Both give IDictionary / object[].
# Measured 2027-01-01: under pwsh 7 `Add-Type System.Web.Extensions` and the constructor SUCCEED and every
# DeserializeObject then throws (System.Web.UI.WebResourceAttribute cannot load) - so the serializer is taken only on
# the Desktop edition, and only after a probe parse worked. Picking it on Core silently captured nothing.
# Under PowerShell 7 ConvertFrom-Json also turns every ISO-looking string into a [DateTime] (measured 2027-01-01 on
# 7.6: "...04:45:12Z" rendered as 02:45Z in a +02:00 zone, and a free-text answer "2027-01-15T10:00:00" was read back
# as "01/15/2027 10:00:00"). -DateKind String (7.5+) keeps strings as strings; an older 7.x falls back without it.
$script:decJsTried = $false
$script:decJs = $null
$script:decDateKind = $true
function ConvertFrom-DecJson([string]$Text) {
  if (-not $Text) { return $null }
  if (-not $script:decJsTried) {
    $script:decJsTried = $true
    try {
      if ("$($PSVersionTable.PSEdition)" -ne 'Core') {
        Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
        $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $ser.MaxJsonLength = [int]::MaxValue
        $ser.RecursionLimit = 256
        [void]$ser.DeserializeObject('{"probe":[1]}')
        $script:decJs = $ser
      }
    } catch { $script:decJs = $null }
  }
  try {
    if ($script:decJs) { return $script:decJs.DeserializeObject($Text) }
    if ($script:decDateKind) {
      try { return (ConvertFrom-Json -InputObject $Text -AsHashtable -DateKind String -ErrorAction Stop) }
      catch [System.Management.Automation.ParameterBindingException] { $script:decDateKind = $false }
    }
    return (ConvertFrom-Json -InputObject $Text -AsHashtable -ErrorAction Stop)
  } catch { return $null }
}

function Get-DecF($d, [string]$k) {
  if ($null -eq $d) { return $null }
  if (-not ($d -is [System.Collections.IDictionary])) { return $null }
  # Dictionary<string,object> has no callable Contains() under 5.1 (explicit interface member): ContainsKey first.
  try { if ($d.ContainsKey($k)) { return $d[$k] } else { return $null } } catch { }
  try { if (([System.Collections.IDictionary]$d).Contains($k)) { return $d[$k] } } catch { }
  return $null
}

# The first of several keys that holds a value.
function Get-DecAny($d, [string[]]$Keys) {
  foreach ($k in $Keys) {
    $v = Get-DecF $d $k
    if ($null -ne $v -and "$v" -ne '') { return $v }
  }
  return $null
}

# Strings out of a value that may be null, a string or a list (emitted plainly: call it as @(Get-DecStrings ..)).
function Get-DecStrings($v) {
  if ($null -eq $v) { return }
  if ($v -is [string]) { if ($v) { $v }; return }
  foreach ($x in @($v)) {
    if ($null -eq $x) { continue }
    if ($x -is [System.Collections.IDictionary]) {
      $l = Get-DecAny $x @('label', 'value', 'text')
      if ($null -ne $l) { "$l" }
      continue
    }
    $s = "$x"
    if ($s) { $s }
  }
}

# The ask-the-user tools: VS Code `vscode_askQuestions`, Copilot CLI / app `ask_user`, Claude Code
# `AskUserQuestion`, the tools-v2 names. Compared on the lowercased letters only.
function Test-AskToolName([string]$Name) {
  if (-not $Name) { return $false }
  $n = [regex]::Replace($Name.ToLowerInvariant(), '[^a-z]', '')
  return (($n -match '^(vscode|copilot)?askquestions?$') -or ($n -match '^askuser(questions?)?$'))
}

function Get-DecCallId([string]$Id) {
  if (-not $Id) { return '' }
  return ($Id -replace '__vscode-\d+$', '')
}

# The JSON object a tool result STARTS with. VS Code appends `<PreToolUse-context>` blocks after the answers, so a
# whole-string parse fails; this scans to the brace that closes the first object (strings and escapes respected).
function Get-DecLeadingJson([string]$Text) {
  if (-not $Text) { return $null }
  $t = $Text.TrimStart()
  if (-not $t.StartsWith('{')) { return $null }
  $whole = ConvertFrom-DecJson $t
  if ($whole -is [System.Collections.IDictionary]) { return $whole }
  $depth = 0; $inStr = $false; $esc = $false
  for ($i = 0; $i -lt $t.Length; $i++) {
    $c = $t[$i]
    if ($inStr) {
      if ($esc) { $esc = $false } elseif ($c -eq [char]92) { $esc = $true } elseif ($c -eq '"') { $inStr = $false }
      continue
    }
    if ($c -eq '"') { $inStr = $true }
    elseif ($c -eq '{') { $depth++ }
    elseif ($c -eq '}') {
      $depth--
      if ($depth -eq 0) {
        $o = ConvertFrom-DecJson $t.Substring(0, $i + 1)
        if ($o -is [System.Collections.IDictionary]) { return $o }
        return $null
      }
    }
  }
  return $null
}

# The questions a call asked: @{ header; question; options = string[] } each, emitted plainly (call it as
# @(Get-DecQuestions ..)). Accepts `questions[]` (VS Code, tools-v2, Claude) and the single `question` +
# `choices` / `options` form (Copilot ask_user, the tools-v2 short form).
function Get-DecQuestions($ToolInput) {
  $inp = $ToolInput
  if ($inp -is [string]) { $parsed = ConvertFrom-DecJson $inp; if ($null -ne $parsed) { $inp = $parsed } }
  if (-not ($inp -is [System.Collections.IDictionary])) { return }
  $qs = Get-DecF $inp 'questions'
  $n = 0
  if ($null -ne $qs -and -not ($qs -is [string])) {
    foreach ($q in @($qs)) {
      if (-not ($q -is [System.Collections.IDictionary])) { continue }
      $opts = @(Get-DecStrings (Get-DecF $q 'options'))
      $n++
      @{ header = "$(Get-DecF $q 'header')"; question = "$(Get-DecF $q 'question')"; options = $opts }
    }
  }
  if ($n -gt 0) { return }
  $single = "$(Get-DecF $inp 'question')"
  if ($single) {
    $opts = @(Get-DecStrings (Get-DecAny $inp @('choices', 'options')))
    @{ header = ''; question = $single; options = $opts }
  }
}

# The question an answer key names: by header, then by question text, then case- and space-insensitively.
function Find-DecQuestion($Questions, [string]$Key) {
  foreach ($q in $Questions) { if ($q.header -and $q.header -ceq $Key) { return $q } }
  foreach ($q in $Questions) { if ($q.question -and $q.question -ceq $Key) { return $q } }
  $k = ($Key -replace '\s+', ' ').Trim().ToLowerInvariant()
  foreach ($q in $Questions) {
    if ($q.header -and (($q.header -replace '\s+', ' ').Trim().ToLowerInvariant() -eq $k)) { return $q }
    if ($q.question -and (($q.question -replace '\s+', ' ').Trim().ToLowerInvariant() -eq $k)) { return $q }
  }
  return $null
}

function New-DecItem($Asked, [string]$Key) {
  $item = [ordered]@{}
  $item.header = $Key
  $item.question = ''
  $item.options = @()
  if ($Asked) {
    if ($Asked.header) { $item.header = "$($Asked.header)" }
    $item.question = "$($Asked.question)"
    $item.options = @($Asked.options | Where-Object { $null -ne $_ })
  }
  $item.selected = @()
  $item.freeText = $null
  $item.skipped = $false
  return $item
}

# One answer value onto an item: VS Code {selected[], freeText, skipped}; the chat-store forms {selectedValues[]},
# {selectedValue}, {freeformValue}; or a bare string (Claude, tools-v2) that is an option label or free text.
function Set-DecAnswer($Item, $Value) {
  if ($null -eq $Value) { $Item.skipped = $true; return }
  if ($Value -is [System.Collections.IDictionary]) {
    $Item.selected = @(Get-DecStrings (Get-DecAny $Value @('selected', 'selectedValues', 'selectedValue', 'selectedOptions')))
    $free = Get-DecAny $Value @('freeText', 'freeformValue', 'freeform', 'text', 'other')
    if ($null -ne $free -and "$free".Trim()) { $Item.freeText = "$free" }
    $sk = Get-DecF $Value 'skipped'
    if ($null -ne $sk) { $Item.skipped = [bool]$sk }
    return
  }
  $s = "$Value"
  if (-not $s.Trim()) { $Item.skipped = $true; return }
  if (@($Item.options) -contains $s) { $Item.selected = @($s) } else { $Item.freeText = $s }
}

function Test-DecItemAnswered($Item) {
  return ((@($Item.selected).Count -gt 0) -or ($null -ne $Item.freeText -and "$($Item.freeText)".Trim() -ne ''))
}

# A postToolUse payload -> an ordered record (no id yet), or $null when this is not an ask tool or nothing was
# answered (a cancelled or fully skipped round records nothing). Shapes handled:
#   VS Code        {hook_event_name, session_id, tool_name, tool_input, tool_response:"{answers:{..}}[+contexts]", tool_use_id}
#   Copilot CLI    {sessionId, toolName:"ask_user", toolArgs:{question,choices}, toolCallId,
#                   toolResult:{textResultForLlm:"User selected: X"|"User responded: X", toolTelemetry:{..answer..}}}
#   CLI VS Code-compatible form {tool_name, tool_input, tool_result:{text_result_for_llm}}
function ConvertTo-DecisionRecord($Payload, [string]$Harness) {
  $p = $Payload
  if (-not ($p -is [System.Collections.IDictionary])) { return $null }
  $tool = "$(Get-DecAny $p @('tool_name', 'toolName'))"
  if (-not (Test-AskToolName $tool)) { return $null }
  $sid = "$(Get-DecAny $p @('session_id', 'sessionId', 'conversation_id'))"
  if (-not (Get-DecisionsSessionKey $sid)) { return $null }
  $questions = @(Get-DecQuestions (Get-DecAny $p @('tool_input', 'toolArgs', 'toolInput', 'tool_args')))
  $resp = Get-DecAny $p @('tool_response', 'toolResponse', 'toolResult', 'tool_result')

  $respText = ''
  $respObj = $null
  if ($resp -is [string]) { $respText = $resp; $respObj = Get-DecLeadingJson $resp }
  elseif ($resp -is [System.Collections.IDictionary]) {
    $t = Get-DecAny $resp @('textResultForLlm', 'text_result_for_llm', 'text')
    if ($null -ne $t) { $respText = "$t"; $respObj = Get-DecLeadingJson $respText }
    if (-not ($respObj -is [System.Collections.IDictionary]) -and $null -ne (Get-DecF $resp 'answers')) { $respObj = $resp }
  }

  $items = New-Object System.Collections.ArrayList
  $answers = $null
  if ($respObj -is [System.Collections.IDictionary]) { $answers = Get-DecF $respObj 'answers' }
  if ($answers -is [System.Collections.IDictionary]) {
    foreach ($key in @($answers.Keys)) {
      $item = New-DecItem (Find-DecQuestion $questions "$key") "$key"
      Set-DecAnswer $item $answers[$key]
      [void]$items.Add($item)
    }
  } else {
    # Copilot ask_user: the raw answer is in the telemetry (the text result may be elided in some logs).
    $tele = Get-DecF $resp 'toolTelemetry'
    $answer = "$(Get-DecF (Get-DecF $tele 'restrictedProperties') 'answer')"
    $wasFree = Get-DecF (Get-DecF $tele 'properties') 'was_freeform'
    if (-not $answer -and $respText) {
      $m = [regex]::Match($respText, '^\s*User (selected|responded|answered|replied|chose|said)[^:\r\n]{0,40}:\s*(.+)$', [Text.RegularExpressions.RegexOptions]::Singleline)
      if ($m.Success) {
        $answer = $m.Groups[2].Value.Trim()
        if ($null -eq $wasFree) { $wasFree = ($m.Groups[1].Value -ne 'selected') }
      }
    }
    if (-not $answer) { return $null }
    $q = $null
    if ($questions.Count -gt 0) { $q = $questions[0] }
    $item = New-DecItem $q ''
    if ((-not [bool]$wasFree) -and (@($item.options) -contains $answer)) { $item.selected = @($answer) } else { $item.freeText = $answer }
    [void]$items.Add($item)
  }

  $answered = @($items | Where-Object { Test-DecItemAnswered $_ })
  if ($answered.Count -eq 0) { return $null }
  $h = $Harness
  if (-not $h) {
    if (Get-DecF $p 'hook_event_name') { $h = 'vscode' } elseif (Get-DecF $p 'toolName') { $h = 'copilot-cli' } else { $h = 'unknown' }
  }
  $rec = [ordered]@{}
  $rec.v = 1
  $rec.id = ''
  $rec.ts = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
  $rec.harness = $h
  $rec.session = $sid
  $rec.cwd = "$(Get-DecAny $p @('cwd', 'workingDirectory'))"
  $rec.tool = $tool
  $rec.toolCallId = Get-DecCallId "$(Get-DecAny $p @('tool_use_id', 'toolCallId', 'tool_call_id', 'toolUseId'))"
  $rec.source = 'user'
  $rec.items = @($items | ForEach-Object { ConvertTo-DecSpecItem $_ })
  return $rec
}

# An item in the agent-core shape: `options` only when some were offered, `freeText` only when text was typed.
function ConvertTo-DecSpecItem($Item) {
  $o = [ordered]@{}
  $o.header = "$($Item.header)"
  $o.question = "$($Item.question)"
  $opts = @(Get-DecStrings $Item.options)
  if ($opts.Count -gt 0) { $o.options = $opts }
  $o.selected = @(Get-DecStrings $Item.selected)
  if ($Item.freeText -is [string] -and $Item.freeText) { $o.freeText = $Item.freeText }
  $o.skipped = [bool]$Item.skipped
  return $o
}

# Every record of a session, oldest first (malformed lines skipped), emitted plainly: call it as
# @(Read-DecisionRecords ..).
function Read-DecisionRecords([string]$SessionId) {
  $list = New-Object System.Collections.ArrayList
  $path = Get-DecisionsPath $SessionId '.jsonl'
  if (-not $path -or -not [IO.File]::Exists($path)) { return }
  $fs = $null; $sr = $null
  try {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $sr = New-Object IO.StreamReader($fs, (New-Object Text.UTF8Encoding $false))
    while ($null -ne ($l = $sr.ReadLine())) {
      if (-not $l.Trim()) { continue }
      $o = ConvertFrom-DecJson $l
      if ($o -is [System.Collections.IDictionary]) { [void]$list.Add($o) }
    }
  } catch { } finally { if ($sr) { $sr.Dispose() } elseif ($fs) { $fs.Dispose() } }
  foreach ($o in $list) { $o }
}

# --- The decision block: agent-core `decision_log.block` (codai packages/agent-core/spec/agent-core.json, version 1),
# ported line for line from the desktop renderer (apps/desktop/src/executor/harness-v2/decision-log.ts,
# renderDecisionBlock), so the desktop, headless, phone, iOS, mobile-agent and these hooks render the same bytes.
# The spec's normative samples are checked in test-capture-decisions.ps1 (case 13), under both engines.
# ASCII source (this file is dot-sourced by Windows PowerShell 5.1): the em dash and the ellipsis are code points.
$script:DecSpec = @{
  Header        = 'Decisions the user made in this session (binding; recorded when answered):'
  OlderSuffix   = ': older decisions, see the session decision log'
  SelectedSep   = '; '
  PartSep       = ' | '
  Skipped       = '(skipped)'
  NoAnswer      = '(no answer)'
  ClipHeader    = 80
  ClipQuestion  = 300
  ClipSelected  = 400
  ClipFreeText  = 600
  ClosingHeader = 'Anything else'
  NoopLabel     = 'Nothing to add ' + [string][char]0x2014 + ' continue'
  Ellipsis      = [string][char]0x2026
}

# Rule 6, first half: whitespace runs collapsed to one space, trimmed.
function Get-DecSquash([string]$s) {
  if ($null -eq $s) { return '' }
  return ($s -replace '\s+', ' ').Trim()
}

# Rule 6: squashed, then clipped to $Max UTF-16 code units: $Max-1 units plus an ellipsis, one unit fewer when the
# cut would split a surrogate pair.
function Get-DecClip([string]$s, [int]$Max) {
  $t = Get-DecSquash $s
  if ($t.Length -le $Max) { return $t }
  $end = $Max - 1
  if ($end -gt 0 -and [char]::IsHighSurrogate($t[$end - 1])) { $end-- }
  if ($end -lt 0) { $end = 0 }
  return $t.Substring(0, $end) + $script:DecSpec.Ellipsis
}

# `D12` -> 12; 0 when it is not a decision id.
function Get-DecIdNumber([string]$Id) {
  $m = [regex]::Match("$Id", '^D(\d+)$')
  if (-not $m.Success) { return 0 }
  $n = 0
  if ([int]::TryParse($m.Groups[1].Value, [ref]$n)) { return $n }
  return 0
}

# Rule 4: the UTC date (YYYY-MM-DD) and hour:minute (HH:MM) of a record's ts; the raw ts and '' when it does not
# parse. A [DateTime] (a reader that converted it) is taken as it is, in UTC.
function Get-DecStamp($Ts) {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  try {
    if ($Ts -is [DateTimeOffset]) { $u = $Ts.UtcDateTime }
    elseif ($Ts -is [DateTime]) { if ($Ts.Kind -eq [DateTimeKind]::Local) { $u = $Ts.ToUniversalTime() } else { $u = $Ts } }
    else { $u = [DateTimeOffset]::Parse("$Ts", $inv).UtcDateTime }
    return @{ Date = $u.ToString('yyyy-MM-dd', $inv); Time = $u.ToString('HH:mm', $inv) }
  } catch { return @{ Date = "$Ts"; Time = '' } }
}

# Rule 7: an item that carries no decision is not rendered - without typed text it picked nothing but the no-op
# label, or it is the closing step left skipped.
function Test-DecItemHidden($Item) {
  $free = Get-DecF $Item 'freeText'
  if ($free -is [string] -and (Get-DecSquash $free)) { return $false }
  $picked = @(@(Get-DecStrings (Get-DecF $Item 'selected')) | ForEach-Object { Get-DecSquash $_ } | Where-Object { $_ })
  if ($picked.Count -eq 1 -and $picked[0] -ceq $script:DecSpec.NoopLabel) { return $true }
  return ((Get-DecF $Item 'skipped') -eq $true -and (Get-DecSquash "$(Get-DecF $Item 'header')") -ceq $script:DecSpec.ClosingHeader)
}

# Rule 5: {answer} of one item - the picks, then the typed text, then (skipped); (no answer) when none applies.
function Format-DecAnswer($Item) {
  $parts = New-Object System.Collections.ArrayList
  $picked = @(@(Get-DecStrings (Get-DecF $Item 'selected')) | ForEach-Object { Get-DecSquash $_ } | Where-Object { $_ }) -join $script:DecSpec.SelectedSep
  if ($picked) { [void]$parts.Add((Get-DecClip $picked $script:DecSpec.ClipSelected)) }
  $f = Get-DecF $Item 'freeText'
  $free = ''
  if ($f -is [string] -and $f) { $free = Get-DecClip $f $script:DecSpec.ClipFreeText }
  if ($free) { [void]$parts.Add('free text: "' + $free + '"') }
  if ((Get-DecF $Item 'skipped') -eq $true) { [void]$parts.Add($script:DecSpec.Skipped) }
  if ($parts.Count -gt 0) { return ($parts -join $script:DecSpec.PartSep) }
  return $script:DecSpec.NoAnswer
}

# `{id} {date} {time}Z - {header}: {question}`, without `{header}: ` when the header is empty or the question
# already starts with it.
function Format-DecItemHead($Record, $Item) {
  $st = Get-DecStamp (Get-DecF $Record 'ts')
  $header = Get-DecClip "$(Get-DecF $Item 'header')" $script:DecSpec.ClipHeader
  $question = Get-DecClip "$(Get-DecF $Item 'question')" $script:DecSpec.ClipQuestion
  $lead = "$(Get-DecF $Record 'id') $($st.Date) $($st.Time)Z - "
  if (-not $header -or $question.StartsWith($header, [StringComparison]::Ordinal)) { return $lead + $question }
  return $lead + $header + ': ' + $question
}

# One record as block lines (emitted plainly: call it as @(Format-DecisionRecord ..)): item_head, then
# "   -> {answer}", for every item that is not hidden. An item with neither header nor question is no item (the
# desktop reader drops it).
function Format-DecisionRecord($Record) {
  foreach ($it in @(Get-DecF $Record 'items')) {
    if (-not ($it -is [System.Collections.IDictionary])) { continue }
    if (-not "$(Get-DecF $it 'header')" -and -not "$(Get-DecF $it 'question')") { continue }
    if (Test-DecItemHidden $it) { continue }
    Format-DecItemHead $Record $it
    '   -> ' + (Format-DecAnswer $it)
  }
}

function Format-DecBlockOf($Candidates) {
  $lines = New-Object System.Collections.ArrayList
  [void]$lines.Add($script:DecSpec.Header)
  $k = Get-DecIdNumber "$(Get-DecF $Candidates[0] 'id')"
  if ($k -gt 1) {
    $span = 'D1'
    if ($k -gt 2) { $span = 'D1-D' + ($k - 1) }
    [void]$lines.Add($span + $script:DecSpec.OlderSuffix)
  }
  foreach ($r in $Candidates) { foreach ($l in @(Format-DecisionRecord $r)) { [void]$lines.Add($l) } }
  return ($lines -join "`n")
}

# THE block (rules 1-3, 8): '' for no record; the newest $MaxRecords records in id order; while more than one
# candidate remains and the block is longer than $MaxChars characters, the oldest candidate is dropped; older ids
# are named on one line.
function Format-DecisionsBlock($Records, [int]$MaxRecords = 20, [int]$MaxChars = 6000) {
  $recs = @($Records | Where-Object { $_ -is [System.Collections.IDictionary] })
  if ($recs.Count -eq 0) { return '' }
  # A stable sort by id number (Sort-Object alone is not stable under Windows PowerShell 5.1).
  $keyed = New-Object System.Collections.ArrayList
  for ($i = 0; $i -lt $recs.Count; $i++) {
    [void]$keyed.Add([pscustomobject]@{ N = (Get-DecIdNumber "$(Get-DecF $recs[$i] 'id')"); I = $i })
  }
  $sorted = @($keyed | Sort-Object N, I | ForEach-Object { $recs[$_.I] })
  if ($MaxRecords -lt 1) { $MaxRecords = 1 }
  $cand = @($sorted | Select-Object -Last $MaxRecords)
  $text = Format-DecBlockOf $cand
  while ($cand.Count -gt 1 -and $text.Length -gt $MaxChars) {
    $cand = @($cand | Select-Object -Skip 1)
    $text = Format-DecBlockOf $cand
  }
  return $text
}

# This session's block, rendered from its records (the source of truth); the .md only when they cannot be read.
# '' when there is none.
function Get-DecisionsBlockText([string]$SessionId) {
  $recs = @(Read-DecisionRecords $SessionId)
  if ($recs.Count -gt 0) { return (Format-DecisionsBlock $recs) }
  $md = Get-DecisionsPath $SessionId '.md'
  if ($md -and [IO.File]::Exists($md)) {
    try { return [IO.File]::ReadAllText($md, (New-Object Text.UTF8Encoding $false)).Trim() } catch { }
  }
  return ''
}

# Append one record under a per-session mutex: the next D<n> (one more than the highest id on file), skipped
# when the same toolCallId is already recorded (a harness that reports one call twice), written through to disk
# before this returns, then the .md block re-rendered. @{ Id; Path; Md; Duplicate } or $null.
function Add-DecisionRecord($Record) {
  if (-not ($Record -is [System.Collections.IDictionary])) { return $null }
  $sid = "$($Record.session)"
  $key = Get-DecisionsSessionKey $sid
  if (-not $key) { return $null }
  $dir = Get-DecisionsDir
  if (-not $dir) { return $null }
  $jsonl = Join-Path $dir ($key + '.jsonl')
  $md = Join-Path $dir ($key + '.md')
  $mx = $null; $held = $false
  try {
    [void][IO.Directory]::CreateDirectory($dir)
    try { $mx = New-Object System.Threading.Mutex($false, ('Global\codai-decisions-' + $key)) } catch { $mx = $null }
    if ($mx) {
      try { $held = $mx.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $held = $true } catch { $held = $false }
    }
    $existing = @(Read-DecisionRecords $sid)
    $max = 0
    foreach ($r in $existing) {
      if ($Record.toolCallId -and "$(Get-DecF $r 'toolCallId')" -eq "$($Record.toolCallId)") {
        return @{ Id = "$(Get-DecF $r 'id')"; Path = $jsonl; Md = $md; Duplicate = $true }
      }
      $m = [regex]::Match("$(Get-DecF $r 'id')", '^D(\d+)$')
      if ($m.Success) { $n = [int]$m.Groups[1].Value; if ($n -gt $max) { $max = $n } }
    }
    $Record.id = 'D' + ($max + 1)
    $line = ($Record | ConvertTo-Json -Compress -Depth 8) -replace "[\r\n]+", ' '
    $bytes = (New-Object Text.UTF8Encoding $false).GetBytes($line + "`n")
    $fs = [IO.FileStream]::new($jsonl, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]'Read, Delete', 4096, [IO.FileOptions]::WriteThrough)
    try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
    try {
      $all = @(Read-DecisionRecords $sid)
      $block = Format-DecisionsBlock $all
      if ($block) { [IO.File]::WriteAllText($md, $block + "`n", (New-Object Text.UTF8Encoding $false)) }
    } catch { }
    return @{ Id = "$($Record.id)"; Path = $jsonl; Md = $md; Duplicate = $false }
  } catch {
    Write-DecisionsError 'Add-DecisionRecord' $_.Exception.Message
    return $null
  } finally {
    if ($held) { try { $mx.ReleaseMutex() } catch { } }
    if ($mx) { $mx.Dispose() }
  }
}

# One diagnostic line in <dir>\capture-errors.jsonl (bounded to 1 MB). Never throws.
function Write-DecisionsError([string]$Where, [string]$Message) {
  try {
    $dir = Get-DecisionsDir
    if (-not $dir) { return }
    [void][IO.Directory]::CreateDirectory($dir)
    $f = Join-Path $dir 'capture-errors.jsonl'
    if ([IO.File]::Exists($f) -and (New-Object IO.FileInfo $f).Length -gt 1MB) { return }
    $o = [ordered]@{ ts = [DateTime]::UtcNow.ToString('o'); where = $Where; error = "$Message" }
    [IO.File]::AppendAllText($f, (($o | ConvertTo-Json -Compress) + "`n"), (New-Object Text.UTF8Encoding $false))
  } catch { }
}

# JSON text whose every non-ASCII character is a \uXXXX escape: Windows PowerShell writes stdout in the console's
# OEM code page, which turns Romanian s-comma / t-comma into '?'. An escape survives any code page.
function ConvertTo-DecAsciiJson([string]$Json) {
  return [regex]::Replace($Json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}
