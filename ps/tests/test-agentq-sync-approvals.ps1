#requires -Version 7
# Hermetic suite for the `approvals` array agentq-sync sends (remote-approval ADR, slice 1). A temporary
# AGENTQ_HOME holds one approval request of every kind, `-Once -DryRun` dumps the payload (AGENTQ_SYNC_DUMP)
# and the array is checked against the field names of the gateway's approvalSchema. Nothing is sent: the
# sync URL points at a loopback listener this suite owns, which must never see a connection. Ends with a
# mutation control: the same checks run against copies of the script with one filter removed, and must fail.
param([string]$Bin)
$ErrorActionPreference = 'Stop'
if (-not $Bin) { $Bin = Join-Path (Split-Path $PSScriptRoot) 'bin' }
$sync = Join-Path $Bin 'agentq-sync.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aq-sync-appr-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:AGENTQ_SYNC_STATE = Join-Path $tmp 'sync-state.json'
$env:AGENTQ_SYNC_DUMP = Join-Path $tmp 'sync-body.json'
$env:AGENTQ_CONFIG = Join-Path $tmp 'cfg.json'
$env:AGENTQ_NOTIFY = 'off'
Remove-Item Env:AGENTQ_GIT_AUTOSYNC -ErrorAction SilentlyContinue
$utf8 = [Text.UTF8Encoding]::new($false)
# daemon collection off: the default list would run the REAL git-autosync -Doctor
[IO.File]::WriteAllText($env:AGENTQ_CONFIG, '{"autosync":{"daemons":[]}}', $utf8)
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$env:AGENTQ_SYNC_URL = "http://127.0.0.1:$(([Net.IPEndPoint]$listener.LocalEndpoint).Port)"
$script:fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail"; $script:fail++ } }
function Iso([datetime]$d) { $d.ToUniversalTime().ToString('o') }
function Put([string]$name, $obj) { [IO.File]::WriteAllText((Join-Path $dir $name), ($obj | ConvertTo-Json -Depth 4), $utf8) }
function SameInstant($a, $b) { try { [DateTimeOffset]::Parse("$a", [cultureinfo]::InvariantCulture) -eq [DateTimeOffset]::Parse("$b", [cultureinfo]::InvariantCulture) } catch { $false } }
function IsInt($x) { $x -is [int] -or $x -is [long] }

# One request of every kind, in the shape agentq-approve.ps1 writes. Times are relative to now.
$dir = Join-Path $env:AGENTQ_HOME 'approvals'
New-Item -ItemType Directory -Force $dir | Out-Null
$now = [DateTime]::UtcNow
$asked = Iso $now.AddMinutes(-5)
$until = Iso $now.AddMinutes(55)
# pending edit request: the one that must be sent
Put 'p-edit.json' ([ordered]@{ id = 'p-edit'; at = $asked; scope = @('ps/hooks/**', 'AGENTS.md'); purpose = 'guard text'; hours = 2; session = 'term-1'; host = 'BOX'; repo = 'agentq'; expires_at = $until })
# pending edit request with one glob and a fractional lifetime (the gateway wants an integer)
Put 'p-half.json' ([ordered]@{ id = 'p-half'; at = $asked; scope = @('docs/**'); purpose = 'half an hour'; hours = 0.5; session = 'term-2'; host = 'BOX'; repo = 'codai'; expires_at = $until })
# decided: denied, and approved
Put 'd-den.json' ([ordered]@{ id = 'd-den'; at = $asked; scope = @('.github/**'); purpose = 'ci'; hours = 2; session = 'term-3'; host = 'BOX'; repo = 'axiom'; expires_at = $until })
Put 'd-den.verdict.json' ([ordered]@{ verdict = 'denied'; at = (Iso $now.AddMinutes(-1)); by = 'owner'; ticket_exit = -1; mint_ms = 0 })
Put 'a-ok.json' ([ordered]@{ id = 'a-ok'; at = $asked; scope = @('rules/**'); purpose = 'rule'; hours = 2; session = 'term-4'; host = 'BOX'; repo = 'codai'; expires_at = $until })
Put 'a-ok.verdict.json' ([ordered]@{ verdict = 'approved'; at = (Iso $now.AddMinutes(-1)); by = 'owner'; ticket_exit = 0; mint_ms = 900 })
# unanswered and expired
Put 'x-old.json' ([ordered]@{ id = 'x-old'; at = (Iso $now.AddHours(-3)); scope = @('src/**'); purpose = 'missed'; hours = 2; session = 'term-5'; host = 'BOX'; repo = 'codai'; expires_at = (Iso $now.AddHours(-2)) })
# pending command-ticket requests: one exact command, one wider pattern
Put 'c-cmd.json' ([ordered]@{ id = 'c-cmd'; at = $asked; scope = @(); purpose = 'dead branch'; hours = 1; session = 'term-6'; host = 'BOX'; repo = 'codai'; expires_at = $until; kind = 'command'; match = @('(?-i)\Agit\ push\ origin\ --delete\ old\z'); wider = $false; command = 'git push origin --delete old' })
Put 'c-wide.json' ([ordered]@{ id = 'c-wide'; at = $asked; scope = @(); purpose = 'cleanup'; hours = 3; session = 'term-7'; host = 'BOX'; repo = 'codai'; expires_at = $until; kind = 'command'; match = @('gsutil rm gs://tmp-.*'); wider = $true })
# not requests: junk, a half-written tmp, the guard's refused-command record in its sub-directory
[IO.File]::WriteAllText((Join-Path $dir 'junk.json'), 'not json {')
[IO.File]::WriteAllText((Join-Path $dir 'half.json.tmp'), '{')
New-Item -ItemType Directory -Force (Join-Path $dir 'refused') | Out-Null
[IO.File]::WriteAllText((Join-Path $dir 'refused\0123456789ab.json'), '{"id":"0123456789ab","cmd":"git push origin --delete old","why":"x"}', $utf8)

function Get-DirState { (Get-ChildItem -LiteralPath $dir -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.FullName)|$((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join "`n" }

function Invoke-Sync([string]$script) {
  Remove-Item -LiteralPath $env:AGENTQ_SYNC_DUMP -ErrorAction SilentlyContinue
  $o = @(& pwsh -NoProfile -File $script -Once -DryRun 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
  $raw = if (Test-Path -LiteralPath $env:AGENTQ_SYNC_DUMP) { Get-Content -LiteralPath $env:AGENTQ_SYNC_DUMP -Raw } else { '' }
  $body = if ($raw) { $raw | ConvertFrom-Json -DateKind String } else { $null }
  @{ code = $code; out = ($o -join "`n"); raw = $raw; body = $body }
}

# Every check as name -> bool, so the same list judges the real script and each mutated copy.
$fields = 'requestId,session,host,repo,purpose,scope,hours,requestedAt,expiresAt'
function Get-Verdicts($r) {
  $b = $r.body
  $ap = @(if ($b -and $b.PSObject.Properties['approvals']) { $b.approvals })
  $ids = @($ap | ForEach-Object { "$($_.requestId)" })
  $e = $ap | Where-Object { "$($_.requestId)" -ceq 'p-edit' } | Select-Object -First 1
  $h = $ap | Where-Object { "$($_.requestId)" -ceq 'p-half' } | Select-Object -First 1
  $v = [ordered]@{}
  $v['the dry-run exits 0'] = ($r.code -eq 0)
  $v['the summary line counts the approvals'] = ($r.out -match 'approvals=2\b')
  $v['the payload holds approvals as a JSON array'] = ($r.raw -match '"approvals"\s*:\s*\[')
  $v['a pending edit request is in the payload'] = ($ids -contains 'p-edit')
  $v['its fields are exactly the gateway names, in order'] = ($null -ne $e -and (@($e.PSObject.Properties.Name) -join ',') -ceq $fields)
  $v['session, host, repo and purpose are mapped'] = ($null -ne $e -and $e.session -ceq 'term-1' -and $e.host -ceq 'BOX' -and $e.repo -ceq 'agentq' -and $e.purpose -ceq 'guard text')
  $v['scope is the array of globs'] = ($null -ne $e -and $e.scope -is [array] -and (@($e.scope) -join '|') -ceq 'ps/hooks/**|AGENTS.md')
  $v['a one-glob scope stays an array'] = ($null -ne $h -and $h.scope -is [array] -and @($h.scope).Count -eq 1 -and $h.scope[0] -ceq 'docs/**')
  $v['hours is an integer (0.5 h is sent as 1)'] = ($null -ne $e -and $null -ne $h -and (IsInt $e.hours) -and $e.hours -eq 2 -and (IsInt $h.hours) -and $h.hours -eq 1)
  $v['requestedAt / expiresAt are the instants of at / expires_at, ISO UTC'] = ($null -ne $e -and (SameInstant $e.requestedAt $asked) -and (SameInstant $e.expiresAt $until) -and "$($e.requestedAt)" -match '^\d{4}-\d{2}-\d{2}T[\d:.]+Z$' -and "$($e.expiresAt)" -match '^\d{4}-\d{2}-\d{2}T[\d:.]+Z$' -and "$($e.requestedAt)".Length -le 40)
  $v['a request with a denied verdict is not sent'] = ($ids -notcontains 'd-den')
  $v['a request with an approved verdict is not sent'] = ($ids -notcontains 'a-ok')
  $v['an expired request is not sent'] = ($ids -notcontains 'x-old')
  $v['a command-ticket request is not sent'] = ($ids -notcontains 'c-cmd')
  $v['a wider command-ticket request is not sent'] = ($ids -notcontains 'c-wide')
  $v['nothing else is sent (junk, a .tmp, the refused records)'] = ($ids.Count -eq 2)
  $v
}

# 1 the real script
$before = Get-DirState
$r = Invoke-Sync $sync
$v = Get-Verdicts $r
$detail = "`n$($r.out)`napprovals: $(ConvertTo-Json -InputObject @(if ($r.body) { $r.body.approvals }) -Depth 4 -Compress)"
foreach ($k in @($v.Keys)) { Check "1 $k" ([bool]$v[$k]) $detail }
Check '1 the sync leaves the approvals directory untouched' ((Get-DirState) -ceq $before)

# 2 mutation control: one filter removed per copy; the checks that guard it must go red
$src = [IO.File]::ReadAllText($sync)
$mutDir = Join-Path $tmp 'mut'
New-Item -ItemType Directory -Force $mutDir | Out-Null
$mutations = @(
  @{ name = 'the verdict filter removed (decided requests are sent)'; find = 'if (Test-Path -LiteralPath (Join-Path $dir "$id.verdict.json")) { continue }'; caught = @('a request with a denied verdict is not sent', 'a request with an approved verdict is not sent') }
  @{ name = 'the expiry filter removed'; find = 'if ($now -ge $expires) { continue }'; caught = @('an expired request is not sent') }
  @{ name = 'the command-ticket filter removed'; find = 'if ("$(& $get ''kind'')" -ceq ''command'') { continue }'; caught = @('a command-ticket request is not sent', 'a wider command-ticket request is not sent') }
)
$i = 0
foreach ($m in $mutations) {
  $i++
  $hits = [regex]::Matches($src, [regex]::Escape($m.find)).Count
  Check "2 mutation $i applies to exactly one line: $($m.name)" ($hits -eq 1) "found $hits time(s)"
  if ($hits -ne 1) { continue }
  $copy = Join-Path $mutDir "agentq-sync-m$i.ps1"
  [IO.File]::WriteAllText($copy, $src.Replace($m.find, ''), $utf8)
  $mr = Invoke-Sync $copy
  $mv = Get-Verdicts $mr
  $red = @($mv.Keys | Where-Object { -not $mv[$_] })
  Check "2 mutation $i is caught: $($m.name)" ($mr.code -eq 0 -and @($m.caught | Where-Object { $red -notcontains $_ }).Count -eq 0) "exit $($mr.code); red: $($red -join '; ')`n$($mr.out)"
}

# 3 nothing went over the network in any of the runs above
Check '3 nothing was sent: the loopback listener behind AGENTQ_SYNC_URL saw no connection' (-not $listener.Pending())
$listener.Stop()

cmd /c rmdir /s /q "`"$tmp`"" 2>$null
if ($script:fail) { Write-Host "$($script:fail) FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
