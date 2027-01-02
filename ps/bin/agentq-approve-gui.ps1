#requires -Version 5.1
<#
.SYNOPSIS
  The WINDOW behind `agentq approve`: shows exactly which paths an edit ticket would unlock, and
  mints it when the owner clicks Approve.

.DESCRIPTION
  Started by agentq-approve.ps1 (pwsh -STA -File ... -Request <path>) once per request. It reads the
  request record, shows a small WPF window, and on Approve runs the ticket script in a NEW console -
  the only place a ticket can be minted, because the mint needs a real interactive console and the
  caller's is redirected.

  UAC (owner, 2027-01-02): that console starts ELEVATED, so Windows raises its UAC consent prompt
  before anything is minted - the approval cannot execute without it. -NoUac skips only the
  elevation, for an account that cannot elevate; the window, its buttons and the mint's own Windows
  Hello / typed-YES prompt are unchanged. A declined UAC answers `denied` (the verdict says
  `uac-declined`).

  TEST windows: -TestClick / -OffScreen draw the window OFF any monitor (-32000,-32000, not
  activated, no taskbar button). Until 2027-01-02 it was on screen and the click suite runs inside
  gate passes, so the owner saw real approval windows flash and vanish on his desktop.

  Reads the request   :  <home>\approvals\<id>.json      (written by agentq-approve.ps1)
  Writes the verdict  :  <home>\approvals\<id>.verdict.json
                         { verdict: approved|denied, at, by, ticket_exit, mint_ms, why? }

  -AutoApprove / -AutoDeny answer without a window: they exist so the whole decision + mint path is
  testable (and usable from a script), never to replace the owner's click. Closing the window is a
  denial - silence is never consent.

  Exit: 0 approved and minted, 3 denied, 5 approved but the mint failed, 2 the request is unreadable.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $true)][string]$Request,
    [switch]$AutoApprove,
    [switch]$AutoDeny,
    # Print, as one JSON line, exactly what the window WOULD show and what Approve WOULD mint, then exit 0
    # with no verdict: the text the owner reads is testable without a desktop.
    [switch]$Describe,
    # TEST ONLY: show the real window and raise the real Click of that button ('ok' = Approve, 'no' =
    # Deny) once it is drawn. -AutoApprove never touches a button, which is how a dead Approve button
    # shipped (2027-01-01). A click that does not close the window within 8 s exits 9, no verdict.
    # The mint then runs without a console window, like -AutoApprove. No more power than -AutoApprove.
    [ValidateSet('', 'ok', 'no')][string]$TestClick = '',
    # TEST ONLY: draw the window OFF any monitor (with -TestClick, or alone). A suite must never put
    # an approval window on the owner's screen: the click suite runs inside gate passes and the owner
    # saw real windows flash and vanish on his desktop (reported 2027-01-02).
    [switch]$OffScreen,
    # Skip the elevation of the interactive mint (its UAC prompt). Only for an account that cannot
    # elevate; the window, its buttons and the mint's own Windows Hello / typed-YES prompt are
    # unchanged (owner asked for the UAC prompt, 2027-01-02).
    [switch]$NoUac,
    # Overrides for tests / a non-standard install root.
    [string]$TicketScript,
    [switch]$Help
)

$ErrorActionPreference = 'Continue'
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) { $PSNativeCommandUseErrorActionPreference = $false }
$script:AqNoUac = [bool]$NoUac

if ($Help) { Get-Help $PSCommandPath -Detailed; exit 0 }

function Write-AqGuiErr([string]$m) { [Console]::Error.WriteLine("agentq approve (window): $m") }

function Write-AqGuiAtomic([string]$Path, [string]$Text) {
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, $Text, [Text.UTF8Encoding]::new($false))
    Move-Item -Force -LiteralPath $tmp -Destination $Path
}

# Waits for the interactive mint and keeps its console on screen. The catcher hides a new console in
# 5-20 ms, before pwsh has set the exempting title, so the owner never saw Windows Hello / the YES
# prompt (live test 2027-01-01 07:50Z: HIDE logged, mint waited unseen). Found by its title, re-shown.
function Wait-AqGuiMintConsole($p) {
    # .Handle can be denied for an ELEVATED child (UIPI); it was only a nudge and the wait loop below
    # is what matters - a throw here would strand the mint.
    try { $null = $p.Handle } catch { }
    if (-not ('AqGui.Win' -as [type])) {
        Add-Type -Namespace 'AqGui' -Name 'Win' -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(IntPtr cls, string title); [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n); [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);'
    }
    $front = $false
    while (-not $p.WaitForExit(150)) {
        $h = [AqGui.Win]::FindWindow([IntPtr]::Zero, 'Codwen approval')
        if ($h -eq [IntPtr]::Zero) { continue }
        if (-not [AqGui.Win]::IsWindowVisible($h)) { [void][AqGui.Win]::ShowWindow($h, 5); $front = $false }
        if (-not $front) { [void][AqGui.Win]::SetForegroundWindow($h); $front = $true }
    }
    return [int]$p.ExitCode
}

# Runs the ONE command that can mint the ticket, in its own console (a real one: Start-Process with
# no -NoNewWindow creates it), and returns its exit code. The scope goes as ONE comma-joined value,
# which is the form the ticket script documents and splits itself.
# -NoWindow: the INTERACTIVE path keeps the real console (the typed-YES fallback needs it), but an
# AUTO path (an answer with no human at the keyboard) must not flash a console window - measured
# 2026-12-16: the gate suite drives -AutoApprove, and each mint opened one visible WindowsTerminal.
function Invoke-AqGuiMint([string[]]$globs, [double]$hours, [string]$ticket, [switch]$NoWindow) {
    if (-not (Test-Path -LiteralPath $ticket)) {
        Write-AqGuiErr "the ticket script is missing: $ticket"
        return 127
    }
    $argv = @('-NoProfile', '-File', $ticket, '-Issue', '-Hours', "$hours", '-Scope', ($globs -join ','))
    if ($NoWindow) { $p = Start-Process -FilePath 'pwsh' -ArgumentList $argv -Wait -PassThru -NoNewWindow }
    else {
        # The interactive mint needs a real console for the owner's typed YES (the AUTO path above
        # already passes -NoWindow). That console is EXEMPT from the catcher's auto-hide by its title -
        # 'Codwen approval' - so a deliberate window is never hidden under the owner's hands
        # (console-flash-catcher.ps1, 2026-12-17).
        $scopeJoined = ($globs -join ',')
        # UAC (owner, 2027-01-02): the interactive mint starts ELEVATED, so Windows raises its UAC
        # consent prompt before anything is minted. -NoUac skips only that elevation; a declined UAC
        # comes back as -2 and the caller answers "denied".
        $elevate = -not $script:AqNoUac
        try {
            if ($scopeJoined -notmatch "'" -and $ticket -notmatch "'") {
                $cmd = "`$Host.UI.RawUI.WindowTitle='Codwen approval'; & '$ticket' -Issue -Hours $hours -Scope '$scopeJoined'"
                if ($elevate) {
                    # console-visible-ok: the owner's UAC + typed-YES mint; the title 'Codwen approval' is the catcher's exemption key.
                    $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-Command', $cmd) -PassThru -Verb RunAs -ErrorAction Stop
                } else {
                    # console-visible-ok: the owner's typed-YES mint without elevation (-NoUac); same exemption key.
                    $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-Command', $cmd) -PassThru -ErrorAction Stop
                }
                return (Wait-AqGuiMintConsole $p)
            } else {
                if ($elevate) {
                    # console-visible-ok: the owner's UAC + typed-YES mint; argv form when a value cannot be single-quoted.
                    $p = Start-Process -FilePath 'pwsh' -ArgumentList $argv -Wait -PassThru -Verb RunAs -ErrorAction Stop
                } else {
                    # console-visible-ok: the owner's typed-YES mint without elevation (-NoUac); argv form.
                    $p = Start-Process -FilePath 'pwsh' -ArgumentList $argv -Wait -PassThru -ErrorAction Stop
                }
            }
        } catch {
            Write-AqGuiErr "could not start the mint (UAC declined, or elevation unavailable on this account): $($_.Exception.Message)"
            return -2
        }
    }
    return [int]$p.ExitCode
}

# The COMMAND-ticket mint. The values (a regex, a free-text reason) can hold spaces and quotes, which
# an argv joined by Start-Process would break, so the whole call travels as ONE -EncodedCommand. The
# exit code starts at 97 and a throw exits 98: a mint that did not say 0 itself is never a success.
function Invoke-AqGuiMintCommand([string[]]$patterns, [double]$hours, [string]$reason, [string]$ticket, [switch]$NoWindow) {
    if (-not (Test-Path -LiteralPath $ticket)) {
        Write-AqGuiErr "the ticket script is missing: $ticket"
        return 127
    }
    $q = { param($s) "'" + (([string]$s) -replace "'", "''") + "'" }
    $matchList = (@($patterns) | ForEach-Object { & $q $_ }) -join ','
    $h = $hours.ToString([Globalization.CultureInfo]::InvariantCulture)
    $call = "& $(& $q $ticket) -Issue -Hours $h -Reason $(& $q $reason) -Match $matchList"
    $body = "`$global:LASTEXITCODE = 97; try { $call } catch { [Console]::Error.WriteLine(`"`$_`"); exit 98 }; exit `$LASTEXITCODE"
    if (-not $NoWindow) { $body = "`$Host.UI.RawUI.WindowTitle='Codwen approval'; " + $body }
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($body))
    if ($NoWindow) { $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-EncodedCommand', $enc) -Wait -PassThru -NoNewWindow }
    else {
        # UAC (owner, 2027-01-02): the command mint starts ELEVATED too; -NoUac skips only the
        # elevation, and a declined UAC is -2 ("denied"), never a failed approval.
        $elevate = -not $script:AqNoUac
        try {
            if ($elevate) {
                # console-visible-ok: the owner's UAC + Windows Hello / typed-YES mint; the title 'Codwen approval' is the catcher's exemption key.
                $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-EncodedCommand', $enc) -PassThru -Verb RunAs -ErrorAction Stop
            } else {
                # console-visible-ok: the owner's Windows Hello / typed-YES mint without elevation (-NoUac); same exemption key.
                $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-EncodedCommand', $enc) -PassThru -ErrorAction Stop
            }
        } catch {
            Write-AqGuiErr "could not start the command mint (UAC declined, or elevation unavailable on this account): $($_.Exception.Message)"
            return -2
        }
        return (Wait-AqGuiMintConsole $p)
    }
    return [int]$p.ExitCode
}

# The same rule agentq-approve.ps1 uses to turn one command into its pattern. The window recomputes it:
# a request whose `command` text does not produce its `match` is NOT shown as that command.
function ConvertTo-AqGuiExactPattern([string]$c) {
    return '(?-i)\A' + ([regex]::Escape($c) -replace ',', '\x2c') + '\z'
}

function Write-AqGuiVerdict([string]$verdictPath, [string]$verdict, [int]$mintExit, [long]$mintMs, [string]$why) {
    $rec = [ordered]@{
        verdict     = $verdict
        at          = (Get-Date).ToUniversalTime().ToString('o')
        by          = 'owner'
        ticket_exit = $mintExit
        mint_ms     = $mintMs
    }
    if ($why) { $rec.why = $why }
    Write-AqGuiAtomic $verdictPath ($rec | ConvertTo-Json -Compress)
}

if (-not (Test-Path -LiteralPath $Request)) { Write-AqGuiErr "request not readable: $Request"; exit 2 }
try { $r = Get-Content -LiteralPath $Request -Raw | ConvertFrom-Json -DateKind String }
catch { Write-AqGuiErr "request is not valid JSON: $Request"; exit 2 }

$dir = Split-Path -Parent $Request
$id = if ($r.PSObject.Properties['id'] -and $r.id) { "$($r.id)" } else { [IO.Path]::GetFileNameWithoutExtension($Request) }
$verdictPath = Join-Path $dir "$id.verdict.json"
$globs = @($r.scope | ForEach-Object { ([string]$_ -split ',') } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
# kind 'command' = a command ticket (match[] is what gets minted; `command` is the plain text of an
# exact request; wider = the owner is asked for a pattern). Anything else is an edit ticket.
$isCommand = ($r.PSObject.Properties['kind'] -and "$($r.kind)" -ceq 'command')
$patterns = @()
if ($isCommand -and $r.PSObject.Properties['match']) { $patterns = @($r.match | ForEach-Object { "$_" } | Where-Object { $_ }) }
$wider = [bool]($isCommand -and $r.PSObject.Properties['wider'] -and $r.wider)
$commandText = if ($isCommand -and $r.PSObject.Properties['command']) { "$($r.command)" } else { '' }
# An exact request whose plain text is missing is shown as what it really mints: a pattern.
if ($isCommand -and -not $commandText) { $wider = $true }
# What the owner reads must be what gets minted. The request is a plain JSON file any process of this
# user can write, so a `command` line is only trusted when it is EXACTLY what the pattern covers;
# otherwise the pattern itself is shown, marked as wider.
if ($isCommand -and $commandText) {
    if ($patterns.Count -ne 1 -or $patterns[0] -cne (ConvertTo-AqGuiExactPattern $commandText)) { $wider = $true; $commandText = '' }
}
$hours = if ($r.PSObject.Properties['hours'] -and $r.hours) { [double]$r.hours } elseif ($isCommand) { 1 } else { 2 }
$purpose = if ($r.PSObject.Properties['purpose']) { "$($r.purpose)" } else { '' }
$session = if ($r.PSObject.Properties['session']) { "$($r.session)" } else { '?' }
$repo = if ($r.PSObject.Properties['repo']) { "$($r.repo)" } else { '?' }
$hostName = if ($r.PSObject.Properties['host']) { "$($r.host)" } else { $env:COMPUTERNAME }
if (-not $TicketScript) { $TicketScript = Join-Path $env:USERPROFILE $(if ($isCommand) { '.copilot\hooks\command-ticket.ps1' } else { '.copilot\hooks\rules-ticket.ps1' }) }
if ($isCommand -and $patterns.Count -eq 0) { Write-AqGuiErr "a command request without a pattern: $Request"; exit 2 }
# The ONE text the window puts in its box, and the one -Describe prints.
$shown = if ($isCommand) { if ($wider) { $patterns -join "`r`n" } else { $commandText } } else { $globs -join "`r`n" }
if ($Describe) {
    [ordered]@{ kind = $(if ($isCommand) { 'command' } else { 'edit' }); wider = $wider; shown = $shown; mints = @(if ($isCommand) { $patterns } else { $globs }); hours = $hours; uac = [bool](-not $script:AqNoUac) } | ConvertTo-Json -Compress
    exit 0
}

if ($AutoDeny) {
    Write-AqGuiVerdict $verdictPath 'denied' -1 0 'answered by -AutoDeny'
    exit 3
}

if ($AutoApprove) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $code = if ($isCommand) { Invoke-AqGuiMintCommand $patterns $hours $purpose $TicketScript -NoWindow } else { Invoke-AqGuiMint $globs $hours $TicketScript -NoWindow }
    $sw.Stop()
    Write-AqGuiVerdict $verdictPath 'approved' $code $sw.ElapsedMilliseconds ''
    Write-Output "approved (mint exit $code)"
    if ($code -eq 0) { exit 0 }
    exit 5
}

# ---- the window ---------------------------------------------------------------------------------
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName WindowsBase

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        Title="Codwen - approve an edit ticket" Width="580" SizeToContent="Height"
        WindowStartupLocation="CenterScreen" ResizeMode="NoResize">
  <StackPanel Margin="16">
    <TextBlock Name="head" FontSize="15" FontWeight="SemiBold" Text="An agent asks for an edit ticket"/>
    <TextBlock Name="warn" Margin="0,10,0,0" TextWrapping="Wrap" FontWeight="Bold" Foreground="Firebrick" Visibility="Collapsed"/>
    <TextBlock Name="intro" Margin="0,10,0,4" TextWrapping="Wrap"
               Text="Approving makes exactly these paths editable, on this machine, until the ticket expires:"/>
    <TextBox Name="scope" IsReadOnly="True" AcceptsReturn="True" Height="96" TextWrapping="Wrap"
             VerticalScrollBarVisibility="Auto" FontFamily="Consolas" Background="WhiteSmoke"/>
    <TextBlock Name="why" Margin="0,10,0,0" TextWrapping="Wrap"/>
    <TextBlock Name="who" Margin="0,10,0,0" Foreground="DimGray" TextWrapping="Wrap"/>
    <TextBlock Name="note" Margin="0,12,0,0" Foreground="DimGray" TextWrapping="Wrap"
               Text="Approve raises a UAC prompt, then asks Windows Hello (a typed YES if Hello is unavailable), and only then mints the ticket here. Nothing is editable before that. Deny, Esc, or closing this window, denies the request."/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
      <Button Name="ok" Content="Approve" Width="112" Height="32" IsDefault="True"/>
      <Button Name="no" Content="Deny" Width="112" Height="32" Margin="8,0,0,0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

try {
    $w = [Windows.Markup.XamlReader]::Parse($xaml)
} catch {
    # No desktop / no WPF: fail CLOSED, and say why (no remote surface can answer yet).
    Write-AqGuiErr "cannot show the window ($($_.Exception.Message)) - denying; the hub and the phone are only notified for now, so ask again from a desktop session of this PC"
    Write-AqGuiVerdict $verdictPath 'denied' -1 0 'window-unavailable'
    exit 3
}

# A suite must never put this window on the owner's screen: -TestClick / -OffScreen draw it OFF any
# monitor (-32000,-32000 is off the virtual desktop), unactivated, with no taskbar button. The click
# suite runs inside gate passes and until 2027-01-02 it was ON screen: the owner saw real approval
# windows flash and vanish on his desktop. Everything the suites assert - the real window, the real
# button Click, the close-or-not verdict - is unchanged off screen.
if ($TestClick -or $OffScreen) {
    $w.WindowStartupLocation = 'Manual'
    $w.Left = -32000
    $w.Top = -32000
    $w.ShowActivated = $false
    $w.ShowInTaskbar = $false
}

$w.FindName('scope').Text = $shown
$w.FindName('why').Text = 'Why: ' + $(if ($purpose) { $purpose } else { '(not stated)' })
$w.FindName('who').Text = "Requested by $session on $hostName in $repo; valid up to $hours h once approved. Ticket id $id."
if ($isCommand) {
    $w.Title = 'Codwen - approve a command ticket'
    $w.FindName('head').Text = 'An agent asks to run a command the guard blocks'
    $w.FindName('note').Text = 'Approve raises a UAC prompt, then asks Windows Hello (a typed YES if Hello is unavailable), and only then mints the ticket here. The command stays blocked before that. Deny, Esc, or closing this window, denies the request.'
    if ($wider) {
        # A pattern is never shown as if it were one command: the owner must see it is wider.
        $w.FindName('warn').Text = 'WIDER THAN ONE COMMAND: this is a pattern. EVERY command it matches passes the hard block until the ticket expires.'
        $w.FindName('warn').Visibility = 'Visible'
        $w.FindName('intro').Text = 'Approving lets agents run every command that matches, on this machine, until the ticket expires:'
    }
    else {
        $w.FindName('intro').Text = 'Approving lets agents run exactly this command, on this machine, until the ticket expires:'
    }
}

$script:aqAnswer = $null
# Approve must CLOSE the window: the mint (Windows Hello) only starts after ShowDialog returns. Only
# the IsCancel button closes a dialog by itself, so without this Close the click looked dead
# (owner's live test, 2027-01-01: Approve did nothing, Cancel denied).
$w.FindName('ok').Add_Click({ $script:aqAnswer = 'approved'; $w.Close() })
$w.FindName('no').Add_Click({ $script:aqAnswer = 'denied'; $w.Close() })
$w.Add_Closed({ if (-not $script:aqAnswer) { $script:aqAnswer = 'denied' } })

# The alarm's buttons (notify.ps1 -ApprovalId -> agentq-approve-act.ps1) leave <id>.act here. It can
# do nothing the buttons above cannot: approve still mints behind Windows Hello, after this window.
$actPath = Join-Path $dir "$id.act"
Remove-Item -LiteralPath $actPath -Force -ErrorAction SilentlyContinue
$actTimer = [Windows.Threading.DispatcherTimer]::new()
$actTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$actTimer.Add_Tick({
    if (-not (Test-Path -LiteralPath $actPath)) { return }
    $act = ''
    try { $act = ([IO.File]::ReadAllText($actPath)).Trim() } catch { return }
    Remove-Item -LiteralPath $actPath -Force -ErrorAction SilentlyContinue
    $click = [Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent)
    if ($act -ceq 'approve') { $w.FindName('ok').RaiseEvent($click) }
    elseif ($act -ceq 'deny') { $w.FindName('no').RaiseEvent($click) }
    elseif ($act -ceq 'show') {
        if ($w.WindowState -eq 'Minimized') { $w.WindowState = 'Normal' }
        $w.Topmost = $true; [void]$w.Activate(); $w.Topmost = $false
    }
})
$w.Add_ContentRendered({ $actTimer.Start() })
$w.Add_Closed({ $actTimer.Stop() })

$script:aqStuck = $false
if ($TestClick) {
    $w.Add_ContentRendered({
        $timer = [Windows.Threading.DispatcherTimer]::new()
        $timer.Interval = [TimeSpan]::FromSeconds(8)
        $timer.Add_Tick({ $script:aqStuck = $true; $this.Stop(); $w.Close() })
        $timer.Start()
        $btn = $w.FindName($TestClick)
        $btn.RaiseEvent([Windows.RoutedEventArgs]::new([Windows.Controls.Primitives.ButtonBase]::ClickEvent))
    })
}

[void]$w.ShowDialog()

if ($script:aqStuck) {
    Write-AqGuiErr "-TestClick ${TestClick}: the click did not close the window (answer so far: $($script:aqAnswer))"
    exit 9
}

if ($script:aqAnswer -ceq 'approved') {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $quiet = [bool]$TestClick
    $code = if ($isCommand) { Invoke-AqGuiMintCommand $patterns $hours $purpose $TicketScript -NoWindow:$quiet } else { Invoke-AqGuiMint $globs $hours $TicketScript -NoWindow:$quiet }
    $sw.Stop()
    if ($code -eq -2) {
        # Approved in the window, but the UAC prompt was declined (or elevation is unavailable):
        # NOTHING was minted, and that is a DENIAL - it must never read as an approval.
        Write-AqGuiVerdict $verdictPath 'denied' -1 $sw.ElapsedMilliseconds 'uac-declined'
        exit 3
    }
    Write-AqGuiVerdict $verdictPath 'approved' $code $sw.ElapsedMilliseconds ''
    if ($code -eq 0) { exit 0 }
    exit 5
}

Write-AqGuiVerdict $verdictPath 'denied' -1 0 ''
exit 3
