<#
.SYNOPSIS
  Single preToolUse entry: runs guard-tooluse, guard-rules-surface and copilot-signal in ONE process.

.DESCRIPTION
  Why (measured 2026-10-12): VS Code runs every preToolUse hook entry SEQUENTIALLY and starts each
  one as `powershell.exe -NoProfile -Command <cmd>` (extension.js J8a). Four entries = four process
  starts per tool call: p50 6.5 s, p90 13.5 s under load, 1 200+ "Hook command timed out" a day,
  and a timeout fails OPEN.

  Also fixes a silent bypass: `powershell -Command script.ps1` turns a script's `exit 2` into
  process exit 1, which VS Code logs as NonBlockingError and RUNS the tool. guard-rules-surface only
  ever used exit 2, so in VS Code it never blocked (proof: a create_file into ~/.copilot/hooks went
  through with "REFUSED" in Hooks.log). Here every deny in a VS Code payload is a JSON
  permissionDecision=deny on stdout with exit 0, the only form VS Code honours.

  Each child keeps its own file, tests and stdin contract: stdin is replayed per child via
  [Console]::SetIn, and `exit` inside a script called with & only ends that script.
  Other harnesses (no hook_event_name: the Copilot CLI and the Copilot app's runtime): a deny is the runtime's
  documented JSON answer {"permissionDecision":"deny","permissionDecisionReason":...} on stdout with exit 0, the
  reason also on stderr. Until 2027-01-01 it was stderr + exit 2, which copilot 1.0.120 honours as a deny but shows
  the model only "hook exited with code 2" - the guard's remedy never reached the agent (A18 probes P1/P2).

  A child that ALLOWS but has something to tell the model (D-40 soft-rule warnings, the askQuestions closing step,
  an edit in a slot nobody holds, a shared-clone write) prints additionalContext JSON; it is relayed as ONE object,
  merged with the AXIOM gate's answer when both speak (VS Code reads the first JSON document only). Until
  2026-12-29 only a child's deny was relayed, and every advisory stopped at stderr, which on exit 0 VS Code does
  not give the model. The classic path (a fresh powershell.exe) reads its stdin as UTF-8 bytes and answers in
  UTF-8 since the same day; see the encoding note at the stdin read.

  Source of truth: the agentq repository, ps/hooks/hook-pre.ps1 (ADR 0009 stage 0, OQ-010), installed
  by ps/install.ps1. Until 2026-11 this file existed only in the installed folder.

  Cost log (OQ-012): every call appends one line to <coord>/hooks/cost-yyyyMMdd.jsonl
  ({ ts, ms, startMs, tool, verb, deny, session, guardMs, gateMs, gateVia, gateWhy, daemonMs }): ms = time spent
  in this script, startMs = from the call
  reaching this process to the first line of the script (the part a resident daemon removes). On the
  resident path the daemon runs this script IN-PROCESS, so the process start is server UPTIME, not this
  call (2026-11-25: startMs 82 425 070 ms == the server's uptime while ms stayed ~800, and `agentq slo`
  read it as 318 162 h/day). A host must therefore (a) set CODAI_HOOK_RESIDENT=1 so the in-process case
  is detectable and (b) pass the request receipt time as CODAI_HOOK_REQUEST_MS (epoch ms); without a
  number the field is null, not a lie - NEVER the host's uptime. A host parses this file ONCE at
  startup, so a change here reaches the resident path only after the host is replaced (install.ps1 now
  restarts it; that staleness is why the defect outlived the first fix attempt).
  `agentq slo` sums it. Best effort: it can neither change a decision nor fail the call.
  AGENTQ_NO_HOOK_COST=1 turns it off.

  `verb` (round 4, 2026-11-28): the ledger named only the VS Code TOOL, so a day file could hold
  10 463 run_in_terminal rows and still not answer "what does one `status` cost beside one `land`".
  The verb the command runs is now recorded for the tools that carry a command (the others' payloads
  are not scanned). It is an empty string when that command runs no agentq, and the field is ALWAYS
  present so every parser sees one shape.
#>
$ErrorActionPreference = 'Continue'
$hookSw = [Diagnostics.Stopwatch]::StartNew()
$hookStartMs = $null
try {
  # Hosted (the resident server runs this script in ITS process) or fresh? Two independent signals,
  # because one alone has been wrong before: the host sets CODAI_HOOK_RESIDENT=1, and its command line
  # names the script that hosts the guard. Under the classic path (a fresh `powershell.exe -File
  # hook-pre.ps1` per call) both are false and the process start IS the call's arrival; under a host
  # both are true, so a process-start value would be the HOST'S UPTIME, not this call.
  $resident = ($env:CODAI_HOOK_RESIDENT -eq '1') -or ([Environment]::CommandLine -match 'resident-server')
  $reqMs = $env:CODAI_HOOK_REQUEST_MS
  if ($reqMs -and $reqMs -match '^\d{10,}$') {
    # The host passes the request's receipt time; that, not the process, is the call's arrival.
    $hookStartMs = [math]::Round(([DateTime]::Now - [DateTimeOffset]::FromUnixTimeMilliseconds([long]$reqMs).LocalDateTime).TotalMilliseconds)
  } elseif (-not $resident) {
    # A fresh process per call: its creation IS the moment the call arrived - but ONLY while it is
    # still fresh. A warm pwsh that is neither the resident host nor a per-call spawn (a terminal
    # running this script by hand) would otherwise record ITS UPTIME as startMs: 2026-11-26 wrote
    # values of 83-104 million ms (23-29 h) whenever a long-lived process reached line 1, which is
    # what made `agentq slo`'s hook cost unphysical. Fail closed: a number under 5 min is a spawn,
    # anything older is not a measurement of this call. The bound is overridable ONLY so a test can
    # squeeze it to a millisecond and force the stale branch against a real (fresh) process;
    # production never sets it.
    $maxAge = 300000
    if ($env:CODAI_HOOK_MAX_AGE_MS -match '^\d+$') { $maxAge = [int]$env:CODAI_HOOK_MAX_AGE_MS }
    $age = [math]::Round(([DateTime]::Now - [Diagnostics.Process]::GetCurrentProcess().StartTime).TotalMilliseconds)
    if ($age -ge 0 -and $age -lt $maxAge) { $hookStartMs = $age } else { $hookStartMs = $null }
  }
  # else: hosted with no receipt time -> leave $null. The contract is explicit above: without a number
  # the field is null, not a lie. Never fall back to the host's uptime.
} catch { }
$raw = ''
# Encoding (2026-12-29). The RESIDENT host hands this script the payload it already decoded as UTF-8, through
# [Console]::In. The CLASSIC path - a fresh `powershell.exe` per call: hookc's fallback, and how VS Code starts
# the hooks - reads the REAL stdin, and [Console]::In decodes a redirected stdin with the console code page (437
# here). A UTF-8 payload's diacritics then reached every guard mangled: the askQuestions closing-step check never
# matched `opreste-te dupa acest tur` WRITTEN WITH ITS DIACRITICS on that path and advised against a correct closing
# step (measured through this dispatcher, with and without a BOM on the guard). Read the BYTES and decode them as
# UTF-8, as hook-stop.ps1 and user-prompt-resume.ps1 already do. Output goes back as UTF-8 too (below): the code page
# in AND out used to round-trip the bytes, so changing only one side would turn an echoed s-comma into '?'.
if ($resident) { try { $raw = [Console]::In.ReadToEnd() } catch { $raw = '' } }
else {
  try {
    $inBuf = [IO.MemoryStream]::new()
    [Console]::OpenStandardInput().CopyTo($inBuf)
    $raw = [Text.UTF8Encoding]::new($false).GetString($inBuf.ToArray())
    if ($raw.Length -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  } catch { $raw = '' }
}
$rawIn = $raw   # the payload exactly as the harness sent it (the AXIOM gate reads its own dialects)
$isVsCode = $raw -match '"hook_event_name"'
# Copilot CLI sends {toolName, toolArgs}; the guards read tool_input/toolInput only, so a CLI `git add -A` was never
# inspected. Give them a toolInput object (pre-existing gap, 2026-10-12). toolArgs used to be a JSON string; copilot
# 1.0.120 (the Copilot app's runtime, and the standalone CLI since 2027-01-01) sends an OBJECT, which this block
# skipped: every guard was blind to that runtime's commands and paths (A18, measured with the runtime itself).
if (-not $isVsCode -and $raw -match '"toolArgs"') {
  try {
    $p = $raw | ConvertFrom-Json
    if ($null -ne $p.toolArgs -and -not $p.toolInput) {
      $ti = if ($p.toolArgs -is [string]) { try { $p.toolArgs | ConvertFrom-Json } catch { $p.toolArgs } } else { $p.toolArgs }
      $p | Add-Member -NotePropertyName toolInput -NotePropertyValue $ti -Force
      $raw = $p | ConvertTo-Json -Compress -Depth 8
    }
  } catch { }
}
# A18 (2027-01-01): the app runtime RECORDS a batch of parallel tool calls as one preToolUse event,
# {sessionId, cwd, toolCalls:[{id, name, args}]} (its session events.jsonl), but hands each command hook ONE call
# ({sessionId, timestamp, cwd, toolCallId, toolName, toolArgs}) - measured with copilot 1.0.120-1. Should a batch ever
# reach this hook, every call in it is judged on its own by the guards below and the first deny answers for the
# batch, naming the call. A batch that does not parse is allowed (fail open), like any malformed payload.
$batch = @()
if (-not $isVsCode -and $raw -match '"toolCalls"\s*:\s*\[' -and $raw -notmatch '"(?:toolName|tool_name)"\s*:') {
  try {
    $bp = $raw | ConvertFrom-Json
    foreach ($bc in @($bp.toolCalls)) {
      if ($null -eq $bc -or -not "$($bc.name)") { continue }
      $batch += ([ordered]@{ sessionId = "$($bp.sessionId)"; timestamp = $bp.timestamp; cwd = "$($bp.cwd)"; toolCallId = "$($bc.id)"; toolName = "$($bc.name)"; toolArgs = $bc.args; toolInput = $bc.args } | ConvertTo-Json -Compress -Depth 8)
    }
  } catch { $batch = @() }
}
# Classic path: what this script writes leaves as UTF-8 as well (see the stdin note above). New writers on the raw
# handles, NOT [Console]::OutputEncoding: that setter changes the code page of the CONSOLE, which other processes
# attached to it share. The resident host captures Out/Err itself and replies UTF-8, so it keeps its writers.
if (-not $resident) {
  try {
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $out8 = [IO.StreamWriter]::new([Console]::OpenStandardOutput(), $utf8NoBom); $out8.AutoFlush = $true
    $err8 = [IO.StreamWriter]::new([Console]::OpenStandardError(), $utf8NoBom); $err8.AutoFlush = $true
    [Console]::SetOut($out8); [Console]::SetError($err8)
  } catch { }
}
$realOut = [Console]::Out
$realErr = [Console]::Error

# F1/F2 (2026-11-23): the tool name and session drive two decisions below. Read them with a REGEX,
# exactly like Write-HookCost does - a full ConvertFrom-Json of a megabyte apply_patch payload with
# embedded file text costs ~88 ms as the process's first JSON parse (measured 2026-11-23), and the
# tool name is a short field that never needs it.
$toolName = ''; $sessId = ''
$mT = [regex]::Match($rawIn, '"(?:tool_name|toolName)"\s*:\s*"([^"\\]{1,80})"'); if ($mT.Success) { $toolName = $mT.Groups[1].Value }
$mS = [regex]::Match($rawIn, '"(?:session_id|sessionId)"\s*:\s*"([^"\\]{1,80})"'); if ($mS.Success) { $sessId = $mS.Groups[1].Value }
# F1: the tools that can only READ. The AXIOM gate is path/command based, so it can never deny one of
# them (the gate's own answer to read_file on a denied path is empty - pinned by the F1 case in
# ps\tests\test-hook-pre.ps1, and by "read tools are not judged"). Running it for a read is observe-only work on the
# critical path of every call, and its node cold start measures ~108 ms here. An ALLOW list on purpose:
# terminal tools, edits, unknown names and a malformed payload (no tool name) all keep the gate. 2027-01-01 (A18): the
# Copilot app runtime's read tools (view, grep, glob, read_powershell, ...) joined the list; its `powershell`, `edit`
# and `create` keep the gate.
$gateReadOnly = '^(read_file|read_notebook_cell_output|copilot_getNotebookSummary|grep_search|file_search|list_dir|semantic_search|get_errors|memory|session_store_sql|fetch_webpage|codai_web_search|codai_web_fetch|vscode_websearchforcopilot_webSearch|read_page|screenshot_page|terminal_last_command|terminal_selection|vscode_listCodeUsages|resolve_memory_file_uri|get_task_output|find-skills|who-owns-file|view|grep|glob|read_powershell|list_powershell|read_agent|list_agents|fetch_copilot_cli_documentation)$'
$runGate = $toolName -notmatch $gateReadOnly

# ROUND 4 (2026-11-28): only a tool that RUNS A COMMAND can name an agentq verb - the other payloads
# (a megabyte apply_patch, a screenshot) are not worth scanning for one. These are the command-carrying
# tool names across the harnesses seen here: VS Code's run_in_terminal, Claude Code's Bash, and the
# generic shell names. An ALLOW list on purpose, like $gateReadOnly above: an unknown name is not
# scanned rather than guessed at.
$cmdTools = '^(run_in_terminal|Bash|bash|sh|shell|execute|execute_command|run_command|terminal|powershell)$'
# The verb is the word the launcher runs: `agentq.ps1 since`, `"...\agentq.ps1" land`,
# `node dist/cli.mjs log`. Anything after a flag (`agentq.ps1 -Purpose x land`) does not match, which
# is deliberate: an empty verb is honest, a guessed one would not be. Bounded to 24 characters and to
# [A-Za-z0-9-], so the value can never carry a quote or a backslash into the JSON line.
$verbRe = [regex]::new('(?<![A-Za-z0-9])(?:agentq(?:-v2)?\.ps1|cli\.mjs)\\?"?\s{1,4}([A-Za-z][A-Za-z0-9-]{0,23})', 'IgnoreCase')

# One line per call; called right before every exit of this script. Regex, not ConvertFrom-Json: the
# payload can be megabytes (file contents) and only two short fields are needed.
function Write-HookCost([bool]$Denied) {
  if ($env:AGENTQ_NO_HOOK_COST -eq '1') { return }
  try {
    $tool = ''; $sid = ''
    $m = [regex]::Match($rawIn, '"(?:tool_name|toolName)"\s*:\s*"([^"\\]{1,80})"'); if ($m.Success) { $tool = $m.Groups[1].Value }
    $m = [regex]::Match($rawIn, '"(?:session_id|sessionId)"\s*:\s*"([^"\\]{1,80})"'); if ($m.Success) { $sid = $m.Groups[1].Value }
    # The VERB (round 4): `tool` alone could not answer what an agentq call costs - a day of this file
    # held 10 463 run_in_terminal rows and no verb. Regex on the raw payload and no spawn: the metric of
    # this round IS the spawn count, so instrumentation that spawns would erase its own measurement.
    $verb = ''
    if ($tool -match $cmdTools) { $v = $verbRe.Match($rawIn); if ($v.Success) { $verb = $v.Groups[1].Value.ToLowerInvariant() } }
    $coord = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
    $dir = Join-Path $coord 'hooks'
    [void][IO.Directory]::CreateDirectory($dir)
    $now = [DateTime]::UtcNow
    $start = if ($null -ne $hookStartMs) { "$hookStartMs" } else { 'null' }
    # guardMs / gateMs (2026-12-05): split `ms` so the next latency round reads which phase costs, not guesses.
    # gateWhy / daemonMs (2027-01-01): why the daemon gave no verdict and how long asking it took, so a `cmd` line
    # says whether the daemon timed out (daemonMs ~1500), refused or was absent - the cause, not a guess.
    $line = '{{"ts":"{0}","ms":{1},"startMs":{2},"tool":"{3}","verb":"{4}","deny":{5},"session":"{6}","guardMs":{7},"gateMs":{8},"gateVia":"{9}","gateWhy":"{10}","daemonMs":{11}}}' -f $now.ToString('o'), [long]$hookSw.ElapsedMilliseconds, $start, $tool, $verb, $(if ($Denied) { 'true' } else { 'false' }), $sid, [long]$script:guardMs, [long]$script:gateMs, "$script:gateVia", "$script:gateWhy", [long]$script:daemonMs
    $file = Join-Path $dir ("cost-{0}.jsonl" -f $now.ToString('yyyyMMdd'))
    $enc = New-Object Text.UTF8Encoding $false
    for ($try = 0; $try -lt 3; $try++) {
      try { [IO.File]::AppendAllText($file, $line + "`n", $enc); break } catch { Start-Sleep -Milliseconds 15 }
    }
  } catch { }
}

function Invoke-Child([string]$Name) {
  $path = Join-Path $PSScriptRoot $Name
  $errW = [IO.StringWriter]::new()
  [Console]::SetIn([IO.StringReader]::new($raw))
  [Console]::SetError($errW)
  $global:LASTEXITCODE = 0
  $out = ''
  try { $out = (& $path 2>&1 | ForEach-Object { "$_" }) -join "`n" } catch { $errW.WriteLine("$Name crashed: $($_.Exception.Message)") }
  finally { [Console]::SetError($realErr); [Console]::SetOut($realOut) }
  [pscustomobject]@{ Rc = [int]$LASTEXITCODE; Out = "$out"; Err = $errW.ToString().TrimEnd() }
}

function Deny([string]$Reason, [string]$Json) {
  Write-HookCost $true
  if ($isVsCode) {
    if (-not $Json) {
      $Json = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } } | ConvertTo-Json -Compress -Depth 4
    }
    $realOut.WriteLine($Json); $realOut.Flush()
    if ($Reason) { $realErr.WriteLine($Reason) }
    exit 0
  }
  # Copilot CLI / app runtime: the documented deny (see the header). A line that already has that shape (the AXIOM
  # gate's CLI answer) goes out unchanged; anything else is rebuilt from the reason.
  $cli = $null
  if ($Json) { try { $jo = $Json | ConvertFrom-Json; if ("$($jo.permissionDecision)" -eq 'deny') { $cli = $Json.Trim() } } catch { } }
  if (-not $cli) {
    if (-not "$Reason".Trim()) { $Reason = 'Denied by the agentq preToolUse guard (hook-pre.ps1).' }
    $cli = @{ permissionDecision = 'deny'; permissionDecisionReason = $Reason } | ConvertTo-Json -Compress
  }
  $realOut.WriteLine($cli); $realOut.Flush()
  if ($Reason) { $realErr.WriteLine($Reason) }
  exit 0
}

# S-1219 (2026-10-14): AXIOM for repos WITHOUT their own .axiom/gate-profile.json (those run the
# AXIOM hook from .github/hooks, or further down when the repo registers none - see $axOwnRun).
# Uses ~/.axiom/gate-profile.json. Runs BEFORE the guards so every
# call is recorded in <repo>/.axiom/decisions.jsonl, including the ones a guard denies (the parity
# replay needs those). Observe-only while $axiomEnforce is $false: its answer is ignored. Cutover
# (>= 2026-10-21, cutover-check CUTOVER_READY=True): set $axiomEnforce = $true. Enforces only RULE
# verdicts (house/git/coord/blind/command) = the retired guard's scope, never path containment.
$axiomEnforce = $false
$axOwnRun = $false
$axiomCmd = Join-Path $env:APPDATA 'npm\axiom.cmd'
if ($runGate -and (Test-Path $axiomCmd)) {
  $axDir = $null; try { $axDir = "$(($raw | ConvertFrom-Json).cwd)" } catch { }
  if (-not $axDir) { $axDir = (Get-Location).Path }
  $ownAxiom = $false
  for ($d = $axDir; $d; $d = Split-Path -Parent $d) {
    if (Test-Path -LiteralPath (Join-Path $d '.axiom\gate-profile.json')) { $ownAxiom = $d -ne $HOME; break }
    if (Test-Path -LiteralPath (Join-Path $d '.git')) { break }
  }
  # 2026-11-10: a repo WITH its own profile got the gate from a second hook entry
  # (.github/hooks/axiom-gate.json) = one more powershell.exe start on EVERY tool call (median 1.6 s
  # under load on top of this hook's 2.2 s). When the checkout registers no such entry, the gate runs
  # in this process instead (below, after the guards). The repo file decides per checkout, so a
  # checkout that still has the entry is not judged twice and one without it is never left unjudged.
  if ($ownAxiom) {
    $axRepoHook = $false
    foreach ($hf in @(Get-ChildItem -LiteralPath (Join-Path $d '.github\hooks') -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      try { if ([IO.File]::ReadAllText($hf.FullName) -match '(?is)"preToolUse"\s*:\s*\[[^\]]*axiom') { $axRepoHook = $true; break } } catch { }
    }
    $axOwnRun = -not $axRepoHook
  }
  if ($axiomEnforce -and -not $ownAxiom) {
    # Observe-only: while $axiomEnforce is $false the verdict below is discarded, but the node
    # process's cold start (~108 ms measured here) is still paid on EVERY call that can change state -
    # most calls. Skip the spawn until enforcement is on; the cutover re-enables it and the
    # decisions.jsonl record it leaves. A repo judged by its OWN profile is NOT this branch: it is
    # $axOwnRun below, which enforces regardless of $axiomEnforce and is set above, outside this gate.
    $axOut = ''
    try { $axOut = (($raw | & $axiomCmd gate --stdin --format auto 2>$null) | ForEach-Object { "$_" }) -join "`n" } catch { }
    if ($axiomEnforce -and $axOut -match '"permissionDecision"\s*:\s*"deny"' -and $axOut -match '"code"\s*:\s*"(house|git|coord|blind|command)\.') {
      $axWhy = 'AXIOM gate deny'; try { $axWhy = "$(($axOut | ConvertFrom-Json).hookSpecificOutput.permissionDecisionReason)" } catch { }
      Deny $axWhy (($axOut -split "`n" | Where-Object { $_ -match '"permissionDecision"' } | Select-Object -First 1))
    }
  }
}

# One POST /v1/gate to the resident AXIOM daemon, protocol 2 (axiom packages/mcp/src/daemon-proto.ts,
# mirrored by crates/axiom-hook/src/http.rs - change all three together). Returns @{ Out; Exit } only
# for a 200 whose x-axiom-mac = hex(HMAC-SHA256(key, nonce "\n" exit "\n" sha256hex(body))) verifies
# under the key in ~/.axiom/daemon.json; $null for anything else (the caller falls back). The client
# is cached in the process so a resident host reuses one loopback connection pool.
# $script:gateWhy names what failed, for the cost line: state (no usable daemon.json), dead (its pid is gone),
# timeout, conn (the connection broke), http<status>, reply (no exit/MAC headers) or mac. Empty on a verdict.
function Test-AxiomTimeout($Err) {
  for ($x = $Err; $null -ne $x; $x = $x.InnerException) {
    if ($x -is [OperationCanceledException] -or $x -is [TimeoutException]) { return $true }
  }
  $false
}
function Invoke-AxiomDaemonGate([string]$Payload, [string]$Cwd, [string[]]$GateArgs) {
  $script:gateWhy = 'state'
  try {
    $stateFile = if ($env:AXIOM_DAEMON_STATE) { $env:AXIOM_DAEMON_STATE } else { Join-Path $HOME '.axiom\daemon.json' }
    $st = [IO.File]::ReadAllText($stateFile) | ConvertFrom-Json
    if ([int]$st.protocol -ne 2 -or "$($st.key)" -notmatch '^[0-9a-f]{64}$' -or $st.host -notin @('127.0.0.1', '::1', 'localhost')) { return $null }
    # daemon.json outlives a daemon that died (the keeper replaces it within ten minutes). Connecting to its port then
    # costs the whole client timeout, because Windows retries a refused loopback connect for ~2 s: every gated call
    # paid 1.5 s for nothing (for days on 2026-12-19; a dead port read as `timeout` in the hook-pre suite). The axiom
    # client checks the pid first for the same reason (packages/mcp/src/daemon-client.ts).
    $script:gateWhy = 'dead'
    $dp = $null
    try { $dp = [Diagnostics.Process]::GetProcessById([int]$st.pid) } catch { }
    if ($null -eq $dp -or $dp.HasExited) { return $null }
    $key = [byte[]]::new(32)
    for ($i = 0; $i -lt 32; $i++) { $key[$i] = [Convert]::ToByte($st.key.Substring($i * 2, 2), 16) }
    if ($null -eq $global:AgentqAxiomHttp) {
      Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
      $h = [Net.Http.HttpClientHandler]::new(); $h.UseProxy = $false
      $c = [Net.Http.HttpClient]::new($h); $c.Timeout = [TimeSpan]::FromMilliseconds(1500)
      $c.DefaultRequestHeaders.ExpectContinue = $false
      $global:AgentqAxiomHttp = $c
    }
    $nonce = [Guid]::NewGuid().ToString('N')
    $hostPart = if ("$($st.host)".Contains(':')) { "[$($st.host)]" } else { $st.host }
    $q = ($GateArgs | ForEach-Object { 'a=' + [Uri]::EscapeDataString($_) }) -join '&'
    $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "http://${hostPart}:$([int]$st.port)/v1/gate?$q")
    $null = $req.Headers.TryAddWithoutValidation('x-axiom-protocol', '2')
    $null = $req.Headers.TryAddWithoutValidation('x-axiom-nonce', $nonce)
    $null = $req.Headers.TryAddWithoutValidation('x-axiom-cwd', [Uri]::EscapeDataString($Cwd))
    $null = $req.Headers.TryAddWithoutValidation('x-axiom-stdin', 'ok')
    $req.Content = [Net.Http.ByteArrayContent]::new([Text.Encoding]::UTF8.GetBytes($Payload))
    $req.Content.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
    $script:gateWhy = 'conn'
    $resp = $global:AgentqAxiomHttp.SendAsync($req).GetAwaiter().GetResult()
    if ([int]$resp.StatusCode -ne 200) { $script:gateWhy = "http$([int]$resp.StatusCode)"; return $null }
    $script:gateWhy = 'reply'
    $exitVals = $null; $macVals = $null
    if (-not $resp.Headers.TryGetValues('x-axiom-exit', [ref]$exitVals) -or -not $resp.Headers.TryGetValues('x-axiom-mac', [ref]$macVals)) { return $null }
    $exit = "$(@($exitVals)[0])"
    if ($exit -notin @('0', '1', '2')) { return $null }
    $body = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    $bodyHash = -join ([Security.Cryptography.SHA256]::Create().ComputeHash($body) | ForEach-Object { $_.ToString('x2') })
    $hmac = [Security.Cryptography.HMACSHA256]::new($key)
    $want = -join ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes("$nonce`n$exit`n$bodyHash")) | ForEach-Object { $_.ToString('x2') })
    if ($want -ne "$(@($macVals)[0])".Trim().ToLowerInvariant()) { $script:gateWhy = 'mac'; return $null }
    $script:gateWhy = ''
    return @{ Out = [Text.Encoding]::UTF8.GetString($body).TrimEnd("`r", "`n"); Exit = [int]$exit }
  } catch {
    if ($script:gateWhy -eq 'conn' -and (Test-AxiomTimeout $_.Exception)) { $script:gateWhy = 'timeout' }
    return $null
  }
}

# Child prefilters (2026-12-05): invoking a child script costs ~15 ms even when its first statement
# exits, so a child that provably cannot act on this payload is not invoked. Each skip mirrors the
# child's OWN first exit, so the verdict is unchanged:
# - guard-rules-surface exits 0 when the raw payload does not match its $preFilter. That regex is
#   read FROM the installed child (cached by mtime), and only when the file has exactly the known
#   shape - any other shape, or a read error, means "invoke it", never "skip it".
# - guard-dev-vm refuses only commands naming gcloud or `az vm`, so a raw payload with neither word
#   cannot be refused. A JSON \u escape could spell them, so its presence also invokes the child.
function Get-ChildPreFilter([string]$Name) {
  try {
    $path = Join-Path $PSScriptRoot $Name
    $key = "$path|$([IO.File]::GetLastWriteTimeUtc($path).Ticks)"
    if ($null -eq $global:AgentqHookPreFilterCache) { $global:AgentqHookPreFilterCache = @{} }
    if (-not $global:AgentqHookPreFilterCache.ContainsKey($key)) {
      $pf = $null
      $m = [regex]::Match([IO.File]::ReadAllText($path), "(?m)^\`$preFilter = '((?:[^']|'')*)'\r?\n(?:#[^\n]*\n)*if \(\`$env:CODAI_RULES_DIR\) \{ \`$preFilter \+= '\|' \+ \[regex\]::Escape\(\(Split-Path \`$env:CODAI_RULES_DIR -Leaf\)\) \}\r?\nif \(\`$raw -notmatch \`$preFilter\) \{ exit 0 \}")
      if ($m.Success) { $pf = $m.Groups[1].Value.Replace("''", "'") }
      $global:AgentqHookPreFilterCache[$key] = $pf
    }
    $pf = $global:AgentqHookPreFilterCache[$key]
    if ($pf -and $env:CODAI_RULES_DIR) { $pf += '|' + [regex]::Escape((Split-Path $env:CODAI_RULES_DIR -Leaf)) }
    return $pf
  } catch { return $null }
}
function Test-ChildCanAct([string]$Name) {
  switch ($Name) {
    'guard-rules-surface.ps1' {
      if (-not $raw) { return $false }
      $pf = Get-ChildPreFilter $Name
      if (-not $pf) { return $true }
      try { return ($raw -match $pf) } catch { return $true }
    }
    'guard-dev-vm.ps1' { return ($raw -match '(?i)gcloud|vm|\\u') }
  }
  return $true
}

$warnings = [System.Collections.Generic.List[string]]::new()
# The children's ALLOW-path advisories (2026-12-29). A guard that allows can still have something to tell the model
# - the askQuestions closing step, an edit in a slot nobody holds, a write in a shared clone - and says it as
# additionalContext on stdout: on exit 0 that is the only channel VS Code gives the model, stderr is not context.
# This dispatcher relayed only a child's DENY, so since it took over (2026-11-12) every such advisory stopped at
# stderr. Collected here and written as ONE object (Write-Context): VS Code reads the first JSON document only.
$contexts = [System.Collections.Generic.List[string]]::new()
$ctxDone = $false
function Write-Context([string]$GateOut) {
  if (-not $contexts.Count) { if ($GateOut.Trim()) { $realOut.WriteLine($GateOut); $realOut.Flush() }; return }
  $obj = $null
  if ($GateOut.Trim()) {
    # The gate's answer stays the document, with every field it set; the advisories join its context. An answer
    # that is not one JSON object goes out unchanged, and the advisories stay on stderr as before.
    try { $obj = $GateOut.Trim() | ConvertFrom-Json } catch { $obj = $null }
    if (-not $obj -or -not $obj.hookSpecificOutput) { $realOut.WriteLine($GateOut); $realOut.Flush(); return }
    $all = @($contexts)
    $prev = "$($obj.hookSpecificOutput.additionalContext)"; if ($prev) { $all = @($prev) + $all }
    $obj.hookSpecificOutput | Add-Member -NotePropertyName additionalContext -NotePropertyValue ($all -join "`n`n") -Force
  } else {
    $obj = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; additionalContext = (@($contexts) -join "`n`n") } }
  }
  $realOut.WriteLine(($obj | ConvertTo-Json -Compress -Depth 8)); $realOut.Flush()
}
$script:guardMs = 0; $script:gateMs = 0; $script:gateVia = ''; $script:gateWhy = ''; $script:daemonMs = 0
$phaseSw = [Diagnostics.Stopwatch]::StartNew()
# One pass of the guards over $raw. $Prefix names the call when a batch is judged call by call ($batch above).
function Invoke-Guards([string]$Prefix) {
  foreach ($child in 'guard-tooluse.ps1', 'guard-rules-surface.ps1', 'guard-dev-vm.ps1') {
    $script:guardMs = $phaseSw.ElapsedMilliseconds
    if (-not (Test-ChildCanAct $child)) { continue }
    $r = Invoke-Child $child
    $json = ($r.Out -split "`n" | Where-Object { $_ -match '"permissionDecision"\s*:\s*"deny"' } | Select-Object -First 1)
    if ($json) { Deny ($Prefix + $r.Err) $json }
    if ($r.Rc -eq 2) { Deny ($Prefix + $r.Err) $null }
    if ($r.Err) { $warnings.Add($Prefix + $r.Err) }
    if ($isVsCode -and $r.Out -match '"additionalContext"') {
      foreach ($ln in @($r.Out -split "`n")) {
        $t = $ln.Trim()
        if (-not $t.StartsWith('{')) { continue }
        try { $c = "$(($t | ConvertFrom-Json).hookSpecificOutput.additionalContext)"; if ($c) { $contexts.Add($c) } } catch { }
      }
    }
  }
}
if ($batch.Count) {
  foreach ($one in $batch) {
    $raw = $one
    $bId = ''; $bName = ''
    try { $bo = $one | ConvertFrom-Json; $bId = "$($bo.toolCallId)"; $bName = "$($bo.toolName)" } catch { }
    Invoke-Guards "toolCall $bId ($bName): "
  }
  $raw = $rawIn
} else { Invoke-Guards '' }
$script:guardMs = $phaseSw.ElapsedMilliseconds
# Allowed: physical signal (never blocks, never fails the call).
# F2 (2026-11-23): the signal script has work ONLY for askQuestions (POST an ask) or to cancel a live
# ask (DELETE, its preToolUse branch when this session still has an ask mark). For every other tool it
# re-reads stdin and re-parses the whole payload - a megabyte apply_patch diff included - to decide
# nothing, and that is on the critical path of every call. Run it only when there is something to
# signal. The mark path is byte-for-byte the one the child itself tests, so an active ask is still
# cancelled and a malformed payload (empty session) still reaches it, unchanged.
$askMark = Join-Path $HOME ('.codai\signal-ask\' + ($sessId -replace '[^A-Za-z0-9_-]', '') + '.ask')
if ($toolName -match 'askQuestions' -or (Test-Path -LiteralPath $askMark)) { $null = Invoke-Child 'copilot-signal.ps1' }
# Repo with its own AXIOM profile and no gate hook of its own: the gate runs here with the flags the
# repo hook used, and its answer goes to the harness unchanged (deny, or additionalContext in warn
# mode). AFTER the guards on purpose: if the gate hangs, the hook timeout fails open and only the
# gate's verdict is lost, never a guard deny. A call a guard denied is not sent to the gate.
if ($axOwnRun -and -not $batch.Count) {
  # The gate reads UTF-8. This was [Console]::InputEncoding, right only while the payload text had been decoded per
  # byte with that same code page (the classic path before 2026-12-29); on the resident host it turned an s-comma
  # into '?'. No BOM: Windows PowerShell 5.1 writes the preamble of an encoding that has one into the native stdin.
  $OutputEncoding = [Text.UTF8Encoding]::new($false)
  $axOut = ''; $axRc = 0
  # 2026-12-05 r2: ask the resident daemon (scheduled task 'axiom-daemon') FROM THIS PROCESS over
  # loopback, speaking the native client's protocol 2 (axiom crates/axiom-hook/src/http.rs). The
  # spawned axiom-hook.exe cost 130-180 ms of pure process start on a loaded machine (the daemon's
  # own work is ~25 ms) and was chosen by a Get-Process liveness probe that cannot see the daemon
  # from every token. No verdict (no daemon, refused, timeout, non-200, bad MAC) -> axiom.cmd,
  # which fails open as it always has.
  $gateSw = [Diagnostics.Stopwatch]::StartNew()
  $axVerdict = Invoke-AxiomDaemonGate $rawIn $axDir @('--stdin', '--fail-open', '--format', 'auto')
  $script:daemonMs = $gateSw.ElapsedMilliseconds
  $script:gateVia = 'daemon'
  if ($axVerdict) {
    $axOut = $axVerdict.Out; $axRc = $axVerdict.Exit
  } else {
    $script:gateVia = 'cmd'
    # AXIOM_GATE_DAEMON=0: this process has just asked the daemon, and axiom.cmd would ask the SAME daemon again, with
    # its own 1.5 s client timeout (axiom packages/mcp/src/cli.ts), before judging in-process. When the daemon was
    # slow that was 1.5 s + node start + 1.5 s + the gate: the ~3.4 s cluster of every fallback in the cost log
    # (1 266 of them on 2026-12-31). No failure mode is cured by asking twice: both read the same daemon.json.
    $savedGd = $env:AXIOM_GATE_DAEMON
    $env:AXIOM_GATE_DAEMON = '0'
    try { $axOut = (($rawIn | & $axiomCmd gate --stdin --fail-open --format auto 2>$null) | ForEach-Object { "$_" }) -join "`n"; $axRc = [int]$LASTEXITCODE } catch { $axOut = '' }
    finally { if ($null -ne $savedGd) { $env:AXIOM_GATE_DAEMON = $savedGd } else { Remove-Item Env:AXIOM_GATE_DAEMON -ErrorAction SilentlyContinue } }
    # PowerShell decoded the gate's UTF-8 answer with the console code page: take those bytes back and read them as
    # UTF-8. A single-byte code page maps every byte to one character and back, so nothing is lost on the way; a
    # console already on UTF-8 decoded it right and is left alone.
    if ($axOut) { try { $ce = [Console]::OutputEncoding; if ($ce.IsSingleByte) { $axOut = [Text.UTF8Encoding]::new($false).GetString($ce.GetBytes($axOut)) } } catch { } }
  }
  $script:gateMs = $gateSw.ElapsedMilliseconds
  if ($isVsCode) {
    $axDeny = ($axOut -split "`n" | Where-Object { $_ -match '"permissionDecision"\s*:\s*"deny"' } | Select-Object -First 1)
    if ($axDeny) {
      $axWhy = 'AXIOM gate deny'; try { $axWhy = "$(($axDeny | ConvertFrom-Json).hookSpecificOutput.permissionDecisionReason)" } catch { }
      Deny $axWhy $axDeny
    }
  } else {
    # CLI / app runtime: the gate's deny leaves as the runtime's JSON answer, exit 0 (Deny). Another non-zero exit is
    # the gate failing, not deciding: it is allowed, because that runtime turns any other hook exit into a DENY.
    $axDeny = ($axOut -split "`n" | Where-Object { $_ -match '"permissionDecision"\s*:\s*"deny"' } | Select-Object -First 1)
    if ($axDeny -or $axRc -eq 2) {
      $axWhy = 'AXIOM gate deny'
      if ($axDeny) { try { $ao = $axDeny | ConvertFrom-Json; $w = "$($ao.permissionDecisionReason)"; if (-not $w) { $w = "$($ao.hookSpecificOutput.permissionDecisionReason)" }; if ($w) { $axWhy = $w } } catch { } }
      if ($warnings.Count) { $realErr.WriteLine(($warnings -join "`n")) }
      Deny $axWhy $axDeny
    }
  }
  if ($axOut.Trim() -or $contexts.Count) { Write-Context $axOut; $ctxDone = $true }
}
if (-not $ctxDone) { Write-Context '' }
if ($warnings.Count) { $realErr.WriteLine(($warnings -join "`n")) }
Write-HookCost $false
exit 0
