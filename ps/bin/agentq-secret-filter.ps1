# agentq secret filter - ONE rule for every tool that snapshots a working tree INCLUDING untracked files and sends it
# off the machine (SECURITY P0, 2026-12-28, coordinator 2b67e1b5; found by WS10).
#
# Incident: Backup-Slot snapshotted a codai slot with `git add -A` on a temp index - every untracked file .gitignore does
# not cover - and pushed it to origin as refs/backup/wt/codai/task-5/<ts>. One such file was root.env.local.bak (a copy of
# the live .env.local: database URLs with passwords, a Sentry token, Stripe secrets, auth secrets). refs/backup/* is
# outside every scheduled scan. The same untracked-inclusive snapshot also feeds git-autosync's park/snapshot pushes,
# wip-snapshot.ps1, git-wip-snapshot.ps1, worktree.ps1's legacy backup and agentq-cloud's delta patch (GCS + the VM).
#
# The contract, applied by each of those writers (dot-source this file next to the tool):
#   1. Remove-AqSecretShapedFromIndex drops every NEWLY ADDED path whose file name looks like a secret from the
#      writer's TEMP index before the tree is written. Tracked files are untouched (they are in history already).
#   2. A writer that later resets or removes the working tree first copies those files to the HELD dir
#      (Copy-AqHeldSecrets: outside every repo and outside ~/.codai, which agentq-sync mirrors) - the filter never
#      destroys work, it only keeps the file on this machine.
#   3. Before anything leaves the machine, Invoke-AqGitleaks scans exactly what would leave (the commits a push would
#      send, or the patch file an upload would send). A finding keeps it LOCAL; gitleaks that cannot run is a finding:
#      fail closed. Never relax this to "push anyway" - a guard that fails open is worse than none.
# Names only, everywhere: no secret VALUE is ever printed, journalled or returned (gitleaks runs with --redact and only
# rule ids and file names are read back).

# File names (not paths) that look like a secret: .env* (also .envrc and encrypted .env*.enc stores - the held copy keeps
# them), *.env.*, *env*.bak, *.pem, *.key, SSH private keys id_rsa/id_dsa/id_ecdsa/id_ed25519 (narrowed from id_*, so a
# source file such as id_helpers.ts is not dropped), *credentials*.json, *service-account*.json, *.p12, *.pfx.
$script:AqSecretNameRe = '(?i)^\.env|\.env\.|env[^/\\]*\.bak$|\.pem$|\.key$|^id_(rsa|dsa|ecdsa|ed25519)|credentials[^/\\]*\.json$|service-account[^/\\]*\.json$|\.p12$|\.pfx$'
$script:AqGitleaksCache = $null
# The external git, resolved ONCE as an application: a host script may define a function named Git - wip-snapshot.ps1
# does, and PowerShell names are case-insensitive - which would otherwise shadow `git` inside these functions and fail
# every snapshot it takes.
$script:AqGitExe = 'git'
$aqGitCmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($aqGitCmd) { $script:AqGitExe = $aqGitCmd.Source }

function Test-AqSecretShapedPath([string]$path) {
  if (-not "$path") { return $false }
  $leaf = ("$path" -split '[\\/]')[-1]
  [bool]($leaf -match $script:AqSecretNameRe)
}

# Paths ADDED in the index GIT_INDEX_FILE points at (the caller's temp index), relative to $base. NUL-separated and
# unquoted, so a non-ASCII or space-carrying name round-trips. THROWS when git cannot list them: a filter that cannot
# see the added files must stop the snapshot, never let it through.
function Get-AqAddedPaths([string]$repoPath, [string]$base) {
  $prevEnc = $null
  try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { $prevEnc = $null }
  try {
    $raw = @(& $script:AqGitExe -c core.quotePath=false -C $repoPath diff --cached --name-only --no-renames --diff-filter=A -z $base 2>$null)
    if ($LASTEXITCODE) { throw "secret filter: could not list the added paths of $repoPath against $base (git exit $LASTEXITCODE) - nothing snapshotted" }
  } finally { if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } } }
  @((($raw -join "`n") -split "`0") | ForEach-Object { "$_".Trim("`n") } | Where-Object { $_ })
}

# Drops every newly added secret-shaped path from the temp index the caller has set in GIT_INDEX_FILE and returns them.
# THROWS if a path cannot be dropped (the tree would still carry it).
function Remove-AqSecretShapedFromIndex([string]$repoPath, [string]$base) {
  if (-not $env:GIT_INDEX_FILE) { throw 'secret filter: Remove-AqSecretShapedFromIndex runs only on a TEMP index (GIT_INDEX_FILE is not set) - refusing to touch the real index' }
  $hit = @(Get-AqAddedPaths $repoPath $base | Where-Object { Test-AqSecretShapedPath $_ })
  foreach ($p in $hit) {
    & $script:AqGitExe --literal-pathspecs -C $repoPath rm -q --cached -- $p 2>$null | Out-Null
    if ($LASTEXITCODE) { throw "secret filter: could not drop '$p' from the temp index of $repoPath - nothing snapshotted" }
  }
  $hit
}

function Get-AqHeldSecretsRoot {
  if ($env:AGENTQ_HELD_SECRETS) { return $env:AGENTQ_HELD_SECRETS }
  Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'agentq\held-secrets'
}

# One line in the agentq coord journal, for the writers with no journal of their own (wip-snapshot.ps1,
# git-wip-snapshot.ps1, worktree.ps1): the same file, shape (ISO-8601 UTC ts, session, event) and mutex as agentq.ps1's
# Write-Journal. Names only. Best effort: a journal failure never changes what the writer already decided.
function Write-AqSecretJournal([hashtable]$e) {
  try {
    if (-not $e.ContainsKey('ts')) { $e.ts = [DateTime]::UtcNow.ToString('o') }
    if (-not $e.ContainsKey('session')) { $e.session = 'secret-filter' }
    $root = if ($env:AGENTQ_SYSTEM_HOME) { $env:AGENTQ_SYSTEM_HOME } elseif ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path (Join-Path $HOME '.codai') 'coord' }
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $line = ($e | ConvertTo-Json -Compress -Depth 6)
    $m = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
    try {
      try { [void]$m.WaitOne(5000) } catch [Threading.AbandonedMutexException] { }
      [IO.File]::AppendAllText((Join-Path $root 'journal.jsonl'), $line + "`n", [Text.UTF8Encoding]::new($false))
    } finally { try { $m.ReleaseMutex() } catch { }; $m.Dispose() }
  } catch { }
}

# Copies $paths (relative to $repoPath) to <held root>\<repo>\<slot>\<relative path>, verified by hash. A file already
# held with the same bytes is not copied again; different bytes go beside it with a UTC stamp. Returns the held file
# paths. THROWS on any copy that cannot be verified - the caller must then keep the working tree as it is.
function Copy-AqHeldSecrets([string]$repoPath, [string]$repoName, [string]$slot, [string[]]$paths) {
  $root = Get-AqHeldSecretsRoot
  $safe = { param([string]$s) ("$s" -replace '[<>:"|?*\\/]', '_').Trim() }
  $dir = Join-Path (Join-Path $root (& $safe $repoName)) (& $safe $slot)
  $held = @()
  foreach ($p in @($paths | Where-Object { $_ })) {
    $src = Join-Path $repoPath $p
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { continue }
    $dst = Join-Path $dir ($p -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path $dst -Parent) | Out-Null
    $h = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    if (Test-Path -LiteralPath $dst -PathType Leaf) {
      if ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -eq $h) { $held += $dst; continue }
      $dst = "$dst.$([DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'))"
    }
    Copy-Item -LiteralPath $src -Destination $dst -Force
    if (-not (Test-Path -LiteralPath $dst -PathType Leaf) -or (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -ne $h) {
      throw "secret filter: the held copy of '$p' does not verify ($dst) - the working tree is kept as it is"
    }
    $held += $dst
  }
  $held
}

# The gitleaks binary this process can actually start. The WinGet Links entry is a symlink that an app-hosted process
# cannot traverse (os error 448, measured 2026-12-28), so the real package binary is tried before PATH.
# AGENTQ_GITLEAKS=<path> pins one; AGENTQ_GITLEAKS=none means unavailable (tests).
function Find-AqGitleaks {
  if ($env:AGENTQ_GITLEAKS -eq 'none') { return $null }
  # One probe per process and per AGENTQ_GITLEAKS value (a writer may scan many slots in one run).
  $key = "$env:AGENTQ_GITLEAKS"
  if ($script:AqGitleaksCache -and $script:AqGitleaksCache.key -eq $key) { return $script:AqGitleaksCache.exe }
  $cands = @()
  if ($env:AGENTQ_GITLEAKS) { $cands += $env:AGENTQ_GITLEAKS }
  $pk = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\WinGet\Packages'
  if (Test-Path -LiteralPath $pk) { $cands += @(Get-ChildItem -LiteralPath $pk -Directory -Filter 'Gitleaks.Gitleaks*' -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'gitleaks.exe' }) }
  $cmd = Get-Command gitleaks -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd) { $cands += $cmd.Source }
  foreach ($c in $cands) {
    try {
      if (-not (Test-Path -LiteralPath $c -PathType Leaf)) { continue }
      $v = @(& $c version 2>$null)
      if (-not $LASTEXITCODE -and "$($v | Select-Object -First 1)" -match '\d+\.\d+') { $script:AqGitleaksCache = @{ key = $key; exe = $c }; return $c }
    } catch { }
  }
  $null
}

# Scans what would leave the machine: -LogOpts '<tip> --not --remotes=origin' (the commits a push would send) in
# -RepoPath, or one -File (a patch). ok=$true only on gitleaks exit 0. Findings, a gitleaks error and gitleaks being
# unavailable are all ok=$false (fail closed). Returns rule ids and file names, never a secret value.
# --diff-merges=first-parent is always passed in git mode: gitleaks reads `git log -p`, which prints NO diff for a merge
# commit, so a two-parent snapshot (git-wip-snapshot's HEAD + previous snapshot) scanned CLEAN with a token planted in it
# (measured 2026-12-28, gitleaks 8.30.1: findings=0 without it, 1 with it) - a guard that failed open.
function Invoke-AqGitleaks {
  param([string]$RepoPath, [string]$LogOpts, [string]$File)
  $r = [ordered]@{ ok = $false; findings = -1; rules = @(); files = @(); why = '' }
  $exe = Find-AqGitleaks
  if (-not $exe) { $r.why = 'gitleaks is not available in this process (fail closed: kept on this machine)'; return [pscustomobject]$r }
  $rep = Join-Path ([IO.Path]::GetTempPath()) ("aq-gl-" + [guid]::NewGuid().ToString('N') + '.json')
  try {
    $a = if ($File) { @('dir', $File) } else { @('git', $RepoPath, "--log-opts=--diff-merges=first-parent $LogOpts") }
    $a += @('--no-banner', '--redact', '--exit-code', '1', '--report-format', 'json', '--report-path', $rep, '--log-level', 'error')
    $out = @(& $exe @a 2>&1 | ForEach-Object { "$_" })
    $rc = $LASTEXITCODE
    if ($rc -eq 0) { $r.ok = $true; $r.findings = 0; return [pscustomobject]$r }
    if ($rc -eq 1 -and (Test-Path -LiteralPath $rep)) {
      $j = @(Get-Content -LiteralPath $rep -Raw | ConvertFrom-Json)
      $r.findings = $j.Count
      $r.rules = @($j | ForEach-Object { "$($_.RuleID)" } | Where-Object { $_ } | Sort-Object -Unique)
      $r.files = @($j | ForEach-Object { "$($_.File)" } | Where-Object { $_ } | Sort-Object -Unique)
      $r.why = "gitleaks: $($j.Count) finding(s) (rules: $(@($r.rules | Select-Object -First 5) -join ', ')) in: $(@($r.files | Select-Object -First 5) -join ', ')"
      return [pscustomobject]$r
    }
    $last = @($out | Where-Object { $_ -match '\S' } | Select-Object -Last 1)
    $r.why = "gitleaks exited $rc (fail closed: kept on this machine)$(if ($last) { ": $(("$last").Substring(0, [math]::Min(160, "$last".Length)))" })"
    [pscustomobject]$r
  } catch {
    $r.why = "gitleaks could not run (fail closed: kept on this machine): $($_.Exception.Message)"
    [pscustomobject]$r
  } finally { Remove-Item -LiteralPath $rep -Force -ErrorAction SilentlyContinue }
}
