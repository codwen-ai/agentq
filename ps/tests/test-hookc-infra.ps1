# hookc infrastructure errors fail OPEN; a deliberate deny still denies (2026-12-25, coordinator ba444d3f).
#
# Why. The Copilot app runtime (copilot 1.0.57+, changelog "preToolUse hook errors now deny the tool call
# instead of silently allowing execution") turns a preToolUse hook's ERROR exit into a DENY. hookc returned
# 3 on its own infrastructure errors (guard missing, temp file, USERPROFILE unset, out of memory), a crashed
# guard came back as powershell's exit 1, and the resident host answered a crashed script with exit 2 - the
# DENY code. Registered for app sessions (owner item A18), one broken install would deny every tool call of
# every app session at once, the coordinator included. VS Code was never affected: there every exit but a
# JSON deny is a non-blocking error and the tool runs. Rule now: hookc passes 0 and 2 (the guard's own
# allow/deny) through untouched and turns ANY other outcome into exit 0 + a stderr warning + one journal line
# `hook-infra-error`; the resident reports a crashed script as exit 1 (a crash, not a deny).
#
# The dynamic half compiles ps/hooks/resident/hookc4.c with gcc (mingw-w64, as build-client.ps1 does) into
# TEMP and drives it with no server, a classic guard, and a real resident-server.ps1 on a unique pipe. Without
# Windows or gcc it is SKIPPED with the reason; the static half always runs.
param(
  [string]$Source = (Join-Path $PSScriptRoot '..\hooks\resident\hookc4.c'),
  [string]$Server = (Join-Path $PSScriptRoot '..\hooks\resident\resident-server.ps1'),
  [string]$Pwsh = 'pwsh'
)
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { $script:pass++; Write-Output "PASS $Name" } else { $script:fail++; Write-Output "FAIL $Name $Detail" }
}

# ---- static half --------------------------------------------------------------------------------------------
$src = [IO.File]::ReadAllText((Resolve-Path $Source).Path)
Check 's1 hookc journals its infrastructure errors as hook-infra-error' ($src -match 'hook-infra-error')
Check 's2 no infrastructure path in hookc returns 3 any more' (-not ($src -match 'return\s+3\s*;'))
$srv = [IO.File]::ReadAllText((Resolve-Path $Server).Path)
Check 's3 the resident reports a crashed script as exit 1, never the deny code 2' (($srv -match "failed state -> 1") -and ($srv -notmatch '\$exit = 2;'))

# ---- dynamic half -------------------------------------------------------------------------------------------
$skip = $null
if ($env:OS -ne 'Windows_NT') { $skip = 'not Windows (named pipes + a PE client)' }
$gcc = (Get-Command gcc -ErrorAction SilentlyContinue).Source
if (-not $skip -and -not $gcc) { $skip = 'gcc (mingw-w64) not on PATH' }
if ($skip) {
  Write-Output "note: dynamic half SKIPPED - $skip"
  Write-Output "hookc infra: pass=$pass fail=$fail (dynamic half skipped)"
  if ($fail) { exit 1 } else { exit 0 }
}
$fx = Join-Path ([IO.Path]::GetTempPath()) ('hkinfra-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $fx, "$fx\coord" | Out-Null
$exe = Join-Path $fx 'hookc.exe'
& $gcc -O2 -municode -Wall -Wextra '-Wl,--no-insert-timestamp' -o $exe (Resolve-Path $Source).Path 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exe)) { Check 'd0 hookc4.c compiles' $false "gcc exit $LASTEXITCODE"; Write-Output "hookc infra: pass=$pass fail=$fail"; exit 1 }
$payload = '{"tool_name":"run_in_terminal","tool_input":{"command":"echo hookc-infra"}}'
$journal = Join-Path $fx 'coord\journal.jsonl'
function Read-InfraLines { if (Test-Path -LiteralPath $journal) { @(Get-Content -LiteralPath $journal | Where-Object { $_ -match '"hook-infra-error"' }) } else { @() } }
# Runs hookc with the payload on stdin, the given args and environment; USERPROFILE can be removed.
function Invoke-Hookc([string[]]$ArgList, [hashtable]$Env = @{}, [switch]$NoUserProfile) {
  $psi = [Diagnostics.ProcessStartInfo]::new($exe)
  foreach ($a in $ArgList) { $psi.ArgumentList.Add($a) }
  $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.Environment['AGENTQ_HOME'] = (Join-Path $fx 'coord')
  $psi.Environment['HOOKC_TIMEOUT_MS'] = '8000'
  foreach ($k in $Env.Keys) { $psi.Environment[$k] = "$($Env[$k])" }
  if ($NoUserProfile) { [void]$psi.Environment.Remove('USERPROFILE') }
  $p = [Diagnostics.Process]::Start($psi)
  $p.StandardInput.Write($payload); $p.StandardInput.Close()
  $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit(90000)) { try { $p.Kill($true) } catch { }; return [pscustomobject]@{ code = -999; out = ''; err = 'TIMEOUT' } }
  [pscustomobject]@{ code = $p.ExitCode; out = $so.Result; err = $se.Result }
}
$noPipe = 'hkinfra-none-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
try {
  # A. the classic guard is missing (no server, so hookc takes the classic path)
  $n0 = (Read-InfraLines).Count
  $r = Invoke-Hookc @((Join-Path $fx 'no-such-guard.ps1'), $noPipe)
  $new = @(Read-InfraLines | Select-Object -Skip $n0)
  Check 'A1 guard missing: hookc fails OPEN (exit 0)' ($r.code -eq 0) "exit=$($r.code) err=$($r.err)"
  Check 'A2 ... says so on stderr' ($r.err -match 'FAILING OPEN' -and $r.err -match 'guard not found') $r.err
  Check 'A3 ... and journals one hook-infra-error line' ($new.Count -eq 1 -and $new[0] -match 'guard not found') "lines=$($new.Count) $($new -join ' | ')"

  # B. USERPROFILE unset and no guard argument
  $n0 = (Read-InfraLines).Count
  $r = Invoke-Hookc @() -NoUserProfile
  $new = @(Read-InfraLines | Select-Object -Skip $n0)
  Check 'B1 USERPROFILE unset: hookc fails OPEN (exit 0)' ($r.code -eq 0) "exit=$($r.code) err=$($r.err)"
  Check 'B2 ... journalled' ($new.Count -eq 1 -and $new[0] -match 'USERPROFILE') "lines=$($new.Count)"

  # C/D/E. classic guards: a crash, a deliberate deny, an allow
  $crash = Join-Path $fx 'guard-crash.ps1'; [IO.File]::WriteAllText($crash, "throw 'hookc-infra guard crash'")
  $deny = Join-Path $fx 'guard-deny.ps1'; [IO.File]::WriteAllText($deny, "[Console]::Error.WriteLine('BLOCKED by hookc-infra test guard'); exit 2")
  $allow = Join-Path $fx 'guard-allow.ps1'; [IO.File]::WriteAllText($allow, 'exit 0')
  $n0 = (Read-InfraLines).Count
  $r = Invoke-Hookc @($crash, $noPipe)
  $new = @(Read-InfraLines | Select-Object -Skip $n0)
  Check 'C1 a crashed classic guard (powershell exit 1) is not a decision: exit 0' ($r.code -eq 0) "exit=$($r.code) err=$($r.err)"
  Check 'C2 ... journalled with the exit it saw' ($new.Count -eq 1 -and $new[0] -match 'exited 1') "lines=$($new.Count) $($new -join ' | ')"
  $n0 = (Read-InfraLines).Count
  $r = Invoke-Hookc @($deny, $noPipe)
  Check 'D1 a deliberate deny (exit 2) still denies' ($r.code -eq 2 -and $r.err -match 'BLOCKED by hookc-infra test guard') "exit=$($r.code) err=$($r.err)"
  $r2 = Invoke-Hookc @($allow, $noPipe)
  Check 'E1 an allow stays an allow, silently' ($r2.code -eq 0 -and $r2.err -notmatch 'FAILING OPEN') "exit=$($r2.code) err=$($r2.err)"
  Check 'E2 neither the deny nor the allow is journalled as an infra error' ((Read-InfraLines).Count -eq $n0) "lines=$((Read-InfraLines).Count - $n0)"

  # P. post mode (2027-01-01): the ask-the-user tools now reach the post dispatcher (capture-decisions.ps1 records
  #    the answers there); a read is still answered in C without starting anything. hookc picks post mode from an
  #    explicit guard whose name contains "post"; no server on $noPipe, so a forwarded call runs the classic guard.
  $postGuard = Join-Path $fx 'fake-post-guard.ps1'
  [IO.File]::WriteAllText($postGuard, "`$null = [Console]::In.ReadToEnd(); '{""forwarded"":1}'")
  $savedPayload = $payload
  try {
    $payload = '{"hook_event_name":"PostToolUse","tool_name":"vscode_askQuestions","tool_input":{"questions":[]},"tool_response":"{}"}'
    $r = Invoke-Hookc @($postGuard, $noPipe)
    Check 'P1 post mode forwards vscode_askQuestions to the dispatcher' ($r.out -match 'forwarded') "exit=$($r.code) out=$($r.out) err=$($r.err)"
    $payload = '{"sessionId":"s","toolName":"ask_user","toolArgs":{"question":"q"},"toolResult":{"textResultForLlm":"User selected: a"}}'
    $r = Invoke-Hookc @($postGuard, $noPipe)
    Check 'P2 ... and the Copilot CLI ask_user' ($r.out -match 'forwarded') "exit=$($r.code) out=$($r.out) err=$($r.err)"
    $payload = '{"hook_event_name":"PostToolUse","tool_name":"read_file","tool_input":{"filePath":"x"},"tool_response":"y"}'
    $r = Invoke-Hookc @($postGuard, $noPipe)
    Check 'P3 ... while a read is still dropped in C (the guard never runs)' ($r.code -eq 0 -and $r.out -notmatch 'forwarded' -and $r.err -notmatch 'falling back') "exit=$($r.code) out=$($r.out) err=$($r.err)"
  } finally { $payload = $savedPayload }

  # F. the resident host runs a script that crashes: a crash is reported as such, and hookc fails open
  $pipe = 'hkinfra-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
  $srvProc = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Resolve-Path $Server).Path, '-PipeName', $pipe, '-GuardName', $crash) -WindowStyle Hidden -PassThru
  $deadline = [DateTime]::UtcNow.AddSeconds(60); $up = $false
  while ([DateTime]::UtcNow -lt $deadline -and -not $srvProc.HasExited) {
    if (@([IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -like "*\$pipe" }).Count) { $up = $true; break }
    Start-Sleep -Milliseconds 250
  }
  if (-not $up) { Check 'F0 a resident host comes up on a unique pipe' $false "exited=$($srvProc.HasExited)" }
  else {
    $n0 = (Read-InfraLines).Count
    $r = Invoke-Hookc @($allow, $pipe)
    $new = @(Read-InfraLines | Select-Object -Skip $n0)
    Check 'F1 a script that crashes in the resident host is not a deny: hookc exit 0' ($r.code -eq 0) "exit=$($r.code) err=$($r.err)"
    Check 'F2 ... journalled as hook-infra-error' ($new.Count -eq 1) "lines=$($new.Count) $($new -join ' | ')"
    Check 'F3 ... and hookc did not fall back (the resident answered)' ($r.err -notmatch 'falling back') $r.err
  }
  try { if (-not $srvProc.HasExited) { Stop-Process -Id $srvProc.Id -Force -ErrorAction SilentlyContinue } } catch { }
  # The resident writes its log beside itself; a unique pipe name keeps it apart, and it is removed here.
  Get-ChildItem -LiteralPath (Split-Path (Resolve-Path $Server).Path) -Filter "server-$pipe-*.log*" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

  # G (2027-01-01). install.ps1 copied hookc4.c but never rebuilt the clients, so the live client ran a 12-05 build
  # until 01-01. ensure-client.ps1 (run by install.ps1) rebuilds the clients that exist when their recorded source
  # differs; $exe above is the reference build of the same source with the same flags.
  $ensure = Join-Path (Split-Path (Resolve-Path $Source).Path) 'ensure-client.ps1'
  $installText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\install.ps1'))
  Check 'G0 install.ps1 installs ensure-client.ps1 and runs it' ($installText -match "'hooks\\resident\\ensure-client\.ps1'\s*=" -and $installText -match "hooks\\resident\\ensure-client\.ps1'\)\s*\}") ''
  $ec = Join-Path $fx 'ec'; New-Item -ItemType Directory -Force $ec | Out-Null
  Copy-Item -LiteralPath (Resolve-Path $Source).Path -Destination (Join-Path $ec 'hookc4.c')
  $ref = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
  $srcHash = (Get-FileHash -LiteralPath (Join-Path $ec 'hookc4.c') -Algorithm SHA256).Hash
  $cl = Join-Path $ec 'hookc.exe'; $clPost = Join-Path $ec 'hookc-post.exe'; $stampG = Join-Path $ec 'hookc.src-sha256'
  [IO.File]::WriteAllText($cl, 'a stale client'); [IO.File]::WriteAllText($clPost, 'a stale client')
  $g1 = "$(& $Pwsh -NoProfile -File $ensure -Dir $ec 2>&1)"
  Check 'G1 stale clients are rebuilt from hookc4.c, both names' ((Get-FileHash $cl -Algorithm SHA256).Hash -eq $ref -and (Get-FileHash $clPost -Algorithm SHA256).Hash -eq $ref -and $g1 -match 'replaced hookc\.exe, hookc-post\.exe') $g1
  Check 'G1 ... the source they were built from is recorded, and nothing is left aside' ((Test-Path -LiteralPath $stampG) -and ([IO.File]::ReadAllText($stampG).Trim() -eq $srcHash) -and -not @(Get-ChildItem -LiteralPath $ec -Filter '*.old-*').Count) "stamp=$(Get-Content -Raw -LiteralPath $stampG -ErrorAction SilentlyContinue)"
  $t1 = (Get-Item -LiteralPath $cl).LastWriteTimeUtc
  $g2 = "$(& $Pwsh -NoProfile -File $ensure -Dir $ec 2>&1)"
  Check 'G2 an unchanged source costs nothing: no output, the client untouched' (-not $g2.Trim() -and (Get-Item -LiteralPath $cl).LastWriteTimeUtc -eq $t1) $g2
  # A client that is RUNNING cannot be overwritten, only renamed: a long ping stands in for it.
  Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\PING.EXE') -Destination $cl -Force
  [IO.File]::WriteAllText($stampG, 'an older source')
  $busy = Start-Process -FilePath $cl -ArgumentList @('-n', '120', '127.0.0.1') -WindowStyle Hidden -PassThru
  try {
    Start-Sleep -Milliseconds 500
    $g3 = "$(& $Pwsh -NoProfile -File $ensure -Dir $ec 2>&1)"
    Check 'G3 a running client is replaced all the same (moved aside while it runs)' (-not $busy.HasExited -and (Get-FileHash $cl -Algorithm SHA256).Hash -eq $ref -and @(Get-ChildItem -LiteralPath $ec -Filter 'hookc.old-*.exe').Count -eq 1) "$g3 | aside=$(@(Get-ChildItem -LiteralPath $ec -Filter '*.old-*' | ForEach-Object Name) -join ',')"
  } finally { try { Stop-Process -Id $busy.Id -Force -ErrorAction SilentlyContinue; $busy.WaitForExit(10000) | Out-Null } catch { } }
  $null = & $Pwsh -NoProfile -File $ensure -Dir $ec 2>&1
  Check 'G4 ... and the file moved aside is removed once nothing runs it' (-not @(Get-ChildItem -LiteralPath $ec -Filter '*.old-*').Count) "$(@(Get-ChildItem -LiteralPath $ec -Filter '*.old-*' | ForEach-Object Name) -join ',')"
  # Without gcc nothing is touched, and the stale state is said out loud.
  [IO.File]::WriteAllText($stampG, 'an older source')
  $g5 = "$(& $Pwsh -NoProfile -File $ensure -Dir $ec -Gcc (Join-Path $ec 'no-such-gcc.exe') 2>&1)"
  Check 'G5 no gcc: a WARNING names the stale clients and the builder, exit 0, nothing replaced' ($LASTEXITCODE -eq 0 -and $g5 -match 'WARNING' -and $g5 -match 'STALE' -and $g5 -match 'build-client\.ps1' -and (Get-FileHash $cl -Algorithm SHA256).Hash -eq $ref) $g5
} finally {
  Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output "hookc infra: pass=$pass fail=$fail"
if ($fail) { exit 1 } else { Write-Output 'ALL PASS'; exit 0 }
