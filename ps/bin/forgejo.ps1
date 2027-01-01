<#
  forgejo.ps1 - talk to the Forgejo server on homepi (API) for the owner and for agents.

  LIVE COPY : %USERPROFILE%\.copilot\bin\forgejo.ps1   (this file)
  MIRROR SRC: E:\gh\agentq\ps\bin\forgejo.ps1          (the agentq install-map source tree;
              install.ps1 does not carry it yet - a map key needs a git-TRACKED file and this
              session does not commit. Keep the two copies byte-identical.)

  Verbs
    -Version                 GET /api/v1/version          (the token is required: this instance
    -Whoami                  GET /api/v1/user              gates the whole API behind sign-in)
    -List                    repositories of the token's owner
    -DeleteRepo <owner/name> DELETE /api/v1/repos/<owner>/<name> - REQUIRES an owner command ticket
    -SetToken                interactively store the API token (DPAPI, CurrentUser) - owner only
    -SelfTest                parse-level checks; no network, no token needed

  Token
    %USERPROFILE%\.codai\forgejo.token, ProtectedData CurrentUser. Created ONLY by -SetToken,
    which refuses when stdin is redirected or the session is non-interactive, so an agent terminal
    cannot mint it. Verbs that need the token read it; when it is missing or unreadable they refuse
    cleanly (exit 2) with the exact owner command. The token reaches curl.exe through a -K config
    FILE, so it never appears in the process list, and the file is removed in a finally block.

  Delete gate
    -DeleteRepo consults lib\CommandTicket.ps1 - the same Test-CommandTicketCovers the PreToolUse
    guard uses - against the delete command text. Without a valid, unexpired ticket whose -Match
    regex covers it: exit 3 plus the owner command to issue one. Every delete ATTEMPT appends one
    line to %USERPROFILE%\.codai\coord\forgejo-deletes.jsonl: {ts, repo, ticket, outcome}.

  Exit codes
    0 ok | 1 no verb given / self-test failed | 2 no usable token | 3 no command ticket |
    4 bad -DeleteRepo spec or HTTP 404 | 5 the API refused / curl failed

  Env hooks (test isolation): FORGEJO_URL overrides the base, FORGEJO_TOKEN_FILE the token store,
  FORGEJO_DELETES_LOG the audit log. -BaseUrl overrides FORGEJO_URL.
#>
[CmdletBinding(DefaultParameterSetName = 'Help')]
param(
  [Parameter(ParameterSetName = 'Version', Mandatory)][switch]$Version,
  [Parameter(ParameterSetName = 'Whoami', Mandatory)][switch]$Whoami,
  [Parameter(ParameterSetName = 'List', Mandatory)][switch]$List,
  [Parameter(ParameterSetName = 'Delete', Mandatory)][string]$DeleteRepo,
  [Parameter(ParameterSetName = 'SetToken', Mandatory)][switch]$SetToken,
  [Parameter(ParameterSetName = 'SelfTest', Mandatory)][switch]$SelfTest,
  [Parameter(ParameterSetName = 'Help')][switch]$Help,
  [Parameter(ParameterSetName = 'Version')][Parameter(ParameterSetName = 'Whoami')][Parameter(ParameterSetName = 'List')][Parameter(ParameterSetName = 'Delete')][string]$BaseUrl = ''
)
Set-StrictMode -Off
$ErrorActionPreference = 'Continue'

# Discovery 2027-01-01: http://homepi.taild1532d.ts.net:3000/api/v1/version -> 403 with a real
# Forgejo body ({"message":"Only signed in user is allowed to call APIs."}) = the API port; the
# https variant on :3000 fails the TLS handshake (that port is plain HTTP) and :80/:443 answer 404.
# Same base as vmui's scripts/forge-init.ps1.
$script:DefaultBaseUrl = 'http://homepi.taild1532d.ts.net:3000'
$script:SelfPath = $PSCommandPath
if (-not $script:SelfPath) { $script:SelfPath = $MyInvocation.MyCommand.Path }

function Get-ForgejoBaseUrl {
  param([string]$Override = '')
  if ($Override) { return ($Override.TrimEnd('/')) }
  if ($env:FORGEJO_URL) { return ($env:FORGEJO_URL.TrimEnd('/')) }
  return $script:DefaultBaseUrl
}

function Get-ForgejoTokenPath {
  if ($env:FORGEJO_TOKEN_FILE) { return $env:FORGEJO_TOKEN_FILE }
  return (Join-Path (Join-Path $env:USERPROFILE '.codai') 'forgejo.token')
}

function Get-DeletesLogPath {
  if ($env:FORGEJO_DELETES_LOG) { return $env:FORGEJO_DELETES_LOG }
  return (Join-Path (Join-Path (Join-Path $env:USERPROFILE '.codai') 'coord') 'forgejo-deletes.jsonl')
}

function Get-SetTokenHint {
  return ('pwsh -NoProfile -File "' + $script:SelfPath + '" -SetToken')
}

function Get-TokenRefusal {
  return ('forgejo: no usable token at ' + (Get-ForgejoTokenPath) + ' - owner must run: ' + (Get-SetTokenHint))
}

function Read-ForgejoToken {
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $p = Get-ForgejoTokenPath
  if (-not (Test-Path -LiteralPath $p)) { return $null }
  try {
    $blob = [IO.File]::ReadAllBytes($p)
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect($blob, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Text.Encoding]::UTF8.GetString($bytes)
  } catch { return $null }
}

function Get-TicketLibPath {
  $rel = Join-Path 'hooks\lib' 'CommandTicket.ps1'
  if ($script:SelfPath) {
    $cand = Join-Path (Split-Path -Parent (Split-Path -Parent $script:SelfPath)) $rel
    if (Test-Path -LiteralPath $cand) { return $cand }
  }
  $cand2 = Join-Path (Join-Path $env:USERPROFILE '.copilot') $rel
  if (Test-Path -LiteralPath $cand2) { return $cand2 }
  return ''
}

function Test-RepoSpec {
  param([string]$Spec)
  if (-not $Spec) { return $false }
  return [bool]($Spec -match '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$')
}

# The two stable texts a ticket regex may cover. The curl one keeps its argv ORDER (curl.exe -X
# DELETE <url>); the invoke one is the shape an agent or the owner types.
function Get-DeleteCommandText {
  param([string]$Base, [string]$Repo)
  return ('curl.exe -X DELETE ' + $Base + '/api/v1/repos/' + $Repo)
}

function Get-DeleteInvokeText {
  param([string]$Repo)
  return ('pwsh -NoProfile -File "' + $script:SelfPath + '" -DeleteRepo ' + $Repo)
}

function New-TicketHint {
  param([string]$Repo)
  $t = 'pwsh -NoProfile -File "$env:USERPROFILE\.copilot\hooks\command-ticket.ps1" -Issue -Hours 1 -Reason ''delete the stale side repository {0}'' -Match ''forgejo\.ps1.*-DeleteRepo {0}|DELETE .*/api/v1/repos/{0}'''
  return ('refused: no valid command ticket covers deleting ' + $Repo + "`n" + 'owner: run  ' + $t.Replace('{0}', $Repo))
}

function New-DeleteRecord {
  param([string]$Repo, $Ticket, [string]$Outcome)
  $t = $null
  if ($Ticket) {
    $t = [ordered]@{
      issued_at  = "$($Ticket.issued_at)"
      expires_at = "$($Ticket.expires_at)"
      reason     = "$($Ticket.reason)"
    }
  }
  $rec = [ordered]@{
    ts      = [DateTimeOffset]::UtcNow.ToString('o')
    repo    = $Repo
    ticket  = $t
    outcome = $Outcome
  }
  return ($rec | ConvertTo-Json -Compress -Depth 6)
}

function Add-DeleteRecord {
  param([string]$Repo, $Ticket, [string]$Outcome)
  $p = Get-DeletesLogPath
  try {
    New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
    [IO.File]::AppendAllText($p, ((New-DeleteRecord -Repo $Repo -Ticket $Ticket -Outcome $Outcome) + "`n"))
  } catch {
    # stderr, and never the pipeline: a warning must not land in a caller's $result.
    [Console]::Error.WriteLine('forgejo: could not append the delete record: ' + $_.Exception.Message)
  }
}

# One curl call. The token lives in a -K config FILE (never in argv / the process list); both
# temp files are removed in the finally block. Returns @{ Code; Body; CurlOut }.
function Invoke-ForgejoCurl {
  param([string]$Method, [string]$Url, [string]$Token = '')
  $tmpDir = [IO.Path]::GetTempPath()
  $cfg = Join-Path $tmpDir ('forgejo-curl-' + [guid]::NewGuid().ToString('N') + '.cfg')
  $body = Join-Path $tmpDir ('forgejo-body-' + [guid]::NewGuid().ToString('N') + '.txt')
  try {
    $argv = @('-sS', '--max-time', '30')
    if ($Token) {
      [IO.File]::WriteAllText($cfg, ('header = "Authorization: token ' + $Token + '"' + "`n"))
      $argv += @('-K', $cfg)
    }
    $argv += @('-X', $Method, '-o', $body, '-w', '%{http_code}', $Url)
    $tail = (& curl.exe @argv 2>&1 | Select-Object -Last 1)
    $httpCode = 0
    if ("$tail" -match '^\d{3}$') { $httpCode = [int]"$tail" }
    $text = ''
    if (Test-Path -LiteralPath $body) { $text = [IO.File]::ReadAllText($body) }
    return @{ Code = $httpCode; Body = $text; CurlOut = "$tail" }
  } finally {
    Remove-Item -LiteralPath $cfg -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $body -Force -ErrorAction SilentlyContinue
  }
}

function Get-HostExe {
  try { $p = (Get-Process -Id $PID).Path; if ($p) { return $p } } catch { }
  $pw = Join-Path $PSHOME 'pwsh.exe'
  if (Test-Path -LiteralPath $pw) { return $pw }
  return (Join-Path $PSHOME 'powershell.exe')
}

function Invoke-ChildProcess {
  param([string[]]$ChildArgs, [hashtable]$EnvSet = @{})
  $exe = Get-HostExe
  $saved = @{}
  foreach ($k in @($EnvSet.Keys)) {
    $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
    [Environment]::SetEnvironmentVariable($k, [string]$EnvSet[$k], 'Process')
  }
  try {
    $out = (& $exe @ChildArgs 2>&1 | Out-String)
    $code = $LASTEXITCODE
  } finally {
    foreach ($k in @($EnvSet.Keys)) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') }
  }
  return @{ Code = $code; Out = $out }
}

function Get-UsageText {
  return ('forgejo.ps1 - Forgejo API at ' + $script:DefaultBaseUrl + "`n" +
    '  verbs: -Version | -Whoami | -List | -DeleteRepo <owner/name> | -SetToken | -SelfTest' + "`n" +
    '  -BaseUrl <url> overrides the base (env FORGEJO_URL too); token file: ' + (Get-ForgejoTokenPath) + "`n" +
    '  -DeleteRepo needs an owner command ticket; see forgejo.md next to this script.')
}

function Invoke-VersionVerb {
  param([string]$Base)
  $tok = Read-ForgejoToken
  if (-not $tok) { return @{ Code = 2; Message = (Get-TokenRefusal) } }
  $r = Invoke-ForgejoCurl -Method 'GET' -Url ($Base + '/api/v1/version') -Token $tok
  if ($r.Code -eq 200) {
    $v = ''
    try { $v = "$(("$($r.Body)" | ConvertFrom-Json).version)" } catch { }
    return @{ Code = 0; Message = ('forgejo version: ' + $v + '  (base ' + $Base + ')') }
  }
  if ($r.Code -eq 401 -or $r.Code -eq 403) { return @{ Code = 2; Message = ('forgejo: the token was rejected (HTTP ' + $r.Code + ') - owner re-runs: ' + (Get-SetTokenHint)) } }
  $detail = ''
  if ("$($r.CurlOut)") { $detail = ' ' + $r.CurlOut }
  return @{ Code = 5; Message = ('forgejo: GET /api/v1/version failed (HTTP ' + $r.Code + ')' + $detail) }
}

function Invoke-WhoamiVerb {
  param([string]$Base)
  $tok = Read-ForgejoToken
  if (-not $tok) { return @{ Code = 2; Message = (Get-TokenRefusal) } }
  $r = Invoke-ForgejoCurl -Method 'GET' -Url ($Base + '/api/v1/user') -Token $tok
  if ($r.Code -eq 200) {
    $login = ''; $id = ''
    try { $j = "$($r.Body)" | ConvertFrom-Json; $login = "$($j.login)"; $id = "$($j.id)" } catch { }
    return @{ Code = 0; Message = ('whoami: ' + $login + ' (id ' + $id + ')') }
  }
  if ($r.Code -eq 401 -or $r.Code -eq 403) { return @{ Code = 2; Message = ('forgejo: the token was rejected (HTTP ' + $r.Code + ') - owner re-runs: ' + (Get-SetTokenHint)) } }
  $detail = ''
  if ("$($r.CurlOut)") { $detail = ' ' + $r.CurlOut }
  return @{ Code = 5; Message = ('forgejo: GET /api/v1/user failed (HTTP ' + $r.Code + ')' + $detail) }
}

function Invoke-ListVerb {
  param([string]$Base)
  $tok = Read-ForgejoToken
  if (-not $tok) { return @{ Code = 2; Message = (Get-TokenRefusal) } }
  $u = Invoke-ForgejoCurl -Method 'GET' -Url ($Base + '/api/v1/user') -Token $tok
  if ($u.Code -eq 401 -or $u.Code -eq 403) { return @{ Code = 2; Message = ('forgejo: the token was rejected (HTTP ' + $u.Code + ') - owner re-runs: ' + (Get-SetTokenHint)) } }
  if ($u.Code -ne 200) {
    $detail = ''
    if ("$($u.CurlOut)") { $detail = ' ' + $u.CurlOut }
    return @{ Code = 5; Message = ('forgejo: GET /api/v1/user failed (HTTP ' + $u.Code + ')' + $detail) }
  }
  $login = ''
  try { $login = "$(("$($u.Body)" | ConvertFrom-Json).login)" } catch { }
  if (-not $login) { return @{ Code = 5; Message = 'forgejo: could not read "login" from GET /api/v1/user' } }
  $r = Invoke-ForgejoCurl -Method 'GET' -Url ($Base + '/api/v1/users/' + $login + '/repos?limit=50') -Token $tok
  if ($r.Code -ne 200) {
    $detail = ''
    if ("$($r.CurlOut)") { $detail = ' ' + $r.CurlOut }
    return @{ Code = 5; Message = ('forgejo: GET /api/v1/users/' + $login + '/repos failed (HTTP ' + $r.Code + ')' + $detail) }
  }
  $repos = @()
  try { $repos = @("$($r.Body)" | ConvertFrom-Json) } catch { }
  $lines = New-Object System.Collections.ArrayList
  foreach ($repo in $repos) {
    $vis = 'public'
    if ($repo.private) { $vis = 'private' }
    [void]$lines.Add("$($repo.full_name)  ($vis)")
  }
  if ($lines.Count -eq 0) { return @{ Code = 0; Message = ('no repositories for ' + $login) } }
  return @{ Code = 0; Message = (($lines -join "`n") + "`n(" + $lines.Count + ' repositories, owner ' + $login + ')') }
}

function Invoke-DeleteVerb {
  param([string]$Base, [string]$Repo)
  $curlText = Get-DeleteCommandText -Base $Base -Repo $Repo
  $invokeText = Get-DeleteInvokeText -Repo $Repo
  $lib = Get-TicketLibPath
  $covered = $false
  $ticket = $null
  if ($lib) {
    . $lib
    try {
      if ([bool](Test-CommandTicketCovers -Command $curlText)) { $covered = $true }
      if ([bool](Test-CommandTicketCovers -Command $invokeText)) { $covered = $true }
      if ($covered) { $ticket = (Get-CommandTicket).Ticket }
    } catch { $covered = $false; $ticket = $null }
  }
  if (-not $covered) {
    Add-DeleteRecord -Repo $Repo -Ticket $null -Outcome 'refused-no-ticket'
    $msg = New-TicketHint -Repo $Repo
    if (-not $lib) { $msg = $msg + "`n" + 'note: CommandTicket.ps1 was not found next to this script - the gate fails closed.' }
    return @{ Code = 3; Message = $msg }
  }
  $tok = Read-ForgejoToken
  if (-not $tok) {
    Add-DeleteRecord -Repo $Repo -Ticket $ticket -Outcome 'refused-no-token'
    return @{ Code = 2; Message = (Get-TokenRefusal) }
  }
  $r = Invoke-ForgejoCurl -Method 'DELETE' -Url ($Base + '/api/v1/repos/' + $Repo) -Token $tok
  $code = 5
  $outcome = 'http-' + $r.Code
  $detail = ''
  if ("$($r.CurlOut)") { $detail = ' ' + $r.CurlOut }
  $msg = 'forgejo: delete of ' + $Repo + ' failed (HTTP ' + $r.Code + ')' + $detail
  if ($r.Code -eq 0) {
    $outcome = 'curl-error'
  } elseif ($r.Code -ge 200 -and $r.Code -lt 300) {
    $code = 0; $outcome = 'deleted'; $msg = 'deleted ' + $Repo + ' (HTTP ' + $r.Code + ')'
  } elseif ($r.Code -eq 404) {
    $code = 4; $outcome = 'http-404'; $msg = 'forgejo: ' + $Repo + ' not found (HTTP 404) - nothing deleted'
  } elseif ($r.Code -eq 401 -or $r.Code -eq 403) {
    $code = 2; $msg = 'forgejo: the token was rejected (HTTP ' + $r.Code + ') - owner re-runs: ' + (Get-SetTokenHint)
  }
  Add-DeleteRecord -Repo $Repo -Ticket $ticket -Outcome $outcome
  return @{ Code = $code; Message = $msg }
}

function Invoke-SetTokenVerb {
  if ([Console]::IsInputRedirected -or -not [Environment]::UserInteractive) {
    return @{ Code = 3; Message = 'refused: -SetToken needs an interactive console (stdin redirected or non-interactive session). The OWNER runs this in his own terminal.' }
  }
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $sec = Read-Host -AsSecureString 'Forgejo API token (input hidden)'
  $plain = ''
  $bstr = [IntPtr]::Zero
  try {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
  } finally {
    if ($bstr -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    $sec = $null
  }
  if (-not $plain) { return @{ Code = 4; Message = 'forgejo: no token entered' } }
  $p = Get-ForgejoTokenPath
  New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
  $bytes = [Text.Encoding]::UTF8.GetBytes($plain)
  $blob = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
  [IO.File]::WriteAllBytes($p, $blob)
  $plain = ''
  [Array]::Clear($bytes, 0, $bytes.Length)
  return @{ Code = 0; Message = ('token stored: ' + $p + ' (DPAPI CurrentUser) - verify with -Whoami') }
}

$script:StPass = 0
$script:StFail = 0

function Add-SelfTestCheck {
  param([string]$Name, [bool]$Ok, [string]$Detail = '')
  # [Console]::Out, not Write-Output: the dispatcher assigns `$result = Invoke-SelfTestVerb`, so a
  # pipeline write here would be CAPTURED into the result instead of printed (2027-01-01).
  if ($Ok) {
    $script:StPass++
    [Console]::Out.WriteLine('PASS ' + $Name)
    return
  }
  $script:StFail++
  $line = 'FAIL ' + $Name
  if ($Detail) { $line = $line + ' - ' + $Detail }
  [Console]::Out.WriteLine($line)
}

function Invoke-SelfTestVerb {
  $tmp = Join-Path ([IO.Path]::GetTempPath()) ('forgejo-selftest-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force $tmp | Out-Null
  $emptyRules = Join-Path $tmp 'rules'
  New-Item -ItemType Directory -Force $emptyRules | Out-Null
  $noToken = Join-Path $tmp 'absent.token'
  $tmpLog = Join-Path $tmp 'deletes.jsonl'

  $errs = $null
  [System.Management.Automation.Language.Parser]::ParseFile($script:SelfPath, [ref]$null, [ref]$errs) | Out-Null
  Add-SelfTestCheck 'parse-clean' (@($errs).Count -eq 0) ('parse errors: ' + @($errs).Count)
  Add-SelfTestCheck 'self-path-resolves' ([bool]$script:SelfPath -and (Test-Path -LiteralPath $script:SelfPath)) "$($script:SelfPath)"

  Add-SelfTestCheck 'repo-spec-accepts-owner-name' ([bool](Test-RepoSpec 'dragos/uvocash-w19'))
  Add-SelfTestCheck 'repo-spec-rejects-bare-name' (-not [bool](Test-RepoSpec 'uvocash-w19'))
  Add-SelfTestCheck 'repo-spec-rejects-nested' (-not [bool](Test-RepoSpec 'a/b/c'))
  Add-SelfTestCheck 'repo-spec-rejects-space' (-not [bool](Test-RepoSpec 'a b/c'))
  Add-SelfTestCheck 'repo-spec-rejects-empty-name' (-not [bool](Test-RepoSpec 'dragos/'))

  Add-SelfTestCheck 'base-url-default' ($script:DefaultBaseUrl -eq 'http://homepi.taild1532d.ts.net:3000')

  $savedTok = [Environment]::GetEnvironmentVariable('FORGEJO_TOKEN_FILE', 'Process')
  $savedUrl = [Environment]::GetEnvironmentVariable('FORGEJO_URL', 'Process')
  $savedLog = [Environment]::GetEnvironmentVariable('FORGEJO_DELETES_LOG', 'Process')
  try {
    [Environment]::SetEnvironmentVariable('FORGEJO_URL', $null, 'Process')
    [Environment]::SetEnvironmentVariable('FORGEJO_TOKEN_FILE', $null, 'Process')
    $defPath = Get-ForgejoTokenPath
    [Environment]::SetEnvironmentVariable('FORGEJO_DELETES_LOG', $null, 'Process')
    $defLog = Get-DeletesLogPath
    [Environment]::SetEnvironmentVariable('FORGEJO_TOKEN_FILE', $noToken, 'Process')
    $ovPath = Get-ForgejoTokenPath
    $readMissing = Read-ForgejoToken
    [Environment]::SetEnvironmentVariable('FORGEJO_DELETES_LOG', $tmpLog, 'Process')
    $ovLog = Get-DeletesLogPath
  } finally {
    [Environment]::SetEnvironmentVariable('FORGEJO_TOKEN_FILE', $savedTok, 'Process')
    [Environment]::SetEnvironmentVariable('FORGEJO_URL', $savedUrl, 'Process')
    [Environment]::SetEnvironmentVariable('FORGEJO_DELETES_LOG', $savedLog, 'Process')
  }
  Add-SelfTestCheck 'base-url-follows-env-is-clean' ([bool]((Get-ForgejoBaseUrl -Override $script:DefaultBaseUrl) -eq $script:DefaultBaseUrl))
  Add-SelfTestCheck 'token-path-default' ($defPath -eq (Join-Path (Join-Path $env:USERPROFILE '.codai') 'forgejo.token')) "$defPath"
  Add-SelfTestCheck 'deletes-log-default-path' ($defLog -eq (Join-Path (Join-Path (Join-Path $env:USERPROFILE '.codai') 'coord') 'forgejo-deletes.jsonl')) "$defLog"
  Add-SelfTestCheck 'token-file-override-honoured' ($ovPath -eq $noToken)
  Add-SelfTestCheck 'deletes-log-override-honoured' ($ovLog -eq $tmpLog)
  Add-SelfTestCheck 'missing-token-reads-null' ($null -eq $readMissing)
  Add-SelfTestCheck 'refusal-message-names-SetToken' ([bool]((Get-TokenRefusal) -match '-SetToken'))

  $lib = Get-TicketLibPath
  Add-SelfTestCheck 'ticket-lib-present' ([bool]$lib -and (Test-Path -LiteralPath $lib)) "lib: $lib"

  $curlText = Get-DeleteCommandText -Base $script:DefaultBaseUrl -Repo 'dragos/uvocash-w19'
  $invokeText = Get-DeleteInvokeText -Repo 'dragos/uvocash-w19'
  Add-SelfTestCheck 'delete-text-stable' ($curlText -eq 'curl.exe -X DELETE http://homepi.taild1532d.ts.net:3000/api/v1/repos/dragos/uvocash-w19') "$curlText"
  $hint = New-TicketHint -Repo 'dragos/uvocash-w19'
  $pat = ''
  $m = [regex]::Match($hint, "-Match '([^']+)'")
  if ($m.Success) { $pat = $m.Groups[1].Value }
  Add-SelfTestCheck 'hint-regex-found' ([bool]$pat)
  Add-SelfTestCheck 'hint-regex-covers-curl-text' ([bool]($pat -and ($curlText -match $pat)))
  Add-SelfTestCheck 'hint-regex-covers-invoke-text' ([bool]($pat -and ($invokeText -match $pat)))
  Add-SelfTestCheck 'hint-names-the-issue-command' ([bool]($hint -match 'command-ticket\.ps1" -Issue'))

  $rec = New-DeleteRecord -Repo 'dragos/x' -Ticket $null -Outcome 'refused-no-ticket'
  $recOk = $false
  try {
    $o = $rec | ConvertFrom-Json
    $names = @($o.PSObject.Properties.Name)
    $recOk = ((@($names).Count -eq 4) -and ($names -contains 'ts') -and ($names -contains 'repo') -and ($names -contains 'ticket') -and ($names -contains 'outcome') -and ($null -eq $o.ticket))
  } catch { $recOk = $false }
  Add-SelfTestCheck 'delete-record-shape' $recOk "$rec"

  $c1 = Invoke-ChildProcess -ChildArgs @('-NoProfile', '-File', $script:SelfPath)
  Add-SelfTestCheck 'child-usage-exit-1' (($c1.Code -eq 1) -and ("$($c1.Out)" -match 'forgejo\.ps1')) ("exit " + $c1.Code)

  $c2 = Invoke-ChildProcess -ChildArgs @('-NoProfile', '-File', $script:SelfPath, '-List', '-Version')
  Add-SelfTestCheck 'child-verbs-exclusive' (($c2.Code -ne 0) -and ("$($c2.Out)" -match '(?i)parameter set')) ("exit " + $c2.Code)

  $c3 = Invoke-ChildProcess -ChildArgs @('-NoProfile', '-File', $script:SelfPath, '-List') -EnvSet @{ FORGEJO_TOKEN_FILE = $noToken; FORGEJO_DELETES_LOG = $tmpLog }
  Add-SelfTestCheck 'child-list-without-token-exit-2' (($c3.Code -eq 2) -and ("$($c3.Out)" -match '-SetToken')) ("exit " + $c3.Code)

  $c4 = Invoke-ChildProcess -ChildArgs @('-NoProfile', '-File', $script:SelfPath, '-DeleteRepo', 'dragos/uvocash-w19-nope') -EnvSet @{ FORGEJO_TOKEN_FILE = $noToken; CODAI_RULES_DIR = $emptyRules; FORGEJO_DELETES_LOG = $tmpLog }
  Add-SelfTestCheck 'child-delete-without-ticket-exit-3' (($c4.Code -eq 3) -and ("$($c4.Out)" -match '-Issue')) ("exit " + $c4.Code)

  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  if ($script:StFail -eq 0) {
    return @{ Code = 0; Message = ('FORGEJO SELFTEST PASS (' + $script:StPass + ' checks)') }
  }
  return @{ Code = 1; Message = ('FORGEJO SELFTEST FAIL (' + $script:StFail + ' failed of ' + ($script:StPass + $script:StFail) + ' checks)') }
}

$base = Get-ForgejoBaseUrl -Override $BaseUrl
$result = @{ Code = 1; Message = (Get-UsageText) }

switch ($PSCmdlet.ParameterSetName) {
  'SetToken' { $result = Invoke-SetTokenVerb }
  'Version' { $result = Invoke-VersionVerb -Base $base }
  'Whoami' { $result = Invoke-WhoamiVerb -Base $base }
  'List' { $result = Invoke-ListVerb -Base $base }
  'Delete' {
    $spec = "$DeleteRepo".Trim()
    if (-not (Test-RepoSpec $spec)) {
      $result = @{ Code = 4; Message = ('forgejo: -DeleteRepo wants <owner>/<name> (letters, digits, dot, underscore, dash), got: ' + $spec) }
    } else {
      $result = Invoke-DeleteVerb -Base $base -Repo $spec
    }
  }
  'SelfTest' { $result = Invoke-SelfTestVerb }
}

if ($result.Message) {
  foreach ($line in @($result.Message -split "`n")) { Write-Output $line }
}
exit [int]$result.Code
