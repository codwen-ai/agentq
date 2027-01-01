# Report cloud queue entries no runner ever claimed.
#
#   pwsh -NoProfile -File ps/bin/cloud-queue-report.ps1 [-Bucket gs://...] [-MinAge 30] [-Json]
#   pwsh -NoProfile -File ps/bin/cloud-queue-report.ps1 [-PlacementWindowHours 24] [-PlacementWarnMin 3]
#
# WHY: the runner DELETES a spec the instant it claims it, so any entry still in `ws/<ws>/queue/` after
# minutes is a job no workspace took. Until 2026-12-03 that state was invisible - the client had already
# printed a job id, and job 20261126-081241-fda408 left nothing else at all, which is indistinguishable
# from a job that never existed. The client now MARKS such a spec `abandonedAt` when it gives up (the
# runner then retires it without running it), but a client killed with the terminal, or a spec an older
# client left behind, is never marked - so the queue itself has to be looked at.
#
# An unmarked entry older than -MinAge is a finding: either the client is still waiting (check its own
# log) or it died without marking. A MARKED entry older than -MinAge means no runner has been up since:
# worth knowing, because it is a job that will never run.
#
# Only the entry's AGE and its marker are judged; the classification is a pure function so
# ps/tests/test-cloud-queue-report.ps1 can drive it without a bucket.
#
# 2027-01-01: the report ALSO summarises the journal's `placement` rows - cloud-eligible heavy work
# that ran LOCALLY while one of the repo's lanes was live - and exits 1 for that too, so the daily run
# is one signal for both "an entry nobody claimed" and "work that should have used a lane". The -Json
# output is now an object { queue, placement } (it was a bare array of queue findings).

[CmdletBinding()]
param(
  [string]$Bucket = 'gs://dragos-devcloud-devcloud-jobs',
  [int]$MinAge = 30,
  [switch]$Json,
  [switch]$SelfTest,  # run the pure classifiers against their fixtures and exit
  [int]$PlacementWindowHours = 24,
  [int]$PlacementWarnMin = 3
)

$ErrorActionPreference = 'Stop'

function Get-QueueFinding([string]$Name, [string]$SpecJson, [datetime]$Now, [int]$MinAgeMin) {
  <#
    One queue entry -> a finding, or $null when there is nothing to report. Pure: the caller supplies the
    object name, the spec body and "now", so a test never needs GCS or a clock.
    An entry with no age in its name (a foreign object in the prefix) is reported as unreadable rather
    than silently skipped - it still occupies the queue.
  #>
  $id = [IO.Path]::GetFileNameWithoutExtension($Name)
  $m = [regex]::Match($id, '^(\d{8})-(\d{6})-([0-9a-f]{6})$')
  if (-not $m.Success) { return [pscustomobject]@{ Id = $id; AgeMin = $null; State = 'unreadable'; Why = 'the object name is not a job id' } }
  # Built field by field, as UTC: `ParseExact` with a $null format provider threw here, which made the
  # function return nothing and silently turned every case into "not a finding" (measured: the age-window
  # case PASSED for the wrong reason while the real ones failed).
  $d = $m.Groups[1].Value; $t = $m.Groups[2].Value
  $stamp = [datetime]::new([int]$d.Substring(0, 4), [int]$d.Substring(4, 2), [int]$d.Substring(6, 2),
    [int]$t.Substring(0, 2), [int]$t.Substring(2, 2), [int]$t.Substring(4, 2), [System.DateTimeKind]::Utc)
  $ageMin = [math]::Round(($Now.ToUniversalTime() - $stamp).TotalMinutes, 1)
  if ($ageMin -lt $MinAgeMin) { return $null }
  $marked = $false
  if ("$SpecJson".Trim()) { try { $marked = [bool]((ConvertFrom-Json $SpecJson).abandonedAt) } catch { $marked = $false } }
  [pscustomobject]@{ Id = $id; AgeMin = $ageMin; State = $(if ($marked) { 'abandoned-but-unretired' } else { 'unclaimed' })
    Why = $(if ($marked) { 'the client marked it; no runner has been up since to retire it' } else { 'no runner claimed it - the client may still be waiting, or it died without marking' }) }
}

function Get-PlacementCounts([string[]]$Lines, [datetime]$Now, [int]$WindowHours, [string[]]$Kinds) {
  <#
    Journal `placement` rows -> the local-vs-cloud split. Pure: the lines, "now" and the eligible
    kinds are parameters, so the test suite drives it with fixtures. A row counts only when it is
    INSIDE the window, its resource kind is eligible, and the reason is not one that stays local BY
    CONSTRUCTION (Windows-only / Windows path - the pool is Linux). A broken line is skipped, never
    fatal: the caller reads a raw tail slice that can start mid-line.
  #>
  $cut = $Now.ToUniversalTime().AddHours(-$WindowHours)
  $cloud = 0; $local = 0; $byRepo = [ordered]@{}
  foreach ($ln in @($Lines)) {
    if ("$ln" -notmatch '"event":"placement"') { continue }
    $d = $null
    try { $d = ConvertFrom-Json "$ln" } catch { continue }
    $where = "$($d.where)"
    if ($where -eq 'cloud') { $cloud++; continue }
    if ($where -ne 'local') { continue }
    $ts = $null
    try { $ts = [datetime]::Parse("$($d.ts)").ToUniversalTime() } catch { $ts = $null }
    if ($null -eq $ts -or $ts -lt $cut) { continue }
    $kind = ("$($d.resource)" -split ':')[0]
    if ($kind -notin @($Kinds)) { continue }
    $reason = "$($d.reason)"
    if ($reason -match 'windows-only|Windows path') { continue }
    $local++
    $r = "$($d.repo)"; if (-not $r) { $r = '(no repo)' }
    if (-not $byRepo.Contains($r)) { $byRepo[$r] = @{ N = 0; Reasons = [ordered]@{} } }
    $byRepo[$r].N++
    $rk = if ($reason) { $reason } else { '(unstated)' }
    $byRepo[$r].Reasons[$rk] = [int]$byRepo[$r].Reasons[$rk] + 1
  }
  [pscustomobject]@{ Cloud = $cloud; Local = $local; ByRepo = $byRepo }
}
function Get-PlacementWarnings($Counts, $RepoLanes, $LiveWs, [int]$WarnMin) {
  <#
    Over-floor repos with a lane LIVE right now -> one finding each. Pure: RepoLanes (repo -> its
    member workspace names, from cloudWorkspaces) and LiveWs (ws -> $true, from the heartbeat
    listing) are parameters. An ASLEEP lane is not a warning - an idle workspace suspends itself
    by design, and a gate wakes it in ~60 s when the work is routed there.
  #>
  $out = @()
  if (-not $Counts -or -not $Counts.ByRepo) { return $out }
  foreach ($r in @($Counts.ByRepo.Keys)) {
    $info = $Counts.ByRepo[$r]
    if ([int]$info.N -lt $WarnMin) { continue }
    $lanes = @()
    if ($RepoLanes -and $RepoLanes.Contains($r)) { $lanes = @($RepoLanes[$r] | Where-Object { $_ }) }
    $live = @($lanes | Where-Object { $LiveWs -and $LiveWs.ContainsKey("$_") })
    if (-not $live.Count) { continue }
    $rtxt = @($info.Reasons.Keys | Sort-Object { -[int]$info.Reasons[$_] } | ForEach-Object { "$([int]$info.Reasons[$_])x $_" }) -join '; '
    $out += [pscustomobject]@{ Repo = $r; N = [int]$info.N; Reasons = $rtxt; Live = @($live) }
  }
  $out
}

if ($SelfTest) {
  # The classifier's own contract, checked without touching the network (mirrored by the test suite).
  $now = [datetime]::Parse('2026-12-03T12:00:00Z')
  $fail = 0
  $f = Get-QueueFinding 'ws/linear-a/queue/20261203-112227-b2fa34.json' '{ "id": "x" }' $now 30
  if (-not $f -or $f.State -ne 'unclaimed') { Write-Host 'FAIL unmarked => unclaimed'; $fail++ } else { Write-Host 'PASS unmarked => unclaimed' }
  $f = Get-QueueFinding 'ws/linear-a/queue/20261203-112227-b2fa34.json' '{ "abandonedAt": "2026-12-03T11:30:00Z" }' $now 30
  if (-not $f -or $f.State -ne 'abandoned-but-unretired') { Write-Host 'FAIL marked => abandoned'; $fail++ } else { Write-Host 'PASS marked => abandoned' }
  $f = Get-QueueFinding 'ws/linear-a/queue/20261203-115900-abcdef.json' '{}' $now 30
  if ($f) { Write-Host 'FAIL a young entry is not a finding'; $fail++ } else { Write-Host 'PASS a young entry is not a finding' }
  $f = Get-QueueFinding 'ws/linear-a/queue/not-a-job-id.json' '{}' $now 30
  if (-not $f -or $f.State -ne 'unreadable') { Write-Host 'FAIL a foreign object is reported'; $fail++ } else { Write-Host 'PASS a foreign object is reported' }
  # placement classifier (2027-01-01): cloud counted; local counted with the Windows-path rows, the
  # non-eligible kinds and the out-of-window rows excluded; warn only over the floor WITH a live lane.
  $pnow = [datetime]::Parse('2027-01-01T12:00:00Z')
  $plines = @(
    '{"event":"placement","where":"cloud","repo":"alpha","resource":"build:alpha","ts":"2027-01-01T11:00:00Z"}',
    '{"event":"placement","where":"local","repo":"alpha","resource":"build:alpha","reason":"-Where local","ts":"2027-01-01T11:10:00Z"}',
    '{"event":"placement","where":"local","repo":"alpha","resource":"build:alpha","reason":"-Where local","ts":"2027-01-01T11:20:00Z"}',
    '{"event":"placement","where":"local","repo":"alpha","resource":"build:alpha","reason":"-Where local","ts":"2027-01-01T11:30:00Z"}',
    '{"event":"placement","where":"local","repo":"alpha","resource":"verify:alpha","reason":"command names a Windows path/executable, stays local","ts":"2027-01-01T11:40:00Z"}',
    '{"event":"placement","where":"local","repo":"alpha","resource":"commit:alpha","reason":"-Where local","ts":"2027-01-01T11:50:00Z"}',
    '{"event":"placement","where":"local","repo":"beta","resource":"build:beta","reason":"AGENTQ_WHERE=local","ts":"2026-12-30T11:00:00Z"}',
    '{"event":"placement","broken'
  )
  $pc = Get-PlacementCounts $plines $pnow 24 @('build','verify')
  if ($pc.Cloud -ne 1) { Write-Host "FAIL placement: cloud rows counted (got $($pc.Cloud))"; $fail++ } else { Write-Host 'PASS placement: cloud rows counted' }
  if ($pc.Local -ne 3) { Write-Host "FAIL placement: local rows, Windows-path/non-eligible/old excluded (got $($pc.Local))"; $fail++ } else { Write-Host 'PASS placement: local rows, Windows-path/non-eligible/old excluded' }
  $pw = Get-PlacementWarnings $pc @{ alpha = @('w1') } @{ w1 = $true } 3
  if (@($pw).Count -ne 1 -or $pw[0].Repo -ne 'alpha' -or $pw[0].N -ne 3) { Write-Host 'FAIL placement: over-floor repo with a live lane warns once'; $fail++ } else { Write-Host 'PASS placement: over-floor repo with a live lane warns once' }
  if (@(Get-PlacementWarnings $pc @{ alpha = @('w1') } @{} 3).Count -ne 0) { Write-Host 'FAIL placement: an asleep lane is not a warning'; $fail++ } else { Write-Host 'PASS placement: an asleep lane is not a warning' }
  if ($fail) { Write-Host "$fail FAILED"; exit 1 }
  Write-Host 'ALL OK'; exit 0
}

$gcloud = (Get-Command gcloud -ErrorAction SilentlyContinue).Source
if (-not $gcloud) { [Console]::Error.WriteLine('cloud-queue-report: gcloud not found on PATH'); exit 2 }

$now = [DateTime]::UtcNow
$entries = @()
foreach ($ws in @(& $gcloud storage ls "$Bucket/ws/" 2>$null)) {
  $name = "$ws".Trim().TrimEnd('/')
  if (-not $name) { continue }
  foreach ($o in @(& $gcloud storage ls "$name/queue/" 2>$null)) {
    $obj = "$o".Trim()
    if (-not $obj) { continue }
    $body = ''
    try { $body = ("$(& $gcloud storage cat $obj 2>$null)" -join "`n") } catch { $body = '' }
    $f = Get-QueueFinding $obj $body $now $MinAge
    if ($f) { $entries += $f }
  }
}

# ---- placement (2027-01-01): work that ran LOCAL while a lane was live ----------------------------
# The journal is the only place `placement` rows exist. A bounded tail (12 MB ~ more than a day at the
# current rate) is read instead of the whole file; the classifier above is pure and unit-driven.
$kinds = @('build', 'verify')
$placement = $null
try {
  $root = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
  $lines = @()
  $jlPath = Join-Path $root 'journal.jsonl'
  if ([IO.File]::Exists($jlPath)) {
    $fs = [IO.File]::Open($jlPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
      $start = [math]::Max(0, $fs.Length - 12582912)
      $null = $fs.Seek($start, [IO.SeekOrigin]::Begin)
      $buf = New-Object byte[] ([int]($fs.Length - $start))
      $read = $fs.Read($buf, 0, $buf.Length)
      $lines = @(([Text.Encoding]::UTF8.GetString($buf, 0, $read)) -split "`n")
      if ($start -gt 0 -and $lines.Count -gt 1) { $lines = @($lines[1..($lines.Count - 1)]) }
    } finally { $fs.Dispose() }
  }
  $repoLanes = @{}
  $cfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $HOME '.copilot\bin\agentq-config.json' }
  if (Test-Path -LiteralPath $cfgPath) {
    try {
      $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json -AsHashtable
      if ($cfg.ContainsKey('cloudWorkspaces') -and $cfg['cloudWorkspaces']) {
        foreach ($e in $cfg['cloudWorkspaces'].GetEnumerator()) {
          $v = $e.Value
          $repoLanes["$($e.Key)"] = @(if ($v -is [string]) { $v } else { @($v) })
        }
      }
      if ($cfg.ContainsKey('cloudEligibleResources') -and $cfg['cloudEligibleResources']) { $kinds = @($cfg['cloudEligibleResources'] | ForEach-Object { "$_" }) }
    } catch { }
  }
  $liveWs = @{}
  try {
    foreach ($ln in @(& $gcloud storage ls -l "$Bucket/ws/*/heartbeat" 2>$null)) {
      if ("$ln" -match '^\s*\d+\s+(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z)\s+gs://[^/\s]+/ws/([^/\s]+)/heartbeat\s*$') {
        $at = $null; try { $at = [datetime]::Parse($Matches[1]).ToUniversalTime() } catch { $at = $null }
        if ($at -and ($now - $at).TotalSeconds -lt 240) { $liveWs[$Matches[2]] = $true }
      }
    }
  } catch { }
  $counts = Get-PlacementCounts $lines $now $PlacementWindowHours $kinds
  $warns = @(Get-PlacementWarnings $counts $repoLanes $liveWs $PlacementWarnMin)
  $placement = [pscustomobject]@{ WindowHours = $PlacementWindowHours; Kinds = @($kinds); Cloud = $counts.Cloud; Local = $counts.Local
    Warn = @($warns | ForEach-Object { [pscustomobject]@{ Repo = $_.Repo; N = $_.N; Reasons = $_.Reasons; Live = @($_.Live) } }) }
} catch { $placement = $null }
$warnN = if ($placement) { @($placement.Warn).Count } else { 0 }

if ($Json) { [pscustomobject]@{ queue = @($entries); placement = $placement } | ConvertTo-Json -Depth 6 } else {
  if (-not $entries.Count) { Write-Output "cloud queue: nothing older than $MinAge min in $Bucket" }
  else {
    Write-Output "cloud queue: $($entries.Count) entr(y/ies) older than $MinAge min in $Bucket"
    $entries | Sort-Object -Property @{Expression={$_.AgeMin}} -Descending |
      ForEach-Object { Write-Output ("  {0,-26} age {1,8} min  {2,-26} {3}" -f $_.Id, $_.AgeMin, $_.State, $_.Why) }
  }
  if ($placement) {
    Write-Output ("placement (last {0} h, kinds {1}): {2} cloud + {3} local explicit row(s)" -f $placement.WindowHours, (@($placement.Kinds) -join '/'), $placement.Cloud, $placement.Local)
    foreach ($w in $placement.Warn) {
      Write-Output ("  {0,-26} {1,3} cloud-eligible local run(s) while lane(s) {2} live - {3}" -f $w.Repo, $w.N, (@($w.Live) -join '+'), $w.Reasons)
    }
  }
}
exit $(if ($entries.Count -or $warnN) { 1 } else { 0 })
