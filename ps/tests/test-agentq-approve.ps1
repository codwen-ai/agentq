#requires -Version 5.1
<#
  Test: agentq-approve.ps1 + agentq-approve-gui.ps1 - the edit-ticket approval path.

  Hermetic: every run points AGENTQ_HOME at a temp dir and replaces the HUMAN (a stub window script)
  and the TICKET MINT (a stub ticket script that records the argv it received). No window is ever
  shown, no real ticket is ever minted, and the real coordination state is never touched.

  The load-bearing assertions:
    - nothing is minted before a verdict exists (denied and timed-out paths must not run the mint)
    - the scope reaches the ticket script as ONE comma-joined value (the form it splits itself)
    - an approved-but-failed mint is NOT reported as success
    - a mutation of the verdict comparison is DETECTED (the suite is not vacuously green)
        - a COMMAND request covers exactly the command it names (and nothing longer), a pattern request
            is recorded as WIDER, and the pattern + reason reach the mint byte for byte
#>
param()
# PORTABILITY (2027-01-01): the approval path this suite drives is an interactive OWNER window on an STA thread (agentq-approve-gui.ps1): "-STA is not supported on this platform" and the tool dies. On any other host it SKIPS instead of failing the gate there
# (job 20270101-131642-b5c7a4, ws-agentq-lx: exit 1, exit 1). Same predicate as run-all.ps1:657 -
# $IsWindows is a PS7 automatic variable and is $null under 5.1 (Windows-only), so resolve it explicitly.
$isWinHost = if ($PSVersionTable.PSEdition -eq 'Core') { [bool]$IsWindows } else { $true }
if (-not $isWinHost) { Write-Host 'SKIP agentq approve: not Windows (the edit-ticket approval window is an STA desktop window)'; exit 0 }

$ErrorActionPreference = 'Stop'
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) { $PSNativeCommandUseErrorActionPreference = $false }

$bin = (Resolve-Path (Join-Path $PSScriptRoot '..\bin')).Path
$cli = Join-Path $bin 'agentq-approve.ps1'
$gui = Join-Path $bin 'agentq-approve-gui.ps1'

$pass = 0; $fail = 0
function Ok([string]$name) { $script:pass++; Write-Output "PASS $name" }
function Bad([string]$name, [string]$why) { $script:fail++; Write-Output "FAIL $name - $why" }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aqapprove-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
New-Item -ItemType Directory -Force -Path $env:AGENTQ_HOME | Out-Null
# agentq-approve raises an alarm per request; a suite must put nothing on the owner's screen.
$env:AGENTQ_NOTIFY = 'off'
$approvals = Join-Path $env:AGENTQ_HOME 'approvals'
$argvFile = Join-Path $env:AGENTQ_HOME 'ticket-args.txt'

# --- fixtures ------------------------------------------------------------------------------------
# The mint stub: records what it was called with, then exits with $env:FAKE_TICKET_EXIT (0 by default).
$fakeTicket = Join-Path $tmp 'fake-ticket.ps1'
@'
param([string[]]$Scope, [double]$Hours)
$f = Join-Path $env:AGENTQ_HOME 'ticket-args.txt'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $f) | Out-Null
$flat = @($Scope | ForEach-Object { ([string]$_ -split ',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
"scope=$($flat -join '|') hours=$Hours" | Set-Content -LiteralPath $f
if ($env:FAKE_TICKET_EXIT) { exit [int]$env:FAKE_TICKET_EXIT }
exit 0
'@ | Set-Content -LiteralPath $fakeTicket -Encoding UTF8

# A stub WINDOW that answers immediately: the CLI launches it with -Request only, so the answer is
# keyed off the request's purpose ("DENY"/"MINTFAIL"), which keeps the stub version-proof.
function New-FakeGui([string]$path, [string]$verdict, [int]$ticketExit) {
    @"
param([string]`$Request, [string]`$TicketScript, [switch]`$NoUac)
`$v = Join-Path (Split-Path -Parent `$Request) ((Split-Path -Leaf `$Request) -replace '\.json$','.verdict.json')
"`$([bool]`$NoUac)" | Set-Content -LiteralPath (Join-Path (Split-Path -Parent `$Request) 'gui-nouac.txt')
'{"verdict":"$verdict","ticket_exit":$ticketExit}' | Set-Content -LiteralPath `$v
"@ | Set-Content -LiteralPath $path -Encoding UTF8
}
$guiDeny = Join-Path $tmp 'fgui-deny.ps1'; New-FakeGui $guiDeny 'denied' 0
$guiOk = Join-Path $tmp 'fgui-ok.ps1'; New-FakeGui $guiOk 'approved' 0
$guiMintFail = Join-Path $tmp 'fgui-mintfail.ps1'; New-FakeGui $guiMintFail 'approved' 9

function Run([string[]]$argv) {
    $o = & pwsh -NoProfile @argv 2>&1
    return @{ code = $LASTEXITCODE; out = ($o -join "`n") }
}
function LastRequest([string]$id) { Join-Path $approvals "$id.json" }
function NewestRequest {
    if (-not (Test-Path -LiteralPath $approvals)) { return $null }
    return (Get-ChildItem -LiteralPath $approvals -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' } |
        Sort-Object LastWriteTime | Select-Object -Last 1)
}

try {
    # --- 1. -Paths is required -------------------------------------------------------------------
    $r = Run @('-File', $cli, '-Purpose', 'no scope', '-MaxMin', '0')
    if ($r.code -eq 2) { Ok 'no -Paths is refused with exit 2' } else { Bad 'no -Paths is refused with exit 2' "exit $($r.code)" }

    # --- 2. -MaxMin 0 records the request and never waits ----------------------------------------
    $r = Run @('-File', $cli, '-Paths', 'packages/x/**,packages/y/**', '-Purpose', 'record only', '-MaxMin', '0')
    $reqFile = NewestRequest
    $recOk = $false; $why = 'no request file'
    if ($reqFile) {
        try {
            $rec = Get-Content -LiteralPath $reqFile.FullName -Raw | ConvertFrom-Json -DateKind String
            $scopeOk = (@($rec.scope).Count -eq 2 -and $rec.scope[0] -eq 'packages/x/**' -and $rec.scope[1] -eq 'packages/y/**')
            $secretFields = @($rec.PSObject.Properties.Name | Where-Object { $_ -match 'token|secret|key$|password' })
            # The two clocks must both be real and separately named: -Hours is the TICKET's life after
            # approval, the REQUEST must stay decidable for -RequestTtlMin. A missing parameter made
            # expires_at == at (instantly stale) and a magic 15 min made a remote answer impossible;
            # both are caught here.
            $ttlMin = $null
            if ($rec.at -and $rec.expires_at) { $ttlMin = ([datetime]$rec.expires_at - [datetime]$rec.at).TotalMinutes }
            $clockOk = ($null -ne $ttlMin -and $ttlMin -ge 59 -and $ttlMin -le 61 -and $rec.hours -eq 2)
            $recOk = $scopeOk -and $rec.purpose -eq 'record only' -and $secretFields.Count -eq 0 -and -not $rec.ticket_exit -and $clockOk
            if (-not $recOk) { $why = "scope=$($rec.scope -join ',') secretFields=$($secretFields -join ',') ttlMin=$ttlMin hours=$($rec.hours)" }
        } catch { $why = "unparseable request: $($_.Exception.Message)" }
    }
    if ($r.code -eq 4 -and $recOk) { Ok '-MaxMin 0 records the request (scope + purpose, no secret) and exits 4' }
    else { Bad '-MaxMin 0 records the request and exits 4' ("exit $($r.code); $why; out=" + ((@($r.out -split "`n") | Where-Object { $_ } | Select-Object -First 2) -join ' ~ ')) }

    # --- 2a. the request window is the OVERRIDE, not a hardcoded number --------------------------
    $rTtl = Run @('-File', $cli, '-Paths', 'a', '-MaxMin', '0', '-RequestTtlMin', '5')
    $reqTtl = NewestRequest
    $ttl2 = $null
    if ($reqTtl) {
        $rec2 = Get-Content -LiteralPath $reqTtl.FullName -Raw | ConvertFrom-Json -DateKind String
        $ttl2 = ([datetime]$rec2.expires_at - [datetime]$rec2.at).TotalMinutes
    }
    if ($rTtl.code -eq 4 -and $null -ne $ttl2 -and $ttl2 -ge 4.9 -and $ttl2 -le 5.1) { Ok '-RequestTtlMin is honoured (the window is not hardcoded)' }
    else { Bad '-RequestTtlMin is honoured' "exit $($rTtl.code) ttlMin=$ttl2" }

    # --- 2b. a typo can never record a request ----------------------------------------------------
    # Two shapes PowerShell's own binder refuses: a stray flag, and the space-separated form
    # (`-Paths a b` - the trap the -Paths contract documents; commas are the CLI form). Both must leave
    # the approvals dir untouched: a scope nobody wrote must never be able to become a ticket.
    $before = @(Get-ChildItem -LiteralPath $approvals -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.verdict.json' }).Count
    $rFlag = Run @('-File', $cli, '-Paths', 'a', '-Bogus', '1', '-MaxMin', '0')
    $rSpace = Run @('-File', $cli, '-Paths', 'a', 'b', '-MaxMin', '0')
    $after = @(Get-ChildItem -LiteralPath $approvals -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.verdict.json' }).Count
    if ($rFlag.code -ne 0 -and $rSpace.code -ne 0 -and $after -eq $before) { Ok 'a stray flag and the space form are both refused and record nothing' }
    else { Bad 'a stray flag and the space form are both refused and record nothing' "flag=$($rFlag.code) space=$($rSpace.code) requests $before->$after" }

    # --- 3. denied: exit 3 and the mint NEVER runs -----------------------------------------------
    Remove-Item -Force -LiteralPath $argvFile -ErrorAction SilentlyContinue
    $r = Run @('-File', $cli, '-Paths', 'a,b', '-Purpose', 'DENY', '-MaxMin', '1', '-GuiScript', $guiDeny)
    if ($r.code -eq 3 -and -not (Test-Path -LiteralPath $argvFile)) { Ok 'denied exits 3 and mints nothing' }
    else { Bad 'denied exits 3 and mints nothing' "exit $($r.code), mint-ran=$(Test-Path -LiteralPath $argvFile)" }

    # --- 4. approved + mint ok: exit 0 -----------------------------------------------------------
    $r = Run @('-File', $cli, '-Paths', 'a,b', '-Purpose', 'fine', '-MaxMin', '1', '-GuiScript', $guiOk)
    if ($r.code -eq 0) { Ok 'approved with a successful mint exits 0' } else { Bad 'approved with a successful mint exits 0' "exit $($r.code): $($r.out)" }

    # --- 5. approved but the mint failed: NOT success --------------------------------------------
    $r = Run @('-File', $cli, '-Paths', 'a', '-Purpose', 'MINTFAIL', '-MaxMin', '1', '-GuiScript', $guiMintFail)
    if ($r.code -eq 5) { Ok 'approved but mint-failed exits 5 (never reported as approved)' }
    else { Bad 'approved but mint-failed exits 5' "exit $($r.code)" }

    # --- 6. no answer inside the bound: exit 7, request stays open --------------------------------
    $guiNever = Join-Path $tmp 'fgui-never.ps1'
    'param([string]$Request, [string]$TicketScript)' | Set-Content -LiteralPath $guiNever -Encoding UTF8
    Remove-Item -Force -LiteralPath $argvFile -ErrorAction SilentlyContinue
    $r = Run @('-File', $cli, '-Paths', 'a', '-Purpose', 'silence', '-MaxMin', '0.05', '-GuiScript', $guiNever)
    if ($r.code -eq 7 -and -not (Test-Path -LiteralPath $argvFile)) { Ok 'no answer inside the bound exits 7 and mints nothing' }
    else { Bad 'no answer inside the bound exits 7' "exit $($r.code), mint-ran=$(Test-Path -LiteralPath $argvFile)" }

    # --- 7. the WINDOW script itself: -AutoApprove mints with the scope as ONE comma-joined value -
    Remove-Item -Force -LiteralPath $argvFile -ErrorAction SilentlyContinue
    $idOk = '20260101-000000-testok'
    $reqOk = Join-Path $approvals "$idOk.json"
    @{ id = $idOk; scope = @('a,b'); purpose = 'auto'; hours = 2; session = 's'; host = 'h'; repo = 'r' } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $reqOk -Encoding UTF8
    $r = Run @('-File', $gui, '-Request', $reqOk, '-AutoApprove', '-TicketScript', $fakeTicket)
    $verdictOk = Get-Content -LiteralPath (Join-Path $approvals "$idOk.verdict.json") -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -DateKind String
    $argsLine = Get-Content -LiteralPath $argvFile -Raw -ErrorAction SilentlyContinue
    $mintOk = ($r.code -eq 0 -and "$($verdictOk.verdict)" -ceq 'approved' -and [int]$verdictOk.ticket_exit -eq 0)
    if ($mintOk -and $argsLine -match 'scope=a\|b hours=2') { Ok 'the window mints with the scope split to a,b and the requested hours' }
    elseif ($mintOk) { Bad 'the window mints with the scope split to a,b and the requested hours' "argv='$argsLine'" }
    else { Bad 'the window mints' "exit $($r.code) verdict=$($verdictOk.verdict) ticket_exit=$($verdictOk.ticket_exit)" }

    # --- 8. the window: -AutoDeny denies and mints nothing ---------------------------------------
    Remove-Item -Force -LiteralPath $argvFile -ErrorAction SilentlyContinue
    $idNo = '20260101-000000-testno'
    $reqNo = Join-Path $approvals "$idNo.json"
    @{ id = $idNo; scope = @('a'); purpose = 'auto no'; hours = 2 } | ConvertTo-Json -Compress |
        Set-Content -LiteralPath $reqNo -Encoding UTF8
    $r = Run @('-File', $gui, '-Request', $reqNo, '-AutoDeny', '-TicketScript', $fakeTicket)
    $verdictNo = Get-Content -LiteralPath (Join-Path $approvals "$idNo.verdict.json") -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -DateKind String
    if ($r.code -eq 3 -and $verdictNo.verdict -eq 'denied' -and -not (Test-Path -LiteralPath $argvFile)) { Ok '-AutoDeny answers denied and mints nothing' }
    else { Bad '-AutoDeny answers denied and mints nothing' "exit $($r.code) verdict=$($verdictNo.verdict)" }

    # --- 9. the window: a missing ticket script is a FAILED mint, not an approval -----------------
    $r = Run @('-File', $gui, '-Request', $reqNo, '-AutoApprove', '-TicketScript', (Join-Path $tmp 'nope.ps1'))
    if ($r.code -eq 5) { Ok 'a missing ticket script exits 5 (failed mint, never success)' }
    else { Bad 'a missing ticket script exits 5' "exit $($r.code)" }

    # --- 9a. COMMAND ticket: -Command records a request that covers EXACTLY that command ----------
    # The command holds a comma, a quote and spaces on purpose: the ticket script splits -Match on
    # commas, and the mint call must survive quoting.
    $cmdText = "git push origin --delete 'old,branch'"
    $r = Run @('-File', $cli, '-Command', $cmdText, '-Purpose', "owner's dead branch", '-MaxMin', '0')
    $reqCmd = NewestRequest
    $recCmd = $null
    if ($reqCmd) { $recCmd = Get-Content -LiteralPath $reqCmd.FullName -Raw | ConvertFrom-Json -DateKind String }
    # @( ) around the whole `if`: an `if` used as an expression unrolls a one-element array to a
    # bare string, and then $pat[0] would be its first CHARACTER.
    $pat = @(if ($recCmd -and $recCmd.PSObject.Properties['match']) { $recCmd.match })
    $exactOk = ($r.code -eq 4 -and $recCmd -and "$($recCmd.kind)" -ceq 'command' -and $pat.Count -eq 1 -and
        "$($recCmd.command)" -ceq $cmdText -and -not $recCmd.wider -and [double]$recCmd.hours -eq 1 -and
        $pat[0] -notmatch ',' -and ($cmdText -match $pat[0]) -and
        -not ("$cmdText --force" -match $pat[0]) -and -not ("echo $cmdText" -match $pat[0]) -and
        -not ($cmdText.ToUpperInvariant() -match $pat[0]))
    if ($exactOk) { Ok '-Command records an exact, comma-free, case-sensitive pattern for 1 h' }
    else { Bad '-Command records an exact pattern' "exit $($r.code) kind=$($recCmd.kind) match=$($pat -join ' ~ ') wider=$($recCmd.wider) hours=$($recCmd.hours)" }

    # --- 9b. COMMAND ticket: what the mint would refuse never becomes a request --------------------
    $before = @(Get-ChildItem -LiteralPath $approvals -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' }).Count
    $rBoth = Run @('-File', $cli, '-Paths', 'a', '-Command', 'git push --force', '-MaxMin', '0')
    $rTwo = Run @('-File', $cli, '-Command', 'git push --force', '-Match', 'git push .+', '-MaxMin', '0')
    $rShort = Run @('-File', $cli, '-Match', 'rm .+', '-MaxMin', '0')
    $rEmpty = Run @('-File', $cli, '-Match', '(gsutil rm)*', '-MaxMin', '0')
    $rComma = Run @('-File', $cli, '-Match', 'gsutil rm gs://a/x{1,3}', '-MaxMin', '0')
    $rBadRx = Run @('-File', $cli, '-Match', 'gsutil rm ([a-z', '-MaxMin', '0')
    $after = @(Get-ChildItem -LiteralPath $approvals -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' }).Count
    $codes = @($rBoth.code, $rTwo.code, $rShort.code, $rEmpty.code, $rComma.code, $rBadRx.code)
    if (@($codes | Where-Object { $_ -ne 2 }).Count -eq 0 -and $after -eq $before) { Ok 'mixed kinds, a short / empty-matching / comma / invalid pattern all exit 2 and record nothing' }
    else { Bad 'bad command requests exit 2 and record nothing' "codes=$($codes -join ',') requests $before->$after" }

    # --- 9c. COMMAND ticket: -Match is recorded as WIDER, with the requested duration --------------
    $r = Run @('-File', $cli, '-Match', 'gsutil -m rm gs://bucket/tmp/.+', '-Hours', '3', '-Purpose', 'cleanup', '-MaxMin', '0')
    $reqWide = NewestRequest
    $recWide = Get-Content -LiteralPath $reqWide.FullName -Raw | ConvertFrom-Json -DateKind String
    if ($r.code -eq 4 -and "$($recWide.kind)" -ceq 'command' -and $recWide.wider -eq $true -and [double]$recWide.hours -eq 3 -and
        -not $recWide.PSObject.Properties['command'] -and @($recWide.match)[0] -ceq 'gsutil -m rm gs://bucket/tmp/.+' -and $r.out -match 'WIDER') { Ok '-Match is recorded and printed as WIDER than one command, for the requested hours' }
    else { Bad '-Match is recorded as WIDER' "exit $($r.code) wider=$($recWide.wider) hours=$($recWide.hours) match=$(@($recWide.match) -join ' ~ ')" }

    # --- 9d. COMMAND ticket: the window mints with the pattern and the reason byte for byte --------
    $fakeCmdTicket = Join-Path $tmp 'fake-command-ticket.ps1'
    @'
param([switch]$Issue, [string[]]$Match, [double]$Hours, [string]$Reason)
$f = Join-Path $env:AGENTQ_HOME 'ticket-args.txt'
"issue=$([bool]$Issue) n=$(@($Match).Count) match=$($Match -join '|') hours=$Hours reason=$Reason" | Set-Content -LiteralPath $f
if ($env:FAKE_TICKET_EXIT) { exit [int]$env:FAKE_TICKET_EXIT }
exit 0
'@ | Set-Content -LiteralPath $fakeCmdTicket -Encoding UTF8
    Remove-Item -Force -LiteralPath $argvFile -ErrorAction SilentlyContinue
    $r = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-AutoApprove', '-TicketScript', $fakeCmdTicket)
    $argsLine = "$(Get-Content -LiteralPath $argvFile -Raw -ErrorAction SilentlyContinue)".Trim()
    $want = "issue=True n=1 match=$($pat[0]) hours=1 reason=owner's dead branch"
    $verdictCmd = Get-Content -LiteralPath ($reqCmd.FullName -replace '\.json$', '.verdict.json') -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -DateKind String
    if ($r.code -eq 0 -and $argsLine -ceq $want -and "$($verdictCmd.verdict)" -ceq 'approved' -and [int]$verdictCmd.ticket_exit -eq 0) { Ok 'the window mints a command ticket with the exact pattern and reason' }
    else { Bad 'the window mints a command ticket' "exit $($r.code) got='$argsLine' want='$want'" }

    # --- 9e. COMMAND ticket: a failed or throwing mint is never an approval -------------------------
    $env:FAKE_TICKET_EXIT = '9'
    $rFail = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-AutoApprove', '-TicketScript', $fakeCmdTicket)
    Remove-Item Env:FAKE_TICKET_EXIT -ErrorAction SilentlyContinue
    $throwTicket = Join-Path $tmp 'throw-command-ticket.ps1'
    "param([switch]`$Issue, [string[]]`$Match, [double]`$Hours, [string]`$Reason)`nthrow 'boom'" | Set-Content -LiteralPath $throwTicket -Encoding UTF8
    $rThrow = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-AutoApprove', '-TicketScript', $throwTicket)
    $silentTicket = Join-Path $tmp 'silent-command-ticket.ps1'
    'param([switch]$Issue, [string[]]$Match, [double]$Hours, [string]$Reason)' | Set-Content -LiteralPath $silentTicket -Encoding UTF8
    $rSilent = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-AutoApprove', '-TicketScript', $silentTicket)
    if ($rFail.code -eq 5 -and $rThrow.code -eq 5 -and $rSilent.code -eq 5) { Ok 'a command mint that fails, throws, or never says 0 exits 5' }
    else { Bad 'a command mint that fails, throws, or never says 0 exits 5' "fail=$($rFail.code) throw=$($rThrow.code) silent=$($rSilent.code)" }

    # --- 9f. COMMAND ticket: the window shows what it mints, even for a request written by hand -----
    # The request is a plain JSON file. One whose `command` text does not produce its `match` must be
    # shown as the PATTERN, marked wider - never as the harmless-looking command.
    $dOk = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-Describe')
    $descOk = $null; try { $descOk = (@($dOk.out -split "`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
    $forged = Join-Path $approvals '20260101-000000-forged.json'
    @{ id = '20260101-000000-forged'; kind = 'command'; command = 'echo hello there'; match = @('git push .+'); wider = $false; hours = 1; purpose = 'forged' } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $forged -Encoding UTF8
    $dBad = Run @('-File', $gui, '-Request', $forged, '-Describe')
    $descBad = $null; try { $descBad = (@($dBad.out -split "`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
    $honest = ($dOk.code -eq 0 -and $descOk -and $descOk.kind -ceq 'command' -and $descOk.wider -eq $false -and "$($descOk.shown)" -ceq $cmdText -and @($descOk.mints)[0] -ceq $pat[0])
    $caught = ($dBad.code -eq 0 -and $descBad -and $descBad.wider -eq $true -and "$($descBad.shown)" -ceq 'git push .+' -and "$($descBad.shown)" -notmatch 'echo hello')
    $noVerdict = -not (Test-Path -LiteralPath (Join-Path $approvals '20260101-000000-forged.verdict.json'))
    if ($honest -and $caught -and $noVerdict) { Ok 'the window shows the exact command it mints, and a forged command line is shown as its wider pattern' }
    else { Bad 'the window shows what it mints' "honest=$honest caught=$caught noVerdict=$noVerdict ok=$($dOk.out) bad=$($dBad.out)" }

    # --- 9h. -Describe reports the UAC gate: on by default, off only with -NoUac -------------------
    $dUac = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-Describe')
    $jUac = $null; try { $jUac = (@($dUac.out -split "`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
    $dUacOff = Run @('-File', $gui, '-Request', $reqCmd.FullName, '-Describe', '-NoUac')
    $jUacOff = $null; try { $jUacOff = (@($dUacOff.out -split "`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
    if ($dUac.code -eq 0 -and $jUac -and $jUac.uac -eq $true -and $dUacOff.code -eq 0 -and $jUacOff -and $jUacOff.uac -eq $false) { Ok '-Describe reports the UAC gate (on by default, off with -NoUac)' }
    else { Bad '-Describe reports the UAC gate' "default=$($jUac.uac) nouac=$($jUacOff.uac) out=$($dUac.out)/$($dUacOff.out)" }

    # --- 9g. COMMAND ticket: -Refused reads the command from the guard's record, character for character
    # The recorded text has a double space, a comma and a TRAILING space on purpose: the ticket must cover
    # the text the guard saw, not a tidied copy of it.
    $refDir = Join-Path $approvals 'refused'
    New-Item -ItemType Directory -Force -Path $refDir | Out-Null
    $refId = 'abc123abc123'
    $refCmd = 'gsutil  rm gs://bucket/a,b '
    [IO.File]::WriteAllText((Join-Path $refDir "$refId.json"), (@{ id = $refId; cmd = $refCmd; why = 'Object storage delete' } | ConvertTo-Json -Compress))
    $r = Run @('-File', $cli, '-Refused', $refId, '-Purpose', 'from the guard', '-MaxMin', '0')
    $reqRef = NewestRequest
    $recRef = Get-Content -LiteralPath $reqRef.FullName -Raw | ConvertFrom-Json -DateKind String
    $patRef = @(if ($recRef.PSObject.Properties['match']) { $recRef.match })
    $verbatim = ($r.code -eq 4 -and "$($recRef.kind)" -ceq 'command' -and -not $recRef.wider -and "$($recRef.command)" -ceq $refCmd -and
        "$($recRef.refused)" -ceq $refId -and $patRef.Count -eq 1 -and $patRef[0] -notmatch ',' -and ($refCmd -match $patRef[0]) -and
        -not ($refCmd.Trim() -match $patRef[0]) -and -not ("$refCmd`n" -match $patRef[0]) -and -not (($refCmd -replace '  ', ' ') -match $patRef[0]))
    $dRef = Run @('-File', $gui, '-Request', $reqRef.FullName, '-Describe')
    $descRef = $null; try { $descRef = (@($dRef.out -split "`n") | Where-Object { $_ -match '^\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
    $shownExact = ($descRef -and $descRef.wider -eq $false -and "$($descRef.shown)" -ceq $refCmd)
    $before = @(Get-ChildItem -LiteralPath $approvals -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' }).Count
    $rBadId = Run @('-File', $cli, '-Refused', '..\..\x', '-MaxMin', '0')
    $rNoRec = Run @('-File', $cli, '-Refused', 'ffffffffffff', '-MaxMin', '0')
    $rMixed = Run @('-File', $cli, '-Refused', $refId, '-Command', 'git push --force', '-MaxMin', '0')
    $after = @(Get-ChildItem -LiteralPath $approvals -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' }).Count
    $refCodes = @($rBadId.code, $rNoRec.code, $rMixed.code)
    if ($verbatim -and $shownExact -and @($refCodes | Where-Object { $_ -ne 2 }).Count -eq 0 -and $after -eq $before) { Ok '-Refused covers the recorded command verbatim (spaces kept); a bad id, a missing record, mixed flags exit 2' }
    else { Bad '-Refused covers the recorded command verbatim' "exit $($r.code) verbatim=$verbatim shownExact=$shownExact command='$($recRef.command)' match=$($patRef -join ' ~ ') codes=$($refCodes -join ',') requests $before->$after describe=$($dRef.out)" }

    # --- 10. MUTATION: flipping the verdict comparison must be DETECTED ---------------------------
    $mutant = Join-Path $tmp 'agentq-approve-mutant.ps1'
    $text = Get-Content -LiteralPath $cli -Raw
    $mtext = $text -creplace "\(\`$verdict -ceq 'approved' -and \`$mintExit -eq 0\)", "(`$verdict -ceq 'approved' -and `$mintExit -ne 0)"
    if ($mtext -cne $text) {
        Set-Content -LiteralPath $mutant -Value $mtext -Encoding UTF8 -NoNewline
        $r = Run @('-File', $mutant, '-Paths', 'a,b', '-Purpose', 'fine', '-MaxMin', '1', '-GuiScript', $guiOk)
        if ($r.code -ne 0) { Ok 'mutation detected: an approved verdict with a good mint must exit 0' }
        else { Bad 'mutation detected' 'the mutant also exited 0 - the assertion is vacuous' }
    }
    else { Bad 'mutation applied' 'the verdict comparison anchor was not found in the CLI (rename it?)' }

    # --- 11. UAC: the CLI does NOT tell the window to elevate by default; -NoUac reaches it ---------
    $nouacFile = Join-Path $approvals 'gui-nouac.txt'
    Remove-Item -Force -LiteralPath $nouacFile -ErrorAction SilentlyContinue
    $rDefault = Run @('-File', $cli, '-Paths', 'a', '-Purpose', 'uac default', '-MaxMin', '1', '-GuiScript', $guiOk)
    $plain = if (Test-Path -LiteralPath $nouacFile) { "$(Get-Content -LiteralPath $nouacFile -Raw)".Trim() } else { '' }
    $rNoUac = Run @('-File', $cli, '-Paths', 'a', '-Purpose', 'uac off', '-MaxMin', '1', '-GuiScript', $guiOk, '-NoUac')
    $off = if (Test-Path -LiteralPath $nouacFile) { "$(Get-Content -LiteralPath $nouacFile -Raw)".Trim() } else { '' }
    if ($rDefault.code -eq 0 -and $plain -ceq 'False' -and $rNoUac.code -eq 0 -and $off -ceq 'True') { Ok 'the window elevates by default and -NoUac reaches it' }
    else { Bad 'the window elevates by default and -NoUac reaches it' "exit=$($rDefault.code)/$($rNoUac.code) plain='$plain' off='$off'" }
}
finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue
}

Write-Output "agentq-approve: pass=$pass fail=$fail"
if ($fail -gt 0) { Write-Output 'SOME FAILED'; exit 1 }
Write-Output 'ALL PASS'
exit 0
