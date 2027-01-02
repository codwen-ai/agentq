# Suite: the REAL buttons of the approval window, pressed by -TestClick, with a stub ticket script.
# It SHOWS the real window four times, under a second each - drawn OFF any monitor since 2027-01-02
# (the owner saw these windows flash on his desktop inside gate passes): -AutoApprove never touches a
# button, which is how a dead Approve button reached him.
# Includes a mutation control: a copy of the window whose Approve click does not close must exit 9.
param([string]$Gui = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\agentq-approve-gui.ps1'))
$ErrorActionPreference = 'Continue'
$root = Join-Path $env:TEMP ('aq-gui-click-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Force -Path $root)
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail) {
    if ($ok) { $script:pass++; "PASS $name" } else { $script:fail++; "FAIL $name :: $detail" }
}
$stub = Join-Path $root 'stub-ticket.ps1'
$mark = Join-Path $root 'minted.txt'
@"
param([switch]`$Issue, `$Hours, `$Scope, `$Reason, [string[]]`$Match)
"scope=`$Scope match=`$(`$Match -join '|') hours=`$Hours" | Set-Content -LiteralPath '$mark'
exit 0
"@ | Set-Content -LiteralPath $stub

function New-Req([string]$id, [hashtable]$extra) {
    $r = [ordered]@{ id = $id; scope = @('docs/x.md'); hours = 1; purpose = 'click test'; session = 'test'; repo = 'test'; host = 'test' }
    foreach ($k in $extra.Keys) { $r[$k] = $extra[$k] }
    $p = Join-Path $root "$id.json"
    $r | ConvertTo-Json -Compress | Set-Content -LiteralPath $p
    return $p
}
function Run-Gui([string]$script, [string]$req, [string]$click) {
    $err = Join-Path $root 'err.txt'
    & pwsh -NoProfile -STA -File $script -Request $req -TestClick $click -TicketScript $stub 2> $err | Out-Null
    $code = $LASTEXITCODE
    return @{ code = $code; err = ((Get-Content -LiteralPath $err -EA SilentlyContinue) -join ' | ') }
}
function Verdict([string]$id) {
    $p = Join-Path $root "$id.verdict.json"
    if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) }
    return $null
}

# 1. Approve on an edit request: closes, mints, verdict approved, exit 0.
Remove-Item -LiteralPath $mark -EA SilentlyContinue
$r = Run-Gui $gui (New-Req 'e1' @{}) 'ok'; $v = Verdict 'e1'
Check '1 Approve (edit) exits 0' ($r.code -eq 0) "exit=$($r.code) err=$($r.err)"
Check '1 Approve (edit) verdict approved, mint exit 0' ($v -and $v.verdict -ceq 'approved' -and $v.ticket_exit -eq 0) ($v | ConvertTo-Json -Compress)
Check '1 Approve (edit) ran the ticket script with the scope' ((Test-Path -LiteralPath $mark) -and ((Get-Content -LiteralPath $mark -Raw) -match 'scope=docs/x\.md')) "mark=$(Get-Content -LiteralPath $mark -Raw -EA SilentlyContinue)"

# 2. Deny: closes, mints nothing, verdict denied, exit 3.
Remove-Item -LiteralPath $mark -EA SilentlyContinue
$r = Run-Gui $gui (New-Req 'e2' @{}) 'no'; $v = Verdict 'e2'
Check '2 Deny exits 3' ($r.code -eq 3) "exit=$($r.code) err=$($r.err)"
Check '2 Deny verdict denied, nothing minted' ($v -and $v.verdict -ceq 'denied' -and -not (Test-Path -LiteralPath $mark)) ($v | ConvertTo-Json -Compress)

# 3. Approve on a command request (the owner's live case).
Remove-Item -LiteralPath $mark -EA SilentlyContinue
$cmd = 'agentq-live-window-test (not a real command)'
$pat = '(?-i)\A' + ([regex]::Escape($cmd) -replace ',', '\x2c') + '\z'
$r = Run-Gui $gui (New-Req 'c1' @{ kind = 'command'; command = $cmd; match = @($pat); wider = $false }) 'ok'; $v = Verdict 'c1'
Check '3 Approve (command) exits 0' ($r.code -eq 0) "exit=$($r.code) err=$($r.err)"
Check '3 Approve (command) verdict approved, mint exit 0' ($v -and $v.verdict -ceq 'approved' -and $v.ticket_exit -eq 0) ($v | ConvertTo-Json -Compress)
Check '3 Approve (command) minted exactly the pattern' ((Test-Path -LiteralPath $mark) -and ((Get-Content -LiteralPath $mark -Raw).Contains("match=$pat "))) "mark=$(Get-Content -LiteralPath $mark -Raw -EA SilentlyContinue)"

# 4. The button is called Deny and the text no longer says Cancel.
$src = Get-Content -LiteralPath $gui -Raw
Check '4 button label is Deny' ($src -match 'Name="no" Content="Deny"' -and $src -notmatch 'Content="Cancel"') 'label'

# 5. MUTATION CONTROL: the old bug (Approve does not close) must be caught as exit 9, no verdict, no mint.
$mut = Join-Path $root 'gui-mutant.ps1'
$needle = "`$script:aqAnswer = 'approved'; `$w.Close() })"
$mutSrc = $src.Replace($needle, "`$script:aqAnswer = 'approved' })")
Check '5 mutant differs from the real file' ($mutSrc -cne $src) 'the needle was not found'
Set-Content -LiteralPath $mut -Value $mutSrc
Remove-Item -LiteralPath $mark -EA SilentlyContinue
$r = Run-Gui $mut (New-Req 'm1' @{}) 'ok'; $v = Verdict 'm1'
Check '5 mutant (dead Approve) exits 9' ($r.code -eq 9) "exit=$($r.code) err=$($r.err)"
Check '5 mutant wrote no verdict and minted nothing' (-not $v -and -not (Test-Path -LiteralPath $mark)) ($v | ConvertTo-Json -Compress)

# 6. UAC: the interactive mint elevates (Windows must ask before anything is minted). The behavioral
#    half of this pin is the suite itself: the quiet test mints above would hang on a UAC prompt if
#    they elevated, so a UAC on the test path breaks the suite, not just the pin.
Check '6 the interactive mint runs elevated (-Verb RunAs)' ($src -match [regex]::Escape('-Verb RunAs')) 'no -Verb RunAs in the gui'
Check '6b -NoUac exists as the escape hatch' ($src -match 'AqNoUac' -and $src -match [regex]::Escape('[switch]$NoUac')) 'no -NoUac in the gui'
$mutA = $src -replace [regex]::Escape('-Verb RunAs'), ''
Check '6c mutation: the elevation pin discriminates' (-not ($mutA -match [regex]::Escape('-Verb RunAs'))) 'the pin matches anything'

# 7. The window must be drawn OFF the owner's screen: it was ON screen until 2027-01-02 and the owner
#    saw it flash on his desktop inside gate passes.
Check '7 -TestClick draws the window off any monitor' ($src -match [regex]::Escape('$w.Left = -32000') -and $src -match [regex]::Escape('$w.Top = -32000') -and $src -match [regex]::Escape('$TestClick -or $OffScreen')) 'no off-screen positioning'
$mutB = $src -replace [regex]::Escape('$w.Left = -32000'), ''
Check '7b mutation: the off-screen pin discriminates' (-not ($mutB -match [regex]::Escape('$w.Left = -32000'))) 'the pin matches anything'

Remove-Item -LiteralPath $root -Recurse -Force -EA SilentlyContinue
"pass=$pass fail=$fail"
if ($fail) { exit 1 }
exit 0
