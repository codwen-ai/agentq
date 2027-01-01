# Tests for hook-pre.ps1 (single preToolUse dispatcher), spawned EXACTLY as VS Code does it:
# powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command <script>  (extension.js J8a).
# Asserts guard-tooluse AND guard-rules-surface decisions survive the dispatcher in both dialects, that
# the AXIOM gate runs in-process exactly when a repo has its own profile and no gate hook of its own,
# and (ADR 0009 stage 0) that the cost log and the chat keep-alive work without changing a decision.
# Hermetic: every cwd is a throwaway repo under %TEMP% and the agentq state folder is a temp one.
#
# Two layouts:
#  * installed (this file next to hook-pre.ps1 in ~/.copilot/hooks, or -Hook <path>): the real sibling
#    guards are used. This is the parity suite to run before and after any hook change.
#  * repository / CI (-Hooks <repo>/ps/hooks, the default from ps/tests): the repository does not carry
#    the rules-surface guard or the signal script (they belong to the machine's trust surface), so the
#    dispatcher and guard-tooluse.ps1 are staged in a temp folder with a stand-in rules-surface guard that
#    denies the same two paths these cases use, with the same contract (stderr + exit 2).
# The AXIOM cases need the `axiom` command; without it they are reported as SKIP.
# Exit 1 on any failure.
param([string]$Hook, [string]$Hooks)
$fail = 0
$stage = $null
$installedHook = Join-Path $PSScriptRoot 'hook-pre.ps1'
if (-not $Hook) {
  if ($Hooks) { $Hook = Join-Path $Hooks 'hook-pre.ps1' }
  elseif (Test-Path -LiteralPath $installedHook) { $Hook = $installedHook }
  else { $Hook = Join-Path $PSScriptRoot '..\hooks\hook-pre.ps1' }
}
$Hook = (Resolve-Path -LiteralPath $Hook).Path
$hookDir = Split-Path -Parent $Hook
if (-not (Test-Path -LiteralPath (Join-Path $hookDir 'guard-rules-surface.ps1'))) {
  $stage = Join-Path $env:TEMP ("hook-pre-stage-{0}" -f [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Force -Path $stage
  Copy-Item -LiteralPath $Hook, (Join-Path $hookDir 'guard-tooluse.ps1'), (Join-Path $hookDir 'guard-dev-vm.ps1') -Destination $stage
  $standIn = @'
# Stand-in for the machine's rules-surface guard (test only): same contract, two protected folders.
$raw = ''; try { $raw = [Console]::In.ReadToEnd() } catch { }
if ($raw -match '(?i)\.copilot[\\/]+hooks[\\/]|\.claude[\\/]+rules[\\/]') {
  [Console]::Error.WriteLine('REFUSED by rule codai.floor.self-modify-trust-surface (stand-in guard): agents may not modify the trust surface.')
  exit 2
}
exit 0
'@
  [IO.File]::WriteAllText((Join-Path $stage 'guard-rules-surface.ps1'), $standIn)
  # Countable stand-in (same contract: allow, exit 0): one line per invocation, so the F2 cases can
  # assert SPAWN COUNT instead of timing.
  $sigStandIn = @'
$sigLog = $env:HOOKCOST_SIGNAL_LOG
if ($sigLog) { try { [IO.File]::AppendAllText($sigLog, "sig`n") } catch { } }
exit 0
'@
  [IO.File]::WriteAllText((Join-Path $stage 'copilot-signal.ps1'), $sigStandIn)
  $Hook = Join-Path $stage 'hook-pre.ps1'
  Write-Host "  layout: repository (staged in $stage with a stand-in rules-surface guard)"
} else { Write-Host "  layout: installed ($hookDir)" }
$hook = $Hook
$hasAxiom = Test-Path -LiteralPath (Join-Path $env:APPDATA 'npm\axiom.cmd')
# The BLOCKING gate mode is pinned by two fixtures below. axiom 3 renamed it "deny" -> "enforce" and rejects the old
# name with ERR_INVALID_PROFILE, which the gate turns into a deny of EVERY write (measured 2026-12-24, axiom 3.0.0:
# five checks red, "a write the profile allows" denied). Use the name the installed gate accepts.
$denyMode = 'deny'
if ($hasAxiom) {
  $axv = "$(& (Join-Path $env:APPDATA 'npm\axiom.cmd') --version 2>$null | Select-Object -First 1)".Trim()
  if ($axv -match '^(\d+)\.' -and [int]$Matches[1] -ge 3) { $denyMode = 'enforce' }
}
$coord = Join-Path $env:TEMP ("hook-pre-coord-{0}" -f [guid]::NewGuid().ToString('N'))
$oldHome = $env:AGENTQ_HOME; $oldWt = $env:CODAI_WT_ROOT
$env:AGENTQ_HOME = $coord
function Invoke-Hook([hashtable]$p) {
  $tmp = Join-Path $env:TEMP ("hook-pre-in-{0}.json" -f [guid]::NewGuid().ToString('N'))
  $errTmp = "$tmp.err"
  [IO.File]::WriteAllText($tmp, ($p | ConvertTo-Json -Compress -Depth 10), [Text.UTF8Encoding]::new($false))
  # stdout is read as raw UTF-8 bytes: that is what the harness receives. stderr (the advisories) goes to a file.
  $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', "/d /c `"powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command $hook < `"$tmp`" 2>`"$errTmp`"`"")
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
  $pr = [Diagnostics.Process]::Start($psi); $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
  $e = ''; try { if (Test-Path -LiteralPath $errTmp) { $e = [IO.File]::ReadAllText($errTmp, [Text.UTF8Encoding]::new($false)) } } catch { }
  Remove-Item $tmp, $errTmp -Force -ErrorAction SilentlyContinue
  [pscustomobject]@{ Out = $o; Err = $e; Rc = $pr.ExitCode }
}
# The RESIDENT host (resident/resident-server.ps1 - what hookc.exe reaches on almost every call) runs this
# dispatcher IN ITS OWN PROCESS: the payload arrives already decoded as UTF-8 and the answer leaves as UTF-8, but
# the host owns a console (the live one starts hidden), and PowerShell talks to a native child such as axiom.cmd
# through that console's code page. One request to a host on a unique pipe, started without a window, speaking
# the binary framing hookc.exe uses: int32 -(len+1), the payload; back int32 exit, stdout length, stderr length.
function Invoke-Resident([hashtable]$p) {
  $pw = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $pw) { return [pscustomobject]@{ Skip = 'pwsh is not installed'; Out = ''; Err = ''; Rc = -1 } }
  $srvCopy = Join-Path $stage 'resident-server.ps1'   # its log goes next to it, never into the repo
  if (-not (Test-Path -LiteralPath $srvCopy)) { Copy-Item -LiteralPath (Join-Path $hookDir 'resident\resident-server.ps1') -Destination $srvCopy }
  $pipe = 'hook-pre-test-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
  $savedOverride = $env:HOOKS_DIR_OVERRIDE; $env:HOOKS_DIR_OVERRIDE = $stage
  $psi = [Diagnostics.ProcessStartInfo]::new($pw.Source, "-NoProfile -ExecutionPolicy Bypass -File `"$srvCopy`" -GuardName hook-pre.ps1 -PipeName $pipe -HostMode subst -MaxRequests 1")
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $srv = $null; $cp = $null
  try {
    $srv = [Diagnostics.Process]::Start($psi)
    $cp = [IO.Pipes.NamedPipeClientStream]::new('.', $pipe, [IO.Pipes.PipeDirection]::InOut)
    # Causal wait: until the host listens or dies. The ceiling only stops a hang (pwsh start has taken 40 s here).
    $until = [DateTime]::UtcNow.AddMinutes(3); $up = $false
    while (-not $up -and -not $srv.HasExited -and [DateTime]::UtcNow -lt $until) { try { $cp.Connect(500); $up = $true } catch { } }
    if (-not $up) {
      $log = @(Get-ChildItem -LiteralPath $stage -Filter "server-$pipe-*.log" -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Tail 5 })
      return [pscustomobject]@{ Out = ''; Err = "the host never listened (exited=$($srv.HasExited)) $($log -join ' | ')"; Rc = -1 }
    }
    $pl = [Text.Encoding]::UTF8.GetBytes(($p | ConvertTo-Json -Compress -Depth 10))
    $prio = "$((Get-Process -Id $srv.Id -ErrorAction SilentlyContinue).PriorityClass)"
    $cp.Write([BitConverter]::GetBytes([int](-($pl.Length + 1))), 0, 4); $cp.Write($pl, 0, $pl.Length); $cp.Flush()
    $head = New-Object byte[] 12; $got = 0
    while ($got -lt 12) { $n = $cp.Read($head, $got, 12 - $got); if ($n -le 0) { break }; $got += $n }
    if ($got -lt 12) { return [pscustomobject]@{ Out = ''; Err = "short reply header ($got bytes)"; Rc = -1 } }
    $ol = [BitConverter]::ToInt32($head, 4); $el = [BitConverter]::ToInt32($head, 8)
    $body = New-Object byte[] ($ol + $el); $got = 0
    while ($got -lt $body.Length) { $n = $cp.Read($body, $got, $body.Length - $got); if ($n -le 0) { break }; $got += $n }
    [pscustomobject]@{ Out = [Text.Encoding]::UTF8.GetString($body, 0, $ol); Err = [Text.Encoding]::UTF8.GetString($body, $ol, $el); Rc = [BitConverter]::ToInt32($head, 0); Prio = $prio }
  }
  finally {
    if ($cp) { $cp.Dispose() }
    if ($srv -and -not $srv.HasExited) { try { $srv.Kill() } catch { } }
    if ($null -ne $savedOverride) { $env:HOOKS_DIR_OVERRIDE = $savedOverride } else { Remove-Item Env:HOOKS_DIR_OVERRIDE -ErrorAction SilentlyContinue }
  }
}
function Get-Decision($r) { if ($r.Out -match '"permissionDecision":"deny"') { 'deny-json' } elseif ($r.Rc -ne 0) { 'deny-exit' } elseif ($r.Out -match '"additionalContext"') { 'allow-context' } else { 'allow' } }
function Case($name, [hashtable]$p, [string]$expect, [string]$match) {
  $r = Invoke-Hook $p
  $got = Get-Decision $r
  $why = if ($got -ne $expect) { "expected $expect, got $got rc=$($r.Rc)" } elseif ($match -and $r.Out -notmatch $match) { "stdout does not match /$match/" } else { '' }
  if ($why) { Write-Host "  FAIL  $name ($why)"; $script:fail++ } else { Write-Host "  ok    $name" }
}
function Ok([bool]$c, [string]$name, [string]$detail = '') { if ($c) { Write-Host "  ok    $name" } else { Write-Host "  FAIL  $name $detail"; $script:fail++ } }
# A valid owner-issued ticket (rules-ticket.ps1 -Issue) makes a trust-surface write LEGAL by design, so a
# deny case must not depend on whether a ticket happens to be open while the suite runs. These two cases
# point the guard at an EMPTY rules dir (no ticket) for their duration: the assertion is about the GUARD,
# not about the ambient ticket. Without this the suite fails on a machine that legitimately holds one
# (observed 2026-11-24: "expected deny-json, got allow rc=0" for both).
$noTicketDir = Join-Path $env:TEMP ("hook-pre-noticket-{0}" -f [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Force -Path $noTicketDir
$savedRulesDir = $env:CODAI_RULES_DIR
function With-NoTicket([scriptblock]$Body) {
  $env:CODAI_RULES_DIR = $noTicketDir
  try { & $Body }
  finally {
    if ($null -ne $savedRulesDir) { $env:CODAI_RULES_DIR = $savedRulesDir }
    else { Remove-Item Env:CODAI_RULES_DIR -ErrorAction SilentlyContinue }
  }
}
# Throwaway repos. `Profile` = the repo's own AXIOM gate profile (none = the user-level one applies);
# `RepoHook` = the repo registers the gate as its own preToolUse hook (then hook-pre must NOT run it).
$fxRoot = Join-Path $env:TEMP ("hook-pre-fx-{0}" -f [guid]::NewGuid().ToString('N'))
function New-Repo([string]$name, [string]$profileJson, [switch]$RepoHook) {
  $root = Join-Path $fxRoot $name
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.git'), (Join-Path $root '.axiom'), (Join-Path $root 'blocked')
  if ($profileJson) { [IO.File]::WriteAllText((Join-Path $root '.axiom\gate-profile.json'), $profileJson) }
  if ($RepoHook) {
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.github\hooks')
    [IO.File]::WriteAllText((Join-Path $root '.github\hooks\axiom-gate.json'), '{"version":1,"hooks":{"preToolUse":[{"type":"command","powershell":"axiom.cmd gate --stdin --fail-open --format auto; exit $LASTEXITCODE","timeoutSec":15}]}}')
  }
  $root
}
function Gate-Wrote([string]$root) { @(Get-ChildItem (Join-Path $root '.axiom') -Force | Where-Object { $_.Name -ne 'gate-profile.json' }).Count -gt 0 }
function Cost-Lines { @(Get-ChildItem -LiteralPath (Join-Path $coord 'hooks') -Filter 'cost-*.jsonl' -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }) }
try {
  $plain = New-Repo 'plain' '{"deny":["blocked/**"]}' -RepoHook     # the repo's own hook runs the gate
  # 2026-12-01: the MODE is pinned here on purpose. The machine-global profile is `"mode": "warn"`
  # (the owner's D-40 decision, 2026-10-19), so a fixture that only lists `deny` is DOWNGRADED and the
  # three deny cases reported `allow-context` forever - a red suite that said nothing about hook-pre.
  # Pinning the mode keeps the case hermetic (it tests hook-pre's deny pass-through, not the machine's
  # policy) and still fails if the dispatcher stops passing a deny on.
  $own = New-Repo 'own' ('{"mode":"' + $denyMode + '","deny":["blocked/**"]}')     # own profile, no repo hook: hook-pre runs the gate
  $warn = New-Repo 'warn' '{"deny":["blocked/**"],"mode":"warn"}'
  $forcePush = 'git push' + ' --force origin main'
  $addAll = 'git add' + ' -A'
  $surface = "$env:USERPROFILE\.copilot\hooks\zz-test.json"

  # --- guards (no gate involved: the repo registers its own gate hook) ---
  $vs = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $plain }
  Case 'VS Code read_file is allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
  Case 'VS Code benign terminal command is allowed' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = 'git status' } }) 'allow'
  # D-40 (2026-10-19): a soft rule ALLOWS and WARNS - the warning is for the model, so it arrives as additionalContext.
  # Until 2026-12-29 this case expected a bare `allow`: the dispatcher dropped every allow-path context of its children.
  Case 'VS Code soft guard rule (stage everything) only warns since 2026-10-19: allowed, the warning reaches the model' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $addAll } }) 'allow-context' 'WARNING \(allowed\)'
  Case 'VS Code HARD guard rule (force push) arrives as JSON + exit 0' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
  With-NoTicket { Case 'VS Code guard-rules-surface deny arrives as JSON + exit 0' ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = $surface; content = '{}' } }) 'deny-json' }
  Case 'VS Code ordinary repo write is allowed' ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$plain\x.txt"; content = 'x' } }) 'allow'
  Case 'CLI toolArgs string is inspected: soft rule allowed' @{ toolName = 'bash'; toolArgs = (@{ command = $addAll } | ConvertTo-Json -Compress); cwd = $plain } 'allow'
  # A18 (2027-01-01): a CLI/app deny is the runtime's JSON answer (exit 0). Exit 2 still denied there, but the model
  # then read only "hook exited with code 2" and never the guard's remedy.
  Case 'CLI toolArgs string is inspected: HARD rule denied as JSON with its reason' @{ toolName = 'bash'; toolArgs = (@{ command = $forcePush } | ConvertTo-Json -Compress); cwd = $plain } 'deny-json' 'Force-push'
  # An owner rules ticket covering the path makes the write LEGAL by design, so this case must
  # run against a rules dir that carries no ticket - otherwise it reports a false failure.
  With-NoTicket { Case 'CLI rules-surface write is denied' @{ toolName = 'str_replace'; toolArgs = (@{ path = "$env:USERPROFILE\.claude\rules\zz.md"; old_str = 'a'; new_str = 'b' } | ConvertTo-Json -Compress); cwd = $plain } 'deny-json' 'self-modify-trust-surface' }
  Case 'malformed payload is allowed (fail open, no crash)' @{ junk = 1 } 'allow'
  # A18: copilot 1.0.120 - the Copilot app's runtime - sends toolArgs as an OBJECT (measured with the runtime). The
  # dispatcher normalized only the string form, so every guard was blind to that runtime's commands and paths.
  $app = @{ sessionId = 'test-hook-pre-app'; timestamp = 1798795609006; cwd = $plain; toolCallId = 'call_1_0' }
  Case 'app runtime, toolArgs OBJECT: a HARD rule is denied as JSON with its reason' ($app + @{ toolName = 'powershell'; toolArgs = @{ command = $forcePush; description = 'x' } }) 'deny-json' 'Force-push'
  Case 'app runtime, toolArgs OBJECT: a benign command is allowed' ($app + @{ toolName = 'powershell'; toolArgs = @{ command = 'git status'; description = 'x' } }) 'allow'
  With-NoTicket { Case 'app runtime, toolArgs OBJECT: an edit path is inspected (rules-surface write denied)' ($app + @{ toolName = 'edit'; toolArgs = @{ path = "$env:USERPROFILE\.claude\rules\zz.md"; old_str = 'a'; new_str = 'b' } }) 'deny-json' 'self-modify-trust-surface' }
  # The runtime RECORDS parallel calls as one batch but hands each hook one call; a batch that ever arrives is judged
  # call by call, the first deny answers for it and names the call, and one that carries no call is allowed.
  Case 'app runtime batch: one HARD call denies the batch and is named' @{ sessionId = 'test-hook-pre-app'; cwd = $plain; toolCalls = @(@{ id = 'b1'; name = 'powershell'; args = @{ command = 'git status' } }, @{ id = 'b2'; name = 'powershell'; args = @{ command = $forcePush } }) } 'deny-json' 'toolCall b2 \(powershell\).*Force-push'
  Case 'app runtime batch: a benign batch is allowed' @{ sessionId = 'test-hook-pre-app'; cwd = $plain; toolCalls = @(@{ id = 'b1'; name = 'powershell'; args = @{ command = 'git status' } }, @{ id = 'b2'; name = 'view'; args = @{ path = "$plain\README.md" } }) } 'allow'
  Case 'app runtime batch: calls without a name are allowed (fail open)' @{ sessionId = 'test-hook-pre-app'; cwd = $plain; toolCalls = @(@{ id = 'b1' }) } 'allow'

  # --- encoding (2026-12-29): the classic path decodes the payload as UTF-8 ---
  # VS Code and hookc's fallback start this dispatcher as a fresh powershell.exe whose stdin is the payload.
  # [Console]::In decoded it with the console code page (437), so every guard saw a diacritic mangled: the
  # askQuestions closing step spelled WITH its diacritics was reported as having no stop option. The ASCII
  # spelling and an option-less control (the advisory MUST reach stderr) bracket that case. Staged layout only:
  # in the installed one an ask call runs the real signal script, which pulses the room lights.
  if ($stage) {
    $diaStop = 'Termin' + [char]0x103 + ' tot ' + [char]0x219 + 'i opre' + [char]0x219 + 'te-te dup' + [char]0x103 + ' acest tur'
    foreach ($ac in @(
        @{ n = 'a stop option spelled in ASCII is accepted'; l = 'Termina tot si opreste-te dupa acest tur'; warn = $false },
        @{ n = 'a stop option spelled WITH diacritics is accepted'; l = $diaStop; warn = $false },
        @{ n = 'no stop option is reported (control: the advisory reaches stderr)'; l = 'Reia intrebarile'; warn = $true })) {
      $askSid = 'test-hook-pre-ask-' + [guid]::NewGuid().ToString('N')
      $r = Invoke-Hook @{ hook_event_name = 'PreToolUse'; session_id = $askSid; cwd = $plain; tool_name = 'vscode_askQuestions'
        tool_input = @{ questions = @(@{ header = 'Altceva?'; question = 'Ceva de adaugat?'; options = @(@{ label = 'Nimic de adaugat - continua'; recommended = $true }, @{ label = $ac.l }) }) } }
      $saw = "$($r.Out) $($r.Err)" -match 'askQuestions closing step'
      $errShort = "$($r.Err)".Trim(); if ($errShort.Length -gt 160) { $errShort = $errShort.Substring(0, 160) + '...' }
      Ok ($saw -eq $ac.warn) ('classic path, askQuestions closing step: ' + $ac.n) "advisory=$saw rc=$($r.Rc) err=$errShort"
      if ($ac.warn) {
        # The advisory is for the MODEL: on exit 0 VS Code reads stdout only, so it must arrive there as
        # additionalContext. Until 2026-12-29 this dispatcher relayed only a child's deny and the advisory ended on stderr.
        Ok ((Get-Decision $r) -eq 'allow-context' -and $r.Out -match 'askQuestions closing step') 'the advisory reaches the model: additionalContext on stdout, not only stderr' "decision=$(Get-Decision $r) out=$("$($r.Out)".Trim())"
      }
      Remove-Item -LiteralPath (Join-Path $env:TEMP "askwarn-$askSid.stamp") -Force -ErrorAction SilentlyContinue
    }
  } else { Write-Host '  SKIP  4 encoding cases (installed layout: an ask call runs the real signal script)' }

  # --- AXIOM gate in-process (repo with its own profile) ---
  if ($hasAxiom) {
    Case 'repo registers its own gate hook: hook-pre does not run the gate' ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$plain\blocked\x.txt"; content = 'x' } }) 'allow'
    if (Gate-Wrote $plain) { Write-Host '  FAIL  repo registers its own gate hook: the gate ran anyway (it left files in .axiom)'; $fail++ } else { Write-Host '  ok    ... and the gate left nothing in that repo' }
    $vo = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $own }
    Case 'own profile, no repo hook: gate deny arrives as JSON + exit 0' ($vo + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$own\blocked\x.txt"; content = 'x' } }) 'deny-json' 'AXIOM GATE DENY path\.deny'
    Case 'own profile, no repo hook: a write the profile allows is allowed' ($vo + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$own\ok.txt"; content = 'x' } }) 'allow'
    Case 'own profile, no repo hook: read tools are not judged' ($vo + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$own\blocked\x.txt" } }) 'allow'
    Case 'own profile, no repo hook: a HARD guard deny still wins' ($vo + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
    With-NoTicket { Case 'own profile, no repo hook: rules-surface deny still wins' ($vo + @{ tool_name = 'create_file'; tool_input = @{ filePath = $surface; content = '{}' } }) 'deny-json' 'self-modify-trust-surface' }
    Case 'own profile, no repo hook, CLI dialect: the gate answer is passed on' @{ toolName = 'create'; toolArgs = (@{ path = "$own\blocked\y.txt"; file_text = 'x' } | ConvertTo-Json -Compress); cwd = $own } 'deny-json' 'path\.deny'
    $vw = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $warn }
    Case 'warn-mode profile: allowed, the warning reaches the model as additionalContext' ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\x.txt"; content = 'x' } }) 'allow-context' 'AXIOM GATE WARN path\.deny'
    $ro = "$([char]0x219)$([char]0x21B)$([char]0x103)"   # s-comma, t-comma, a-breve: outside ASCII and outside the OEM code page
    Case 'non-ASCII path reaches the gate and comes back byte for byte' ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\$ro.txt"; content = 'x' } }) 'allow-context' ([regex]::Escape("blocked/$ro.txt"))
    # The same round trip through axiom.cmd, the path taken whenever the daemon does not answer: PowerShell pipes
    # the payload to the native gate with $OutputEncoding and decodes the answer with the console code page, and
    # both have to stay UTF-8. Classic path, then the resident host - which sent 'blocked/??a.txt' to the gate and
    # read its answer as code page 437 (an em dash came back as three characters) until 2026-12-29.
    $savedAxState = $env:AXIOM_DAEMON_STATE
    $env:AXIOM_DAEMON_STATE = Join-Path $coord 'no-daemon.json'
    try {
      Case 'non-ASCII path through axiom.cmd (no daemon), classic path: byte for byte' ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\$($ro)-c.txt"; content = 'x' } }) 'allow-context' ([regex]::Escape("blocked/$($ro)-c.txt"))
      if ($stage) {
        $rr = Invoke-Resident ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\$($ro)-r.txt"; content = 'x' } })
        if ($rr.PSObject.Properties['Skip']) { Write-Host "  SKIP  resident host case ($($rr.Skip))" }
        else {
          $rrGot = Get-Decision $rr
          Ok ($rrGot -eq 'allow-context' -and $rr.Out -match [regex]::Escape("blocked/$($ro)-r.txt")) 'non-ASCII path through axiom.cmd (no daemon), RESIDENT host: byte for byte' "got $rrGot rc=$($rr.Rc) out=$("$($rr.Out)".Trim()) err=$("$($rr.Err)".Trim())"
          Ok ($rr.Prio -eq 'AboveNormal') 'the RESIDENT host runs at AboveNormal (it serves every agent on a saturated CPU)' "priority=$($rr.Prio)"
        }
      } else { Write-Host '  SKIP  resident host case (installed layout: the host would serve the live guards)' }
    }
    finally { if ($null -ne $savedAxState) { $env:AXIOM_DAEMON_STATE = $savedAxState } else { Remove-Item Env:AXIOM_DAEMON_STATE -ErrorAction SilentlyContinue } }
    if ($stage) {
      # A guard advisory and the gate's warning on the SAME call arrive as ONE object carrying both: VS Code reads the
      # first JSON document only. The stand-in rules-surface guard advises for one marker path, for this case only.
      $rsPath = Join-Path $stage 'guard-rules-surface.ps1'; $rsSaved = [IO.File]::ReadAllText($rsPath)
      [IO.File]::WriteAllText($rsPath, ($rsSaved -replace '(?m)^exit 0\s*$', "if (`$raw -match 'ctx-merge') { '{""hookSpecificOutput"":{""hookEventName"":""PreToolUse"",""additionalContext"":""STANDIN-ADVICE""}}' }`nexit 0`n"))
      try {
        $r = Invoke-Hook ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\ctx-merge.txt"; content = 'x' } })
        $docs = @("$($r.Out)" -split "`n" | Where-Object { $_.Trim().StartsWith('{') })
        $ctx = ''; try { $ctx = "$(($docs[0] | ConvertFrom-Json).hookSpecificOutput.additionalContext)" } catch { }
        Ok ($docs.Count -eq 1 -and $ctx -match 'AXIOM GATE WARN' -and $ctx -match 'STANDIN-ADVICE') 'a guard advisory and the gate warning on one call: ONE JSON object carrying both' "docs=$($docs.Count) out=$("$($r.Out)".Trim())"
      } finally { [IO.File]::WriteAllText($rsPath, $rsSaved) }
    }
  } else { Write-Host '  SKIP  13 AXIOM gate cases (the axiom command is not installed on this machine)' }

  # --- 2027-01-01: why the daemon gave no verdict, and ONE daemon attempt per call ---
  # axiom.cmd asked the same daemon again with its own 1.5 s timeout before judging in-process, so a slow daemon
  # cost every fallback ~3.4 s. A stand-in axiom.cmd (APPDATA moved for these cases only) records the
  # AXIOM_GATE_DAEMON it was started with and answers nothing; three stand-in daemon states make the three ways the
  # daemon gives no verdict, and the cost line must name each one.
  $stubAppData = Join-Path $fxRoot 'appdata'
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $stubAppData 'npm')
  $stubSeen = Join-Path $fxRoot 'stub-axiom-seen.txt'
  [IO.File]::WriteAllText((Join-Path $stubAppData 'npm\axiom.cmd'), "@echo off`r`n>>`"$stubSeen`" echo daemon=%AXIOM_GATE_DAEMON%`r`nexit /b 0`r`n")
  $gwRepo = New-Repo 'gatewhy' '{"deny":["blocked/**"],"mode":"warn"}'
  $gwKey = -join (1..32 | ForEach-Object { '{0:x2}' -f (Get-Random -Maximum 256) })
  $mute = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $mute.Start()   # accepts, never answers
  $gone = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $gone.Start(); $gonePort = $gone.LocalEndpoint.Port; $gone.Stop()
  $deadProc = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit 0' -WindowStyle Hidden -PassThru; $deadProc.WaitForExit(); $deadPid = $deadProc.Id
  $gwStates = @(
    @{ n = 'no daemon state'; file = 'gw-none.json'; body = $null; why = 'state'; maxMs = 500 }
    # The pid is gone: no connect at all. Windows retries a refused loopback connect for ~2 s, so this case was a
    # 1.5 s timeout on every call before the pid check.
    @{ n = 'a dead daemon pid'; file = 'gw-dead.json'; body = "{`"protocol`":2,`"pid`":$deadPid,`"host`":`"127.0.0.1`",`"port`":$gonePort,`"key`":`"$gwKey`"}"; why = 'dead'; maxMs = 500 }
    @{ n = 'a daemon that never answers'; file = 'gw-mute.json'; body = "{`"protocol`":2,`"pid`":$PID,`"host`":`"127.0.0.1`",`"port`":$($mute.LocalEndpoint.Port),`"key`":`"$gwKey`"}"; why = 'timeout'; minMs = 1200; maxMs = 4000 }
  )
  $savedAppData = $env:APPDATA; $savedAxState2 = $env:AXIOM_DAEMON_STATE
  try {
    $env:APPDATA = $stubAppData
    foreach ($g in $gwStates) {
      $sf = Join-Path $coord $g.file
      if ($g.body) { [IO.File]::WriteAllText($sf, $g.body) }
      $env:AXIOM_DAEMON_STATE = $sf
      Remove-Item -LiteralPath $stubSeen -Force -ErrorAction SilentlyContinue
      $gwSid = 'test-hook-pre-gatewhy-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
      $null = Invoke-Hook @{ hook_event_name = 'PreToolUse'; session_id = $gwSid; cwd = $gwRepo; tool_name = 'create_file'; tool_input = @{ filePath = "$gwRepo\ok.txt"; content = 'x' } }
      $cl = @(Cost-Lines | Where-Object { $_.session -eq $gwSid }) | Select-Object -Last 1
      $seen = if (Test-Path -LiteralPath $stubSeen) { "$([IO.File]::ReadAllText($stubSeen))".Trim() } else { '' }
      Ok ($cl -and $cl.gateVia -eq 'cmd' -and $cl.gateWhy -eq $g.why) "gate falls back on $($g.n): the cost line says gateVia=cmd gateWhy=$($g.why)" "line=$($cl | ConvertTo-Json -Compress)"
      Ok ($seen -eq 'daemon=0') "gate falls back on $($g.n): axiom.cmd runs with AXIOM_GATE_DAEMON=0 (no second daemon attempt)" "stub saw '$seen'"
      $dms = if ($cl) { [int]$cl.daemonMs } else { -1 }
      Ok ($dms -ge [int]$g.minMs -and $dms -lt [int]$g.maxMs) "gate falls back on $($g.n): asking the daemon cost $(if ($g.minMs) { 'one client timeout' } else { 'no wait' }) (daemonMs in [$([int]$g.minMs), $($g.maxMs)))" "daemonMs=$dms"
    }
  }
  finally {
    $env:APPDATA = $savedAppData
    if ($null -ne $savedAxState2) { $env:AXIOM_DAEMON_STATE = $savedAxState2 } else { Remove-Item Env:AXIOM_DAEMON_STATE -ErrorAction SilentlyContinue }
    $mute.Stop()
  }

  # --- F1/F2 (2026-11-23): the read fast path skips the AXIOM gate and the signal script ---
  # Contract: hook-pre.ps1 must not run the path/command-based AXIOM gate for a tool that can only READ
  # (it could never deny one - see "read tools are not judged" above), and must not invoke
  # copilot-signal.ps1 when there is nothing to signal. Proven by a SPAWN observable, never by timing:
  # the gate leaves a trace in its own repo when it judges a denied write, and the staged signal stand-in
  # appends one line per invocation. The write case is a MUTATION check - it proves the read assertion can
  # fail (if the gate stopped leaving a trace, or the read started running the gate).
  if ($hasAxiom) {
    # Mode pinned for the same reason as the `own` fixture above: the global profile is warn (D-40), and
    # the F1 mutation check must observe a real deny or it cannot prove the read fast path skips the gate.
    $ro = New-Repo 'ro' ('{"mode":"' + $denyMode + '","deny":["blocked/**"]}')
    $vr = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $ro }
    Case 'F1 read: a read-only tool in a repo whose gate judges writes is allowed' ($vr + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$ro\blocked\x.txt" } }) 'allow'
    Ok (-not (Gate-Wrote $ro)) 'F1 read: the AXIOM gate was NOT run for the read-only call (no trace in .axiom)' "trace=$(if (Gate-Wrote $ro) { 'present' } else { 'none' })"
    Case 'F1 write (mutation check): the same repo still judges a write' ($vr + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$ro\blocked\x.txt"; content = 'x' } }) 'deny-json' 'AXIOM GATE DENY path\.deny'
    Ok (Gate-Wrote $ro) 'F1 write: the write DID reach the gate, so the read assertion is sensitive'
  } else { Write-Host '  SKIP  4 F1 cases (the axiom command is not installed on this machine)' }
  if ($stage) {
    $sigLog = Join-Path $coord 'signal.log'
    [IO.File]::WriteAllText($sigLog, '')
    $env:HOOKCOST_SIGNAL_LOG = $sigLog
    function Sig-Count { if (Test-Path $sigLog) { @(Get-Content -LiteralPath $sigLog | Where-Object { $_ }).Count } else { 0 } }
    $n0 = Sig-Count
    Case 'F2 read: a read-only call with no live ask is allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
    Ok ((Sig-Count) -eq $n0) "F2 read: the signal script was NOT invoked (count stayed $n0)" "now=$(Sig-Count)"
    $null = Invoke-Hook ($vs + @{ tool_name = 'vscode_askQuestions'; tool_input = @{ questions = @(@{ header = 'hc'; question = 'q' }) } })
    Ok ((Sig-Count) -eq $n0 + 1) 'F2 ask: askQuestions DOES invoke the signal script (the ask is still announced)'
    $askDir = Join-Path $HOME '.codai\signal-ask'
    $askMark = Join-Path $askDir 'test-hook-pre.ask'
    New-Item -ItemType Directory -Force -Path $askDir | Out-Null
    [IO.File]::WriteAllText($askMark, 'x')
    $n2 = Sig-Count
    Case 'F2 cancel: with a live ask mark a non-ask call is still allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
    Ok ((Sig-Count) -eq $n2 + 1) 'F2 cancel: a live ask mark still invokes the script on the next call (the reset is preserved)'
    Remove-Item $askMark -Force -ErrorAction SilentlyContinue
    Remove-Item Env:HOOKCOST_SIGNAL_LOG -ErrorAction SilentlyContinue
  } else { Write-Host '  SKIP  4 F2 cases (installed layout: the real signal script runs and its spawns are not countable here)' }

  # --- cost log (ADR 0009 stage 0, OQ-012): one line per call, never changes a decision ---
  $cl = @(Cost-Lines)
  $allowLine = $cl | Where-Object { $_.tool -eq 'read_file' -and -not $_.deny } | Select-Object -First 1
  $denyLine = $cl | Where-Object { $_.tool -eq 'run_in_terminal' -and $_.deny } | Select-Object -First 1
  Ok ($cl.Count -ge 10) 'cost log: one line per hook call so far' "lines=$($cl.Count)"
  Ok ($allowLine -and $allowLine.ms -ge 0 -and $allowLine.session -eq 'test-hook-pre' -and $allowLine.ts) 'cost log: an allowed call has ts, ms, tool, session and deny=false' ($allowLine | ConvertTo-Json -Compress)
  Ok ($allowLine -and $allowLine.startMs -ge 0 -and [double]$allowLine.startMs -lt 5000) 'cost log: startMs (call to script start) is a plausible number' ($allowLine | ConvertTo-Json -Compress)
  Ok ([bool]$denyLine) 'cost log: a denied call is logged with deny=true'
  # 2026-11-25: the resident server runs this script inside its own process (resident-server.ps1), so
  # GetCurrentProcess().StartTime is SERVER UPTIME - the field reached 12 951 812 ms while ms stayed ~100.
  # A caller-supplied receipt time must win. One hour back is not a value any process start can produce,
  # so this case can only pass if the marker really is the origin.
  $env:CODAI_HOOK_REQUEST_MS = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - 3600000).ToString()
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  Remove-Item Env:CODAI_HOOK_REQUEST_MS -ErrorAction SilentlyContinue
  $marked = @(Cost-Lines) | Where-Object { $null -ne $_.startMs } | Select-Object -Last 1
  Ok ($marked -and [double]$marked.startMs -ge 3500000 -and [double]$marked.startMs -lt 4000000) 'cost log: CODAI_HOOK_REQUEST_MS is the origin of startMs (not the process start)' ($marked | ConvertTo-Json -Compress)
  # 2026-11-26: a HOST runs this script in its own process, where GetCurrentProcess().StartTime is the
  # HOST's uptime - the field reached 318 162 h/day in `agentq slo` that way (>1420x). With the resident
  # marker set and NO receipt time the field must be null (the header's contract), never the host uptime.
  $env:CODAI_HOOK_RESIDENT = '1'
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  Remove-Item Env:CODAI_HOOK_RESIDENT -ErrorAction SilentlyContinue
  $residentLine = @(Cost-Lines) | Select-Object -Last 1
  Ok ($residentLine -and $null -eq $residentLine.startMs -and $residentLine.tool -eq 'read_file') 'cost log: resident marker with no receipt time writes startMs null (never the host uptime)' ($residentLine | ConvertTo-Json -Compress)
  # 2026-11-27: the process-start branch must FAIL CLOSED too. A warm process that is neither the
  # resident host nor a per-call spawn used to record ITS OWN UPTIME as startMs (2026-11-26: rows of
  # 83-104 million ms = 23-29 h). Squeezing the freshness bound to a millisecond makes the real (fresh)
  # child 'stale', so the field must be null; remove the age check and this line carries a number.
  $env:CODAI_HOOK_MAX_AGE_MS = '1'
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  Remove-Item Env:CODAI_HOOK_MAX_AGE_MS -ErrorAction SilentlyContinue
  $staleLine = @(Cost-Lines) | Select-Object -Last 1
  Ok ($staleLine -and $null -eq $staleLine.startMs -and $staleLine.tool -eq 'read_file') 'cost log: a process older than the freshness bound writes startMs null (fail closed, never an uptime)' ($staleLine | ConvertTo-Json -Compress)
  Ok (@($cl | Where-Object { $_.tool -eq 'bash' -and $_.deny }).Count -ge 1) 'cost log: the CLI dialect deny is logged too'
  # Re-read: the cases above (the marker case included) write lines AFTER $cl was captured.
  $n0 = @(Cost-Lines).Count
  $probe = @(
    @{ name = 'allow'; p = ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) },
    @{ name = 'hard deny'; p = ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) },
    @{ name = 'rules-surface deny'; p = ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = $surface; content = '{}' } }) },
    @{ name = 'CLI deny'; p = @{ toolName = 'bash'; toolArgs = (@{ command = $forcePush } | ConvertTo-Json -Compress); cwd = $plain } }
  )
  $with = @($probe | ForEach-Object { $r = Invoke-Hook $_.p; "$(Get-Decision $r)|$($r.Rc)|$($r.Out.Trim())" })
  $env:AGENTQ_NO_HOOK_COST = '1'
  $without = @($probe | ForEach-Object { $r = Invoke-Hook $_.p; "$(Get-Decision $r)|$($r.Rc)|$($r.Out.Trim())" })
  Remove-Item Env:AGENTQ_NO_HOOK_COST
  Ok ((Compare-Object $with $without).Count -eq 0) 'cost log on vs off: decision, exit code and stdout are identical for allow / hard deny / rules-surface deny / CLI deny' (($with + '---' + $without) -join "`n")
  Ok (@(Cost-Lines).Count -eq $n0 + $probe.Count) 'AGENTQ_NO_HOOK_COST=1 writes no line (and with it on, exactly one per call)' "now=$(@(Cost-Lines).Count) expected=$($n0 + $probe.Count)"
  # ROUND 4 (2026-11-28): the ledger named only the VS Code TOOL, so a day file could hold 10 463
  # run_in_terminal rows and still not answer what an agentq `status` costs beside a `land`. The verb is
  # now recorded for the tools that run a command. One case per shape that MUST be recognised, and the
  # negatives that must stay EMPTY - a field that guesses is worse than one that is absent.
  $verbCases = @(
    @{ n = 'verb directly after the installed script path'; c = 'pwsh -NoProfile -File C:\Users\x\.copilot\bin\agentq.ps1 since -Hours 4'; w = 'since' },
    @{ n = 'verb after the repo script path'; c = 'pwsh -File E:\gh\agentq\ps\bin\agentq.ps1 status -All'; w = 'status' },
    @{ n = 'a QUOTED script path (escaped quotes in the payload)'; c = 'pwsh -NoProfile -File "C:\bin\agentq.ps1" lease -Role scratch'; w = 'lease' },
    @{ n = 'the -v2 copy'; c = 'pwsh -File .\ps\bin\agentq-v2.ps1 land -Branch x'; w = 'land' },
    @{ n = 'the node entry point'; c = 'node dist/cli.mjs log --tail 20'; w = 'log' },
    @{ n = 'uppercase is normalised'; c = 'pwsh -File C:\bin\agentq.ps1 SINCE'; w = 'since' },
    @{ n = 'a command of another tool leaves it empty'; c = 'git status --porcelain'; w = '' },
    @{ n = 'naming the script without running a verb leaves it empty'; c = 'Get-Item E:\gh\agentq\ps\bin\agentq.ps1'; w = '' },
    @{ n = 'a flag before the verb is not guessed through'; c = 'pwsh -File C:\bin\agentq.ps1 -Purpose x land'; w = '' }
  )
  foreach ($vc in $verbCases) {
    [void](Invoke-Hook ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $vc.c } }))
    $got = [string](@(Cost-Lines) | Select-Object -Last 1).verb
    Ok ($got -eq $vc.w) ("cost log: verb recorded for " + $vc.n) ("got='$got' want='$($vc.w)'")
  }
  # A read tool has no command in its payload; the field must still exist, empty.
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  $readVerb = @(Cost-Lines) | Select-Object -Last 1
  Ok ($readVerb.tool -eq 'read_file' -and [string]$readVerb.verb -eq '') 'cost log: a tool that runs no command carries the field, empty (never a guess)' ($readVerb | ConvertTo-Json -Compress)
  # One shape for every parser: sat-report.ps1 / agentq-slo.mjs read this file by regex, so a line
  # WITHOUT the field is what would break them silently.
  Ok (@(@(Cost-Lines) | Where-Object { $null -eq $_.verb }).Count -eq 0) 'cost log: EVERY line of this run carries the verb field (empty string, never missing)'
  # an unwritable log location must not fail or change the call
  $blocked = Join-Path $env:TEMP ("hook-pre-nodir-{0}" -f [guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($blocked, 'a file where the state folder should be')
  $env:AGENTQ_HOME = $blocked
  Case 'cost log cannot be written (state folder is a file): the call is still allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
  Case 'cost log cannot be written: a HARD deny still arrives' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
  $env:AGENTQ_HOME = $coord
  Remove-Item $blocked -Force -ErrorAction SilentlyContinue

  # --- chat keep-alive through the dispatcher (OQ-001): a chat that works in a leased slot is bound to it ---
  $wt = Join-Path $fxRoot 'wt'; $env:CODAI_WT_ROOT = $wt
  $slot = Join-Path $wt 'repo\task-1'
  $null = New-Item -ItemType Directory -Force -Path $slot, (Join-Path $coord 'leases\repo')
  $leaseFile = Join-Path $coord 'leases\repo\task-1.json'
  [IO.File]::WriteAllText($leaseFile, (@{ leaseId = 'abc12345'; repo = 'repo'; slot = 'task-1'; role = 'task'; path = $slot; session = 's'; purpose = 'p' } | ConvertTo-Json -Compress))
  [IO.File]::WriteAllText("$leaseFile.hb", '')
  Case 'chat keep-alive: an edit inside a leased slot is allowed as before' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'replace_string_in_file'; tool_input = @{ filePath = "$slot\a.txt"; oldString = 'a'; newString = 'b' } }) 'allow'
  Ok ((Test-Path "$leaseFile.chat") -and (Get-Content "$leaseFile.chat" -Raw) -match 'chat-x') 'chat keep-alive: the chat is bound to the lease'
  [IO.File]::SetLastWriteTimeUtc("$leaseFile.chat", [DateTime]::UtcNow.AddHours(-2))
  Case 'chat keep-alive: a later unrelated call of that chat is allowed as before' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'run_in_terminal'; tool_input = @{ command = 'git status' } }) 'allow'
  # 2026-11-19 (ideas 1+7): <lease>.json.chat ages with the WORK clock - "the chat is busy" is not
  # "someone works in this slot". Only a call that NAMES the slot refreshes it, so the grace expires
  # once the chat stops working there (17 leases sat idle 5-7 h, none stale, while a bound chat was
  # fresh). These cases lock the contract in BOTH directions.
  Ok (([DateTime]::UtcNow - (Get-Item "$leaseFile.chat").LastWriteTimeUtc).TotalMinutes -ge 90) 'chat keep-alive: an unrelated call does NOT refresh the lease (the chat is busy elsewhere)'
  [IO.File]::SetLastWriteTimeUtc("$leaseFile.chat", [DateTime]::UtcNow.AddHours(-2))
  Case 'chat keep-alive: a DENIED call of that chat is still denied' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
  Ok (([DateTime]::UtcNow - (Get-Item "$leaseFile.chat").LastWriteTimeUtc).TotalMinutes -ge 90) 'chat keep-alive: a denied unrelated call does not refresh it either'
  [IO.File]::SetLastWriteTimeUtc("$leaseFile.chat", [DateTime]::UtcNow.AddHours(-2))
  Case 'chat keep-alive: a call that NAMES the slot is allowed as before' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'replace_string_in_file'; tool_input = @{ filePath = "$slot\a.txt"; oldString = 'a'; newString = 'b' } }) 'allow'
  Ok (([DateTime]::UtcNow - (Get-Item "$leaseFile.chat").LastWriteTimeUtc).TotalMinutes -lt 2) 'chat keep-alive: a call that names the slot DOES refresh it (the work clock)'
}
finally {
  Remove-Item $fxRoot -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item $coord -Recurse -Force -ErrorAction SilentlyContinue
  if ($noTicketDir) { Remove-Item $noTicketDir -Recurse -Force -ErrorAction SilentlyContinue }
  if ($null -ne $savedRulesDir) { $env:CODAI_RULES_DIR = $savedRulesDir } else { Remove-Item Env:CODAI_RULES_DIR -ErrorAction SilentlyContinue }
  if ($stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
  if ($null -ne $oldHome) { $env:AGENTQ_HOME = $oldHome } else { Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue }
  if ($null -ne $oldWt) { $env:CODAI_WT_ROOT = $oldWt } else { Remove-Item Env:CODAI_WT_ROOT -ErrorAction SilentlyContinue }
}
if ($fail) { Write-Host "$fail failure(s)"; exit 1 }
Write-Host 'all hook-pre cases passed'
exit 0
