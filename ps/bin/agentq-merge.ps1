# agentq merge (2026-12-30, owner ask): record a REAL two-parent merge of <ref> into the branch of a leased slot.
# `agentq commit` cannot write a second parent and `agentq land` rebases/picks. The verb never runs `git merge` and
# never commits working-tree changes: the tree is `git merge-tree --write-tree`'s (clean), or HEAD's own tree once
# every path the other side changed is verified as already integrated (reconciled). Dot-sourced by the `merge` arm.

# Reads $res/$repo of Invoke-Merge (dynamic scope). `exit` still runs the caller's finally, which drops the ticket.
function Stop-Merge([int]$mgCode, [string]$mgWhy, [string[]]$mgDetail = @()) {
  [Console]::Error.WriteLine("agentq merge: REFUSED - $mgWhy Nothing was created.")
  foreach ($mgLine in $mgDetail) { [Console]::Error.WriteLine("  $mgLine") }
  if ($repo) { Write-Journal @{ event = 'merge-refused'; resource = $res; exit = $mgCode; reason = $mgWhy.Substring(0, [math]::Min(400, $mgWhy.Length)); repo = $repo.Name } }
  exit $mgCode
}

# path -> "<mode> <object id>" of every file in a tree. Ordinal keys: a PowerShell hashtable folds a.txt and A.txt.
function Get-MergeBlobMap([string]$mgTreeish) {
  $mgMap = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $mgOut = (@(& git ls-tree -r -z $mgTreeish) -join "`n")
  if ($LASTEXITCODE -ne 0) { throw "agentq merge: git ls-tree $mgTreeish failed ($LASTEXITCODE)" }
  foreach ($mgEntry in $mgOut.Split([char]0)) {
    if (-not $mgEntry) { continue }
    $mgTab = $mgEntry.IndexOf("`t")
    $mgMeta = @($mgEntry.Substring(0, [math]::Max(0, $mgTab)) -split ' ')
    if ($mgTab -lt 1 -or $mgMeta.Count -lt 3) { throw "agentq merge: unreadable git ls-tree entry in $mgTreeish" }
    $mgMap[$mgEntry.Substring($mgTab + 1)] = "$($mgMeta[0]) $($mgMeta[2])"
  }
  $mgMap
}

function Invoke-Merge {
  $mgUsage = 'agentq merge -Ref <ref> -Purpose "why" [-Message "merge: ..."] [-Reconciled a,b] [-NoPush]'
  $mgHex = '^[0-9a-f]{40,64}$'
  $repo = Get-RepoInfo $Repo
  Assert-ExpectedRepo $repo
  $res = if ($repo) { "commit:$($repo.Name)" } else { 'commit' }
  if (-not $repo) { Stop-Merge 2 'this is not inside a git work tree.' }
  if (-not $Ref) { Stop-Merge 2 "-Ref <ref> is required ($mgUsage)." }
  if ("$Ref".StartsWith('-')) { Stop-Merge 2 "-Ref '$Ref' is not a ref name." }
  if (-not $Purpose) { Stop-Merge 2 "-Purpose is required ($mgUsage)." }
  Assert-SlotWriter $repo.Top 'merge'
  Assert-SharedCloneWriteAllowed $repo 'merge'
  Assert-NotMarked $res
  $mgNamed = @($Reconciled | ForEach-Object { "$_" -split ',' } | ForEach-Object { ($_.Trim() -replace '\\', '/') -replace '^\./', '' } | Where-Object { $_ } | Select-Object -Unique)
  $t = New-Ticket $res $Purpose "merge $Ref" $repo.Top
  Write-Journal @{ event = 'queued'; resource = $res; ticket = $t.id; purpose = $Purpose; ref = $Ref; repo = $repo.Name }
  $script:PushTicket = $null; $script:PushDone = $false
  $tPush = $null; $sha = ''; $mgOk = $false
  $mgEnc = [Console]::OutputEncoding
  try {
    Wait-Turn $t $TimeoutMin $null
    Set-LaneHolderPriority
    $env:AGENTQ_HELD = (@($env:AGENTQ_HELD, $res) | Where-Object { $_ }) -join ','
    $env:AGENTQ_PURPOSE = $Purpose; $env:AGENTQ_SESSION = $Session
    # git prints paths as UTF-8; without this a non-ASCII path never equals the -Reconciled value the caller typed.
    try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
    Push-Location $repo.Top
    try {
      # 1. refusals: every one leaves the repository exactly as it was.
      $mgHead = "$(& git rev-parse --verify -q 'HEAD^{commit}' 2>$null)".Trim()
      if ($LASTEXITCODE -ne 0 -or $mgHead -notmatch $mgHex) { Stop-Merge 2 'HEAD does not resolve to a commit (an empty repository has nothing to merge into).' }
      $mgRef = "$(& git rev-parse --verify -q "$Ref^{commit}" 2>$null)".Trim()
      if ($LASTEXITCODE -ne 0 -or $mgRef -notmatch $mgHex) { Stop-Merge 2 "-Ref '$Ref' does not resolve to a commit." }
      $branch = "$(& git symbolic-ref -q --short HEAD 2>$null)".Trim()
      if ($LASTEXITCODE -ne 0 -or -not $branch) { Stop-Merge 2 'HEAD is detached: a merge is recorded on a branch, so check one out first.' }
      foreach ($mgOp in 'MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply') {
        $mgOpPath = "$(& git rev-parse --git-path $mgOp 2>$null)".Trim()
        if (-not $mgOpPath) { Stop-Merge 2 "git could not say where $mgOp lives, so an operation in progress cannot be ruled out." }
        if (Test-Path -LiteralPath $mgOpPath) { Stop-Merge 2 "a merge, rebase or cherry-pick is in progress ($mgOp exists): finish or abort it first." }
      }
      & git diff --cached --quiet 2>$null
      if ($LASTEXITCODE -ne 0) {
        $mgStaged = @(& git diff --cached --name-only 2>$null | Select-Object -First 5)
        Stop-Merge 2 "something is staged ($($mgStaged -join ', ')): commit it with agentq commit, or unstage it, first."
      }
      & git diff --quiet 2>$null
      if ($LASTEXITCODE -ne 0) {
        $mgDirty = @(& git diff --name-only 2>$null | Select-Object -First 5)
        Stop-Merge 2 "the work tree has modified tracked files ($($mgDirty -join ', ')): this verb never commits working-tree changes, so commit them with agentq commit first."
      }
      $mgShortHead = "$(& git rev-parse --short $mgHead)".Trim(); $mgShortRef = "$(& git rev-parse --short $mgRef)".Trim()
      # 2. already merged
      & git merge-base --is-ancestor $mgRef $mgHead 2>$null
      $mgAnc = $LASTEXITCODE
      if ($mgAnc -eq 0) {
        Write-Output "already merged: $Ref ($mgShortRef) is an ancestor of HEAD ($mgShortHead) - nothing created"
        Write-Journal @{ event = 'merge-noop'; resource = $res; ref = $Ref; head = $mgShortHead; purpose = $Purpose; repo = $repo.Name }
        $mgOk = $true
        exit 0
      }
      if ($mgAnc -ne 1) { throw "agentq merge: git merge-base --is-ancestor failed ($mgAnc) - nothing created" }
      # 3. the merge, computed without touching the index or the work tree
      $mgRaw = (@(& git merge-tree --write-tree --no-messages --name-only -z $mgHead $mgRef 2>$null) -join "`n")
      $mgMt = $LASTEXITCODE
      if ($mgMt -ne 0 -and $mgMt -ne 1) { throw "agentq merge: git merge-tree --write-tree failed ($mgMt): unrelated histories, or a git older than 2.38 - nothing created" }
      $mgParts = @($mgRaw.Split([char]0))
      $mgTree = "$($mgParts[0])".Trim()
      if ($mgTree -notmatch $mgHex) { throw 'agentq merge: git merge-tree printed no tree id - nothing created' }
      $mgConf = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      foreach ($mgPath in @($mgParts | Select-Object -Skip 1)) { if ("$mgPath".Trim()) { [void]$mgConf.Add("$mgPath") } }
      if ($mgMt -eq 1 -and $mgConf.Count -eq 0) { throw 'agentq merge: git merge-tree reported a conflict and named no path - nothing created' }
      $mgBase = "$(& git merge-base $mgHead $mgRef 2>$null)".Trim()
      if ($LASTEXITCODE -ne 0 -or $mgBase -notmatch $mgHex) { throw "agentq merge: HEAD and $Ref have no merge base - nothing created" }
      $mgChanged = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $mgDiff = (@(& git diff --name-only --no-renames -z $mgBase $mgRef) -join "`n")
      if ($LASTEXITCODE -ne 0) { throw "agentq merge: git diff $mgBase $mgRef failed ($LASTEXITCODE) - nothing created" }
      foreach ($mgPath in $mgDiff.Split([char]0)) { if ($mgPath) { [void]$mgChanged.Add($mgPath) } }
      $mgStray = @($mgNamed | Where-Object { -not $mgChanged.Contains("$_") })
      if ($mgStray.Count -gt 0) { Stop-Merge 2 "-Reconciled names path(s) that $Ref did not change since the merge base (a typo would hide here): $($mgStray -join ', ')." }
      $mgHeadTree = "$(& git rev-parse "$mgHead^{tree}")".Trim()
      if ($mgHeadTree -notmatch $mgHex) { throw 'agentq merge: HEAD has no readable tree - nothing created' }
      $mgRecon = @()
      if ($mgMt -eq 0) {
        $mgMode = 'clean'; $mgNewTree = $mgTree
        if ($mgNamed.Count -gt 0) { Write-Output 'agentq merge: the merge is clean, so -Reconciled was not needed and is not recorded' }
      } else {
        # 4. reconciled: the caller says HEAD already holds the integrated content. Verify it path by path.
        $mgMode = 'reconciled'; $mgNewTree = $mgHeadTree; $mgRecon = @($mgNamed)
        $mgAtHead = Get-MergeBlobMap $mgHead; $mgAtRef = Get-MergeBlobMap $mgRef; $mgAtMerge = Get-MergeBlobMap $mgTree
        $mgNamedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($mgPath in $mgNamed) { [void]$mgNamedSet.Add("$mgPath") }
        $mgCheck = [Collections.Generic.HashSet[string]]::new($mgChanged, [StringComparer]::Ordinal)
        foreach ($mgPath in $mgConf) { [void]$mgCheck.Add($mgPath) }
        $mgBad = [Collections.Generic.List[string]]::new()
        foreach ($mgPath in $mgCheck) {
          $mgH = if ($mgAtHead.ContainsKey($mgPath)) { $mgAtHead[$mgPath] } else { '' }
          $mgR = if ($mgAtRef.ContainsKey($mgPath)) { $mgAtRef[$mgPath] } else { '' }
          $mgM = if ($mgAtMerge.ContainsKey($mgPath)) { $mgAtMerge[$mgPath] } else { '' }
          if ($mgH -ceq $mgR) { continue }
          if (-not $mgConf.Contains($mgPath) -and $mgH -ceq $mgM) { continue }
          if ($mgNamedSet.Contains($mgPath)) { continue }
          $mgBad.Add($(if ($mgConf.Contains($mgPath)) { "$mgPath (conflict)" } else { "$mgPath (HEAD has neither $Ref's version nor the merged one)" }))
        }
        if ($mgBad.Count -gt 0) {
          $mgBad.Sort([StringComparer]::Ordinal)
          Stop-Merge 5 "the merge of $Ref conflicts, and $($mgBad.Count) path(s) it changed are not integrated in HEAD (not identical to $Ref, not the clean merge result, not named in -Reconciled). Integrate them, commit with agentq commit, then name the hand-resolved ones: -Reconciled a,b." @($mgBad)
        }
      }
      # 5. the commit object, then the move: work tree first (fails closed), ref last (compare-and-swap).
      $mgMsg = if ($Message) { $Message } else { "merge: $Ref into $branch" }
      $mgBody = "$mgMsg`n`nAgent-Session: $Session`nAgent-Purpose: $Purpose"
      foreach ($mgPath in $mgRecon) { $mgBody += "`nReconciled: $mgPath" }
      $tmp = [IO.Path]::GetTempFileName()
      [IO.File]::WriteAllText($tmp, "$mgBody`n", [Text.UTF8Encoding]::new($false))
      $mgNew = "$(& git commit-tree $mgNewTree -p $mgHead -p $mgRef -F $tmp)".Trim()
      $mgCc = $LASTEXITCODE; Remove-Item $tmp -Force
      if ($mgCc -ne 0 -or $mgNew -notmatch $mgHex) { throw "agentq merge: git commit-tree failed ($mgCc) - nothing moved" }
      $mgMoves = ($mgNewTree -cne $mgHeadTree)
      if ($mgMoves) {
        $mgRt = @(& git read-tree -u -m $mgHead $mgNew 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -ne 0) {
          $mgRt | Select-Object -Last 15 | ForEach-Object { [Console]::Error.WriteLine($_) }
          throw 'agentq merge: the work tree could not take the merge result (git read-tree -u -m refused it: an untracked file in the way?) - nothing moved'
        }
      }
      & git update-ref -m "agentq merge: $Ref" "refs/heads/$branch" $mgNew $mgHead
      if ($LASTEXITCODE -ne 0) {
        if ($mgMoves) { & git read-tree -u -m $mgNew $mgHead *> $null }
        throw "agentq merge: refs/heads/$branch is no longer at $mgShortHead (compare-and-swap failed) - nothing recorded"
      }
      $mgNow = "$(& git rev-parse --verify -q HEAD 2>$null)".Trim()
      if ($mgNow -cne $mgNew) { throw "agentq merge: HEAD reads back as '$mgNow', not the merge commit $mgNew" }
      $sha = "$(& git rev-parse --short $mgNew)".Trim()
      $mgOk = $true
      # 6. report + journal
      Write-Journal @{ event = 'merge'; resource = $res; sha = $sha; parents = @($mgHead, $mgRef); ref = $Ref; branch = $branch; mode = $mgMode; reconciled = @($mgRecon); purpose = $Purpose; message = $mgMsg; repo = $repo.Name }
      Write-Output "merged $sha (parents $mgShortHead $mgShortRef; mode $mgMode; $(@($mgRecon).Count) path(s) reconciled)"
    } finally {
      Pop-Location
      try { [Console]::OutputEncoding = $mgEnc } catch { }
    }
    Drop-Ticket $t
    $mgOrigin = $false
    Push-Location $repo.Top
    try { $mgOrigin = (@(& git remote) -contains 'origin') } finally { Pop-Location }
    if (-not $NoPush -and -not $mgOrigin) {
      [Console]::Error.WriteLine("agentq: no 'origin' remote in $($repo.Top) - merge commit $sha stays LOCAL (nothing pushed)")
    }
    if (-not $NoPush -and $mgOrigin) { Invoke-PushPhase $repo $res $sha }
  } catch {
    $mgErr = "$($_.Exception.Message)"
    Write-Journal @{ event = $(if ($sha) { 'push-failed' } else { 'merge-failed' }); resource = $res; purpose = $Purpose; ref = $Ref; reason = $mgErr.Substring(0, [math]::Min(400, $mgErr.Length)); repo = $repo.Name }
    throw
  } finally {
    $tPush = $script:PushTicket
    if ($t) { Complete-TicketRun $t $(if ($mgOk) { 'ok' } else { 'fail' }) }
    if ($tPush) { Complete-TicketRun $tPush $(if ($script:PushDone) { 'ok' } else { 'fail' }) }
    Drop-Ticket $t; Drop-Ticket $tPush
  }
}
