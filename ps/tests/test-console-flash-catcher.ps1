# The console-flash catcher is the machine's safety net against visible cmd/powershell windows, and a
# safety net that dies silently is not one (2026-12-16: the catcher crashed and the ensure script kept
# "seeing" a heartbeat that a dead process had left behind). This suite proves the RESURRECTION path
# end to end where the catcher is installed: kill it, run the ensure script, require a NEW pid that is
# alive with a fresh heartbeat. Where the catcher is not installed (a fresh machine, another box) the
# live stages print SKIP - the source and registration checks still run.
[CmdletBinding()]
param(
  # PORTABILITY (2027-01-01): null-safe so the platform guard below is REACHABLE where $env:USERPROFILE
  # is unset - Join-Path with a null path throws at parameter BINDING, before any body line could skip.
  [string]$Bin = $(if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.copilot\bin' })
)
$ErrorActionPreference = 'Continue'
# PORTABILITY (2027-01-01): this suite's subject - console windows, the desktop heap and the WSH launcher - exists only on Windows. On any other host it SKIPS instead of failing the gate there
# (job 20270101-131642-b5c7a4, ws-agentq-lx: exit 1, exit 1). Same predicate as run-all.ps1:657 -
# $IsWindows is a PS7 automatic variable and is $null under 5.1 (Windows-only), so resolve it explicitly.
$isWinHost = if ($PSVersionTable.PSEdition -eq 'Core') { [bool]$IsWindows } else { $true }
if (-not $isWinHost) { Write-Host 'SKIP console flash catcher: not Windows (console windows, desktop heap and WSH exist only here)'; exit 0 }
$fail = 0
function Check([string]$n, [bool]$ok, [string]$d = '') {
  if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fail++ }
}
$src = Join-Path $PSScriptRoot '..\bin'

# 1. versioned sources exist and parse (a broken copy is a net with a hole in it)
foreach ($f in 'console-flash-catcher.ps1', 'ensure-console-flash-catcher.ps1', 'register-console-flash-catcher.ps1') {
  $p = Join-Path $src $f
  Check "source $f present" (Test-Path $p) $p
  if (Test-Path $p) {
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$t, [ref]$e)
    Check "source $f parses" (@($e).Count -eq 0) (($e | Select-Object -First 1).Message)
  }
}

# 2. the register script pins BOTH halves of the no-flash convention
$regPath = Join-Path $src 'register-console-flash-catcher.ps1'
if (Test-Path $regPath) {
  $reg = Get-Content $regPath -Raw
  Check 'register script routes the task through hidden-run.vbs' ($reg -match 'hidden-run') ''
  Check 'register script points at the ensure script' ($reg -match 'ensure-console-flash-catcher') ''
}

# 2b. the ensure script starts the catcher OUTSIDE any job object (2026-12-29). Through ShellExecute it stayed in the
# CALLER's job: this suite resurrects it from inside a gate, a kill-on-close job, and the gate's end killed the machine's
# catcher (pid 44360 lived 9 s past the 10:08 gate) until the task's next tick.
$ensSrc = Get-Content (Join-Path $src 'ensure-console-flash-catcher.ps1') -Raw
$wmiAt = $ensSrc.IndexOf('Win32_Process'); $sheAt = $ensSrc.IndexOf('UseShellExecute = $true')
Check 'ensure starts the catcher through WMI (no job object), ShellExecute only as the fallback' ($wmiAt -ge 0 -and $ensSrc -match 'MethodName Create' -and $ensSrc -match 'hidden-run' -and $sheAt -gt $wmiAt) "wmi@$wmiAt shellexecute@$sheAt"

# 3. resurrection, only where a catcher is actually running
$hb = Join-Path $Bin 'console-flash-catcher.hb'
$ensure = Join-Path $Bin 'ensure-console-flash-catcher.ps1'
# Self-match trap (measured 2026-12-16): this suite's OWN file name contains the string it searches
# for, so a naive -match killed the suite's own process (exit -1, the real catcher untouched). Exclude
# the current process, this suite and the ensure/register helpers by name.
$live = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
  $_.ProcessId -ne $PID -and
  $_.CommandLine -match '(?<![\w-])console-flash-catcher\.ps1' -and
  $_.CommandLine -notmatch 'ensure-|register-|test-|testconsole'
  })
if (-not (Test-Path $ensure)) {
  Write-Host 'SKIP resurrection: catcher not installed on this machine'
} else {
  # No live catcher is NOT a reason to skip: a dead catcher is exactly what this stage must heal
  # (measured 2026-12-16 - a crashed catcher left the net down and the skip reported it as fine).
  $oldPid = ((Get-Content $hb -Raw -ErrorAction SilentlyContinue) + '').Trim()
  foreach ($p in $live) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Seconds 1
  & pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ensure | Out-Null
  $ok = $false; $newPid = ''
  for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    if (-not (Test-Path $hb)) { continue }
    $newPid = ((Get-Content $hb -Raw -ErrorAction SilentlyContinue) + '').Trim()
    if ($newPid -match '^\d+$' -and $newPid -ne $oldPid -and (Get-Process -Id ([int]$newPid) -ErrorAction SilentlyContinue)) { $ok = $true; break }
  }
  Check 'ensure resurrects the catcher (new pid, alive, fresh heartbeat)' $ok "old=$oldPid new=$newPid"
  $age = if (Test-Path $hb) { ((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds } else { 9999 }
  Check 'heartbeat is fresh after resurrection' ($age -lt 60) "age=$([int]$age)s"
  # 2b, live: only where the installed ensure IS this source - until the install, the old one runs here.
  if ((Get-FileHash -LiteralPath $ensure).Hash -ne (Get-FileHash -LiteralPath (Join-Path $src 'ensure-console-flash-catcher.ps1')).Hash) {
    Write-Host 'SKIP job-object check: the installed ensure differs from this source (install pending)'
  } elseif ($ok) {
    if (-not ('AqCatcherTest.Native' -as [type])) {
      Add-Type -Namespace AqCatcherTest -Name Native -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
[DllImport("kernel32.dll", SetLastError=true)] public static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
[DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
'@
    }
    $h = [AqCatcherTest.Native]::OpenProcess(0x1000, $false, [int]$newPid); $inJob = $null
    if ($h -ne [IntPtr]::Zero) { $r = $false; if ([AqCatcherTest.Native]::IsProcessInJob($h, [IntPtr]::Zero, [ref]$r)) { $inJob = $r }; [void][AqCatcherTest.Native]::CloseHandle($h) }
    Check 'the resurrected catcher runs in no job object (it outlives the gate that resurrected it)' ($inJob -eq $false) "inJob=$inJob pid=$newPid"
  }
}

# 4. task readback, only where the task exists
$q = & schtasks.exe /query /tn codai-console-flash-catcher /fo list /v 2>$null | Out-String
if ($LASTEXITCODE -eq 0) {
  Check 'task action goes through wscript hidden-run' ($q -match 'hidden-run') ''
  Check 'task action points at the ensure script' ($q -match 'ensure-console-flash-catcher') ''
} else {
  Write-Host 'SKIP task readback: codai-console-flash-catcher not registered on this machine'
}

# 5. app-error contract (owner, 2026-12-17): the "<exe> - Application Error (0xc0000142)" dialogs MUST
# stay VISIBLE - the catcher OBSERVES them (APPERROR record with the blocked process + parent chain)
# and never dismisses. A dismissal regression would re-hide the signal the owner wants to see.
$catSrc = Get-Content (Join-Path $src 'console-flash-catcher.ps1') -Raw
Check 'app-error titles are matched (Test-AppErrorTitle)' ($catSrc -match 'function Test-AppErrorTitle') ''
Check 'app-error events are recorded (kind=APPERROR)' ($catSrc -match "kind='APPERROR'") ''
Check 'app-error records say the dialog was KEPT VISIBLE' ($catSrc -match 'kept-visible') ''
Check 'the catcher never dismisses a dialog (no Dismiss call)' ($catSrc -notmatch 'Dismiss\(') ''
Check 'the catcher samples session resources (SessionObjects)' ($catSrc -match 'SessionObjects') ''
Check 'the catcher counts console windows at each event (CountConsoles)' ($catSrc -match 'CountConsoles') ''

# 6. v8 dead-console probe, BEHAVIOURAL (2026-12-29): the catcher's own C# is compiled under another name and run
# against a console host this suite creates and kills - never a host another process owns. A client survives its
# host's death (measured), and DeadConsoles must name it; a live client must not be named.
Check 'dead-console records are written (kind=DEADCONSOLE)' ($catSrc -match "kind='DEADCONSOLE'") ''
$isWinHost = if ($PSVersionTable.PSEdition -eq 'Core') { [bool]$IsWindows } else { $true }
if (-not $isWinHost) { Write-Host 'SKIP dead-console probe: not Windows' }
else {
  $csSrc = [regex]::Match($catSrc, "(?s)\`$cs = @'\r?\n(.*?)\r?\n'@").Groups[1].Value
  $probeType = 'FlashCatcherT' + [guid]::NewGuid().ToString('N').Substring(0, 8)
  Add-Type -TypeDefinition $csSrc.Replace('public static class FlashCatcher', "public static class $probeType") -Language CSharp
  $F = $probeType -as [type]
  $dh = $F::DesktopHeap()
  if ($dh[1] -le 0) { Write-Host 'SKIP desktop heap: this process has no desktop' }
  else { Check 'DesktopHeap reads a committed size inside the configured heap' ($dh[0] -gt 0 -and $dh[0] -le $dh[1]) "committed=$($dh[0]) heap=$($dh[1])" }
  $names = [string[]]@('pwsh.exe')
  Check 'a live console client is not reported dead' (@($F::DeadConsoles($names, 0) | Where-Object { $_[0] -eq $PID }).Count -eq 0) ''
  Check 'CmdLine reads a command line from the kernel' ("$($F::CmdLine($PID))" -match '(?i)pwsh') "got: $($F::CmdLine($PID))"
  # v10 (2026-12-29): the top handle holders, biggest first, with the command line of a holder of CmdMin+ - the
  # 16.8-17.1M-handle week (12-17..12-26) had no record naming the holder. Synthetic rows; this process stands in.
  $thSrc = [regex]::Match($catSrc, '(?s)function Get-TopHandleHolders.*?\r?\n\}').Value
  Check 'v10 Get-TopHandleHolders is in the catcher' ([bool]$thSrc) ''
  if ($thSrc) {
    Invoke-Expression $thSrc.Replace('[FlashCatcher]', "[$probeType]")
    $rows = @([pscustomobject]@{ pid = 11; name = 'small'; handles = 40 }, [pscustomobject]@{ pid = $PID; name = 'hog'; handles = 2000000 },
      [pscustomobject]@{ pid = 12; name = 'mid'; handles = 900 }, [pscustomobject]@{ pid = 13; name = 'tiny'; handles = 7 })
    $top = @(Get-TopHandleHolders $rows 3 1000000)
    Check 'v10 the top handle holders come biggest first, N of them' ((@($top | ForEach-Object { $_.pid }) -join ',') -eq "$PID,12,11") (($top | ConvertTo-Json -Compress))
    Check 'v10 a holder of CmdMin+ handles is named with its command line (from the kernel)' ($top.Count -ge 1 -and "$($top[0].cmd)" -match '(?i)pwsh') (($top | ConvertTo-Json -Compress))
    Check 'v10 a holder below CmdMin carries no command line' ($top.Count -ge 2 -and -not $top[1].Contains('cmd')) (($top | ConvertTo-Json -Compress))
  }
  Check 'v10 the resource sample and every APPERROR record carry the top holders' ($catSrc -match "kind='sample';[^\r\n]*top=\`$top" -and $catSrc -match "kind='APPERROR';[^\r\n]*top=@\(\`$topNow\)") ''
  # v9: a client that has not connected yet holds its CREATOR's pid (flag 2) - a suspended one never connects.
  # Its creator is alive and is no console host; v8 reported exactly this as a dead console.
  $suspType = 'SuspT' + [guid]::NewGuid().ToString('N').Substring(0, 8)
  Add-Type -TypeDefinition (@'
using System; using System.Runtime.InteropServices;
public static class SUSPTYPE {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct SI { public int cb; public string r, d, t; public int x, y, xs, ys, xc, yc, fa, fl; public short sw, r2; public IntPtr r3, hi, ho, he; }
  [StructLayout(LayoutKind.Sequential)] struct PI { public IntPtr hp, ht; public int pid, tid; }
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool CreateProcessW(string app, System.Text.StringBuilder cmd, IntPtr pa, IntPtr ta, bool inh, uint flags, IntPtr env, string cwd, ref SI si, out PI pi);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr h, uint c);
  static IntPtr last;
  public static int Start(string cmd) { var si = new SI(); si.cb = Marshal.SizeOf(typeof(SI)); PI pi; if (!CreateProcessW(null, new System.Text.StringBuilder(cmd), IntPtr.Zero, IntPtr.Zero, false, 0x4, IntPtr.Zero, null, ref si, out pi)) return -1; last = pi.hp; CloseHandle(pi.ht); return pi.pid; }
  public static void Kill() { if (last != IntPtr.Zero) { TerminateProcess(last, 1); CloseHandle(last); last = IntPtr.Zero; } }
}
'@).Replace('SUSPTYPE', $suspType)
  $S = $suspType -as [type]
  $sp = $S::Start("$env:SystemRoot\System32\cmd.exe /c exit")
  try {
    if ($sp -le 0) { Write-Host 'SKIP unconnected-client probe: could not create a suspended process' }
    else {
      $raw = $F::ConsoleHostRaw($sp)
      Check 'a suspended client holds its creator''s pid with flag 2' (($raw -band 3) -eq 2 -and ($raw -band [long]-4) -eq $PID) ('raw=0x{0:x} me={1}' -f $raw, $PID)
      Check 'an unconnected client is not reported dead (v9)' (@($F::DeadConsoles([string[]]@('cmd.exe'), 0) | Where-Object { $_[0] -eq $sp }).Count -eq 0) ''
    }
  } finally { $S::Kill() }
  $victim = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep -Seconds 60' -WindowStyle Hidden -PassThru
  try {
    $vh = 0; $vhp = $null
    for ($i = 0; $i -lt 20 -and -not $vhp; $i++) {
      Start-Sleep -Milliseconds 500
      $vh = $F::ConsoleHostPid($victim.Id)
      if ($vh -gt 0) { $vhp = Get-CimInstance Win32_Process -Filter "ProcessId=$vh" -ErrorAction SilentlyContinue }
    }
    # only a host created FOR the victim (its child) is ever killed
    if (-not $vhp -or $vhp.Name -notin 'conhost.exe', 'OpenConsole.exe' -or [int]$vhp.ParentProcessId -ne $victim.Id) {
      Write-Host "SKIP dead-console probe: the victim's console host is not its own (host=$vh $($vhp.Name))"
    } else {
      Check 'the victim is not dead before its host is killed' (@($F::DeadConsoles($names, 0) | Where-Object { $_[0] -eq $victim.Id }).Count -eq 0) ''
      Stop-Process -Id $vh -Force
      $hit = $false
      for ($i = 0; $i -lt 10 -and -not $hit; $i++) { Start-Sleep -Milliseconds 300; $hit = @($F::DeadConsoles($names, 0) | Where-Object { $_[0] -eq $victim.Id -and $_[1] -eq $vh }).Count -eq 1 }
      Check 'a client whose console host was killed stays alive' (-not $victim.HasExited) ''
      Check 'DeadConsoles names that client and its dead host' $hit "victim=$($victim.Id) host=$vh"
      Check 'a client younger than minAgeSec is not judged yet' (@($F::DeadConsoles($names, 3600) | Where-Object { $_[0] -eq $victim.Id }).Count -eq 0) ''
    }
  } finally { Stop-Process -Id $victim.Id -Force -ErrorAction SilentlyContinue }
}

if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
