#requires -Version 5.1
<#
.SYNOPSIS
    agentq-approve-act.ps1 - what a button of the approval alarm runs (the codwen-agentq: link).

.DESCRIPTION
    Windows starts this with ONE argument, the link the alarm carried:

      codwen-agentq:approve?id=<request id>     the Approve button
      codwen-agentq:deny?id=<request id>        the Deny button
      codwen-agentq:show?id=<request id>        a click on the alarm's body

    ANY program of this user can open such a link, so this script has no power of its own: it writes
    <approvals>\<id>.act for a request that is still open, and the approval WINDOW of that request
    (agentq-approve-gui.ps1) does what its own button would do. Approve therefore still ends in the
    window's mint, behind Windows Hello. It never mints, never writes a verdict, never runs anything
    named by the link.

    Exit 0 signalled, 2 not a link of this form, 3 no open request with that id.
#>
param([Parameter(Position = 0)][string]$Url)

$ErrorActionPreference = 'Stop'
# One strict, case-sensitive form; anything else (extra text, another verb, a path) is refused.
$m = [regex]::Match("$Url", '\Acodwen-agentq:(approve|deny|show)\?id=(\d{8}-\d{6}-[0-9a-f]{6})\z')
if (-not $m.Success -or $args.Count -gt 0) { exit 2 }
$act = $m.Groups[1].Value
$id = $m.Groups[2].Value

$dir = if ($env:AGENTQ_HOME) { Join-Path $env:AGENTQ_HOME 'approvals' }
else { Join-Path $(if ($env:CODAI_COORD) { $env:CODAI_COORD } else { Join-Path $env:USERPROFILE '.codai\coord' }) 'approvals' }
if (-not (Test-Path -LiteralPath (Join-Path $dir "$id.json"))) { exit 3 }
if (Test-Path -LiteralPath (Join-Path $dir "$id.verdict.json")) { exit 3 }

$path = Join-Path $dir "$id.act"
$tmp = "$path.tmp"
[IO.File]::WriteAllText($tmp, $act, [Text.UTF8Encoding]::new($false))
Move-Item -Force -LiteralPath $tmp -Destination $path
exit 0
