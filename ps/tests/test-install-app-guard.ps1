# Suite `app guard install` (A18, 2027-01-01): ps/bin/install-app-guard.ps1 writes ONE file, codai-guard.json, into a
# Copilot app home's hooks dir and nothing else; -Check reports drift, -Remove is the one-file rollback, and the
# refusals keep it from registering in ~/.copilot or with a client path cmd.exe could not run. Hermetic: fake app
# homes and a stand-in client under one temp root, removed at the end. Exit 1 on any failure.
param([string]$Script = (Join-Path $PSScriptRoot '..\bin\install-app-guard.ps1'))
$ErrorActionPreference = 'Stop'
$fail = 0
function Ok([bool]$c, [string]$name, [string]$detail = '') { if ($c) { "PASS $name" } else { "FAIL $name $detail"; $script:fail++ } }
function Run([string[]]$ArgList) {
  $o = & pwsh -NoProfile -ExecutionPolicy Bypass -File $Script @ArgList 2>&1 | ForEach-Object { "$_" }
  [pscustomobject]@{ Rc = $LASTEXITCODE; Out = ($o -join "`n") }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('aag-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
  $h1 = Join-Path $root 'home1'; $h2 = Join-Path $root 'home2'
  foreach ($h in $h1, $h2) { New-Item -ItemType Directory -Force -Path (Join-Path $h 'session-state'), (Join-Path $h 'hooks') | Out-Null }
  $client = Join-Path $root 'hookc.exe'; [IO.File]::WriteAllText($client, 'stand-in')
  $other = Join-Path $h1 'hooks\codai-decisions.json'; [IO.File]::WriteAllText($other, '{"version":1}')
  $homes = "$h1,$h2"

  $r = Run @('-CopilotHome', $homes, '-Hookc', $client)
  $f1 = Join-Path $h1 'hooks\codai-guard.json'
  Ok ($r.Rc -eq 0 -and (Test-Path $f1) -and (Test-Path (Join-Path $h2 'hooks\codai-guard.json'))) 'writes codai-guard.json into every target' "rc=$($r.Rc) $($r.Out)"
  $j = Get-Content -LiteralPath $f1 -Raw | ConvertFrom-Json
  $e = @($j.hooks.preToolUse)[0]
  Ok ($j.version -eq 1 -and @($j.hooks.PSObject.Properties.Name).Count -eq 1 -and @($j.hooks.preToolUse).Count -eq 1) 'registers preToolUse only, one entry'
  Ok ($e.type -eq 'command' -and $e.exec -like '*\System32\cmd.exe' -and $e.timeoutSec -eq 20) 'the entry execs cmd.exe (no shell of the runtime), timeoutSec 20'
  Ok ((@($e.args)[0..3] -join ' ') -eq '/d /s /v:on /c' -and @($e.args)[4] -eq ($client + ' & if !errorlevel! equ 2 (exit /b 2) else (exit /b 0)')) 'fail-open wrapper: exit 2 stays a deny, every other exit becomes 0' (@($e.args) -join ' | ')
  Ok ((Get-Content -LiteralPath $other -Raw) -eq '{"version":1}') 'another hook file in the same dir is left alone'

  $r = Run @('-CopilotHome', $homes, '-Hookc', $client, '-Check')
  Ok ($r.Rc -eq 0 -and $r.Out -match 'in sync') '-Check: in sync is exit 0' "rc=$($r.Rc)"
  [IO.File]::WriteAllText($f1, '{"version":1,"hooks":{}}')
  $r = Run @('-CopilotHome', $homes, '-Hookc', $client, '-Check')
  Ok ($r.Rc -eq 1 -and $r.Out -match 'DRIFT') '-Check: a changed file is drift, exit 1, nothing written' "rc=$($r.Rc)"
  Ok ((Get-Content -LiteralPath $f1 -Raw) -eq '{"version":1,"hooks":{}}') '-Check writes nothing'
  $r = Run @('-CopilotHome', $homes, '-Hookc', $client)
  Ok ($r.Rc -eq 0 -and (Run @('-CopilotHome', $homes, '-Hookc', $client, '-Check')).Rc -eq 0) 'a re-run repairs the drift'

  $r = Run @('-CopilotHome', $homes, '-Remove')
  Ok ($r.Rc -eq 0 -and -not (Test-Path $f1) -and (Test-Path $other)) '-Remove deletes only codai-guard.json (one-file rollback)' "rc=$($r.Rc)"
  $r = Run @('-CopilotHome', $homes, '-Hookc', $client, '-Check')
  Ok ($r.Rc -eq 1 -and $r.Out -match 'MISSING') '-Check after -Remove: missing, exit 1'

  $r = Run @('-CopilotHome', (Join-Path $env:USERPROFILE '.copilot'), '-Hookc', $client)
  Ok ($r.Rc -eq 2 -and -not (Test-Path (Join-Path $env:USERPROFILE '.copilot\hooks\codai-guard.json'))) 'refuses ~/.copilot (the guard already runs there), writes nothing' "rc=$($r.Rc)"
  $spaced = Join-Path $root 'with space'; New-Item -ItemType Directory -Force -Path $spaced | Out-Null
  $spacedClient = Join-Path $spaced 'hookc.exe'; [IO.File]::WriteAllText($spacedClient, 'x')
  $r = Run @('-CopilotHome', $homes, '-Hookc', $spacedClient)
  Ok ($r.Rc -eq 2 -and -not (Test-Path $f1)) 'refuses a client path cmd.exe would have to quote, writes nothing' "rc=$($r.Rc)"
  $r = Run @('-CopilotHome', $homes, '-Hookc', (Join-Path $root 'missing.exe'))
  Ok ($r.Rc -eq 3 -and -not (Test-Path $f1)) 'a missing client is exit 3 and registers nothing' "rc=$($r.Rc)"
} finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
if ($fail) { "FAILED $fail" } else { 'ALL OK' }
exit $(if ($fail) { 1 } else { 0 })
