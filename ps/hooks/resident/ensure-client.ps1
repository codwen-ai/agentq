# Keeps the compiled hook clients (hookc.exe, hookc-post.exe) built from the hookc4.c beside them.
#   pwsh -NoProfile -File ensure-client.ps1 [-Dir <resident dir>] [-Gcc <path to gcc.exe>]
#
# Why (2027-01-01). install.ps1 copies hookc4.c, but the clients are build products and are not in its map, so a
# changed source reached ~\.copilot\hooks\resident\ as text while the harness kept running the old build: on this
# machine from 12-05 to 01-01, which kept 12-25's "an infrastructure error fails open" from ever running (a broken
# guard path still exited 3, which the app runtime reads as a deny). Nothing reported it; build-client.ps1 -Check
# found it by hand.
#
# How. hookc.src-sha256 records the hash of the source the clients were built from. When it matches hookc4.c there
# is nothing to do (one hash, no compile). Otherwise the source is compiled with build-client.ps1's flags, which are
# byte-reproducible, and every client that exists and differs is replaced. A running client cannot be overwritten
# but can be renamed, so the old file moves aside as <name>.old-<pid>.exe and is deleted once nothing runs it (this
# run, or a later one). Only existing clients are replaced: this never installs a client the machine did not have.
# Without gcc the clients are left alone and one WARNING line says they are stale. Never fails its caller: exit 0.
[CmdletBinding()]
param([string]$Dir = '', [string]$Gcc = $null)
$ErrorActionPreference = 'Stop'
if (-not $Dir) { $Dir = $PSScriptRoot }
$src = Join-Path $Dir 'hookc4.c'
$stamp = Join-Path $Dir 'hookc.src-sha256'
$names = @('hookc.exe', 'hookc-post.exe')
try {
  if (-not (Test-Path -LiteralPath $src)) { exit 0 }
  $clients = @($names | ForEach-Object { Join-Path $Dir $_ } | Where-Object { Test-Path -LiteralPath $_ })
  if (-not $clients.Count) { exit 0 }
  # Leftovers of an earlier swap whose client has finished since. One still running stays for the next run.
  Get-ChildItem -LiteralPath $Dir -Filter 'hookc*.old-*.exe' -File -ErrorAction SilentlyContinue |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
  $srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
  $built = if (Test-Path -LiteralPath $stamp) { ([IO.File]::ReadAllText($stamp)).Trim() } else { '' }
  if ($built -eq $srcHash) { exit 0 }
  if ($PSBoundParameters.ContainsKey('Gcc')) { $gccExe = $Gcc } else { $gccExe = (Get-Command gcc -ErrorAction SilentlyContinue).Source }
  if (-not $gccExe -or -not (Test-Path -LiteralPath $gccExe)) {
    $why = if ($built) { "they were built from hookc4.c $($built.Substring(0, 12)), the source is now $($srcHash.Substring(0, 12))" } else { 'nothing records which hookc4.c they were built from' }
    Write-Output "WARNING: the hook clients may be STALE ($why) and gcc is not on PATH. Build them: pwsh -NoProfile -File `"$(Join-Path $Dir 'build-client.ps1')`" -Out `"$(Join-Path $Dir 'hookc.exe')`" (then copy it to hookc-post.exe)"
    exit 0
  }
  $new = Join-Path $Dir ("hookc.build-{0}.exe" -f $PID)
  # The flags of build-client.ps1, kept in step with it: -Wl,--no-insert-timestamp makes the output byte-reproducible.
  & $gccExe -O2 -municode -Wall -Wextra '-Wl,--no-insert-timestamp' -o $new $src 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $new)) {
    Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue
    Write-Output "WARNING: the hook clients could not be rebuilt from hookc4.c (gcc exit $LASTEXITCODE); they are left as they were"
    exit 0
  }
  $newHash = (Get-FileHash -LiteralPath $new -Algorithm SHA256).Hash
  $replaced = @()
  try {
    foreach ($c in $clients) {
      if ((Get-FileHash -LiteralPath $c -Algorithm SHA256).Hash -eq $newHash) { continue }
      $aside = Join-Path $Dir ('{0}.old-{1}.exe' -f [IO.Path]::GetFileNameWithoutExtension($c), $PID)
      Move-Item -LiteralPath $c -Destination $aside -Force
      # A client must never be missing: a failed copy puts the old one back before the error surfaces.
      try { Copy-Item -LiteralPath $new -Destination $c -Force }
      catch { Move-Item -LiteralPath $aside -Destination $c -Force -ErrorAction SilentlyContinue; throw }
      Remove-Item -LiteralPath $aside -Force -ErrorAction SilentlyContinue
      $replaced += [IO.Path]::GetFileName($c)
    }
  } finally { Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue }
  [IO.File]::WriteAllText($stamp, $srcHash, [Text.UTF8Encoding]::new($false))
  if ($replaced.Count) { Write-Output "hook clients rebuilt from hookc4.c $($srcHash.Substring(0, 12)): replaced $($replaced -join ', ')" }
  else { Write-Output "hook clients already match hookc4.c $($srcHash.Substring(0, 12)) (recorded)" }
} catch {
  Write-Output "WARNING: checking the hook clients against hookc4.c failed: $($_.Exception.Message)"
}
exit 0
