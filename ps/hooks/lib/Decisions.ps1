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

  Record (the agent-core decision_log shape, plus where it came from):
    {"v":1,"id":"D3","ts":"<ISO-8601 UTC>","harness":"vscode|copilot-cli|copilot-app","session":"<id>","cwd":"..",
     "tool":"vscode_askQuestions","toolCallId":"call_..","source":"user",
     "items":[{"header":"..","question":"..","options":[".."],"selected":[".."],"freeText":null,"skipped":false}]}
  toolCallId is the id the transcript uses: VS Code's hook id `call_x__vscode-<n>` loses its `__vscode-<n>` suffix.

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
$script:decJsTried = $false
$script:decJs = $null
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
  $rec.items = @($items)
  return $rec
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

function Get-DecClip([string]$s, [int]$Max) {
  if ($null -eq $s) { return '' }
  $t = ($s -replace '\s+', ' ').Trim()
  if ($t.Length -le $Max) { return $t }
  return $t.Substring(0, $Max) + '...'
}

function Format-DecAnswer($Item) {
  $parts = New-Object System.Collections.ArrayList
  $sel = @(Get-DecStrings (Get-DecF $Item 'selected'))
  if ($sel.Count -gt 0) { [void]$parts.Add((@($sel | ForEach-Object { Get-DecClip $_ 300 }) -join '; ')) }
  $free = Get-DecF $Item 'freeText'
  if ($null -ne $free -and "$free".Trim()) { [void]$parts.Add('free text: "' + (Get-DecClip "$free" 1500) + '"') }
  $text = $parts -join ' | '
  if ([bool](Get-DecF $Item 'skipped') -or -not $text) { $text = (($text + ' (skipped)').Trim()) }
  return $text
}

# One record as block lines: "D3 2027-01-01 04:45Z - <header>: <question>" then "   -> <answer>" per item.
function Format-DecisionRecord($Record) {
  $id = "$(Get-DecF $Record 'id')"
  $when = ''
  try {
    $dto = [DateTimeOffset]::Parse("$(Get-DecF $Record 'ts')", [Globalization.CultureInfo]::InvariantCulture)
    $when = $dto.UtcDateTime.ToString('yyyy-MM-dd HH:mm') + 'Z'
  } catch { $when = '' }
  $lines = New-Object System.Collections.ArrayList
  foreach ($it in @(Get-DecF $Record 'items')) {
    if (-not ($it -is [System.Collections.IDictionary])) { continue }
    $hd = Get-DecClip "$(Get-DecF $it 'header')" 120
    $qs = Get-DecClip "$(Get-DecF $it 'question')" 300
    $what = $hd
    if ($hd -and $qs) { $what = "${hd}: $qs" } elseif ($qs) { $what = $qs }
    $head = ("$id $when".Trim() + ' - ' + $what).TrimEnd(' ', '-')
    [void]$lines.Add($head)
    [void]$lines.Add('   -> ' + (Format-DecAnswer $it))
  }
  return ($lines -join "`n")
}

# The block the resume paths inject: newest last, at most $MaxRecords records and $MaxChars characters; older
# records collapse into one line that points at the log. '' when there is nothing.
function Format-DecisionsBlock($Records, [int]$MaxRecords = 20, [int]$MaxChars = 6000, [string]$LogPath = '') {
  $recs = @($Records | Where-Object { $_ -is [System.Collections.IDictionary] })
  if ($recs.Count -eq 0) { return '' }
  $where = ''
  if ($LogPath) { $where = "; log: $LogPath" }
  $header = "Decisions the user made in this chat (binding; recorded the moment each was answered$where):"
  $kept = New-Object System.Collections.ArrayList
  $used = $header.Length
  for ($i = $recs.Count - 1; $i -ge 0; $i--) {
    if ($kept.Count -ge $MaxRecords) { break }
    $txt = Format-DecisionRecord $recs[$i]
    if (-not $txt) { continue }
    if ($kept.Count -gt 0 -and ($used + $txt.Length + 1) -gt $MaxChars) { break }
    if ($kept.Count -eq 0 -and $txt.Length -gt $MaxChars) { $txt = $txt.Substring(0, [Math]::Max(0, $MaxChars - $header.Length - 20)) + '...' }
    [void]$kept.Add(@{ Index = $i; Text = $txt })
    $used += $txt.Length + 1
  }
  $kept.Reverse()
  $out = New-Object System.Collections.ArrayList
  [void]$out.Add($header)
  $oldest = $recs.Count
  if ($kept.Count -gt 0) { $oldest = $kept[0].Index }
  if ($oldest -gt 0) {
    $first = "$(Get-DecF $recs[0] 'id')"
    $last = "$(Get-DecF $recs[$oldest - 1] 'id')"
    $span = $first
    if ($last -and $last -ne $first) { $span = "$first-$last" }
    [void]$out.Add("$span`: older decisions of this chat, see the log")
  }
  foreach ($k in $kept) { [void]$out.Add($k.Text) }
  return ($out -join "`n")
}

# This session's block: the rendered .md when present, else rendered from the records. '' when none.
function Get-DecisionsBlockText([string]$SessionId) {
  $md = Get-DecisionsPath $SessionId '.md'
  if ($md -and [IO.File]::Exists($md)) {
    try {
      $t = [IO.File]::ReadAllText($md, (New-Object Text.UTF8Encoding $false)).Trim()
      if ($t) { return $t }
    } catch { }
  }
  $recs = @(Read-DecisionRecords $SessionId)
  if ($recs.Count -eq 0) { return '' }
  return (Format-DecisionsBlock $recs 20 6000 (Get-DecisionsPath $SessionId '.jsonl'))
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
      $block = Format-DecisionsBlock $all 20 6000 $jsonl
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
