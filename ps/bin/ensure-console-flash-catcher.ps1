# Keeps the console-flash catcher running: scheduled task entry point (every 15 min).
# If a catcher process is already alive, exits at once; otherwise starts it hidden.
# Deliberately launched by the task through wscript + hidden-run.vbs so the task itself never flashes.
$ErrorActionPreference = 'Continue'
$catcher = Join-Path $PSScriptRoot 'console-flash-catcher.ps1'
$log = Join-Path $PSScriptRoot 'console-flash-ensure.log'
$hb = Join-Path $PSScriptRoot 'console-flash-catcher.hb'

function Say([string]$m) {
    try { Add-Content -LiteralPath $log -Value ((Get-Date -Format o) + ' ' + $m) -ErrorAction Stop } catch { }
}

# already running? match the script path in any pwsh/powershell command line
try {
    # Freshness of the catcher's heartbeat is the liveness test: a process-line scan cannot tell the
    # catcher from its own ensure/job wrappers, whose command lines contain the same path.
    if (Test-Path $hb) {
        $age = ((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds
        $hbPid = ((Get-Content $hb -Raw -EA 0).Trim())
        if ($age -lt 180) {
            # Fresh heartbeat is not enough: a crashed process leaves the file fresh for a while.
            # The pid it wrote is the cheap second witness (Get-Process costs ~1 ms here).
            $alivePid = $false
            if ($hbPid -match '^\d+$') { $alivePid = [bool](Get-Process -Id ([int]$hbPid) -ErrorAction SilentlyContinue) }
            if ($alivePid) { Say ('alive (heartbeat ' + [int]$age + 's) pid=' + $hbPid); exit 0 }
            Say ('heartbeat ' + [int]$age + 's but pid ' + $hbPid + ' is gone - restarting')
        } else {
            Say ('stale heartbeat ' + [int]$age + 's - restarting')
        }
    } else { Say 'no heartbeat - starting' }

    if (-not (Test-Path $catcher)) { Say 'catcher script missing'; exit 2 }

    # A daemon outlives whoever starts it (2026-12-29). ShellExecute left the catcher in the CALLER's job object: the
    # console-flash suite resurrects it from inside a gate - a kill-on-close job (agentq run W2-4, a job-start runner's
    # own job, an app tool shell) - and that job's close killed the machine's catcher (pid 44360 lived 9 s past the
    # 10:08 gate) until this task's next tick. WMI creates it in no job of ours (ADR 0008/0041), through wscript +
    # hidden-run.vbs (a console program created by WMI gets a visible window). ShellExecute + Hidden stays the fallback.
    $vbs = Join-Path $PSScriptRoot 'hidden-run.vbs'
    $pw = (Get-Command pwsh -ErrorAction Stop).Source
    if ($IsWindows -and (Test-Path -LiteralPath $vbs)) {
        try {
            $cl = '"{0}" "{1}" "{2}" -NoProfile -ExecutionPolicy Bypass -File "{3}"' -f (Join-Path ([Environment]::SystemDirectory) 'wscript.exe'), $vbs, $pw, $catcher
            $su = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
            $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cl; CurrentDirectory = $PSScriptRoot; ProcessStartupInformation = $su } -OperationTimeoutSec 30 -ErrorAction Stop
            if ([int]$r.ReturnValue -eq 0 -and [int]$r.ProcessId -gt 0) { Say ('started outside any job object (WMI, launcher pid=' + $r.ProcessId + ')'); exit 0 }
            Say ('WMI create returned ' + $r.ReturnValue + ' - falling back to ShellExecute')
        } catch { Say ('WMI create failed (' + $_.Exception.Message + ') - falling back to ShellExecute') }
    }
    # ShellExecute + Hidden: its own hidden console, no inherited handles.
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $pw
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $catcher + '"'
    $psi.UseShellExecute = $true
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $psi.WorkingDirectory = $PSScriptRoot
    $p = [Diagnostics.Process]::Start($psi)
    Say ('started pid=' + $p.Id)
    exit 0
} catch {
    Say ('ERROR ' + $_.Exception.Message)
    exit 3
}
