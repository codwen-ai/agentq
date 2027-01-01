<#
.SYNOPSIS
  UserPromptSubmit: when VS Code lost this chat's PREVIOUS turn (the extension host crashed or restarted
  while the turn was running), put back what that turn did -- rebuilt from the chat's own transcript -- so
  a short "continua" / "Try Again" resumes the work instead of starting it over.

.DESCRIPTION
  Why (owner report, 2026-12-31): when the extension host dies, every running chat stops with no Try Again
  button, and typing "@agent Try Again" made the agent restart the task from scratch. Measured the same
  day on this machine: 3 extension-host crashes in 4 days (exit 134 twice, -36861 once) cut 11 requests,
  9 of them in one window at 06:14:14.

  The mechanism, read out of the shipped Copilot extension (0.80) and VERIFIED on those 11 requests:
    - Copilot keeps the tool-call rounds of a turn in that turn's result `metadata` (toolCallRounds,
      toolCallResults, renderedUserMessage) and rebuilds the next request's history from it.
    - A turn the extension host never finished has NO metadata: VS Code itself closes the request with
      result {"errorDetails":{"message":"Canceled"}}. All 11 cut requests carry exactly that signature,
      each within 2 s of a crash in main.log; Copilot's own "Try Again" (a transport error) and a normal
      end keep their metadata (106 of 106).
    - So the next request sees only the text the turn streamed. The tool calls are gone.
    - The chat's transcript (GitHub.copilot-chat\transcripts\<session>.jsonl, flushed before every hook)
      still has every user.message, assistant.message (text, reasoning, toolRequests) and
      tool.execution_start/complete of the lost turn. It does NOT store tool results; the chat store
      (workspaceStorage\<ws>\chatSessions\<session>.jsonl) keeps the terminal output of finished commands.

  What this hook does, on ANY prompt (not only "continue": the lost history matters whatever the user types):
    0. A SUBAGENT's first prompt fires this event too, under the PARENT chat's session_id and transcript
       (measured in Hooks.log, 2026-12-31). When the prompt is the `prompt` argument of a tool call the main
       loop started, it is a subagent of a RUNNING turn -> silent, before anything is read but the tail.
    1. FAST PATH: the transcript tail. When the previous turn ended normally (its last assistant.message had
       no toolRequests and its turn_end follows), exit silently. This is the common case and costs one
       small tail read.
    2. Verdict from the chat store: the LAST `requests/<n>/result` op. With `metadata` the history is
       intact (a user Stop, a tool-call limit, a stop hook, a transport error) -> silent. Without it the
       turn was lost. No chat store (format change, missing file) -> fall back to the transcript alone.
    3. The lost turn(s): the transcript segment between the previous main user.message and the current one
       (Copilot logs the current prompt before it runs this hook). Subagent prompts are user.message lines
       too; they are told apart by matching the `prompt` argument of the tool call that started them, and
       everything a subagent does is left out -- only its launch and its outcome are reported.
       Up to 3 consecutive lost turns are included (a crash during the resumed turn loses the injected
       context too).
    4. Inject ONE bounded additionalContext: the request, every round's text and tool calls (arguments
       compacted) with their outcome -- ok / FAILED / INTERRUPTED (running when the turn died) / NOT RUN
       (requested, never started) --, the subagents launched, the output tail of the last terminal
       commands, the last reasoning, and what to do next.
    5. (2027-01-01, owner report) Under each askQuestions step, the answers the user gave: the transcript
       logs that call as `success:true` and nothing else, so a crash right after his answer rebuilt the
       questions without the decisions. capture-decisions.ps1 wrote them to this chat's decision log
       (lib\Decisions.ps1) before the model saw them; they are matched here by toolCallId.

  Silent (exit 0, no output) in every other case and on every error: empty or malformed stdin, another
  event, no transcript, an intact previous turn, a subagent's prompt, a run over -BudgetMs. A recovery hook
  that injects into an intact turn is worse than none. Bounded to AGENTQ_RECOVER_MAX_CHARS characters
  (default 24000): additionalContext is re-sent and billed with every later model call of the turn.

  How it runs: user-prompt-resume.ps1 - the UserPromptSubmit hook codai-hooks.json already registers -
  calls this script IN ITS OWN PROCESS on every prompt (`& user-prompt-recover.ps1 -Payload <stdin json>
  -BudgetMs <ms left>`) and puts this answer first in the one answer it gives. That costs no second
  powershell.exe per prompt (a process start is 0.4-5 s on this machine under load, paid on EVERY prompt,
  where the fast path below is one tail read) and no change to the protected registration. Over -BudgetMs
  this script stops and stays silent: the registered hook is killed at its timeout, and a killed hook loses
  the resume note too. Run on its own (no parameters) it reads the payload from stdin, so registering it
  as its own `userPromptSubmitted` entry also works - never both, or the turn is injected twice.

  PowerShell 5.1 compatible (VS Code invokes hooks as powershell.exe): no ternary, no `??`, and no
  [CmdletBinding()] (see README round 16). Source is ASCII only.
#>
param([string]$Payload = '', [int]$BudgetMs = 0)
$ErrorActionPreference = 'SilentlyContinue'

$hookSw = [Diagnostics.Stopwatch]::StartNew()
# The caller's time budget (0 = none). Checked between phases and inside the long loops; once it trips, the
# hook stops and says nothing - a recovery it could not finish is never guessed.
$script:overBudget = $false
function Test-OverBudget {
  if ($BudgetMs -le 0) { return $false }
  if ($hookSw.ElapsedMilliseconds -gt $BudgetMs) { $script:overBudget = $true }
  return $script:overBudget
}
function Stop-IfOverBudget {
  if (Test-OverBudget) { $script:stageKind = 'recover-timeout'; exit 0 }
}
$hookStartMs = $null
# The spawn tax, only when this script IS the process VS Code started: run in-process by the resume hook, the
# process age is that hook's, and a number that is not this call's is left null rather than recorded.
if (-not $Payload) {
  try {
    $age = [math]::Round(([DateTime]::Now - [Diagnostics.Process]::GetCurrentProcess().StartTime).TotalMilliseconds)
    if ($age -ge 0 -and $age -lt 300000) { $hookStartMs = $age }
  } catch { }
}
$script:stageSid = ''
$script:stageKind = 'recover'
# Same sibling file and format as user-prompt-resume.ps1 (stage-yyyyMMdd.jsonl, never cost-*.jsonl).
function Write-HookStageCost {
  if ($env:AGENTQ_NO_HOOK_COST -eq '1') { return }
  try {
    $coord = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
    $dir = Join-Path $coord 'hooks'
    [void][IO.Directory]::CreateDirectory($dir)
    $now = [DateTime]::UtcNow
    $start = if ($null -ne $hookStartMs) { "$hookStartMs" } else { 'null' }
    $line = '{{"ts":"{0}","kind":"{1}","ms":{2},"startMs":{3},"session":"{4}"}}' -f $now.ToString('o'), $script:stageKind, [long]$hookSw.ElapsedMilliseconds, $start, $script:stageSid
    $file = Join-Path $dir ("stage-{0}.jsonl" -f $now.ToString('yyyyMMdd'))
    $enc = New-Object Text.UTF8Encoding $false
    for ($try = 0; $try -lt 3; $try++) {
      try { [IO.File]::AppendAllText($file, $line + "`n", $enc); break } catch { Start-Sleep -Milliseconds 15 }
    }
  } catch { }
}

# --- JSON: JavaScriptSerializer on Windows PowerShell 5.1 (dictionaries, no PSObject cost, no 2 MB cap);
# ConvertFrom-Json -AsHashtable when the hook is run by pwsh 7 (tests, hand runs). Both give IDictionary.
$script:js = $null
try {
  Add-Type -AssemblyName System.Web.Extensions
  $script:js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
  $script:js.MaxJsonLength = [int]::MaxValue
  $script:js.RecursionLimit = 1024
} catch { $script:js = $null }

function ConvertFrom-JsonLine([string]$line) {
  if (-not $line) { return $null }
  try {
    if ($script:js) { return $script:js.DeserializeObject($line) }
    return ($line | ConvertFrom-Json -AsHashtable)
  } catch { return $null }
}
function ConvertTo-JsonText($value) {
  try {
    if ($script:js) { return $script:js.Serialize($value) }
    return ($value | ConvertTo-Json -Compress -Depth 8)
  } catch { return "$value" }
}
# The hook's answer as pure-ASCII JSON: Windows PowerShell encodes stdout with the console's OEM code page
# (measured 2026-12-31, spawned by Node as VS Code does: a-breve -> 'a', i-circumflex -> 0x8C, s/t-comma
# -> '?'), so every non-ASCII character leaves as a \uXXXX escape, which no code page can damage.
function ConvertTo-AsciiJson([string]$json) {
  return [regex]::Replace($json, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}
# A clip at N characters can split a surrogate pair, and the model API rejects a lone surrogate (400).
function Remove-LoneSurrogates([string]$s) {
  return [regex]::Replace($s, '[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]', '')
}
function Get-F($d, [string]$k) {
  if ($null -eq $d) { return $null }
  if (-not ($d -is [System.Collections.IDictionary])) { return $null }
  # Dictionary<string,object> (JavaScriptSerializer) has no callable Contains() in PowerShell 5.1 - it is an
  # explicit interface member - so ask ContainsKey first and the IDictionary interface only as a fallback.
  try { if ($d.ContainsKey($k)) { return $d[$k] } else { return $null } } catch { }
  try { if (([System.Collections.IDictionary]$d).Contains($k)) { return $d[$k] } } catch { }
  return $null
}

function Get-Clipped([string]$s, [int]$max) {
  if ($null -eq $s) { return '' }
  $t = ($s -replace '\s+', ' ').Trim()
  if ($t.Length -le $max) { return $t }
  return $t.Substring(0, $max) + "...(+$($t.Length - $max) chars)"
}
# The LAST $max characters (a command's output tail is where its verdict is).
function Get-Tail([string]$s, [int]$max) {
  if ($null -eq $s) { return '' }
  $t = ($s -replace '(\r?\n)+', ' | ').Trim()
  if ($t.Length -le $max) { return $t }
  return '...' + $t.Substring($t.Length - $max)
}

# A tool call's arguments as compact JSON-ish text: long strings cut to a head, nested values serialised
# and cut. A file path or a command stays readable; a 40 KB file body does not ride along.
function Format-Args($a) {
  if ($null -eq $a) { return '' }
  if ($a -is [string]) { return (Get-Clipped $a 300) }
  if (-not ($a -is [System.Collections.IDictionary])) { return (Get-Clipped (ConvertTo-JsonText $a) 300) }
  $parts = New-Object System.Collections.ArrayList
  foreach ($k in @($a.Keys)) {
    $v = $a[$k]
    if ($null -eq $v) { continue }
    $txt = ''
    if ($v -is [string]) { $txt = '"' + (Get-Clipped $v 140) + '"' }
    elseif ($v -is [bool]) { $txt = "$v".ToLowerInvariant() }
    elseif ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) { $txt = "$v" }
    else { $txt = Get-Clipped (ConvertTo-JsonText $v) 140 }
    [void]$parts.Add("$k=$txt")
  }
  return (Get-Clipped ($parts -join ', ') 420)
}

function Get-LocalClock([string]$ts) {
  if (-not $ts) { return '' }
  try { return ([DateTimeOffset]::Parse($ts, [Globalization.CultureInfo]::InvariantCulture)).ToLocalTime().ToString('HH:mm:ss') } catch { return '' }
}

# Read the last $bytes of a file as UTF-8 text, whole lines only (the first, cut line is dropped).
function Read-TailLines([string]$path, [int]$bytes) {
  $fs = $null
  try {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $len = $fs.Length
    $start = [long][Math]::Max(0, $len - $bytes)
    [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] ([int]($len - $start))
    $read = 0
    while ($read -lt $buf.Length) {
      $n = $fs.Read($buf, $read, $buf.Length - $read)
      if ($n -le 0) { break }
      $read += $n
    }
    $text = [Text.Encoding]::UTF8.GetString($buf, 0, $read)
    $lines = @($text -split "`r?`n")
    if ($start -gt 0 -and $lines.Count -gt 0) { $lines = @($lines | Select-Object -Skip 1) }
    return ,@($lines | Where-Object { $_ })
  } catch { return ,@() } finally { if ($fs) { $fs.Dispose() } }
}

function Read-AllLinesShared([string]$path) {
  $fs = $null; $sr = $null
  try {
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
    $list = New-Object System.Collections.Generic.List[string]
    while ($null -ne ($l = $sr.ReadLine())) {
      if ($l) { $list.Add($l) }
      if (($list.Count -band 1023) -eq 1023 -and (Test-OverBudget)) { break }
    }
    return ,$list.ToArray()
  } catch { return ,@() } finally { if ($sr) { $sr.Dispose() } elseif ($fs) { $fs.Dispose() } }
}

function Get-EventType([string]$line) {
  if ($line -match '^\{"type":"([^"]+)"') { return $Matches[1] }
  $o = ConvertFrom-JsonLine $line
  return "$(Get-F $o 'type')"
}

# A prompt's comparison key: whitespace runs folded, trimmed, the first 200 characters.
function Get-PromptKey([string]$s) {
  if (-not $s) { return '' }
  $t = ($s -replace '\s+', ' ').Trim()
  if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
  return $t
}

# $true when $key is the prompt of a SUBAGENT the main loop started: the `prompt` argument of a
# tool.execution_start in $lines[$from..]. Measured 2026-12-31 in Hooks.log: a subagent's first prompt fires
# UserPromptSubmit too, with the PARENT chat's session_id and transcript_path, while the parent's own request
# has no result yet - so after a lost turn the chat store still says 'lost', and without this check the
# parent's lost turn would be injected into every subagent of the resumed turn.
function Test-SubagentPrompt([string[]]$lines, [int]$from, [string]$key) {
  if (-not $key -or $key.Length -lt 20) { return $false }
  for ($i = $lines.Count - 1; $i -ge $from; $i--) {
    $l = $lines[$i]
    if (-not $l.StartsWith('{"type":"tool.execution_start"') -or -not $l.Contains('"prompt":"')) { continue }
    $o = ConvertFrom-JsonLine $l
    $a = Get-PromptKey "$(Get-F (Get-F (Get-F $o 'data') 'arguments') 'prompt')"
    $k = [Math]::Min($a.Length, $key.Length)
    if ($k -ge 20 -and $a.Substring(0, $k) -eq $key.Substring(0, $k)) { return $true }
  }
  return $false
}

# FAST PATH. $true when the transcript tail proves the previous turn ENDED NORMALLY: walking back from the
# end over the current prompt (a user.message with nothing after it), the last events are the main loop's
# final assistant.message with an empty toolRequests and its turn_end.
function Test-PreviousTurnEndedNormally([string[]]$tail) {
  if ($tail.Count -eq 0) { return $false }
  $i = $tail.Count - 1
  if ((Get-EventType $tail[$i]) -eq 'user.message') { $i-- }
  if ($i -lt 1) { return $false }
  if ((Get-EventType $tail[$i]) -ne 'assistant.turn_end') { return $false }
  $msg = ConvertFrom-JsonLine $tail[$i - 1]
  if ("$(Get-F $msg 'type')" -ne 'assistant.message') { return $false }
  $reqs = @(Get-F (Get-F $msg 'data') 'toolRequests')
  return (@($reqs | Where-Object { $null -ne $_ }).Count -eq 0)
}

# The chat store, read for what this hook needs and nothing more (a store can be 70 MB, its compacted
# kind:0 snapshot alone 64 MB): per request index, the verdict of its result op and its completion time
# (both small kind:1 ops), and the response lines that carry terminal output for the newest requests -
# kept raw and searched by toolCallId later, never parsed whole.
#   verdict 'intact' : the result has metadata (normal end, user Stop, tool-call limit, Copilot's Try Again)
#   verdict 'lost'   : no metadata and errorDetails "Canceled" - VS Code closed the request, Copilot never
#                      finished it (the exact signature of all 11 crash-cut requests of 2026-12-28..31)
#   verdict 'other'  : no metadata for another reason (no verdict: the caller falls back on the transcript)
function Read-ChatStore([string]$chatStore) {
  $res = @{ Found = $false; Last = $null; ByIndex = @{}; TermLines = (New-Object System.Collections.ArrayList) }
  if (-not $chatStore -or -not [IO.File]::Exists($chatStore)) { return $res }
  $res.Found = $true
  $opRx = [regex]'^\{"kind":1,"k":\["requests",(\d+),"(result|modelState)"\],"v":'
  $respRx = [regex]'^\{"kind":[12],"k":\["requests",(\d+),"response"'
  $doneRx = [regex]'"completedAt":(\d{10,})'
  $term = @{}
  $fs = $null; $sr = $null
  $lineNo = 0
  try {
    $fs = [IO.File]::Open($chatStore, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
    $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
    while ($null -ne ($l = $sr.ReadLine())) {
      $lineNo++
      if (($lineNo -band 15) -eq 0 -and (Test-OverBudget)) { break }
      if ($l.StartsWith('{"kind":1,"k":["requests",')) {
        $m = $opRx.Match($l)
        if ($m.Success) {
          $n = [int]$m.Groups[1].Value
          if (-not $res.ByIndex.ContainsKey($n)) { $res.ByIndex[$n] = @{ Index = $n; Verdict = ''; DoneMs = [long]0 } }
          $e = $res.ByIndex[$n]
          if ($m.Groups[2].Value -eq 'result') {
            if ($l.Contains('"metadata":')) { $e.Verdict = 'intact' }
            elseif ($l.Contains('"message":"Canceled"')) { $e.Verdict = 'lost' }
            else { $e.Verdict = 'other' }
            $res.Last = $e
          } else {
            $d = $doneRx.Match($l)
            if ($d.Success) { $e.DoneMs = [long]$d.Groups[1].Value }
          }
          continue
        }
      }
      if ($l.Contains('"terminalCommandOutput"')) {
        $m2 = $respRx.Match($l)
        if ($m2.Success) {
          $n = [int]$m2.Groups[1].Value
          if (-not $term.ContainsKey($n)) { $term[$n] = New-Object System.Collections.ArrayList }
          [void]$term[$n].Add($l)
          foreach ($k in @($term.Keys)) { if ($k -lt $n - 3) { $term.Remove($k) } }
        }
      }
    }
  } catch { } finally { if ($sr) { $sr.Dispose() } elseif ($fs) { $fs.Dispose() } }
  foreach ($k in @($term.Keys | Sort-Object)) { foreach ($l in $term[$k]) { [void]$res.TermLines.Add($l) } }
  return $res
}

# The end of a JSON string value that starts at $from (just after its opening quote): the index of its
# closing quote, or -1. A quote preceded by an odd run of backslashes is escaped.
function Find-JsonStringEnd([string]$s, [int]$from) {
  $p = $from
  while ($p -lt $s.Length) {
    $q = $s.IndexOf('"', $p)
    if ($q -lt 0) { return -1 }
    $b = 0; $r = $q - 1
    while ($r -ge $from -and $s[$r] -eq '\') { $b++; $r-- }
    if (($b % 2) -eq 0) { return $q }
    $p = $q + 1
  }
  return -1
}

# The terminal output the chat store kept for one tool call: @{ text; exit } (tail only) or $null.
function Find-TerminalOutput($store, [string]$id) {
  if (-not $id -or -not $store -or $store.TermLines.Count -eq 0) { return $null }
  $needle = '"toolCallId":"' + $id
  $marker = '"terminalCommandOutput":{"text":"'
  for ($i = $store.TermLines.Count - 1; $i -ge 0; $i--) {
    $l = [string]$store.TermLines[$i]
    $p = $l.LastIndexOf($needle)
    if ($p -lt 0) { continue }
    $partStart = $l.LastIndexOf('"kind":"toolInvocationSerialized"', $p)
    $q = $l.LastIndexOf($marker, $p)
    if ($q -lt 0 -or $q -lt $partStart) { continue }
    $start = $q + $marker.Length
    $end = Find-JsonStringEnd $l $start
    if ($end -lt 0) { continue }
    # Only the tail is shown: decode the last 6000 escaped characters, cut at an unescaped space.
    $from = $start
    if ($end - $start -gt 6000) {
      $from = $l.IndexOf(' ', $end - 6000)
      if ($from -lt 0 -or $from -ge $end) { $from = $end - 6000 }
    }
    $text = ConvertFrom-JsonLine ('"' + $l.Substring($from, $end - $from) + '"')
    if (-not ($text -is [string])) { $text = $l.Substring($from, $end - $from) }
    $exit = $null
    $span = $l.Substring([Math]::Max(0, $partStart), $p - [Math]::Max(0, $partStart))
    $em = [regex]::Match($span, '"exitCode":(-?\d+)')
    if ($em.Success) { $exit = [int]$em.Groups[1].Value }
    return @{ text = $text; exit = $exit }
  }
  return $null
}

function ConvertTo-EpochMs([string]$ts) {
  if (-not $ts) { return [long]0 }
  try { return [DateTimeOffset]::Parse($ts, [Globalization.CultureInfo]::InvariantCulture).ToUnixTimeMilliseconds() } catch { return [long]0 }
}
function Get-LineTimestamp([string]$line) {
  $i = $line.LastIndexOf('"timestamp":"')
  if ($i -lt 0) { return '' }
  $j = $line.IndexOf('"', $i + 13)
  if ($j -lt 0) { return '' }
  return $line.Substring($i + 13, $j - $i - 13)
}

# The MAIN user.message boundaries of the transcript. A user.message whose text starts like the `prompt`
# argument of a tool call started before it is a SUBAGENT's prompt, not a user turn. Compared on the raw
# (JSON-escaped) text, which both lines carry from the same JSON.stringify - no line is parsed here.
function Get-MainMessages([string[]]$lines) {
  $mains = New-Object System.Collections.ArrayList
  $pending = New-Object System.Collections.ArrayList
  $promptRx = [regex]'"prompt":"((?:[^"\\]|\\.){1,120})'
  $contentRx = [regex]'^\{"type":"user\.message","data":\{"content":"((?:[^"\\]|\\.){0,120})'
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if (($i -band 1023) -eq 1023 -and (Test-OverBudget)) { break }
    $l = $lines[$i]
    if ($l.StartsWith('{"type":"tool.execution_start"')) {
      $m = $promptRx.Match($l)
      if ($m.Success) {
        [void]$pending.Add($m.Groups[1].Value)
        if ($pending.Count -gt 64) { $pending.RemoveAt(0) }
      }
      continue
    }
    if (-not $l.StartsWith('{"type":"user.message"')) { continue }
    $raw = ''
    $m = $contentRx.Match($l)
    if ($m.Success) { $raw = $m.Groups[1].Value }
    $isSub = $false
    if ($raw.Length -ge 8) {
      for ($j = $pending.Count - 1; $j -ge 0; $j--) {
        $pj = [string]$pending[$j]
        $k = [Math]::Min($pj.Length, $raw.Length)
        if ($k -ge 8 -and $pj.Substring(0, $k) -eq $raw.Substring(0, $k)) { $isSub = $true; $pending.RemoveAt($j); break }
      }
    }
    if (-not $isSub) { [void]$mains.Add(@{ Index = $i; Ts = (Get-LineTimestamp $l) }) }
  }
  return ,$mains
}

function Get-MessageContent([string]$line) {
  $o = ConvertFrom-JsonLine $line
  return "$(Get-F (Get-F $o 'data') 'content')"
}

function Test-SubagentCall($call) {
  if ($call.isSub) { return $true }
  return ("$($call.name)" -match '(?i)subagent')
}

# One turn of the main loop, rebuilt from the events between two main user.messages. Events are told
# apart by a regex on the line head (the transcript writer's fixed key order); only the main loop's
# assistant.message lines are parsed. While a subagent the main loop started is running, the main loop is
# blocked in that tool call, so every event not owned by a main tool call belongs to a subagent.
function Read-Segment([string[]]$lines, [int]$from, [int]$to) {
  $seg = @{ Rounds = (New-Object System.Collections.ArrayList); Cut = $false; LastTs = ''; Reasoning = ''; SubEvents = 0; Count = 0 }
  $callById = @{}
  $openSub = @{}
  $openTurns = 0
  $lastMain = $null
  $typeRx = [regex]'^\{"type":"([a-z_.]+)"'
  $idRx = [regex]'^\{"type":"tool\.execution_(?:start|complete)","data":\{"toolCallId":"([^"]+)"'
  $okRx = [regex]'"success":(true|false)'
  for ($i = $from; $i -le $to; $i++) {
    if ((($i - $from) -band 255) -eq 255 -and (Test-OverBudget)) { break }
    $l = $lines[$i]
    $tm = $typeRx.Match($l)
    if (-not $tm.Success) { continue }
    $seg.Count++
    $type = $tm.Groups[1].Value
    $inSub = ($openSub.Count -gt 0)
    switch ($type) {
      'assistant.turn_start' { if (-not $inSub) { $openTurns++ } else { $seg.SubEvents++ } }
      'assistant.turn_end' { if (-not $inSub) { if ($openTurns -gt 0) { $openTurns-- } } else { $seg.SubEvents++ } }
      'assistant.message' {
        if ($inSub) { $seg.SubEvents++; break }
        $o = ConvertFrom-JsonLine $l
        $data = Get-F $o 'data'
        $round = @{ ts = "$(Get-F $o 'timestamp')"; content = "$(Get-F $data 'content')"; calls = (New-Object System.Collections.ArrayList) }
        $rt = Get-F $data 'reasoningText'
        if ($rt) { $seg.Reasoning = "$rt" }
        foreach ($tr in @(Get-F $data 'toolRequests')) {
          if ($null -eq $tr) { continue }
          $id = "$(Get-F $tr 'toolCallId')"
          $call = @{ id = $id; name = "$(Get-F $tr 'name')"; args = (Get-F $tr 'arguments'); state = 'NOT RUN'; isSub = $false }
          if ($call.args -is [string]) {
            $parsed = ConvertFrom-JsonLine ([string]$call.args)
            if ($parsed -is [System.Collections.IDictionary]) { $call.args = $parsed }
          }
          [void]$round.calls.Add($call)
          if ($id) { $callById[$id] = $call }
        }
        [void]$seg.Rounds.Add($round)
        $lastMain = $round
      }
      'tool.execution_start' {
        $im = $idRx.Match($l)
        $id = ''
        if ($im.Success) { $id = $im.Groups[1].Value }
        if ($id -and $callById.ContainsKey($id)) {
          $call = $callById[$id]
          $call.state = 'INTERRUPTED'
          if (Test-SubagentCall $call) { $openSub[$id] = $true }
        } elseif (-not $inSub -and $id) {
          # A main tool start with no logged request: keep it, in a round of its own.
          $o = ConvertFrom-JsonLine $l
          $data = Get-F $o 'data'
          $call = @{ id = $id; name = "$(Get-F $data 'toolName')"; args = (Get-F $data 'arguments'); state = 'INTERRUPTED'; isSub = $false }
          $orphan = @{ ts = "$(Get-F $o 'timestamp')"; content = ''; calls = (New-Object System.Collections.ArrayList) }
          [void]$orphan.calls.Add($call)
          [void]$seg.Rounds.Add($orphan)
          $callById[$id] = $call
          if (Test-SubagentCall $call) { $openSub[$id] = $true }
        } else { $seg.SubEvents++ }
      }
      'tool.execution_complete' {
        $im = $idRx.Match($l)
        $id = ''
        if ($im.Success) { $id = $im.Groups[1].Value }
        if ($id -and $callById.ContainsKey($id)) {
          $okm = $okRx.Match($l)
          if ($okm.Success -and $okm.Groups[1].Value -eq 'false') { $callById[$id].state = 'FAILED' } else { $callById[$id].state = 'ok' }
          if ($openSub.ContainsKey($id)) { $openSub.Remove($id) }
        } else { $seg.SubEvents++ }
      }
      'user.message' {
        # A subagent's prompt. When the main call that launched it has no "subagent" in its name, find
        # it by its prompt argument, so the subagent's own events stop counting as the main loop's.
        $seg.SubEvents++
        $candidates = @($callById.Values | Where-Object { $_.state -eq 'INTERRUPTED' -and -not $openSub.ContainsKey($_.id) -and (Get-F $_.args 'prompt') })
        if ($candidates.Count -gt 0) {
          $content = ((Get-MessageContent $l) -replace '\s+', ' ').Trim()
          foreach ($call in $candidates) {
            $pr = ("$(Get-F $call.args 'prompt')" -replace '\s+', ' ').Trim()
            $k = [Math]::Min(160, [Math]::Min($pr.Length, $content.Length))
            if ($k -gt 0 -and $pr.Substring(0, $k) -eq $content.Substring(0, $k)) { $call.isSub = $true; $openSub[$call.id] = $true; break }
          }
        }
      }
      default { }
    }
  }
  if ($to -ge $from -and $to -lt $lines.Count) { $seg.LastTs = Get-LineTimestamp $lines[$to] }
  $seg.Cut = ($openTurns -gt 0) -or ($openSub.Count -gt 0)
  foreach ($r in $seg.Rounds) { foreach ($c in $r.calls) { if ($c.state -ne 'ok' -and $c.state -ne 'FAILED') { $seg.Cut = $true } } }
  if ($lastMain -and @($lastMain.calls).Count -gt 0) { $seg.Cut = $true }
  return $seg
}

function Format-Segment($seg, [string]$request, $store, [int]$budget) {
  $head = "Request of that turn: `"$(Get-Clipped $request 700)`""
  $tail = ''
  if ($seg.Reasoning) { $tail = "Your last reasoning before the stop: `"$(Get-Tail $seg.Reasoning 900)`"" }
  $budget = [Math]::Max(1200, $budget - $head.Length - $tail.Length - 200)
  # Newest rounds first until the budget is spent, then reversed: the end of a cut turn matters most.
  $blocks = New-Object System.Collections.ArrayList
  $used = 0
  $termShown = 0
  $rounds = @($seg.Rounds)
  $skipped = 0
  $skippedCalls = @{}
  for ($r = $rounds.Count - 1; $r -ge 0; $r--) {
    $round = $rounds[$r]
    $lines = New-Object System.Collections.ArrayList
    $clock = Get-LocalClock $round.ts
    $said = Get-Clipped $round.content 600
    $first = "$($r + 1). $clock"
    if ($said) { [void]$lines.Add("$first said: `"$said`"") } else { [void]$lines.Add($first) }
    foreach ($c in @($round.calls)) {
      $what = "$($c.name) $(Format-Args $c.args)".Trim()
      $state = $c.state
      if ($state -eq 'INTERRUPTED') { $state = 'INTERRUPTED (was running when the turn died)' }
      if ($state -eq 'NOT RUN') { $state = 'NOT RUN (requested, never started)' }
      if (Test-SubagentCall $c) { $what = "subagent $what" }
      [void]$lines.Add("   $what -> $state")
      # 2027-01-01: the answers to an askQuestions round are NOT in the transcript (it logs success:true only);
      # capture-decisions.ps1 wrote them to this chat's decision log when the user answered.
      if ($script:decByCall.Count -gt 0 -and $script:decByCall.ContainsKey("$($c.id)")) {
        $dec = $script:decByCall["$($c.id)"]
        $answerParts = New-Object System.Collections.ArrayList
        foreach ($it in @(Get-DecF $dec 'items')) {
          $hd = "$(Get-DecF $it 'header')"
          if ($hd) { [void]$answerParts.Add("${hd}: $(Format-DecAnswer $it)") } else { [void]$answerParts.Add((Format-DecAnswer $it)) }
        }
        [void]$lines.Add("      the user answered (decision $(Get-DecF $dec 'id')): $(Get-Clipped ($answerParts -join ' | ') 1500)")
      }
      if ($termShown -lt 3 -and $c.state -ne 'NOT RUN' -and "$($c.name)" -match '(?i)terminal') {
        $t = Find-TerminalOutput $store $c.id
        if ($t -and $t.text) {
          $ex = ''
          if ($null -ne $t.exit) { $ex = " (exit $($t.exit))" }
          [void]$lines.Add("      output tail$($ex): $(Get-Tail $t.text 500)")
          $termShown++
        }
      }
    }
    $block = $lines -join "`n"
    if ($used + $block.Length -gt $budget -and $blocks.Count -gt 0) {
      $skipped = $r + 1
      for ($q = $r; $q -ge 0; $q--) { foreach ($c in @($rounds[$q].calls)) { $skippedCalls[$c.name] = 1 + [int]$skippedCalls[$c.name] } }
      break
    }
    [void]$blocks.Add($block)
    $used += $block.Length + 1
  }
  $blocks.Reverse()
  $out = New-Object System.Collections.ArrayList
  [void]$out.Add($head)
  if ($skipped -gt 0) {
    $names = @($skippedCalls.Keys | Sort-Object { -[int]$skippedCalls[$_] } | Select-Object -First 8 | ForEach-Object { "$_ x$($skippedCalls[$_])" })
    [void]$out.Add("(rounds 1-$skipped are summarised to fit: $($names -join ', '))")
  }
  foreach ($b in $blocks) { [void]$out.Add($b) }
  if ($tail) { [void]$out.Add($tail) }
  return ($out -join "`n")
}

# The verdict of the request that ran in a transcript segment: the request whose completion time falls
# between the segment's first event and the next main prompt. 2 s of slack each side absorbs the two
# writers' clocks, but a completion INSIDE the window always beats one in the slack: a request that died
# within 2 s of the next prompt (a crash right after a Try Again) belongs to the NEXT segment. '' = no match.
function Get-SegmentVerdict($store, [long]$fromMs, [long]$toMs) {
  if (-not $store -or $fromMs -le 0 -or $toMs -le 0) { return '' }
  $best = $null
  $bestGap = [long]::MaxValue
  foreach ($e in @($store.ByIndex.Values)) {
    if (-not $e.Verdict -or $e.DoneMs -le 0) { continue }
    $gap = [long]0
    if ($e.DoneMs -lt $fromMs) { $gap = $fromMs - $e.DoneMs } elseif ($e.DoneMs -gt $toMs) { $gap = $e.DoneMs - $toMs }
    if ($gap -gt 2000) { continue }
    if ($gap -lt $bestGap -or ($gap -eq $bestGap -and $e.DoneMs -gt $best.DoneMs)) { $best = $e; $bestGap = $gap }
  }
  if ($null -eq $best) { return '' }
  return $best.Verdict
}

# The owner's fleet-stop latch (lib\FleetStop.ps1: <agentq home>\fleet-stop.json, armed unless `armed` is
# false). While it is in force, the resume hook's fleet notice tells this same chat to stop on this very prompt, so
# the rebuilt turn must not say "continue". Read here directly: that module parsed with -AsHashtable, which
# Windows PowerShell 5.1 - the engine VS Code runs hooks with - does not have. Unreadable = armed.
function Test-FleetStopArmed {
  try {
    $coord = $env:AGENTQ_HOME
    if (-not $coord) {
      $h = $env:USERPROFILE
      if (-not $h) { $h = $HOME }
      $coord = Join-Path $h '.codai\coord'
    }
    $f = Join-Path $coord 'fleet-stop.json'
    if (-not [IO.File]::Exists($f)) { return $false }
    $j = ConvertFrom-JsonLine ([IO.File]::ReadAllText($f))
    if (-not ($j -is [System.Collections.IDictionary])) { return $true }
    $armed = Get-F $j 'armed'
    if ($null -ne $armed -and -not [bool]$armed) { return $false }
    return $true
  } catch { return $true }
}

try {
  # The payload: the caller's copy when run in-process by user-prompt-resume.ps1 (stdin is already read
  # there), else stdin as raw UTF-8 bytes (Windows PowerShell decodes a redirected [Console]::In with the
  # console code page).
  $raw = $Payload
  if (-not $raw) {
    try {
      $in = [Console]::OpenStandardInput()
      $ms = New-Object System.IO.MemoryStream
      $buf = New-Object byte[] 4096
      while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) }
      $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    } catch { $raw = '' }
  }
  if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  if (-not $raw) { exit 0 }

  $p = ConvertFrom-JsonLine $raw
  if (-not ($p -is [System.Collections.IDictionary])) { exit 0 }
  $ev = "$(Get-F $p 'hook_event_name')$(Get-F $p 'hookEventName')"
  if ($ev -and $ev -ne 'UserPromptSubmit') { exit 0 }
  $sid = "$(Get-F $p 'session_id')"
  $script:stageSid = $sid
  $transcript = "$(Get-F $p 'transcript_path')"
  if (-not $sid -or -not $transcript -or -not [IO.File]::Exists($transcript)) { exit 0 }
  $promptKey = Get-PromptKey "$(Get-F $p 'prompt')"

  $tail = Read-TailLines $transcript 262144
  if (Test-SubagentPrompt $tail 0 $promptKey) { $script:stageKind = 'recover-subagent'; exit 0 }
  if (Test-PreviousTurnEndedNormally $tail) { exit 0 }
  Stop-IfOverBudget

  # transcripts\<sid>.jsonl -> <workspaceStorage entry>\chatSessions\<sid>.jsonl
  $chatStore = ''
  try {
    $wsDir = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $transcript))
    if ($wsDir) { $chatStore = Join-Path $wsDir ("chatSessions\{0}.jsonl" -f $sid) }
  } catch { $chatStore = '' }
  $store = Read-ChatStore $chatStore
  Stop-IfOverBudget
  $prevVerdict = ''
  if ($store.Last) { $prevVerdict = $store.Last.Verdict }
  if ($prevVerdict -eq 'intact') { $script:stageKind = 'recover-intact'; exit 0 }

  $lines = Read-AllLinesShared $transcript
  Stop-IfOverBudget
  if ($lines.Count -eq 0) { exit 0 }
  $mains = Get-MainMessages $lines
  Stop-IfOverBudget
  if ($mains.Count -eq 0) { exit 0 }

  # Copilot logs the CURRENT prompt before it runs this hook, so a last main user.message with nothing
  # after it is the current request and the lost turn ends right before it. When the flush missed the
  # current prompt, the last main user.message itself opens the lost turn.
  $lastMain = $mains[$mains.Count - 1]
  # Beyond the tail: a subagent prompt whose launch is further back than the fast path read.
  if (Test-SubagentPrompt $lines ($lastMain.Index + 1) $promptKey) { $script:stageKind = 'recover-subagent'; exit 0 }
  $boundaryTs = ''
  if ($lastMain.Index -ge $lines.Count - 1) { $boundary = $lastMain.Index; $boundaryTs = $lastMain.Ts; $k = $mains.Count - 2 }
  else { $boundary = $lines.Count; $boundaryTs = [DateTimeOffset]::UtcNow.ToString('o'); $k = $mains.Count - 1 }
  # Walk back over consecutive lost turns, newest first, at most 3. The previous turn is lost by the chat
  # store's verdict (or, with no verdict, by its own transcript); an earlier turn only when the chat store
  # says ITS request lost its metadata too - a crash during the resumed turn loses the injected context.
  # An earlier turn that merely looks unfinished in the transcript (a transport error answered with
  # Copilot's own Try Again, a tool-call limit) kept its metadata and is NOT repeated.
  $segments = New-Object System.Collections.ArrayList
  while ($k -ge 0 -and $segments.Count -lt 3) {
    $m = $mains[$k]
    $seg = Read-Segment $lines ($m.Index + 1) ($boundary - 1)
    Stop-IfOverBudget
    if ($segments.Count -eq 0) {
      if ($prevVerdict -eq 'lost') { $lost = $true } else { $lost = $seg.Cut }
    } else {
      $lost = ((Get-SegmentVerdict $store (ConvertTo-EpochMs $m.Ts) (ConvertTo-EpochMs $boundaryTs)) -eq 'lost')
    }
    if (-not $lost) { break }
    [void]$segments.Add(@{ Seg = $seg; Request = (Get-MessageContent $lines[$m.Index]) })
    $boundary = $m.Index
    $boundaryTs = $m.Ts
    $k--
  }
  if ($segments.Count -eq 0) { exit 0 }

  # This chat's DECISION LOG (lib\Decisions.ps1), keyed by the transcript's toolCallId: Format-Segment shows the
  # user's answers under each askQuestions step of the lost turn. No lib (a temp copy, an old install) = no answers.
  $script:decByCall = @{}
  try {
    $decLib = Join-Path $PSScriptRoot 'lib\Decisions.ps1'
    if ($PSScriptRoot -and [IO.File]::Exists($decLib)) {
      . $decLib
      foreach ($r in @(Read-DecisionRecords $sid)) {
        $cid = "$(Get-DecF $r 'toolCallId')"
        if ($cid) { $script:decByCall[$cid] = $r }
      }
    }
  } catch { $script:decByCall = @{} }
  $answeredAsk = $false
  foreach ($entry in $segments) {
    foreach ($round in @($entry.Seg.Rounds)) {
      foreach ($c in @($round.calls)) { if ($script:decByCall.ContainsKey("$($c.id)")) { $answeredAsk = $true } }
    }
  }

  $max = 24000
  if ($env:AGENTQ_RECOVER_MAX_CHARS -match '^\d+$') { $max = [Math]::Max(4000, [int]$env:AGENTQ_RECOVER_MAX_CHARS) }
  $lastTs = Get-LocalClock $segments[0].Seg.LastTs
  $n = $segments.Count
  if ($n -eq 1) { $what = 'The previous turn of this chat did not finish' } else { $what = "The last $n turns of this chat did not finish" }
  $when = ''
  if ($lastTs) { $when = " (last recorded step at $lastTs)" }
  $intro = "[Recovered turn] $what$($when): the VS Code extension host stopped while it was running, and Copilot keeps a turn's tool calls only when the turn finishes. Your history therefore holds at most the text you streamed, not what you did. Below is that work, rebuilt from this chat's own transcript ($([IO.Path]::GetFileName($transcript))), oldest first. Tool results are not stored there (only the output tail of finished terminal commands): re-read or re-run whatever you still need."
  $outro = 'Continue that request from where it stopped. Steps marked ok happened: do not redo them unless you need their output again. A step marked INTERRUPTED or NOT RUN may have run partly or not at all, and a subagent marked INTERRUPTED may have left partial work: check the effect before relying on it. Background terminals or jobs started in that turn may still be running - check them before starting the same work again.'
  if (Test-FleetStopArmed) {
    $outro = 'A FLEET STOP IS IN FORCE (the owner armed fleet-stop.json): do NOT resume this work now - follow the fleet-stop instructions given with this prompt. Use this record for the handoff note: the steps marked ok are done; the ones marked INTERRUPTED or NOT RUN are what is left, and may have run partly.'
  }
  if ($answeredAsk) {
    $outro += ' A question step that shows "the user answered (decision Dn)" is DONE: those answers are the user''s decisions, recorded when given - act on them and do not ask them again.'
  }
  # The intro and the instructions always survive; only the rebuilt rounds share what is left.
  $bodyMax = $max - $intro.Length - $outro.Length - 16
  $per = [int][Math]::Floor($bodyMax / $n)
  $body = New-Object System.Collections.ArrayList
  for ($s = $segments.Count - 1; $s -ge 0; $s--) {
    $entry = $segments[$s]
    $title = ''
    if ($n -gt 1) { $title = "--- lost turn $($n - $s) of $n ---`n" }
    [void]$body.Add($title + (Format-Segment $entry.Seg $entry.Request $store ($per - $title.Length)))
  }
  $bodyText = $body -join "`n`n"
  if ($bodyText.Length -gt $bodyMax) { $bodyText = $bodyText.Substring(0, [Math]::Max(0, $bodyMax - 40)) + "`n... (rebuilt rounds cut to fit)" }
  $ctx = Remove-LoneSurrogates ($intro + "`n`n" + $bodyText + "`n`n" + $outro)

  $script:stageKind = 'recover-inject'
  ConvertTo-AsciiJson (@{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = $ctx } } | ConvertTo-Json -Compress -Depth 5)
  exit 0
} catch {
  exit 0
} finally {
  Write-HookStageCost
}
