<#
  hook-post.ps1 - the ONE postToolUse hook (2026-12-05). Registered through hookc-post.exe, which serves it
  from a resident server (pipe codai-hookc-post) and falls back to `powershell.exe -File hook-post.ps1`.

  Why it exists: codai-hooks.json used to register THREE postToolUse entries, each a fresh powershell.exe
  on EVERY tool call - measured 2026-12-05 under load: big-output-nudge 1.0-2.1 s, post-create-format
  1.2-1.5 s, post-edit-verify 2.6-10.9 s, i.e. 4-14 s added to every call although nearly every call was
  one all three exit on at once. The client (hookc4.c, post mode) now drops those calls before any
  PowerShell runs; this dispatcher runs the remaining ones IN-PROCESS and merges what they report.

  The children are unchanged scripts that still work standalone. Each one is handed the payload two ways:
  [Console]::In (big-output-nudge, post-create-format) and $global:CodaiHookPayload (post-edit-verify,
  which otherwise reads the OS stdin - already consumed here on the fallback path). A post hook only
  reports, it never blocks: every failure is swallowed and the exit code is always 0.
  PS 5.1 compatible, ASCII only.
#>
$ErrorActionPreference = 'Continue'
# Encoding (2026-12-29), the same as hook-pre.ps1. The resident host hands this script the payload it already
# decoded as UTF-8, through [Console]::In. The classic path - hookc-post's fallback, a fresh powershell.exe -
# reads the REAL stdin, which [Console]::In decodes with the console code page (437 here): a child looked for
# the file the tool touched under a mangled name as soon as that name had a diacritic. Read the bytes as UTF-8,
# and answer through UTF-8 writers on the raw handles (not [Console]::OutputEncoding: that setter changes the
# code page of a console other processes share).
$resident = ($env:CODAI_HOOK_RESIDENT -eq '1') -or ([Environment]::CommandLine -match 'resident-server')
$raw = ''
if ($resident) { try { $raw = [Console]::In.ReadToEnd() } catch { } }
else {
  try {
    $inBuf = [IO.MemoryStream]::new()
    [Console]::OpenStandardInput().CopyTo($inBuf)
    $raw = [Text.UTF8Encoding]::new($false).GetString($inBuf.ToArray())
    if ($raw.Length -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  } catch { $raw = '' }
  try {
    $utf8NoBom = [Text.UTF8Encoding]::new($false)
    $out8 = [IO.StreamWriter]::new([Console]::OpenStandardOutput(), $utf8NoBom); $out8.AutoFlush = $true
    $err8 = [IO.StreamWriter]::new([Console]::OpenStandardError(), $utf8NoBom); $err8.AutoFlush = $true
    [Console]::SetOut($out8); [Console]::SetError($err8)
  } catch { }
}
$realOut = [Console]::Out
$realErr = [Console]::Error
if (-not $raw) { exit 0 }

# The children named literally, in order: the integrity and reachability suites read them from here.
# capture-decisions.ps1 (2027-01-01) goes first: it records the user's answers to an ask-the-user tool before the
# model sees them, and it is the one child whose work must not wait behind a slow verifier.
$children = @('capture-decisions.ps1', 'big-output-nudge.ps1', 'post-create-format.ps1', 'post-edit-verify.ps1')

function Invoke-PostChild([string]$Name) {
  $path = Join-Path $PSScriptRoot $Name
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  $errW = [IO.StringWriter]::new()
  [Console]::SetIn([IO.StringReader]::new($raw))
  [Console]::SetError($errW)
  $global:CodaiHookPayload = $raw
  $global:LASTEXITCODE = 0
  $out = ''
  try { $out = (& $path 2>$null | ForEach-Object { "$_" }) -join "`n" } catch { }
  finally {
    [Console]::SetError($realErr); [Console]::SetOut($realOut)
    Remove-Variable -Name CodaiHookPayload -Scope Global -ErrorAction SilentlyContinue
  }
  [pscustomobject]@{ Out = "$out"; Err = $errW.ToString().TrimEnd() }
}

$contexts = @()
foreach ($c in $children) {
  $r = $null
  try { $r = Invoke-PostChild $c } catch { }
  if (-not $r -or -not $r.Out.Trim()) { continue }
  # A child prints exactly one JSON object; take its additionalContext. Anything that does not parse is
  # dropped rather than passed through: two concatenated objects would be invalid output for the harness.
  foreach ($line in @($r.Out -split "`n")) {
    $t = $line.Trim()
    if (-not $t.StartsWith('{')) { continue }
    try {
      $j = $t | ConvertFrom-Json
      $ctx = "$($j.hookSpecificOutput.additionalContext)"
      if ($ctx) { $contexts += $ctx }
    } catch { }
  }
}

if ($contexts.Count -gt 0) {
  $obj = @{ hookSpecificOutput = @{ hookEventName = 'PostToolUse'; additionalContext = ($contexts -join "`n`n") } }
  $realOut.WriteLine(($obj | ConvertTo-Json -Compress -Depth 4))
  $realOut.Flush()
}
exit 0
