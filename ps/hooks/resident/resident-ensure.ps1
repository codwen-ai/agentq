# resident-ensure.ps1 - make sure a resident hook server is listening; optionally REPLACE a running one.
#
# Why this file exists: the resident server hosts hook-pre.ps1 IN-PROCESS and reads the guard text ONCE
# at startup, so a change to hook-pre.ps1 or to the server itself does nothing until the server is
# replaced. That staleness is exactly how the `startMs` defect (the server recording its own uptime as
# the call's start, read by `agentq slo` as 318 162 h/day) outlived a first fix attempt. The launcher
# used to live only inside the installed session-start.ps1; it is here so it is version-controlled and
# so `install.ps1` can reuse it to restart the server after a code change.
#
# Silent by default (session-start.ps1 calls it and ANY stdout would corrupt the hook's JSON reply).
# Pass -Restart to stop the running server and start a fresh one; that mode prints one status line,
# which install.ps1 shows.
[CmdletBinding()]
param([switch]$Restart)
$ErrorActionPreference = 'Continue'

$here = $PSScriptRoot
$client = Join-Path $here 'hookc.exe'
$srv = Join-Path $here 'resident-server.ps1'
# Two roles share the server script: `pre` hosts hook-pre.ps1 (preToolUse, client hookc.exe) and `post`
# hosts hook-post.ps1 (postToolUse, client hookc-post.exe - the same binary under a name that selects
# post mode). One server process serves ONE request at a time, so the pre role runs several processes on
# the same pipe name (CODAI_HOOK_SERVERS, default 2): parallel agents no longer queue behind each other.
$preCount = 2
if ($env:CODAI_HOOK_SERVERS -match '^\d+$' -and [int]$env:CODAI_HOOK_SERVERS -ge 1) { $preCount = [int]$env:CODAI_HOOK_SERVERS }
$roles = @(
    [pscustomobject]@{ Pipe = 'codai-hookc'; Guard = 'hook-pre.ps1'; Count = $preCount; Client = $client }
    [pscustomobject]@{ Pipe = 'codai-hookc-post'; Guard = 'hook-post.ps1'; Count = 1; Client = (Join-Path $here 'hookc-post.exe') }
)

# The client is a compiled artifact (build-client.ps1); without it the harness command is the classic
# `powershell.exe -File hook-pre.ps1`, which is exactly what ran before the resident path existed.
if (-not (Test-Path -LiteralPath $client)) {
    if ($Restart) { "resident: no client at $client - nothing to do" }
    return
}
if (-not (Test-Path -LiteralPath $srv)) {
    if ($Restart) { "resident: missing $srv" }
    return
}

# Every pipe instance a role should hold: each server arms a pool of HOOKC_POOL instances (default 4,
# resident-server.ps1) on the shared name.
$pool = 4
if ($env:HOOKC_POOL -match '^\d+$' -and [int]$env:HOOKC_POOL -gt 0) { $pool = [int]$env:HOOKC_POOL }

# CIM, not Get-Process: Get-Process exposes NO CommandLine in pwsh 7, so such a filter matches nothing
# and would start a duplicate server (measured 2026-11-25). Match on the server path.
function Get-ResidentServers {
    $needle = $srv.ToLowerInvariant()
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { "$($_.CommandLine)".ToLowerInvariant().Contains($needle) })
}
# The pipe name is matched EXACTLY: `-like '*codai-hookc*'` also matched codai-hookc-post, so a running
# post server would have hidden a dead pre server.
# A live NAME is not a full role either: one surviving pre server keeps `codai-hookc` listed while the
# second is dead, and every pre call then queues behind the survivor (2026-12-31: pre p50 792 ms with
# 1 of 2 servers). The pipe file system lists a name once and reports its live instance count as the
# entry's length, under Windows PowerShell 5.1 as under pwsh 7.
function Get-PipeInstances([string]$Name) {
    try {
        $f = @(([IO.DirectoryInfo]::new('\\.\pipe\')).GetFiles("$Name*") | Where-Object { $_.Name -ieq $Name })
        if ($f.Count) { return [long]$f[0].Length }
    } catch { }
    0
}
function Test-Role($Role, $Proc) {
    $cl = "$($Proc.CommandLine)"
    $cl -match ("(?i)-PipeName\s+'?" + [regex]::Escape($Role.Pipe) + "'?(\s|$)")
}
# A server started without -Instance (the launcher in older session-start.ps1 copies) is instance 0.
function Get-InstanceNo($Proc) {
    if ("$($Proc.CommandLine)" -match "(?i)-Instance\s+'?(\d+)") { return [int]$Matches[1] }
    0
}
# Launch OUTSIDE the caller's process tree. Start-Process makes the server a child of whatever ran this
# script, so it lives in that program's job object, and the Copilot app's job is KILL_ON_JOB_CLOSE without
# breakaway (measured 2027-01-01). The app restarting, or the editor that ran session-start exiting, then takes
# the fleet's hook servers down with it. 2026-12-29/30: all three servers vanished inside one hour with nothing
# in their logs, and for two days every postToolUse paid the classic ~900 ms fallback while pre calls queued
# behind the single server session-start restarted. Win32_Process.Create makes WMI the parent, so the server
# belongs to no client's job (measured: inJob=False against True for a Start-Process launch). Start-Process
# stays the fallback when WMI is unavailable.
function Start-ResidentServer([string[]]$ServerArgs) {
    $exe = $null
    $cmd = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $exe = $cmd.Source } elseif ($PSVersionTable.PSEdition -eq 'Core') { $exe = Join-Path $PSHOME 'pwsh.exe' }
    if ($exe -and (Test-Path -LiteralPath $exe)) {
        $line = (@($exe) + $ServerArgs | ForEach-Object { if ($_ -match '[\s"]' -or $_ -eq '') { '"' + $_ + '"' } else { $_ } }) -join ' '
        try {
            $si = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
            $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $line; CurrentDirectory = $here; ProcessStartupInformation = $si } -ErrorAction Stop
            if ($r.ReturnValue -eq 0) { return }
        } catch { }
    }
    Start-Process pwsh -ArgumentList $ServerArgs -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
}

$hooksDir = Split-Path -Parent $here
$active = @($roles | Where-Object { Test-Path -LiteralPath (Join-Path $hooksDir $_.Guard) })
# verify-resident.ps1 owns the production pipe name while it runs (its installed-form case can only reach
# codai-hookc) and restores the servers itself when it ends. A server started meanwhile would answer its calls
# as if it were the copy under test. Its lock holds its pid; a lock whose process is gone, or older than a run
# can last, is a run that was killed half way and is ignored.
$verifyLock = Join-Path $here 'verify.lock'
if (-not $Restart -and [IO.File]::Exists($verifyLock)) {
    try {
        $vp = [int]([IO.File]::ReadAllText($verifyLock).Trim())
        $fresh = ([DateTime]::UtcNow - [IO.File]::GetLastWriteTimeUtc($verifyLock)).TotalMinutes -lt 15
        if ($fresh -and $vp -gt 0 -and (Get-Process -Id $vp -ErrorAction SilentlyContinue)) { return }
    } catch { }
}
$running = @()
if ($Restart) {
    foreach ($p in Get-ResidentServers) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 300
} else {
    # Fast path for session-start and the keeper: every role at full strength = nothing to do, and no CIM
    # query (~1 s under load). A short count (a server down, or one re-arming an instance) takes the slow
    # path, which counts the server PROCESSES and starts only the missing ones.
    if (@($active | Where-Object { (Get-PipeInstances $_.Pipe) -lt ($_.Count * $pool) }).Count -eq 0) { return }
    $running = Get-ResidentServers
}

$started = @()
foreach ($r in $active) {
    if (-not (Test-Path -LiteralPath $r.Client)) { continue }
    # Fill the missing instance NUMBERS: with #0 dead and #1 alive, the next server is #0 (not a second #1
    # writing #1's log).
    $mine = @($running | Where-Object { Test-Role $r $_ })
    $used = @($mine | ForEach-Object { Get-InstanceNo $_ })
    $need = $r.Count - $mine.Count
    for ($n = 0; $need -gt 0 -and $n -lt 64; $n++) {
        if ($used -contains $n) { continue }
        Start-ResidentServer @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $srv, '-GuardName', $r.Guard, '-PipeName', $r.Pipe, '-HostMode', 'subst', '-Instance', "$n")
        $started += "$($r.Pipe)#$n"
        $need--
    }
}
if ($Restart) { "resident: started hook servers $($started -join ', ')" }