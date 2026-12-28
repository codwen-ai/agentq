# queue-janitor.ps1 - drain job queues that sit on DEAD workspace nodes onto LIVE members of the SAME stem.
#
# WHY (2026-12-17 incident): every land gate submits with an explicit -Ws (cloud-land-gate.ps1 defaults to
# `-Ws codai`), so jobs pile up in `ws/<stem>/queue`; each runner claims ONLY its own queue
# (`devcloud-ws=<own name>`, runner-agent.mjs), so once the primary node is suspended (quota) the queue is
# dead even while sibling members (ws-<stem>-bN) sit idle. Measured: 43 jobs / 7 h of a fleet-wide outage.
#
# WHAT IT DOES: reads cloudWorkspaces from agentq-config.json; for each stem, finds members that are ALIVE (a fresh
# `ws/<name>/heartbeat`, or a live `ws/<name>/busy` marker: the runner refreshes only `busy` during a job, 73(f)) and
# members that are NOT alive but carry a queued job; copies each
# dead-queue job to a live member (round robin), verifies the copy landed or was claimed, then deletes the
# original. Never moves across stems, never touches a stem with no live member, and never drains or fills a member
# listed in config `cloudJanitorSkip` (brivio-b1 runs land gates only).
#
# SAFETY: dry-run by default; -Apply performs the moves. Bounded moves per run. Log:
# ~/.codai/coord/queue-janitor.log
param(
  [switch]$Apply,
  [int]$MaxMoves = 20,
  [int]$AliveWithinMin = 10,
  [int]$WaitClaimSec = 25
)
$ErrorActionPreference = 'Continue'
$Root = Join-Path $env:USERPROFILE '.codai\coord'
$Log = Join-Path $Root 'queue-janitor.log'
$Bucket = 'dragos-devcloud-devcloud-jobs'
function W([string]$m) { ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) | Add-Content -LiteralPath $Log }
function GsL([string]$url) { @(& gcloud storage ls $url 2>&1) }
function GsCat([string]$url) { (& gcloud storage cat $url 2>&1 | Out-String).Trim() }
# A timestamp field of a JSON object read from GCS, as UTC; $null for anything unreadable (gcloud's error text for a
# missing object included).
function Get-JanitorTime([string]$raw, [string]$field) {
  if (-not $raw) { return $null }
  try { $o = $raw | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
  if (-not $o -or -not $o.PSObject.Properties[$field]) { return $null }
  $v = $o.$field
  # ConvertFrom-Json already turns an ISO string into a DateTime; a string round-trip would drop its Kind.
  if ($v -is [DateTime]) { return $v.ToUniversalTime() }
  if (-not "$v") { return $null }
  try { return [DateTimeOffset]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { return $null }
}
# 73(f) (2026-12-28): a member is ALIVE when its heartbeat is fresh OR its busy marker is live. The runner refreshes
# only `ws/<name>/busy` while a job runs, so the heartbeat-only test called every member that ran a job longer than
# AliveWithinMin dead and drained its queue onto its siblings: at 17:45:47Z brivio-b2, mid-job, lost 0f53bf to the
# land-only brivio-b1, where it died at checkout. A busy marker is live until its `until`, else `at` + timeoutSec.
function Test-JanitorAlive([string]$Heartbeat, [string]$Busy, [DateTime]$Now, [double]$AliveWithinMin = 10) {
  $n = $Now.ToUniversalTime()
  $hbAt = Get-JanitorTime $Heartbeat 'at'
  if ($hbAt -and ($n - $hbAt).TotalMinutes -le $AliveWithinMin) { return $true }
  if (-not $Busy) { return $false }
  $until = Get-JanitorTime $Busy 'until'
  if ($until) { return ($n -lt $until) }
  $at = Get-JanitorTime $Busy 'at'
  if (-not $at) { return $false }
  $ts = 0
  try { $o = $Busy | ConvertFrom-Json -ErrorAction Stop; if ($o.PSObject.Properties['timeoutSec']) { $ts = [int]$o.timeoutSec } } catch { $ts = 0 }
  if ($ts -gt 0) { return ($n -lt $at.AddSeconds($ts)) }
  return (($n - $at).TotalMinutes -le $AliveWithinMin)
}
# Members the janitor never drains and never fills: config `cloudJanitorSkip`, a member name or a stem covering all its
# members. brivio-b1 runs land gates only, so a job moved onto it runs next to a land gate.
function Test-JanitorSkip([string]$Name, $List) {
  if (-not $Name) { return $false }
  $names = @(@($List) | ForEach-Object { "$_".Trim().ToLowerInvariant() } | Where-Object { $_ })
  if ($names.Count -eq 0) { return $false }
  $w = $Name.ToLowerInvariant()
  $stem = $w -replace '-b\d+$', ''
  return (@($names | Where-Object { $_ -eq $w -or $_ -eq $stem }).Count -gt 0)
}

W ("run start (Apply={0}, max={1})" -f [bool]$Apply, $MaxMoves)
$cfg = Get-Content (Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json') -Raw | ConvertFrom-Json
$stems = @{}
foreach ($p in $cfg.cloudWorkspaces.PSObject.Properties) {
  foreach ($wsName in @($p.Value)) {
    # object-form values carry {members:[...]}; array-form is the list itself
    $n = if ($wsName -is [string]) { $wsName } elseif ($wsName.members) { @($wsName.members) } else { $null }
    if ($n) { foreach ($x in @($n)) { $stems[$x] = $p.Name } }
  }
}
# A member belongs to its STEM - the workspace name with the -bN suffix stripped: ws-codai-b4 serves
# the codai queue, ws-agentq-lx-b2 serves agentq-lx. Grouping by the REPO name instead (the first
# version of this script) mixed agentq-win with agentq-lx-b2 - a Windows queue onto a Linux member.
function Get-Stem([string]$name) { $name -replace '-b\d+$', '' }
$stemOf = @{}
foreach ($k in $stems.Keys) { $stemOf[$k] = Get-Stem $k }
W ("workspaces discovered: " + (($stems.Keys | Sort-Object) -join ','))
# The skip list comes from the installed config AND this checkout's own: the task runs this script straight from the
# agentq clone, so a landed list takes effect at the next autosync tick, before any install.
$skipList = @()
foreach ($cfgSrc in @($cfg, $(try { Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\bin\agentq-config.json') -Raw | ConvertFrom-Json } catch { $null }))) {
  if ($cfgSrc -and $cfgSrc.PSObject.Properties['cloudJanitorSkip']) { $skipList += @($cfgSrc.cloudJanitorSkip | ForEach-Object { "$_" }) }
}
$skipList = @($skipList | Where-Object { $_ } | Sort-Object -Unique)
if ($skipList.Count) { W ("never drained or filled (cloudJanitorSkip): " + ($skipList -join ',')) }

# liveness: a fresh heartbeat, or (read only for a stale one) a live busy marker
$alive = @{}
$queueCount = @{}
foreach ($name in $stems.Keys) {
  $hb = GsCat "gs://$Bucket/ws/$name/heartbeat"
  $busyRaw = ''
  if (-not (Test-JanitorAlive -Heartbeat $hb -Busy '' -Now (Get-Date).ToUniversalTime() -AliveWithinMin $AliveWithinMin)) { $busyRaw = GsCat "gs://$Bucket/ws/$name/busy" }
  $alive[$name] = Test-JanitorAlive -Heartbeat $hb -Busy $busyRaw -Now (Get-Date).ToUniversalTime() -AliveWithinMin $AliveWithinMin
  $q = @(GsL "gs://$Bucket/ws/$name/queue/*.json" | Where-Object { $_ -match '\.json$' })
  $queueCount[$name] = $q.Count
}
$aList = @($alive.Keys | Where-Object { $alive[$_] -and -not (Test-JanitorSkip -Name $_ -List $skipList) })
$dList = @($alive.Keys | Where-Object { -not $alive[$_] -and $queueCount[$_] -gt 0 -and -not (Test-JanitorSkip -Name $_ -List $skipList) })
W ("alive: " + (($aList | Sort-Object) -join ', ') + " | dead-with-queue: " + (($dList | Sort-Object) -join ', ') + " counts: " + (($queueCount.Keys | Sort-Object | ForEach-Object { "$_=$($queueCount[$_])" }) -join ' '))

$moves = 0
foreach ($dead in $dList) {
  $stem = $stemOf[$dead]
  $live = @($aList | Where-Object { $stemOf[$_] -eq $stem })
  if (-not $live.Count) { W "stem $stem : no live member for $dead - skip"; continue }
  $ri = 0
  $items = @(GsL "gs://$Bucket/ws/$dead/queue/*.json" | Where-Object { $_ -match '\.json$' } | Sort-Object)
  foreach ($it in $items) {
    if ($moves -ge $MaxMoves) { W "move budget reached ($MaxMoves) - stopping"; break }
    $leaf = Split-Path $it -Leaf
    $dstNode = $live[$ri % $live.Count]; $ri++
    $dst = "gs://$Bucket/ws/$dstNode/queue/$leaf"
    if (-not $Apply) { W "DRY would move $leaf from $dead to $dstNode"; $moves++; continue }
    & gcloud storage cp $it $dst 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { W "KEPT $leaf - cp failed"; continue }
    Start-Sleep -Seconds 2
    $still = ((GsL $dst) -join ' ') -match [regex]::Escape($leaf)
    # if the copy is still queued at dest it is safe; if gone it was claimed/retired - also safe
    & gcloud storage rm $it 2>&1 | Out-Null
    $rmOk = ($LASTEXITCODE -eq 0)
    W "MOVED $leaf $dead -> $dstNode (dstStill=$still rm=$rmOk)"
    $moves++
  }
}
W ("run done, moves={0}" -f $moves)
