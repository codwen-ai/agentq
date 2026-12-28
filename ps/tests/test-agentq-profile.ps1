# `agentq-profile -Check` is the regression gate on top of the fleet baselines. It can only be trusted
# if it goes RED when the shape really regresses and GREEN when it does not, so both directions are
# pinned here on synthetic baseline pairs - the verdict is driven from the PRODUCTION function
# (extracted from bin\agentq-profile.ps1 by AST, so a rename or a reference to the caller's script
# scope fails this suite instead of silently passing).
#
# The property that matters and is easy to get wrong: `depth` must NOT be part of the verdict. Depth is
# the queue at the instant the profiler ran; a gate run queues its own land, so a depth-based verdict
# would be red every time the gate ran - a gate that fails for the reason it caused. Only sharing (a
# config fact) and historical p90 are allowed to decide.
param([string]$Source = (Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-profile.ps1'))
$ErrorActionPreference = 'Stop'
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { Write-Host "PASS $Name" } else { Write-Host "FAIL $Name - $Detail"; $script:fail++ }
}

# ---- the pure verdict, straight out of the production file -----------------------------------------
$tok = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$tok, [ref]$errs)
Check 'the profiler parses' (@($errs).Count -eq 0) "$(@($errs).Count) parse error(s)"
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Compare-ProfileBaseline' }, $true))
Check 'Compare-ProfileBaseline is defined in agentq-profile.ps1' ($fns.Count -eq 1) "found $($fns.Count) in $Source"
if ($fns.Count -ne 1) { Write-Host "$([math]::Max($fail, 1)) FAILED"; exit 1 }
. ([scriptblock]::Create($fns[0].Extent.Text))
if (-not (Get-Command Compare-ProfileBaseline -ErrorAction SilentlyContinue)) {
  Write-Host "$([math]::Max($fail, 1)) FAILED (Compare-ProfileBaseline is not in $Source - nothing to drive)"
  exit 1
}

function Base([hashtable]$Share, [array]$Repos) {
  [pscustomobject]@{
    sharing = @($Share.GetEnumerator() | ForEach-Object { [pscustomobject]@{ workspace = $_.Key; repos = @($_.Value); n = @($_.Value).Count } })
    repos   = @($Repos)
  }
}
function Rep([string]$Repo, [string]$Ws, [double]$P90, [int]$ShareN = 1, [int]$Depth = 0) {
  [pscustomobject]@{ repo = $Repo; workspace = $Ws; shareN = $ShareN; landDepth = $Depth; holderMin = 0; p50Min = 0; p90Min = $P90; slots = 0; stale = 0; gateSec = $null }
}

# ---- no change = no finding (the green direction) ---------------------------------------------------
$same = Base @{ 'codai' = @('codai', 'dashy') } @((Rep 'codai' 'codai' 0 2), (Rep 'dashy' 'codai' 0 2))
Check 'an unchanged baseline reports nothing' (@(Compare-ProfileBaseline $same $same 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $same $same 5) -join ' | ')"

# ---- sharing grew = a finding (a repo was added to a workspace that already served others) ----------
$grew = Base @{ 'codai' = @('codai', 'dashy', 'freimi') } @((Rep 'codai' 'codai' 0 3), (Rep 'dashy' 'codai' 0 3), (Rep 'freimi' 'codai' 0 3))
$f = @(Compare-ProfileBaseline $same $grew 5)
Check 'sharing growing is a finding' ($f.Count -ge 1) "got $(@($f).Count)"
Check 'the sharing finding names the workspace and the counts' (($f -join ' ') -match "codai' 2 -> 3") "got $($f -join ' | ')"

# ---- a SPLIT is an improvement, never a regression --------------------------------------------------
$split = Base @{ 'codai' = @('codai', 'dashy') } @((Rep 'codai' 'codai' 0 1), (Rep 'dashy' 'dashy' 0 1))
Check 'sharing FALLING is not a finding (the whole point of the split)' (@(Compare-ProfileBaseline $same $split 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $same $split 5) -join ' | ')"

# ---- p90 at/over the floor = a finding, below it = not ----------------------------------------------
$slow = Base @{ 'brivio' = @('brivio') } @((Rep 'brivio' 'brivio' 13.8 1))
Check 'p90 over the floor is a finding' (@(Compare-ProfileBaseline $same $slow 5).Count -ge 1) 'expected a finding'
Check 'the p90 finding names the repo and the value' ((@(Compare-ProfileBaseline $same $slow 5) -join ' ') -match 'p90 13.8 m >= 5 m on land:brivio') "got $(@(Compare-ProfileBaseline $same $slow 5) -join ' | ')"
$border = Base @{ 'x' = @('x') } @((Rep 'x' 'x' 5 1))
$justUnder = Base @{ 'x' = @('x') } @((Rep 'x' 'x' 4.9 1))
# These three are about the FLOOR, so both sides must describe the SAME workspaces - comparing against
# $same (a different set of workspaces) would add a sharing finding and make the assertion prove nothing.
$prevX = Base @{ 'x' = @('x') } @((Rep 'x' 'x' 0 1))
$prevB = Base @{ 'brivio' = @('brivio') } @((Rep 'brivio' 'brivio' 0 1))
Check 'p90 exactly at the floor is a finding (>=, not >)' (@(Compare-ProfileBaseline $prevX $border 5).Count -ge 1) "got $(@(Compare-ProfileBaseline $prevX $border 5) -join ' | ')"
Check 'p90 just under the floor is not a finding' (@(Compare-ProfileBaseline $prevX $justUnder 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $prevX $justUnder 5) -join ' | ')"
Check 'the floor is honoured when raised' (@(Compare-ProfileBaseline $prevB $slow 20).Count -eq 0) 'a higher floor must clear a 13.8 m p90'

# ---- THE PROPERTY THAT PROTECTS THE GATE: depth alone is never a finding ----------------------------
# A gate run queues its own land; if depth decided the verdict the gate would be red every time.
$deep = Base @{ 'codai' = @('codai') } @((Rep 'codai' 'codai' 0 1 9))
Check 'a deep queue with a fast historical p90 is NOT a regression (the gate must not fail on its own land)' (@(Compare-ProfileBaseline $same $deep 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $same $deep 5) -join ' | ')"

# ---- an unknown workspace in the new baseline is a new share, not a crash ---------------------------
$newWs = Base @{ 'brand-new' = @('brand-new') } @((Rep 'brand-new' 'brand-new' 0 1))
Check 'a workspace absent from the previous baseline counts as 0 -> 1' (@(Compare-ProfileBaseline $same $newWs 5).Count -ge 1) 'expected a finding'

# ---- wiring: the script really has the -Check switch and really calls the verdict -------------------
$txt = [IO.File]::ReadAllText($Source)
Check 'the script declares a -Check switch' ($txt -match '(?m)^\s*\[switch\]\$Check\b') 'no [switch]$Check in the param block'
Check 'the script compares two baselines through Compare-ProfileBaseline' ($txt -match '(?m)^\s*\$findings = @\(Compare-ProfileBaseline ') 'the -Check block does not call the shared verdict'
Check 'the script exits 1 on a regression' ($txt -match '(?s)-Check.*?exit 1') 'no exit 1 path in the -Check block'
Check 'the script sets a nonzero exit for the gate' ($txt -match '\$CheckP90Min') 'the floor override is not wired'

# ---- the LAND ETA line: both readers must parse the line `agentq status` really prints ----------------
# 2026-12-28 (ticket 0, ADR 0038 D9): agentq.ps1's Show-Status prints "hold p50 5.5m / p90 12.9m (n=40, 3d)",
# but the profiler and the doctor's land-wait check both expected "p50 5.5 / p90" (no unit). Neither ever
# matched: the profiler read a land queue of 11 as depth 0, its -Check p90 floor could not fire, and the
# doctor always reported "0 repo(s) report a land queue". Both guards failed OPEN. So the line is rendered
# HERE by the producer's own code (the loop over $landEta.Keys, extracted by AST), and each reader's parser
# must return the same answers from it.
$binDir = Split-Path -Parent $Source
$aqSrc = Join-Path $binDir 'agentq.ps1'
$docSrc = Join-Path $binDir 'agentq-doctor.ps1'
$aqAst = [System.Management.Automation.Language.Parser]::ParseFile($aqSrc, [ref]$tok, [ref]$errs)
$producer = @($aqAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] -and $n.Condition.Extent.Text -match '\$landEta\.Keys' }, $true))
Check 'agentq.ps1 has exactly one LAND ETA producer loop' ($producer.Count -eq 1) "found $($producer.Count) in $aqSrc"
function Get-LandEtaLine($Hist, [int]$Waiting) {
  if ($producer.Count -ne 1) { return '' }
  # the producer loop's free variables: $landEta, $rows and the Now helper
  $sb = [scriptblock]::Create("param(`$landEta, `$rows)`nfunction Now { [DateTime]::UtcNow }`n" + $producer[0].Extent.Text)
  $qrows = @(@(if ($Waiting -gt 0) { 1..$Waiting | ForEach-Object { [pscustomobject]@{ resource = 'land:codai'; role = "wait#$_" } } }) + @([pscustomobject]@{ resource = 'land:codai'; role = 'HOLD' }))
  (@(& $sb @{ 'land:codai' = $Hist } $qrows) | Where-Object { "$_" -match 'LAND ETA' } | Select-Object -First 1) -as [string]
}
$fixtures = @(
  @{ name = 'history + holder'; line = (Get-LandEtaLine ([pscustomobject]@{ p50 = 330; p90 = 774; n = 40; lastAcq = [DateTime]::UtcNow.AddMinutes(-3) }) 11)
    want = [pscustomobject]@{ repo = 'codai'; depth = 12; waiting = 11; holderMin = 3; p50Min = 5.5; p90Min = 12.9 } }
  @{ name = 'no history'; line = (Get-LandEtaLine $null 2)
    want = [pscustomobject]@{ repo = 'codai'; depth = 3; waiting = 2; holderMin = $null; p50Min = $null; p90Min = $null } }
  @{ name = 'history, no grant time'; line = (Get-LandEtaLine ([pscustomobject]@{ p50 = 90; p90 = 3600; n = 5; lastAcq = $null }) 0)
    want = [pscustomobject]@{ repo = 'codai'; depth = 1; waiting = 0; holderMin = $null; p50Min = 1.5; p90Min = 60 } }
)
foreach ($fx in $fixtures) { Check "the producer renders a LAND ETA line ($($fx.name))" ([bool]$fx.line) 'no line rendered' }
function Format-Eta($e) { if ($null -eq $e) { return '<null>' }; 'repo={0} depth={1} waiting={2} holder={3} p50={4} p90={5}' -f $e.repo, $e.depth, $e.waiting, $e.holderMin, $e.p50Min, $e.p90Min }
foreach ($reader in @(@{ name = 'agentq-profile'; src = $Source }, @{ name = 'agentq-doctor'; src = $docSrc })) {
  $rAst = [System.Management.Automation.Language.Parser]::ParseFile($reader.src, [ref]$tok, [ref]$errs)
  # the bug itself, independent of how a fix is shaped: the reader's LAND ETA regex vs the real line
  $lits = @($rAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -match 'LAND ETA land:' }, $true))
  Check "$($reader.name) has exactly one LAND ETA pattern" ($lits.Count -eq 1) "found $($lits.Count)"
  foreach ($lit in $lits) { Check "$($reader.name)'s LAND ETA pattern matches the line agentq prints" ([regex]::IsMatch("$($fixtures[0].line)", $lit.Value)) "pattern $($lit.Value) vs '$($fixtures[0].line)'" }
  $pf = @($rAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertFrom-LandEtaLine' }, $true))
  Check "$($reader.name) defines ConvertFrom-LandEtaLine once" ($pf.Count -eq 1) "found $($pf.Count)"
  if ($pf.Count -ne 1) { continue }
  Check "$($reader.name)'s LAND ETA pattern lives in its parser" ($lits.Count -eq 1 -and $lits[0].Extent.StartOffset -gt $pf[0].Extent.StartOffset -and $lits[0].Extent.EndOffset -lt $pf[0].Extent.EndOffset) 'a pattern outside ConvertFrom-LandEtaLine can drift on its own'
  $parse = [scriptblock]::Create($pf[0].Extent.Text + "`nConvertFrom-LandEtaLine `$args[0]")
  foreach ($fx in $fixtures) {
    $got = & $parse $fx.line
    Check "$($reader.name) reads the $($fx.name) line" ((Format-Eta $got) -eq (Format-Eta $fx.want)) "got $(Format-Eta $got), want $(Format-Eta $fx.want) from '$($fx.line)'"
  }
  Check "$($reader.name) returns nothing for a line that is not a LAND ETA line" ($null -eq (& $parse '== QUEUES: idle')) 'a non-ETA line must not read as a queue'
  Check "$($reader.name) reads the status lines through ConvertFrom-LandEtaLine" ([IO.File]::ReadAllText($reader.src) -match 'ConvertFrom-LandEtaLine \$l\b') 'the status loop does not call the pinned parser'
}

if ($fail) { Write-Host "$fail FAILED"; exit 1 }
Write-Host 'ALL PASS'
exit 0
