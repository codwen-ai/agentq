# .SYNOPSIS
#   Prunes old files from <repo>\.copilot-tmp\build-logs directories.
#
# .DESCRIPTION
#   Keeps per-repo build-log directories bounded on disk. For every root in -Roots the script finds
#   each child repo directory <root>\<name> that has a .copilot-tmp\build-logs folder, plus the
#   root's own <root>\.copilot-tmp\build-logs if it exists. In each directory found a file is KEPT
#   when its LastWriteTime is newer than -MinAgeDays OR when it is among the -KeepNewest newest
#   files; every other file is a prune candidate. Candidates are deleted only when -Apply is passed
#   - without it the script is a dry run and deletes nothing. A file that cannot be deleted because
#   something holds a lock is skipped silently. Only files directly inside the discovered
#   build-logs directories are considered; nothing else on disk is touched.
#
# .PARAMETER Roots
#   Root directories whose child repositories are scanned. Default: E:\gh, E:\GitHub.
#
# .PARAMETER KeepNewest
#   Per directory, always keep at least this many of the newest files. Default: 40.
#
# .PARAMETER MinAgeDays
#   Always keep files younger than this many days. Default: 14.
#
# .PARAMETER Apply
#   Delete the prune candidates. Without this switch the script only reports what it would delete.
#
# .PARAMETER Log
#   File the run report is appended to (best effort; a failure to log never blocks the prune).
#   Default: ~\.codai\coord\build-log-prune.log
#
# .EXAMPLE
#   pwsh -NoProfile -File prune-build-logs.ps1
#   Dry run against the default roots; prints per-directory and total keep/delete numbers.
#
# .EXAMPLE
#   pwsh -NoProfile -File prune-build-logs.ps1 -Apply
#   Deletes every prune candidate under E:\gh and E:\GitHub.
#
# .NOTES
#   Requires PowerShell 7+ (pwsh). ASCII only. No external dependencies.

[CmdletBinding()]
param(
    [string[]]$Roots = @('E:\gh', 'E:\GitHub'),
    [ValidateRange(0, 2147483647)][int]$KeepNewest = 40,
    [ValidateRange(0, 2147483647)][int]$MinAgeDays = 14,
    [switch]$Apply,
    [string]$Log = (Join-Path $env:USERPROFILE '.codai\coord\build-log-prune.log')
)

if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw 'prune-build-logs.ps1 requires PowerShell 7 or newer; run it with pwsh.exe.'
}

$ErrorActionPreference = 'Stop'

function Format-Size {
    param([long]$Bytes)
    $c = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Bytes -ge 1GB) { return [string]::Format($c, '{0:N1} GB', $Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return [string]::Format($c, '{0:N1} MB', $Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return [string]::Format($c, '{0:N1} KB', $Bytes / 1KB) }
    return [string]::Format($c, '{0} B', $Bytes)
}

$mode = 'dry-run'
if ($Apply) { $mode = 'apply' }
$cutoff = (Get-Date).AddDays(-1 * $MinAgeDays)

# ---- discover the build-logs directories ---------------------------------------------------------
$seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$targets = [System.Collections.Generic.List[string]]::new()
foreach ($root in $Roots) {
    if ([string]::IsNullOrWhiteSpace($root)) { continue }
    try { $rootFull = [System.IO.Path]::GetFullPath($root) } catch { continue }
    if (-not (Test-Path -LiteralPath $rootFull -PathType Container)) { continue }
    $central = Join-Path $rootFull '.copilot-tmp\build-logs'
    if ((Test-Path -LiteralPath $central -PathType Container) -and $seen.Add($central)) {
        $targets.Add($central)
    }
    foreach ($child in @(Get-ChildItem -LiteralPath $rootFull -Directory -Force -ErrorAction SilentlyContinue)) {
        $candidate = Join-Path $child.FullName '.copilot-tmp\build-logs'
        if ((Test-Path -LiteralPath $candidate -PathType Container) -and $seen.Add($candidate)) {
            $targets.Add($candidate)
        }
    }
}

# ---- prune ---------------------------------------------------------------------------------------
$report = [System.Collections.Generic.List[string]]::new()
$report.Add(('prune-build-logs: mode={0} keepNewest={1} minAgeDays={2} roots={3}' -f $mode, $KeepNewest, $MinAgeDays, ($Roots -join ';')))

$totalDirs = 0; $totalFiles = 0; $totalKept = 0; $totalDeleted = 0; $totalLocked = 0
$totalBytes = [long]0

foreach ($dir in @($targets | Sort-Object)) {
    $files = @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue)

    $keep = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($f in $files) {
        if ($f.LastWriteTime -ge $cutoff) { [void]$keep.Add($f.FullName) }
    }
    if ($KeepNewest -gt 0) {
        $newest = @($files | Sort-Object -Descending -Property LastWriteTime, Name | Select-Object -First $KeepNewest)
        foreach ($f in $newest) { [void]$keep.Add($f.FullName) }
    }

    $kept = 0; $deleted = 0; $locked = 0; $bytes = [long]0
    foreach ($f in $files) {
        if ($keep.Contains($f.FullName)) { $kept++; continue }
        if (-not $Apply) { $deleted++; $bytes += $f.Length; continue }
        try {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            $deleted++; $bytes += $f.Length
        } catch {
            $locked++
        }
    }

    $line = ('  {0} | files={1} kept={2} deleted={3} freed={4}' -f $dir, $files.Count, $kept, $deleted, (Format-Size $bytes))
    if ($locked -gt 0) { $line += (' locked={0}' -f $locked) }
    $report.Add($line)

    $totalDirs++
    $totalFiles += $files.Count
    $totalKept += $kept
    $totalDeleted += $deleted
    $totalLocked += $locked
    $totalBytes += $bytes
}

$suffix = ''
if (-not $Apply) { $suffix = ' - dry-run, nothing was deleted' }
if ($totalLocked -gt 0) { $suffix += (', locked={0} skipped' -f $totalLocked) }
$report.Add(('totals: dirs={0} files={1} kept={2} deleted={3} freed={4} ({5} bytes){6}' -f $totalDirs, $totalFiles, $totalKept, $totalDeleted, (Format-Size $totalBytes), $totalBytes, $suffix))

foreach ($line in $report) { Write-Output $line }

try {
    $logDir = Split-Path -Parent $Log
    if ($logDir -and -not (Test-Path -LiteralPath $logDir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    }
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -LiteralPath $Log -Value (@(('[{0}]' -f $stamp)) + @($report)) -ErrorAction Stop
} catch {
    Write-Warning ('prune-build-logs: could not append to the log file: ' + $_.Exception.Message)
}
