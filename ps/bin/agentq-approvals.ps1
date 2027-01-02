#requires -Version 7
<#
.SYNOPSIS
    agentq approvals - the owner-approval requests of this machine: what waits, what was answered.

.DESCRIPTION
    `agentq approve` leaves one <id>.json per request under <coord>\approvals and the window leaves
    <id>.verdict.json next to it (the hub and the phone are only NOTIFIED for now; the answer is given
    at this PC). Until now the only way to see them was to open the directory. This verb reads them:

      agentq approvals [-All] [-Json]      list: pending first, then what was asked or answered in the
                                           last 24 h (-RecentHours); -All lists every request on record
      agentq approvals -Prune [-Days 7]    delete the requests that stopped mattering more than -Days ago

    One row says WHO asked (session, repo), WHAT (the paths of an edit ticket, the command of a command
    ticket, or its pattern when it is wider than one command), WHEN (asked, answered, until when the
    ticket is valid) and, for an approved command ticket, how many guarded commands it let through
    (counted from <coord>\command-ticket-uses.jsonl: uses inside the ticket's window that its pattern
    matches).

    States: pending (no answer, still decidable), expired (no answer, past expires_at), approved,
    denied, mint-failed (approved, but the ticket script did not exit 0 - no ticket is valid),
    unreadable (the file is not a request).

    Listing never writes. -Prune removes a request and its verdict once the moment it stopped mattering
    (the end of an approved ticket, the answer of a denied one, expires_at of an unanswered one) is
    older than -Days; a pending request is never removed. It authorises nothing and revokes nothing:
    a ticket lives in the hooks' own files, not here.

    Exit 0. AGENTQ_HOME / CODAI_COORD are honoured exactly as `agentq approve` honours them.
#>
[CmdletBinding()]
param(
    [switch]$All,
    [switch]$Json,
    [switch]$Prune,
    [double]$Days = 7,
    [double]$RecentHours = 24,
    [switch]$Help
)

$ErrorActionPreference = 'Continue'

if ($Help) {
    Get-Help $PSCommandPath -Detailed
    exit 0
}

# The same rule as agentq-approve.ps1 (Get-AqApprovalDir): a fixture never touches the real state.
function Get-AqApprovalsRoot {
    if ($env:AGENTQ_HOME) { return $env:AGENTQ_HOME }
    if ($env:CODAI_COORD) { return $env:CODAI_COORD }
    Join-Path $env:USERPROFILE '.codai\coord'
}

function Get-AqProp($o, [string]$name) {
    if ($null -ne $o -and $o.PSObject.Properties[$name]) { return $o.$name }
    return $null
}

function ConvertTo-AqUtc($s) {
    if (-not $s) { return $null }
    try {
        return [datetimeoffset]::Parse("$s", [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime
    } catch { return $null }
}

function Format-AqSpan([timespan]$t) {
    $m = [math]::Abs($t.TotalMinutes)
    if ($m -lt 90) { return "$([math]::Round($m)) min" }
    if ($m -lt 48 * 60) { return "$([math]::Round($m / 60, 1)) h" }
    return "$([math]::Round($m / 1440, 1)) d"
}

function Format-AqWhen($utc) {
    if (-not $utc) { return '?' }
    return ([datetime]$utc).ToString('yyyy-MM-dd HH:mm') + 'Z'
}

$root = Get-AqApprovalsRoot
$dir = Join-Path $root 'approvals'
$usesPath = Join-Path $root 'command-ticket-uses.jsonl'
$now = (Get-Date).ToUniversalTime()

$requests = @()
if (Test-Path -LiteralPath $dir) {
    $requests = @(Get-ChildItem -LiteralPath $dir -File -Filter '*.json' | Where-Object { $_.Name -notlike '*.verdict.json' } | Sort-Object Name)
}

# The uses journal is read once, and only when an approved command ticket is on the list.
$script:AqUses = $null
function Get-AqUses {
    if ($null -ne $script:AqUses) { return , $script:AqUses }
    $list = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $usesPath) {
        foreach ($line in [IO.File]::ReadLines($usesPath)) {
            if (-not $line.Trim()) { continue }
            try {
                $u = $line | ConvertFrom-Json -DateKind String
                $ts = ConvertTo-AqUtc (Get-AqProp $u 'ts')
                if ($ts) { $list.Add([pscustomobject]@{ ts = $ts; cmd = "$(Get-AqProp $u 'cmd')" }) }
            } catch { }
        }
    }
    $script:AqUses = $list.ToArray()
    return , $script:AqUses
}

function Measure-AqUses([string[]]$patterns, $from, $until) {
    if (-not $from -or -not $until -or -not @($patterns).Count) { return $null }
    $n = 0
    foreach ($u in (Get-AqUses)) {
        if ($u.ts -lt $from -or $u.ts -gt $until) { continue }
        foreach ($p in $patterns) {
            $hit = $false
            try { $hit = [regex]::IsMatch($u.cmd, $p) } catch { $hit = $false }
            if ($hit) { $n++; break }
        }
    }
    return $n
}

$rows = New-Object System.Collections.Generic.List[object]
foreach ($f in $requests) {
    $id = [IO.Path]::GetFileNameWithoutExtension($f.Name)
    $r = $null
    try { $r = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json -DateKind String } catch { $r = $null }
    if ($null -eq $r -or -not (Get-AqProp $r 'at')) {
        $rows.Add([ordered]@{ id = $id; status = 'unreadable'; kind = ''; what = ''; purpose = ''; session = ''; repo = ''; host = ''; asked = $null; expires = $null; answered = $null; hours = $null; ticket_until = $null; uses = $null; ended = $f.LastWriteTimeUtc; request = $f.FullName; verdict = $null })
        continue
    }
    $isCommand = ("$(Get-AqProp $r 'kind')" -ceq 'command')
    $patterns = @(if ($isCommand) { @(Get-AqProp $r 'match') | Where-Object { $_ } | ForEach-Object { "$_" } })
    $command = if ($isCommand) { Get-AqProp $r 'command' } else { $null }
    $kind = if (-not $isCommand) { 'edit' } elseif ($command -and -not (Get-AqProp $r 'wider')) { 'command' } else { 'pattern' }
    $what = switch ($kind) {
        'edit' { (@(Get-AqProp $r 'scope') | Where-Object { $_ }) -join ', ' }
        'command' { "$command" }
        default { $patterns -join ' | ' }
    }
    $asked = ConvertTo-AqUtc (Get-AqProp $r 'at')
    $expires = ConvertTo-AqUtc (Get-AqProp $r 'expires_at')
    $hours = Get-AqProp $r 'hours'

    $verPath = Join-Path $dir "$id.verdict.json"
    $v = $null
    if (Test-Path -LiteralPath $verPath) {
        try { $v = Get-Content -LiteralPath $verPath -Raw | ConvertFrom-Json -DateKind String } catch { $v = $null }
    }
    $verdict = "$(Get-AqProp $v 'verdict')"
    $answered = ConvertTo-AqUtc (Get-AqProp $v 'at')
    $until = $null
    $uses = $null
    if ($verdict) {
        $mint = Get-AqProp $v 'ticket_exit'
        if ($verdict -ceq 'approved' -and $null -ne $mint -and [int]$mint -eq 0) {
            $status = 'approved'
            if ($answered -and $null -ne $hours) { $until = $answered.AddHours([double]$hours) }
            if ($isCommand) { $uses = Measure-AqUses $patterns $answered $until }
        }
        elseif ($verdict -ceq 'approved') { $status = 'mint-failed' }
        else { $status = 'denied' }
    }
    elseif ($expires -and $now -gt $expires) { $status = 'expired' }
    else { $status = 'pending' }

    # The moment the request stopped mattering (what -Prune and the 'recent' filter are measured from).
    $ended = switch ($status) {
        'approved' { if ($until) { $until } else { $answered } }
        'pending' { $null }
        'expired' { $expires }
        default { if ($answered) { $answered } else { $f.LastWriteTimeUtc } }
    }
    $rows.Add([ordered]@{
            id = $id; status = $status; kind = $kind; what = $what
            purpose = "$(Get-AqProp $r 'purpose')"; session = "$(Get-AqProp $r 'session')"; repo = "$(Get-AqProp $r 'repo')"; host = "$(Get-AqProp $r 'host')"
            asked = $asked; expires = $expires; answered = $answered; hours = $hours; ticket_until = $until; uses = $uses
            ended = $ended; request = $f.FullName; verdict = $(if ($v) { $verPath } else { $null })
        })
}

if ($Prune) {
    $cut = $now.AddDays(-1 * [math]::Max(0, $Days))
    $removed = New-Object System.Collections.Generic.List[object]
    foreach ($row in $rows) {
        if ($row.status -ceq 'pending' -or -not $row.ended -or $row.ended -gt $cut) { continue }
        $ok = $true
        foreach ($p in @($row.request, (Join-Path $dir "$($row.id).verdict.json"))) {
            if ($p -and (Test-Path -LiteralPath $p)) {
                try { [IO.File]::Delete($p) } catch { $ok = $false; [Console]::Error.WriteLine("agentq approvals: could not delete ${p}: $($_.Exception.Message)") }
            }
        }
        if ($ok) { $removed.Add([pscustomobject]@{ id = $row.id; status = $row.status; ended = ([datetime]$row.ended).ToString('o') }) }
    }
    # A verdict whose request is gone, and a half-written .tmp, are litter once they are that old.
    $orphans = 0
    if (Test-Path -LiteralPath $dir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -like '*.verdict.json' -or $_.Name -like '*.tmp' })) {
            if ($f.LastWriteTimeUtc -gt $cut) { continue }
            if ($f.Name -like '*.verdict.json') {
                $req = Join-Path $dir ($f.Name -replace '\.verdict\.json$', '.json')
                if (Test-Path -LiteralPath $req) { continue }
            }
            try { [IO.File]::Delete($f.FullName); $orphans++ } catch { }
        }
    }
    $kept = $rows.Count - $removed.Count
    # .ToArray(): `@()` around a generic List of objects throws 'Argument types do not match' here.
    if ($Json) { [ordered]@{ removed = $removed.ToArray(); orphans = $orphans; kept = $kept; olderThanDays = $Days; dir = $dir } | ConvertTo-Json -Depth 4 -Compress }
    else {
        Write-Output "approvals pruned: $($removed.Count) request(s) that stopped mattering more than $Days day(s) ago, $orphans stray file(s); $kept kept"
        foreach ($x in $removed) { Write-Output "  removed $($x.id)  $($x.status)  ended $(Format-AqWhen $x.ended)" }
    }
    exit 0
}

$recentCut = $now.AddHours(-1 * [math]::Max(0, $RecentHours))
$shown = @($rows | Where-Object {
        $All -or $_.status -ceq 'pending' -or ($_.asked -and $_.asked -ge $recentCut) -or ($_.answered -and $_.answered -ge $recentCut) -or ($_.ticket_until -and $_.ticket_until -ge $now)
    } | Sort-Object @{ Expression = { if ($_.status -ceq 'pending') { 0 } else { 1 } } }, @{ Expression = { if ($_.asked) { $_.asked } else { [datetime]::MinValue } }; Descending = $true })

if ($Json) {
    $out = @($shown | ForEach-Object {
            $o = [ordered]@{}
            foreach ($k in $_.Keys) {
                $val = $_[$k]
                $o[$k] = if ($val -is [datetime]) { ([datetime]$val).ToString('o') } else { $val }
            }
            $o
        })
    # -InputObject with an array prints ONE array, also for one row or none; -AsArray would nest it.
    ConvertTo-Json -InputObject @($out) -Depth 4 -Compress
    exit 0
}

$pending = @($rows | Where-Object { $_.status -ceq 'pending' }).Count
Write-Output "approvals: $pending pending, $($shown.Count - @($shown | Where-Object { $_.status -ceq 'pending' }).Count) other shown, $($rows.Count) on record$(if (-not $All -and $shown.Count -lt $rows.Count) { ' (-All lists every one)' })"
if (-not $rows.Count) { Write-Output "  nothing under $dir" }
foreach ($row in $shown) {
    $who = "$(if ($row.session) { $row.session } else { '?' })$(if ($row.repo) { " in $($row.repo)" })"
    Write-Output "  $($row.status.ToUpperInvariant().PadRight(11)) $($row.id)  $($row.kind)  asked $(Format-AqWhen $row.asked) by $who"
    if ($row.status -ceq 'unreadable') { Write-Output "              not a request: $($row.request)"; continue }
    $what = "$($row.what)"
    if ($what.Length -gt 300) { $what = $what.Substring(0, 300) + ' ...' }
    Write-Output "              $(switch ($row.kind) { 'edit' { 'paths' } 'command' { 'command' } default { 'pattern (WIDER than one command)' } }): $what"
    if ($row.purpose) { Write-Output "              purpose: $($row.purpose)" }
    switch ($row.status) {
        'pending' {
            $left = if ($row.expires) { "decidable for another $(Format-AqSpan ($row.expires - $now))" } else { 'no expiry recorded' }
            Write-Output "              $left; a ticket would be valid $($row.hours) h. Answer: at this PC, in the window of agentq approve (the hub /ops/agentq and the Codwen phone app are only notified for now)"
        }
        'expired' { Write-Output "              nobody answered; it stopped being decidable $(Format-AqWhen $row.expires) ($(Format-AqSpan ($now - $row.expires)) ago)" }
        'approved' {
            $life = if (-not $row.ticket_until) { 'ticket lifetime not recorded' } elseif ($row.ticket_until -gt $now) { "ticket valid until $(Format-AqWhen $row.ticket_until) ($(Format-AqSpan ($row.ticket_until - $now)) left)" } else { "ticket ended $(Format-AqWhen $row.ticket_until)" }
            $used = if ($null -ne $row.uses) { "; let $($row.uses) guarded command(s) through" } else { '' }
            Write-Output "              approved $(Format-AqWhen $row.answered); $life$used"
        }
        'mint-failed' { Write-Output "              approved $(Format-AqWhen $row.answered), but the mint failed - no ticket is valid" }
        'denied' { Write-Output "              denied $(Format-AqWhen $row.answered); nothing was minted" }
    }
}
exit 0
