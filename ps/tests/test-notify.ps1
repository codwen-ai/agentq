#requires -Version 7
# Suite for bin\notify.ps1. It NEVER shows a toast: every case is -DryRun or runs with the off switch
# (AGENTQ_NOTIFY=off), so a suite run puts nothing on the owner's screen. What it pins is the part that
# can go wrong silently: the text a caller passes must arrive as TEXT (escaped XML, one line, bounded),
# whatever it holds. A real toast was shown once by hand on 2027-01-01 (exit 0); no suite can see one.
param(
    [string]$Script = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\notify.ps1')
)
$ErrorActionPreference = 'Continue'
$script:pass = 0; $script:fail = 0
function Check([string]$n, [bool]$cond, [string]$why = '') { if ($cond) { $script:pass++; Write-Output "PASS $n" } else { $script:fail++; Write-Output "FAIL $n :: $why" } }

if (-not (Test-Path -LiteralPath $Script)) { Write-Output "FAIL the script under test is missing: $Script"; exit 1 }
$oldSwitch = $env:AGENTQ_NOTIFY
# Belt and braces: even a case that forgot -DryRun shows nothing.
$env:AGENTQ_NOTIFY = 'off'

function Dry([string]$scriptPath, [string]$title, [string]$message) {
    $out = & pwsh -NoProfile -File $scriptPath -Title $title -Message $message -DryRun 2>&1
    $code = $LASTEXITCODE
    $j = $null; try { $j = (@($out | ForEach-Object { "$_" }) -join "`n") | ConvertFrom-Json } catch { }
    [pscustomobject]@{ code = $code; json = $j; raw = (@($out | ForEach-Object { "$_" }) -join "`n") }
}
function TextNodes($json) {
    try { $x = [xml]$json.xml; return @($x.toast.visual.binding.text | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.InnerText } }) } catch { return $null }
}

function Invoke-Checks([string]$scriptPath, [string]$tag) {
    # --- 1. hostile text arrives as text
    $title = 'Codwen: <approval> & "wait"'
    $msg = 'git push "x" <b>&amp; $(Get-Date) `whoami` ' + "`r`n" + "second 'line'" + "`t" + 'tab'
    $d = Dry $scriptPath $title $msg
    $nodes = TextNodes $d.json
    Check "$tag 1a -DryRun exits 0 and prints one JSON object" ($d.code -eq 0 -and $null -ne $d.json) $d.raw
    Check "$tag 1b the XML is well formed and holds exactly the two text nodes" ($null -ne $nodes -and @($nodes).Count -eq 2) $d.raw
    Check "$tag 1c the title arrives character for character" (@($nodes).Count -eq 2 -and $nodes[0] -ceq $title) $d.raw
    Check "$tag 1d the message is one line, with its quotes, angle brackets and dollar expression as text" (@($nodes).Count -eq 2 -and $nodes[1] -ceq ('git push "x" <b>&amp; $(Get-Date) `whoami` second ' + "'line' tab")) $d.raw
    Check "$tag 1e no element other than toast/visual/binding/text exists (nothing was injected)" ($d.json -and ([regex]::Matches("$($d.json.xml)", '<(?!/)([a-zA-Z]+)') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notin @('toast', 'visual', 'binding', 'text') }).Count -eq 0) $d.raw

    # --- 2. bounds
    $long = 'x' * 1000
    $b = Dry $scriptPath $long $long
    Check "$tag 2 a long title and message are cut (80 and 240) and end with ..." ($b.json -and "$($b.json.title)".Length -eq 80 -and "$($b.json.message)".Length -eq 240 -and "$($b.json.message)".EndsWith('...')) $b.raw

    # --- 3. no message: one text node
    $t = Dry $scriptPath 'only a title' ''
    Check "$tag 3 a title alone is a toast with one text node" (@(TextNodes $t.json).Count -eq 1) $t.raw

    # --- 4. a control character XML cannot carry is dropped, not a crash
    $c = Dry $scriptPath ("bell" + [char]7 + "here") 'm'
    Check "$tag 4 a control character is dropped and the XML still parses" ($c.code -eq 0 -and @(TextNodes $c.json).Count -eq 2 -and "$($c.json.title)" -ceq 'bellhere') $c.raw

    # --- 5. bad arguments
    $null = & pwsh -NoProfile -File $scriptPath -Message 'no title' 2>&1
    Check "$tag 5 no title is refused with exit 2" ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE"

    # --- 6. the off switch: exit 0, and the toast host is never started
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $o = & pwsh -NoProfile -File $scriptPath -Title 'must not show' -Message 'off' 2>&1
    $offCode = $LASTEXITCODE
    Check "$tag 6a AGENTQ_NOTIFY=off exits 0 with no output" ($offCode -eq 0 -and -not "$o".Trim()) "exit=$offCode out=$o"
    Check "$tag 6b -DryRun reports the switch" ($d.json -and $d.json.off -eq $true) $d.raw

    # --- 7. the app id is one the Start menu knows. Windows drops a toast shown under an unknown id and
    # the call still exits 0 - a wrong digit in the id was invisible to every other check (2027-01-01).
    $known = @()
    try { $known = @(Get-StartApps -ErrorAction Stop | ForEach-Object { "$($_.AppID)" }) } catch { $known = @() }
    if (-not $known.Count) { Write-Output "SKIP $tag 7 Get-StartApps is not available here - the app id is not checked" }
    else { Check "$tag 7 the FALLBACK app id is one the Start menu knows" ($d.json -and ($known -contains "$($d.json.fallbackAppId)")) "fallbackAppId=$($d.json.fallbackAppId)" }
    # --- 8. the toast's own identity: a fixed id and display name, and -DryRun only REPORTS whether the
    # per-user key exists (it must never write the registry).
    Check "$tag 8a the own app id and name are the fixed ones" ($d.json -and "$($d.json.appId)" -ceq 'Codwen.Agentq' -and "$($d.json.appName)" -ceq 'Codwen agentq') $d.raw
    $keyNow = $false
    try { $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Classes\AppUserModelId\Codwen.Agentq'); if ($k) { $keyNow = ("$($k.GetValue('DisplayName'))" -ceq 'Codwen agentq'); $k.Dispose() } } catch { }
    Check "$tag 8b -DryRun reports the registration state truthfully and does not change it" ($d.json -and ([bool]$d.json.appRegistered -eq $keyNow)) "reported=$($d.json.appRegistered) key=$keyNow"
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aq-notify-$PID-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
try {
    Invoke-Checks $Script 'real'

    # --- mutation control: without the XML escape the hostile text must break 1b-1e.
    $src = [IO.File]::ReadAllText($Script)
    $needle = '$esc = { param($s) [Security.SecurityElement]::Escape("$s") }'
    if (-not $src.Contains($needle)) { Check 'M0 the mutation anchor exists in the script' $false 'the escape line changed - update the mutation control' }
    else {
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        $mut = Join-Path $tmp 'notify.mutant.ps1'
        [IO.File]::WriteAllText($mut, $src.Replace($needle, '$esc = { param($s) "$s" }'))
        $p0 = $script:pass; $f0 = $script:fail
        $mutOut = @(Invoke-Checks $mut 'mutant')
        $mutFails = $script:fail - $f0
        $script:pass = $p0; $script:fail = $f0
        Check 'M1 removing the XML escape breaks the suite (checks 1b-1e are load-bearing)' ($mutFails -ge 2) "mutant failed only $mutFails checks: $(@($mutOut | Where-Object { $_ -match '^FAIL' }) -join ' / ')"
    }
}
finally {
    $env:AGENTQ_NOTIFY = $oldSwitch
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
}

Write-Output "pass=$($script:pass) fail=$($script:fail)"
if ($script:fail) { exit 1 }
Write-Output 'ALL PASS'
exit 0
