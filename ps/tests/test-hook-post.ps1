<#
.SYNOPSIS
  Tests for hook-post.ps1, the single postToolUse dispatcher (2026-12-05).

.DESCRIPTION
  The dispatcher replaced three powershell.exe entries that ran on every tool call. What must hold:
  every child's additionalContext reaches the harness in ONE JSON object, a crashing child never costs
  the others' output nor a non-zero exit, and post-edit-verify still sees the payload after the
  dispatcher consumed stdin (it reads $global:CodaiHookPayload). Runs under Windows PowerShell 5.1,
  which is what the client's fallback path launches.

  Run: pwsh -NoProfile -File test-hook-post.ps1 [-HookRoot <dir with hook-post.ps1>]
#>
[CmdletBinding()]
param([switch]$Quiet, [string]$HookRoot)
# PORTABILITY (2027-01-01): every case drives the dispatcher the way the client's fallback path does - through `cmd` and Windows PowerShell 5.1 (powershell.exe), both Windows-only. On any other host it SKIPS instead of failing the gate there
# (job 20270101-131642-b5c7a4, ws-agentq-lx: exit 1, "The term 'cmd' is not recognized"). Same predicate as run-all.ps1:657 -
# $IsWindows is a PS7 automatic variable and is $null under 5.1 (Windows-only), so resolve it explicitly.
$isWinHost = if ($PSVersionTable.PSEdition -eq 'Core') { [bool]$IsWindows } else { $true }
if (-not $isWinHost) { Write-Host 'SKIP hook post: not Windows (drives the dispatcher through cmd + powershell.exe 5.1)'; exit 0 }
if (-not $HookRoot) {
  $HookRoot = if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'hook-post.ps1')) { $PSScriptRoot } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'hooks' }
}
$ErrorActionPreference = 'Stop'
$disp = Join-Path $HookRoot 'hook-post.ps1'
$verify = Join-Path $HookRoot 'post-edit-verify.ps1'
if (-not (Test-Path -LiteralPath $disp)) { Write-Host "FAIL  missing $disp"; exit 1 }

$script:fail = 0
function Ok([bool]$c, [string]$name, [string]$detail = '') {
  if ($c) { if (-not $Quiet) { Write-Host "  ok    $name" } } else { Write-Host "  FAIL  $name $detail"; $script:fail++ }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) "hookpost-$PID"
try {
  function New-Rig([hashtable]$Children) {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    Copy-Item -LiteralPath $disp -Destination $tmp
    foreach ($k in $Children.Keys) { Set-Content -LiteralPath (Join-Path $tmp $k) -Value $Children[$k] -Encoding ASCII }
  }
  function Invoke-Disp([string]$Payload) {
    $in = Join-Path $tmp 'payload.json'
    [IO.File]::WriteAllText($in, $Payload)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $o = cmd /c "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $tmp 'hook-post.ps1')`" < `"$in`" 2>nul" }
    finally { $ErrorActionPreference = $prev }
    [pscustomobject]@{ Rc = $LASTEXITCODE; Out = (@($o) -join "`n").Trim() }
  }
  $emit = { param($m) "@{ hookSpecificOutput = @{ hookEventName = 'PostToolUse'; additionalContext = '$m' } } | ConvertTo-Json -Compress -Depth 4" }
  $payload = '{"tool_name":"create_file","tool_input":{"filePath":"x"}}'

  # 1. two children report -> one object carrying both, in order
  New-Rig @{ 'big-output-nudge.ps1' = (& $emit 'NUDGE-A'); 'post-create-format.ps1' = '$null = [Console]::In.ReadToEnd(); exit 0'; 'post-edit-verify.ps1' = (& $emit 'VERIFY-B') }
  $r = Invoke-Disp $payload
  $j = $null; try { $j = $r.Out | ConvertFrom-Json } catch { }
  Ok ($r.Rc -eq 0) 'exit 0 when children report' "rc=$($r.Rc)"
  Ok ($null -ne $j -and @($r.Out -split "`n").Count -eq 1) 'a single JSON object on stdout' "out=$($r.Out)"
  $ctx = "$($j.hookSpecificOutput.additionalContext)"
  Ok ($ctx -match 'NUDGE-A' -and $ctx -match 'VERIFY-B' -and $ctx.IndexOf('NUDGE-A') -lt $ctx.IndexOf('VERIFY-B')) 'both contexts merged in child order' "ctx=$ctx"
  Ok ("$($j.hookSpecificOutput.hookEventName)" -eq 'PostToolUse') 'event name is PostToolUse'

  # 2. silence stays silence
  New-Rig @{ 'big-output-nudge.ps1' = 'exit 0'; 'post-create-format.ps1' = 'exit 0'; 'post-edit-verify.ps1' = 'exit 0' }
  $r = Invoke-Disp $payload
  Ok ($r.Rc -eq 0 -and -not $r.Out) 'no child output -> no stdout, exit 0' "rc=$($r.Rc) out=$($r.Out)"

  # 3. a crashing / failing child does not cost the others
  New-Rig @{ 'big-output-nudge.ps1' = 'throw "boom"'; 'post-create-format.ps1' = 'exit 7'; 'post-edit-verify.ps1' = (& $emit 'SURVIVES') }
  $r = Invoke-Disp $payload
  Ok ($r.Rc -eq 0 -and $r.Out -match 'SURVIVES') 'a crashing child is contained; exit stays 0' "rc=$($r.Rc) out=$($r.Out)"

  # 4. every child sees the full payload on BOTH channels, including the third
  $probe = '$a = [Console]::In.ReadToEnd(); $b = "$global:CodaiHookPayload"; ' + (& $emit 'LEN-$($a.Length)-$($b.Length)').Replace("'LEN-", '"LEN-').Replace(")'", ')"')
  New-Rig @{ 'big-output-nudge.ps1' = 'exit 0'; 'post-create-format.ps1' = 'exit 0'; 'post-edit-verify.ps1' = $probe }
  $r = Invoke-Disp $payload
  Ok ($r.Out -match "LEN-$($payload.Length)-$($payload.Length)") 'the last child still gets the payload on stdin and the global' "out=$($r.Out)"

  # 5. the REAL post-edit-verify behind the dispatcher still flags a broken file (stdin already consumed)
  if (Test-Path -LiteralPath $verify) {
    New-Rig @{}
    Copy-Item -LiteralPath $verify -Destination $tmp
    $bad = Join-Path $tmp 'broken.ps1'
    Set-Content -LiteralPath $bad -Value "function x {`n  if (`$true) {`n" -Encoding ASCII
    $p = @{ tool_name = 'create_file'; tool_input = @{ filePath = $bad; content = 'function x {' } } | ConvertTo-Json -Compress
    $r = Invoke-Disp $p
    Ok ($r.Out -match 'BROKEN') 'real post-edit-verify reports a broken .ps1 through the dispatcher' "out=$($r.Out)"
  } else { Write-Host "  skip  post-edit-verify.ps1 not beside the dispatcher" }

  # 6. (2026-12-29) the payload is read as UTF-8: a child finds the file the tool touched when its name has
  #    diacritics. [Console]::In decoded the redirected stdin with the console code page (437), so the child looked
  #    under a mangled name. Echoing the text back cannot show it - 437 in and out round-trips the bytes - a lookup
  #    does. The JSON is built by hand so the name travels as raw UTF-8, never \u-escaped.
  $seenChild = @'
$p = $null; try { $p = ([Console]::In.ReadToEnd() | ConvertFrom-Json).tool_input.filePath } catch { }
$m = if ($p -and (Test-Path -LiteralPath $p)) { 'PATH-SEEN' } else { 'PATH-MISSING' }
@{ hookSpecificOutput = @{ hookEventName = 'PostToolUse'; additionalContext = $m } } | ConvertTo-Json -Compress -Depth 4
'@
  New-Rig @{ 'big-output-nudge.ps1' = 'exit 0'; 'post-create-format.ps1' = 'exit 0'; 'post-edit-verify.ps1' = $seenChild }
  $diaFile = Join-Path $tmp ('f' + [char]0x219 + [char]0x21B + [char]0x103 + '.txt')
  [IO.File]::WriteAllText($diaFile, 'x')
  $r = Invoke-Disp ('{"tool_name":"create_file","tool_input":{"filePath":"' + $diaFile.Replace('\', '\\') + '"}}')
  Ok ($r.Out -match 'PATH-SEEN') 'a child finds the file whose name has diacritics (the payload is read as UTF-8)' "out=$($r.Out)"
} finally {
  if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Host ''
if ($script:fail) { Write-Host "$script:fail FAILED"; exit 1 }
Write-Host 'all passed'
exit 0
