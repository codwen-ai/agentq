# Suite: the alarm's link handler (agentq-approve-act.ps1) and the window's reaction to its signal.
# Hermetic: AGENTQ_HOME points at a temp dir; the ticket script is a stub. One real window is shown
# OFF any monitor (-OffScreen; the Deny signal closes it) - a suite must not put it on the owner's
# screen. Approve-by-signal is NOT driven here: it would open the interactive mint console; it raises
# the same Click that test-agentq-approve-click.ps1 covers.
param([string]$Bin = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin'))
$ErrorActionPreference = 'Continue'
$act = Join-Path $Bin 'agentq-approve-act.ps1'
$notify = Join-Path $Bin 'notify.ps1'
$gui = Join-Path $Bin 'agentq-approve-gui.ps1'
$root = Join-Path $env:TEMP ('aq-act-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$env:AGENTQ_HOME = $root
$dir = Join-Path $root 'approvals'
[void](New-Item -ItemType Directory -Force -Path $dir)
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail) {
    if ($ok) { $script:pass++; "PASS $name" } else { $script:fail++; "FAIL $name :: $detail" }
}
function Act([string[]]$argv) { & pwsh -NoProfile -File $act @argv 2>$null | Out-Null; return $LASTEXITCODE }
function New-Req([string]$id) {
    $p = Join-Path $dir "$id.json"
    [ordered]@{ id = $id; scope = @('docs/x.md'); hours = 1; purpose = 'act test'; session = 'test'; repo = 'test'; host = 'test' } | ConvertTo-Json -Compress | Set-Content -LiteralPath $p
    return $p
}

try {
    $open = '20270101-000001-aaaaaa'; $done = '20270101-000002-bbbbbb'; $none = '20270101-000003-cccccc'
    [void](New-Req $open); [void](New-Req $done)
    '{"verdict":"denied"}' | Set-Content -LiteralPath (Join-Path $dir "$done.verdict.json")
    $sig = Join-Path $dir "$open.act"

    # 1. Only the one strict form is accepted.
    $bad = @(
        @("codwen-agentq:mint?id=$open"),
        @("CODWEN-AGENTQ:approve?id=$open"),
        @("codwen-agentq:approve?id=$open&x=1"),
        @('codwen-agentq:approve?id=..\..\x'),
        @("codwen-agentq:approve?id=$open", '-Extra'),
        @("codwen-agentq:approve?id=$open", 'second'),
        @('')
    )
    $i = 0
    foreach ($b in $bad) {
        $i++
        $code = Act $b
        Check "1.$i refused: $($b -join ' ')" ($code -ne 0 -and -not (Test-Path -LiteralPath $sig)) "exit=$code signal=$(Test-Path -LiteralPath $sig)"
    }

    # 2. A request that does not exist, or is already answered, gets no signal.
    $code = Act @("codwen-agentq:approve?id=$none")
    Check '2a unknown id exits 3, writes nothing' ($code -eq 3 -and @(Get-ChildItem -LiteralPath $dir -Filter '*.act').Count -eq 0) "exit=$code"
    $code = Act @("codwen-agentq:approve?id=$done")
    Check '2b answered id exits 3, writes nothing' ($code -eq 3 -and @(Get-ChildItem -LiteralPath $dir -Filter '*.act').Count -eq 0) "exit=$code"

    # 3. An open request gets exactly the verb, and nothing else is written (no verdict, no ticket).
    foreach ($verb in 'approve', 'deny', 'show') {
        Remove-Item -LiteralPath $sig -EA SilentlyContinue
        $code = Act @("codwen-agentq:${verb}?id=$open")
        $got = if (Test-Path -LiteralPath $sig) { (Get-Content -LiteralPath $sig -Raw).Trim() } else { '' }
        Check "3 $verb writes the signal" ($code -eq 0 -and $got -ceq $verb -and -not (Test-Path -LiteralPath (Join-Path $dir "$open.verdict.json"))) "exit=$code got=[$got]"
    }
    Remove-Item -LiteralPath $sig -EA SilentlyContinue

    # 4. The alarm's XML: two protocol buttons for exactly this id, body click = show, no dismiss.
    $d = & pwsh -NoProfile -File $notify -Title 't' -Message 'm' -ApprovalId $open -DryRun | ConvertFrom-Json
    $x = [xml]$d.xml
    $acts = @($x.toast.actions.action)
    Check '4a alarm with buttons' ($d.alarm -eq $true -and $d.buttons -eq $true -and $x.toast.scenario -ceq 'alarm') $d.xml
    Check '4b body click shows the window' ($x.toast.activationType -ceq 'protocol' -and $x.toast.launch -ceq "codwen-agentq:show?id=$open") $d.xml
    Check '4c Approve + Deny, nothing else' ($acts.Count -eq 2 -and $acts[0].content -ceq 'Approve' -and $acts[0].arguments -ceq "codwen-agentq:approve?id=$open" -and $acts[1].content -ceq 'Deny' -and $acts[1].arguments -ceq "codwen-agentq:deny?id=$open" -and @($acts | Where-Object { $_.activationType -cne 'protocol' }).Count -eq 0) $d.xml
    & pwsh -NoProfile -File $notify -Title 't' -ApprovalId 'not-an-id' -DryRun 2>$null | Out-Null
    Check '4d a malformed id is refused (exit 2)' ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE"
    $d2 = & pwsh -NoProfile -File $notify -Title 't' -ApprovalId $open -HandlerScript (Join-Path $root 'missing.ps1') -DryRun | ConvertFrom-Json
    Check '4e no handler = no buttons (plain alarm)' ($d2.buttons -eq $false -and $d2.xml -notmatch 'codwen-agentq:') $d2.xml
    Check '4f -DryRun registered no link for the temp handler' ("$((Get-ItemProperty -LiteralPath 'HKCU:\Software\Classes\codwen-agentq\shell\open\command' -EA SilentlyContinue).'(default)')" -notmatch [regex]::Escape($root)) 'registry'

    # 5. The real window obeys a Deny signal: closes, verdict denied, nothing minted.
    $stub = Join-Path $root 'stub-ticket.ps1'; $mark = Join-Path $root 'minted.txt'
    "'minted' | Set-Content -LiteralPath '$mark'; exit 0" | Set-Content -LiteralPath $stub
    $wid = '20270101-000004-dddddd'; $req = New-Req $wid
    $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-STA', '-File', $gui, '-Request', $req, '-TicketScript', $stub, '-OffScreen') -NoNewWindow -PassThru
    $null = $p.Handle
    $end = (Get-Date).AddSeconds(90)
    while (-not $p.HasExited -and (Get-Date) -lt $end) { [void](Act @("codwen-agentq:deny?id=$wid")); [void]$p.WaitForExit(1500) }
    if (-not $p.HasExited) { try { $p.Kill() } catch { } }
    $vp = Join-Path $dir "$wid.verdict.json"
    $v = if (Test-Path -LiteralPath $vp) { Get-Content -LiteralPath $vp -Raw | ConvertFrom-Json } else { $null }
    Check '5a the window closed on the Deny signal (exit 3)' ($p.HasExited -and $p.ExitCode -eq 3) "exited=$($p.HasExited) code=$($p.ExitCode)"
    Check '5b verdict denied, nothing minted' ($v -and $v.verdict -ceq 'denied' -and -not (Test-Path -LiteralPath $mark)) ($v | ConvertTo-Json -Compress)
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -EA SilentlyContinue
    Remove-Item Env:AGENTQ_HOME -EA SilentlyContinue
}
"pass=$pass fail=$fail"
if ($fail) { exit 1 }
exit 0
