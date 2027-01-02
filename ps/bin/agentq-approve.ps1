#requires -Version 5.1
<#
.SYNOPSIS
  Ask the OWNER to approve an edit ticket (a GUI window), then mint it. The agent-side half of
  remote/local consent.

.DESCRIPTION
  WHY THIS EXISTS
    An agent that touches a trust surface (hooks, rules, instructions, agents, skills, AGENTS.md,
    .github/**) needs a user-issued edit ticket. `rules-ticket.ps1 -Issue` REFUSES to run with a
    redirected console - by design, the mint is a human gesture - so an agent can never mint one
    itself, and asking the owner to type a command breaks the flow entirely.
    This tool moves the gesture into a window: the agent asks, the window states EXACTLY which paths
    would become editable, for how long and why, the owner clicks Approve, and the ticket is minted
    from a process that owns a real console. Two clicks, no command to type.

  THE FLOW
    agentq approve -Paths 'a','b' -Purpose "why" [-Hours 2] [-RequestTtlMin 60] [-MaxMin 10]
      1. writes <home>\approvals\<id>.json      - the request: scope, purpose, session, host, expiry
      2. starts agentq-approve-gui.ps1 -STA in its own process (the window; nothing else is shown)
      3. polls <id>.verdict.json for up to -MaxMin minutes
      4. approved + mint ok  -> exit 0   (the ticket exists and is valid for <Hours>)
         denied              -> exit 3   (nothing was minted)
         approved, mint failed -> exit 5 (the ticket script's own exit code is in the verdict)
         no answer in -MaxMin  -> exit 7 (the request STAYS OPEN: its window can still answer)
         -MaxMin 0             -> exit 4 (record only: never start a window, never wait)

  THE SECOND SURFACE (remote) - NOTIFIED ONLY, FOR NOW
    -MaxMin 0 records the request and returns at once. agentq-sync sends a pending EDIT request to
    the gateway, so the hub `/ops/agentq` page and the Codwen phone app are NOTIFIED of it. Neither
    can answer yet: nothing on this machine reads a remote decision, and the ticket can only be minted
    on THIS machine (its HMAC key is a DPAPI blob in ~/.copilot/rules/ticket.key). Answer at this PC.

  SAFETY
    The request record carries NO secret. Nothing is minted before a verdict exists. A window the
    owner merely closes answers `denied`: silence is never consent. The scope string is passed to the
    ticket script as ONE comma-joined value, which is the form that script documents and splits
    itself (a real array handed to Start-Process is joined with spaces and would bind only the first
    element).

  UAC (owner, 2027-01-02)
    The mint runs ELEVATED on the interactive path, so Windows raises its UAC consent prompt before
    anything is minted; a declined prompt answers `denied` (the verdict says `uac-declined`).
    -NoUac skips only the elevation, for an account that cannot elevate. Suite windows never appear
    on the owner's screen: agentq-approve-gui.ps1 draws -TestClick / -OffScreen windows off any
    monitor.

  Exit: 0 approved, 3 denied, 4 recorded (not answered), 5 mint failed, 7 timed out, 2 bad arguments.

  Examples:
    pwsh -NoProfile -File ps/bin/agentq-approve.ps1 -Paths 'packages/x/**' -Purpose "fix the guard"
    pwsh -NoProfile -File ps/bin/agentq-approve.ps1 -Paths 'a,b' -Purpose "batch" -Hours 1 -MaxMin 5
    pwsh -NoProfile -File ps/bin/agentq-approve.ps1 -Paths 'a' -Purpose "record only" -MaxMin 0

    COMMAND TICKETS (owner, 2027-01-01)
        The same window also approves a COMMAND ticket - the one override of a HARD block of the command
        guard (ps/hooks/command-ticket.ps1). One request is one ticket: -Paths OR -Command OR -Match.
            -Command '<the blocked command>'   the DEFAULT: the ticket covers exactly that command text
                                                                                 (an anchored, case-sensitive, escaped pattern), 1 h
            -Match '<regex>' [-Hours n]        ON EXPLICIT REQUEST: a pattern, up to 24 h; the window marks
                                                                                 it as WIDER than one command
        pwsh -NoProfile -File ps/bin/agentq-approve.ps1 -Command 'git push origin --delete old-branch' -Purpose "dead branch"
        pwsh -NoProfile -File ps/bin/agentq-approve.ps1 -Match 'gsutil -m rm gs://bucket/tmp/.+' -Hours 3 -Purpose "cleanup"
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    # The paths the ticket must authorise - the exact globs, as `rules-ticket.ps1 -Scope` takes them.
    # ACCEPTED FORMS: `-Paths a,b` (ONE comma-joined value - the CLI form, split below) and the array an
    # in-process caller passes (`agentq approve` passes @($Paths -join ',')). The SPACE form `-Paths a b`
    # is refused by PowerShell's own binder before this script runs, so commas are NOT optional on the
    # CLI: `ValueFromRemainingArguments` is inert under CmdletBinding and would not have collected it.
    [string[]]$Paths,
    # A COMMAND ticket instead of an edit ticket (never both). -Command is the exact blocked command
    # (the default form); -Match is a regex the owner is asked to approve as WIDER than one command.
    [string]$Command,
    [string[]]$Match,
    # The id the command guard printed when it refused a HARD command (`approve -Refused <id>`): the
    # command is read from the guard's own record, VERBATIM, so the ticket covers exactly the text the
    # guard will see again. This is the form an agent uses; -Command is for a hand-typed request.
    [string]$Refused,
    [string]$Purpose = '',
    # Ticket lifetime in hours (the mint caps at 2; a larger value is clamped and reported).
    [double]$Hours = 2,
    # How long the REQUEST stays decidable (the hub `/ops/agentq` and the phone only show it) - the window
    # in which the owner can still answer. This is the SECOND clock and it is not -Hours: -Hours is how long
    # the minted TICKET lives AFTER approval, this is how long the question itself is worth answering. A
    # magic 15 min here made a request silently stale sooner than most owners would see it.
    [double]$RequestTtlMin = 60,
    # How long to wait for the owner's answer. 0 = record only, never start a window (exit 4).
    [double]$MaxMin = 10,
    [switch]$Json,
    # Skip the UAC prompt of the interactive mint: the mint runs ELEVATED by default, so Windows asks
    # for consent before anything is minted (owner, 2027-01-02). -NoUac is only for an account that
    # cannot elevate and changes nothing else - the window, its buttons and the mint's own Windows
    # Hello / typed-YES prompt stay.
    [switch]$NoUac,
    # Overrides for tests / a non-standard install root. Defaults: the hooks dir, and the GUI beside
    # this script - so an override is only ever needed to replace the HUMAN with a stub.
    [string]$TicketScript,
    [string]$GuiScript,
    [switch]$Help
)

$ErrorActionPreference = 'Continue'
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) { $PSNativeCommandUseErrorActionPreference = $false }

if ($Help) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

function Write-AqApproveErr([string]$m) { [Console]::Error.WriteLine("agentq approve: $m") }

# <home>\approvals, honouring AGENTQ_HOME so a fixture never touches the real coordination state.
function Get-AqApprovalDir {
    if ($env:AGENTQ_HOME) { return (Join-Path $env:AGENTQ_HOME 'approvals') }
    $coord = if ($env:CODAI_COORD) { $env:CODAI_COORD } else { Join-Path $env:USERPROFILE '.codai\coord' }
    Join-Path $coord 'approvals'
}

# A real array out of any of: -Paths a,b / -Paths 'a,b' / -Paths a b (an in-process caller passes an
# array; `pwsh -File -Paths a,b` binds ONE string - the repo's documented trap).
function Normalize-AqGlob([string[]]$raw) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($s in @($raw)) {
        if (-not $s) { continue }
        foreach ($p in ([string]$s -split ',')) { $t = $p.Trim(); if ($t) { $out.Add($t) } }
    }
    return , $out.ToArray()
}

# The pattern that covers EXACTLY one command text: anchored at both ends (\A ... \z, so not even a
# trailing newline is extra), case-sensitive ((?-i) - the guard matches with -match, which ignores
# case), escaped, and NOT trimmed: the text is matched as the guard sees it. A literal comma is
# written \x2c because the ticket script splits its -Match value on commas.
function ConvertTo-AqExactPattern([string]$c) {
    return '(?-i)\A' + ([regex]::Escape($c) -replace ',', '\x2c') + '\z'
}

function Write-AqAtomic([string]$Path, [string]$Text) {
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, $Text, [Text.UTF8Encoding]::new($false))
    Move-Item -Force -LiteralPath $tmp -Destination $Path
}

# Poll for the window's answer. Returns $null when the bound expires (the request stays open).
function Wait-AqVerdict([string]$Path, [double]$MaxMin, [int]$PollMs = 750) {
    $deadline = (Get-Date).AddMinutes($MaxMin)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $Path) {
            try {
                $v = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -DateKind String
                if ($v.verdict) { return $v }
            } catch { }
        }
        Start-Sleep -Milliseconds $PollMs
    }
    return $null
}

$globs = Normalize-AqGlob $Paths
# A glob that begins with '-' is a typo, not a path: refuse it rather than mint a ticket for a scope
# nobody wrote (the binder refuses most of these first, this is the belt to its braces).
foreach ($g in @($globs)) {
    if ($g.StartsWith('-')) {
        Write-AqApproveErr "unexpected argument '$g' - scope globs are comma-separated (-Paths 'a,b')"
        exit 2
    }
}
$refusedWhy = ''
if ($Refused) {
    if ($Refused -cnotmatch '^[0-9a-f]{12}$') {
        Write-AqApproveErr "-Refused wants the id the guard printed (12 hex digits), got '$Refused'"
        exit 2
    }
    if (-not [string]::IsNullOrWhiteSpace($Command) -or @($Match | Where-Object { $_ }).Count -gt 0 -or ($globs -and $globs.Count -gt 0)) {
        Write-AqApproveErr '-Refused names the command by itself: do not add -Command / -Match / -Paths'
        exit 2
    }
    # The guard writes under its own coordination dir (AGENTQ_HOME, else ~\.codai\coord); look there too
    # when CODAI_COORD points this tool somewhere else.
    $refDirs = @((Join-Path (Get-AqApprovalDir) 'refused'))
    if (-not $env:AGENTQ_HOME) { $refDirs += (Join-Path (Join-Path $env:USERPROFILE '.codai\coord\approvals') 'refused') }
    $refFile = $refDirs | ForEach-Object { Join-Path $_ "$Refused.json" } | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $refFile) {
        Write-AqApproveErr "no refused command recorded under id $Refused (records are kept 2 days) - run the command again and use the id the guard prints"
        exit 2
    }
    try { $refRec = Get-Content -LiteralPath $refFile -Raw | ConvertFrom-Json -DateKind String }
    catch { Write-AqApproveErr "the refused-command record is not readable: $refFile"; exit 2 }
    $Command = "$($refRec.cmd)"
    $refusedWhy = "$($refRec.why)"
    if ([string]::IsNullOrWhiteSpace($Command)) { Write-AqApproveErr "the refused-command record holds no command: $refFile"; exit 2 }
}
$kind = 'edit'
$patterns = @()
$wider = $false
$hasCommand = -not [string]::IsNullOrWhiteSpace($Command)
# A hand-typed command is trimmed; one read from the guard's record is kept character for character.
if ($hasCommand -and -not $Refused) { $Command = $Command.Trim() }
$rawMatch = @($Match | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
if ($hasCommand -or $rawMatch.Count -gt 0) {
    $kind = 'command'
    if ($globs -and $globs.Count -gt 0) {
        Write-AqApproveErr 'one request is one ticket: -Paths (an edit ticket) cannot be combined with -Command / -Match (a command ticket)'
        exit 2
    }
    if ($hasCommand -and $rawMatch.Count -gt 0) {
        Write-AqApproveErr 'give -Command (exactly that command) OR -Match (a pattern, wider), not both'
        exit 2
    }
    if ($hasCommand) { $patterns = @(ConvertTo-AqExactPattern $Command) }
    else { $wider = $true; $patterns = @($rawMatch | ForEach-Object { "$_".Trim() }) }
    # The mint's own rules, checked BEFORE the owner is asked: a request the mint would refuse must
    # never reach the window.
    foreach ($p in $patterns) {
        if ($p -match ',') {
            Write-AqApproveErr "a pattern cannot hold a literal comma (the ticket script splits on it) - write \x2c instead: '$p'"
            exit 2
        }
        if ($p.Length -lt 6) {
            Write-AqApproveErr "pattern too short to be a specific authorisation: '$p'"
            exit 2
        }
        $emptyHit = $false
        try { $emptyHit = ('' -match $p) }
        catch { Write-AqApproveErr "pattern is not a valid regex: '$p'"; exit 2 }
        if ($emptyHit) {
            Write-AqApproveErr "pattern matches the EMPTY string, so it would authorise every command: '$p'"
            exit 2
        }
    }
    if (-not $PSBoundParameters.ContainsKey('Hours') -or $Hours -le 0) { $Hours = 1 }
    if ($Hours -gt 24) {
        Write-AqApproveErr "a command ticket lives at most 24 h; -Hours $Hours clamped to 24"
        $Hours = 24
    }
    if (-not $TicketScript) { $TicketScript = Join-Path $env:USERPROFILE '.copilot\hooks\command-ticket.ps1' }
}
else {
    if (-not $globs -or $globs.Count -eq 0) {
        Write-AqApproveErr '-Paths is required: the exact paths the ticket must authorise (a,b or an array) - or -Command / -Match for a command ticket'
        exit 2
    }
    if ($Hours -le 0) { $Hours = 2 }
    if ($Hours -gt 2) {
        Write-AqApproveErr "a ticket lives at most 2 h on this machine; -Hours $Hours clamped to 2"
        $Hours = 2
    }
    if (-not $TicketScript) { $TicketScript = Join-Path $env:USERPROFILE '.copilot\hooks\rules-ticket.ps1' }
}
$scopeLabel = if ($kind -ceq 'command') { if ($wider) { 'pattern (WIDER than one command)' } else { 'command' } } else { 'scope' }
$scopeText = if ($kind -ceq 'command') { if ($wider) { $patterns -join ' | ' } else { $Command } } else { $globs -join ', ' }
if (-not $GuiScript) { $GuiScript = Join-Path $PSScriptRoot 'agentq-approve-gui.ps1' }

$dir = Get-AqApprovalDir
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$id = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 6))
$reqPath = Join-Path $dir "$id.json"
$verPath = Join-Path $dir "$id.verdict.json"

$session = if ($env:AGENTQ_SESSION) { $env:AGENTQ_SESSION } else { "term-$PID" }
$repoLeaf = ''
try { $repoLeaf = Split-Path -Leaf (Get-Location).Path } catch { }
$rec = [ordered]@{
    id         = $id
    at         = (Get-Date).ToUniversalTime().ToString('o')
    scope      = @($globs)
    purpose    = $Purpose
    hours      = $Hours
    session    = $session
    host       = $env:COMPUTERNAME
    repo       = $repoLeaf
    expires_at = (Get-Date).ToUniversalTime().AddMinutes($RequestTtlMin).ToString('o')
}
if ($kind -ceq 'command') {
    # An edit request keeps its old shape; a command request says what it is. `match` is what the
    # ticket will hold; `command` is the plain text the owner reads (absent for a pattern request).
    $rec.kind = 'command'
    $rec.match = @($patterns)
    $rec.wider = $wider
    if (-not $wider) { $rec.command = $Command }
    if ($Refused) { $rec.refused = $Refused; $rec.guard_why = $refusedWhy }
}
Write-AqAtomic $reqPath ($rec | ConvertTo-Json -Depth 4)
if (Get-Command Write-Journal -ErrorAction SilentlyContinue) {
    Write-Journal @{ event = 'approval-request'; resource = "approval:$id"; id = $id; scope = @($globs); purpose = $Purpose; hours = $Hours; ttlMin = $RequestTtlMin; session = $session }
}

# What the remote surfaces do with this request today (remote-approval ADR, slice 1): notify, never answer.
$remoteNote = if ($kind -ceq 'command') { 'a command request is not sent to the hub or the phone yet' } else { 'the hub /ops/agentq and the Codwen phone app are only NOTIFIED for now' }

if ($MaxMin -le 0) {
    if ($Json) { [ordered]@{ id = $id; status = 'pending'; request = $reqPath } | ConvertTo-Json -Compress }
    else {
        Write-Output "approval requested: $id"
        Write-Output "  $scopeLabel : $scopeText"
        Write-Output "  purpose : $(if ($Purpose) { $Purpose } else { '(not stated)' })"
        Write-Output "  valid   : up to $Hours h once approved"
        Write-Output "  decidable: $(if ($RequestTtlMin -ge 60) { "$([math]::Round($RequestTtlMin / 60, 1)) h" } else { "$RequestTtlMin min" }) from now (answer before then; after that the hub row is stale)"
        Write-Output "  answer  : at this PC - no window was started, so ask again without -MaxMin 0 ($remoteNote)"
        Write-Output "  request : $reqPath"
    }
    exit 4
}

if (-not (Test-Path -LiteralPath $GuiScript)) {
    Write-AqApproveErr "the window script is missing: $GuiScript"
    exit 2
}

# -STA: WPF needs a single-threaded apartment, and pwsh 7's default is not one.
# -NoNewWindow: Start-Process defaults to ShellExecute, which does NOT inherit the caller's console -
# a console child gets a NEW VISIBLE window even when the caller's console is hidden. Measured
# 2026-12-16: the gate suite's fake GUI flashed 12 real WindowsTerminal windows in 18 s from the land
# pre-gate this way. The WPF approval window shows on its own; hiding the console changes nothing for
# the owner (and the GUI's inner ticket-mint step still spawns its deliberate interactive console).
$guiArgs = @('-NoProfile', '-STA', '-File', $GuiScript, '-Request', $reqPath, '-TicketScript', $TicketScript)
if ($NoUac) { $guiArgs += '-NoUac' }
$gui = Start-Process -FilePath 'pwsh' -ArgumentList $guiArgs -NoNewWindow -PassThru
# The alarm: shown even under Do Not Disturb, with Approve / Deny that signal the window above (the
# owner missed plain toasts and a hidden window, 2027-01-01). Best effort: a request never fails
# because an alarm did. AGENTQ_NOTIFY=off (the suites) shows nothing.
$notify = Join-Path $PSScriptRoot 'notify.ps1'
$alarm = ("$env:AGENTQ_NOTIFY" -ine 'off') -and (Test-Path -LiteralPath $notify)
if ($alarm) {
    $alarmTitle = if ($kind -ceq 'command') { 'Codwen agentq: approve a command?' } else { 'Codwen agentq: approve an edit ticket?' }
    try { $null = & pwsh -NoProfile -File $notify -Title $alarmTitle -Message "${scopeLabel}: $scopeText" -ApprovalId $id 2>&1 } catch { }
}
$v = Wait-AqVerdict $verPath $MaxMin
# Answered: take the alarm down. Unanswered, it stays with the window, whose buttons it still drives.
if ($alarm -and $v) { try { $null = & pwsh -NoProfile -File $notify -ApprovalId $id -Remove 2>&1 } catch { } }

if (-not $v) {
    Write-Output "approval pending: $id (no answer within $MaxMin min; pid $($gui.Id) may still be showing the window)"
    Write-Output "  the request is still open - answer in its window at this PC ($remoteNote)"
    Write-Output "  request: $reqPath"
    exit 7
}

$verdict = "$($v.verdict)"
$mintExit = -1
if ($v.PSObject.Properties['ticket_exit'] -and $null -ne $v.ticket_exit) { $mintExit = [int]$v.ticket_exit }

if ($verdict -ceq 'approved' -and $mintExit -eq 0) {
    if ($Json) { [ordered]@{ id = $id; status = 'approved'; hours = $Hours; scope = @($globs); verdict = $verPath } | ConvertTo-Json -Compress }
    else {
        Write-Output "approved: the ticket is valid for $Hours h (id $id)"
        Write-Output "  ${scopeLabel}: $scopeText"
    }
    exit 0
}
if ($verdict -ceq 'approved') {
    Write-AqApproveErr "the owner approved, but the mint failed (rules-ticket exit $mintExit) - no ticket is valid"
    Write-Output "  verdict: $verPath"
    exit 5
}

Write-Output "denied: nothing was minted (id $id)"
Write-Output "  verdict: $verPath"
exit 3
