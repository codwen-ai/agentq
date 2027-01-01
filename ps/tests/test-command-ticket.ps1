# Suite: the owner COMMAND-TICKET - the single override for a HARD destructive command in
# guard-tooluse.ps1 (object-storage delete / destructive SQL / force-push). Proves the hard block
# stands WITHOUT a ticket, and that a valid ticket whose -Match regex matches the EXACT command
# allows it. The mapping between the two is the whole feature, so the checks that matter are the
# negative ones; two mutation controls pin that a green run cannot be vacuous.
#
#   usage: test-command-ticket.ps1 [-Guard <path>] [-Lib <path>]
# Exit 0 = all pass, 1 = a check failed.
param(
  [string]$Guard = (Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1'),
  [string]$Lib = (Join-Path $PSScriptRoot '..\hooks\lib\CommandTicket.ps1')
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Guard)) { $Guard = Join-Path $env:USERPROFILE '.copilot\hooks\guard-tooluse.ps1' }
if (-not (Test-Path $Lib)) { $Lib = Join-Path $env:USERPROFILE '.copilot\hooks\lib\CommandTicket.ps1' }
$Guard = (Resolve-Path $Guard).Path
$Lib = (Resolve-Path $Lib).Path
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d"; $script:fails++ } }

# Isolated rules dir + coord dir: the guard (a child process) reads its command-ticket from
# CODAI_RULES_DIR and writes its allow-journal under AGENTQ_HOME, so the real ones stay untouched.
$root = Join-Path ([IO.Path]::GetTempPath()) ('ct-suite-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$rules = Join-Path $root 'rules'
$coord = Join-Path $root 'coord'
New-Item -ItemType Directory -Force $rules | Out-Null
New-Item -ItemType Directory -Force $coord | Out-Null
$env:CODAI_RULES_DIR = $rules
$env:AGENTQ_HOME = $coord
. $Lib
Initialize-CommandTicketKey -Dir $rules | Out-Null

function Hook([string]$g, [string]$command) {
  $p = @{ tool_name = 'run_in_terminal'; hook_event_name = 'PreToolUse'; tool_input = @{ command = $command; explanation = 'x'; goal = 'y'; mode = 'sync' } }
  $out = (($p | ConvertTo-Json -Compress) | pwsh -NoProfile -File $g 2>$null) -join ''
  [pscustomobject]@{ raw = $out; code = $LASTEXITCODE; json = $(try { $out | ConvertFrom-Json } catch { $null }) }
}
function Denied($r) { [bool]($r.raw -match '"permissionDecision":"deny"') }
function TicketFile { Join-Path $rules 'command-ticket.json' }
function Clear-Ticket { if (Test-Path (TicketFile)) { Remove-Item (TicketFile) -Force } }
# Write a ticket with an EXPLICIT window (for the expiry arm) but a real HMAC from the real key.
function Write-RawTicket([string]$issuedIso, [string]$expiresIso, [string[]]$match) {
  $secret = Get-CommandTicketSecret -Dir $rules
  $t = [ordered]@{ issued_at = $issuedIso; expires_at = $expiresIso; reason = 'suite-raw'; match = $match }
  $t.hmac = Get-CommandTicketHmac $secret (Get-CommandTicketCanonical ([pscustomobject]$t))
  [IO.File]::WriteAllText((TicketFile), ([pscustomobject]$t | ConvertTo-Json -Depth 4))
}

$del = 'gcloud storage ' + 'rm -r gs://dragun-bucket/prod/sc-d16-20261203-115634/'
$other = 'gcloud storage ' + 'rm -r gs://dragun-bucket/prod/SOMETHING-ELSE/'

# --- 1. no ticket: the hard block stands, and the denial is actionable ---------------------------
Clear-Ticket
$r = Hook $Guard $del
Check '1a no ticket: object-storage delete is HARD-denied' ((Denied $r) -and ($r.raw -match 'HARD block')) $r.raw
Check '1b no ticket: denial echoes the exact owner command' ($r.raw -match 'OWNER-ONLY' -and $r.raw.Contains($del)) $r.raw
Check '1c no ticket: denial points at the minting tool' ($r.raw -match 'command-ticket\.ps1')

# --- 2. a matching ticket allows it -------------------------------------------------------------
New-CommandTicket -Match ([regex]::Escape($del)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$r = Hook $Guard $del
Check '2a matching ticket: the same delete is ALLOWED (exit 0, no deny)' ((-not (Denied $r)) -and ($r.code -eq 0)) ("code=$($r.code) raw=$($r.raw)")
$jt = Get-ChildItem $root -Recurse -File -Filter 'command-ticket-uses.jsonl' -EA SilentlyContinue | Select-Object -First 1
Check '2b the allowed use is journalled (with the command)' ($null -ne $jt -and ((Get-Content $jt.FullName -Raw) -match '"cmd":')) ("found=" + $(if ($jt) { $jt.FullName } else { 'NONE' }))

# --- 3. a ticket for a DIFFERENT command does NOT cover this one --------------------------------
Clear-Ticket
New-CommandTicket -Match ([regex]::Escape($other)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$r = Hook $Guard $del
Check '3 a ticket for command B does not allow command A' (Denied $r) $r.raw

# --- 4. an EXPIRED ticket does not cover --------------------------------------------------------
$now = [DateTimeOffset]::UtcNow
Write-RawTicket ($now.AddHours(-2).ToString('o')) ($now.AddHours(-1).ToString('o')) @([regex]::Escape($del))
$r = Hook $Guard $del
Check '4 expired ticket: still HARD-denied' (Denied $r) $r.raw

# --- 5. a TAMPERED ticket (flipped HMAC) does not cover -----------------------------------------
Write-RawTicket ($now.ToString('o')) ($now.AddHours(1).ToString('o')) @([regex]::Escape($del))
$raw = Get-Content (TicketFile) -Raw
$raw2 = $raw -replace '"([0-9a-f]{64})"', ('"' + ('0' * 64) + '"')
[IO.File]::WriteAllText((TicketFile), $raw2)
$r = Hook $Guard $del
Check '5 tampered ticket (bad HMAC): still HARD-denied' (Denied $r) $r.raw

# --- 6. unrelated / soft commands are untouched -------------------------------------------------
Clear-Ticket
$r = Hook $Guard 'git log --oneline -3'
Check '6a unrelated command still passes with no ticket' (-not $r.raw) $r.raw
New-CommandTicket -Match ([regex]::Escape($del)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$r = Hook $Guard ('DELETE ' + 'FROM users WHERE id = 1;')
Check '6b a soft (WHERE) delete is unaffected by the mechanism' (-not (Denied $r)) $r.raw

# --- 7. the refusal is RECORDED, and `agentq approve -Refused <id>` asks for exactly that command --
# End to end without a human: guard refuses -> record -> approve request -> the pattern of THAT
# request, minted with the real lib, lets the same command through and nothing longer.
Clear-Ticket
$r = Hook $Guard $del
$rid = if ($r.raw -cmatch 'approve -Refused ([0-9a-f]{12})\b') { $Matches[1] } else { '' }
$r7again = Hook $Guard $del
# The reason text is compared, not the raw JSON: the guard builds the object from a plain hashtable,
# so the ORDER of its keys differs from one process to the next.
$reason1 = "$($r.json.hookSpecificOutput.permissionDecisionReason)"
$reason2 = "$($r7again.json.hookSpecificOutput.permissionDecisionReason)"
Check '7a2 the same command gets the same id and the same denial text on every refusal' ($rid -and $reason1 -and $reason2 -ceq $reason1) $r7again.raw
Check '7a the HARD denial prints a ready approve -Refused <id> line' ([bool]$rid -and (Denied $r)) $r.raw
$refFile = Join-Path $coord "approvals\refused\$rid.json"
$refRec = if ($rid -and (Test-Path -LiteralPath $refFile)) { Get-Content -LiteralPath $refFile -Raw | ConvertFrom-Json } else { $null }
Check '7b the record holds the exact command the guard saw' ($refRec -and "$($refRec.cmd)" -ceq $del) "file=$refFile cmd=$($refRec.cmd)"
$approveCli = Join-Path (Split-Path -Parent (Split-Path -Parent $Guard)) 'bin\agentq-approve.ps1'
if (-not (Test-Path -LiteralPath $approveCli)) { Check '7c agentq-approve.ps1 sits beside the hooks dir' $false $approveCli }
elseif ($rid) {
  # -MaxMin 0: the request is recorded and the wait ends at once (exit 4) - no window, no mint.
  $null = & pwsh -NoProfile -File $approveCli -Refused $rid -Purpose 'suite' -MaxMin 0 2>&1
  $approveExit = $LASTEXITCODE
  $reqFile = Get-ChildItem -LiteralPath (Join-Path $coord 'approvals') -Filter '*.json' -File | Where-Object { $_.Name -notlike '*.verdict.json' } | Sort-Object LastWriteTime | Select-Object -Last 1
  $reqRec = if ($reqFile) { Get-Content -LiteralPath $reqFile.FullName -Raw | ConvertFrom-Json } else { $null }
  $reqPat = @(if ($reqRec -and $reqRec.PSObject.Properties['match']) { $reqRec.match })
  Check '7c approve -Refused records a request for that one command' ($approveExit -eq 4 -and $reqPat.Count -eq 1 -and "$($reqRec.command)" -ceq $del -and "$($reqRec.refused)" -ceq $rid) "exit=$approveExit match=$($reqPat -join ' ~ ')"
  if ($reqPat.Count -eq 1) {
    New-CommandTicket -Match $reqPat[0] -Hours 1 -Reason 'suite-refused' -Dir $rules | Out-Null
    $r = Hook $Guard $del
    Check '7d a ticket minted from that request lets the SAME command through' (-not (Denied $r)) $r.raw
    $r = Hook $Guard ($del + 'more/')
    Check '7e the same ticket does NOT cover a longer command' (Denied $r) $r.raw
    $r = Hook $Guard $other
    Check '7f the same ticket does NOT cover another path' (Denied $r) $r.raw
  }
}
Clear-Ticket

# --- mutation controls: the checks above must be able to FAIL -----------------------------------
function Mutate([string]$from, [string]$to, [string]$tag) {
  $m = Join-Path $root ("mut-$tag.ps1")
  $src = [IO.File]::ReadAllText($Guard)
  $mut = $src.Replace($from, $to)
  if ($mut -eq $src) { Write-Host "FAIL mutation $tag did not apply ($from)"; $script:fails++; return }
  [IO.File]::WriteAllText($m, $mut, [Text.UTF8Encoding]::new($true))
  return $m
}
# M1: force the ticket query TRUE -> the no-ticket and wrong-command denials must break.
Clear-Ticket
$m1 = Mutate 'try { $covered = [bool](Test-CommandTicketCovers -Command $cmd -Reason $msg) } catch { $covered = $false }' '$covered = $true' 'm1'
if ($m1) {
  $r1 = Hook $m1 $del
  Check 'M1 forcing the query TRUE breaks the no-ticket HARD deny (checks 1a/3/4/5 are load-bearing)' (-not (Denied $r1)) $r1.raw
}
# M2: force the ticket query FALSE -> the matching-ticket ALLOW must break.
New-CommandTicket -Match ([regex]::Escape($del)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$m2 = Mutate 'try { $covered = [bool](Test-CommandTicketCovers -Command $cmd -Reason $msg) } catch { $covered = $false }' '$covered = $false' 'm2'
if ($m2) {
  $r2 = Hook $m2 $del
  Check 'M2 forcing the query FALSE breaks the matching-ticket ALLOW (check 2a is load-bearing)' (Denied $r2) $r2.raw
}

Remove-Item Env:CODAI_RULES_DIR -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
if ($fails) { Write-Host "$fails FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
