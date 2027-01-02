#requires -Version 7
<#
.SYNOPSIS
    notify.ps1 - one Windows toast (title + message). No module, no install: the toast API of Windows itself.

.DESCRIPTION
    The helper `git-autosync.ps1` (Send-AutosyncToast) and `agentq approve` look for beside themselves:

      notify.ps1 -Title "..." -Message "..." [-DryRun]

    The WinRT toast types do not load in PowerShell 7, so the toast is raised by Windows PowerShell 5.1
    (always present on Windows), called DIRECTLY (no Start-Process: a direct call opens no console
    window) with one -EncodedCommand. The text travels inside that command as base64 and is loaded as
    XML text nodes, so a title or message can hold quotes, angle brackets or dollar signs and is never
    run as code. The 5.1 side uses no cmdlet (only .NET and WinRT calls), so it does not depend on
    module auto-loading under a PowerShell 7 parent.

    The toast is shown under the AppUserModelID of Windows PowerShell, which every Windows has
    registered; it lands in the notification centre like any other.

    -DryRun prints, as one JSON line, exactly what WOULD be shown, and shows nothing (tests use it).
    AGENTQ_NOTIFY=off shows nothing and exits 0 (the owner's off switch; suites set it).

    Exit 0 shown (or -DryRun, or switched off), 1 the toast call failed, 2 bad arguments,
    3 not possible here (not Windows, or no Windows PowerShell).
    Best effort by contract: a caller must never fail because a toast did.
#>
[CmdletBinding()]
param(
    [string]$Title,
    [string]$Message,
    [switch]$DryRun,
    # An approval request: shown as an ALARM, which Windows keeps on screen until answered and shows
    # even under Do Not Disturb (the owner missed three plain toasts that way, 2027-01-01).
    [switch]$Alarm,
    # The id of an approval request: the alarm then carries Approve + Deny, and a click on its body
    # shows the approval window (owner, 2027-01-01). The buttons only SIGNAL the open window through
    # agentq-approve-act.ps1; the ticket is still minted by the window, behind Windows Hello.
    [string]$ApprovalId,
    # With -ApprovalId: take that request's alarm off the screen (it was answered).
    [switch]$Remove,
    [string]$HandlerScript,
    [switch]$Help
)

$ErrorActionPreference = 'Continue'
if ($Help) { Get-Help $PSCommandPath -Detailed; exit 0 }
if ($ApprovalId -and $ApprovalId -cnotmatch '^\d{8}-\d{6}-[0-9a-f]{6}$') { [Console]::Error.WriteLine('notify: -ApprovalId is not a request id'); exit 2 }
if ($Remove -and -not $ApprovalId) { [Console]::Error.WriteLine('notify: -Remove needs -ApprovalId'); exit 2 }
if (-not $Remove -and -not "$Title".Trim()) { [Console]::Error.WriteLine('notify: -Title is required'); exit 2 }
if (-not $HandlerScript) { $HandlerScript = Join-Path $PSScriptRoot 'agentq-approve-act.ps1' }
# No handler beside this script = no buttons: a button that does nothing is worse than none.
$withButtons = [bool]($ApprovalId -and -not $Remove -and (Test-Path -LiteralPath $HandlerScript))
if ($ApprovalId) { $Alarm = $true }

# One line each, bounded: a toast shows about two lines of body text and cuts the rest anyway.
function Limit-NotifyText([string]$s, [int]$max) {
    $t = (("$s" -replace '[\r\n\t]+', ' ') -replace '\s{2,}', ' ').Trim()
    # Characters XML 1.0 cannot carry (other control characters) are dropped, not escaped.
    $t = [regex]::Replace($t, '[\x00-\x08\x0B\x0C\x0E-\x1F]', '')
    if ($t.Length -gt $max) { $t = $t.Substring(0, $max - 3) + '...' }
    return $t
}
$titleText = Limit-NotifyText $Title 80
$messageText = Limit-NotifyText $Message 240

$esc = { param($s) [Security.SecurityElement]::Escape("$s") }
# Windows honours scenario="alarm" only on a toast that has a button, and with no <audio> an alarm
# LOOPS its sound, so both are explicit (same findings as E:\gh\vitals apps/watchdog/src/notify.rs).
# This script exits at once, so a button cannot call back into it: buttons and body use protocol
# activation (a per-user URL scheme). The id was checked above, so the links hold nothing to escape.
$scheme = 'codwen-agentq'
$audio = '<audio src="ms-winsoundevent:Notification.Reminder" loop="false"/>'
$toastOpen = if ($withButtons) { '<toast scenario="alarm" activationType="protocol" launch="' + $scheme + ':show?id=' + $ApprovalId + '">' } elseif ($Alarm) { '<toast scenario="alarm">' } else { '<toast>' }
$toastTail = if ($withButtons) { '<actions><action content="Approve" activationType="protocol" arguments="' + $scheme + ':approve?id=' + $ApprovalId + '"/><action content="Deny" activationType="protocol" arguments="' + $scheme + ':deny?id=' + $ApprovalId + '"/></actions>' + $audio } elseif ($Alarm) { '<actions><action activationType="system" arguments="dismiss" content=""/></actions>' + $audio } else { '' }
$xml = $toastOpen + '<visual><binding template="ToastGeneric"><text>' + (& $esc $titleText) + '</text>' +
    $(if ($messageText) { '<text>' + (& $esc $messageText) + '</text>' } else { '' }) + '</binding></visual>' + $toastTail + '</toast>'
# The AppUserModelID of Windows PowerShell: {FOLDERID_System}\WindowsPowerShell\v1.0\powershell.exe.
# It must be an id the Start menu knows (`Get-StartApps`): Windows DROPS a toast shown under an unknown
# id and the call still succeeds. The first cut had one wrong hex digit here (4E5F for 4E5D): exit 0,
# nothing on screen (owner, 2027-01-01). test-notify.ps1 checks the id against Get-StartApps.
$fallbackAppId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
# The toast's OWN name (owner's choice, 2027-01-01): under the Windows PowerShell id it was kept in the
# notification centre but lost among ~100 alert toasts of the same id, with no banner seen. Windows
# accepts an unpackaged id that has HKCU\Software\Classes\AppUserModelId\<id> with a DisplayName; the
# key is per user, needs no elevation and is written once, on the first real toast (never by -DryRun).
# If it cannot be written, the toast falls back to the Windows PowerShell id.
$ownAppId = 'Codwen.Agentq'
$ownAppName = 'Codwen agentq'
$ownAppKey = "Software\Classes\AppUserModelId\$ownAppId"
function Test-NotifyOwnApp {
    try {
        $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($ownAppKey)
        if (-not $k) { return $false }
        try { return ("$($k.GetValue('DisplayName'))" -ceq $ownAppName) } finally { $k.Dispose() }
    } catch { return $false }
}
function Register-NotifyOwnApp {
    try {
        $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($ownAppKey)
        try { $k.SetValue('DisplayName', $ownAppName, [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Dispose() }
        return (Test-NotifyOwnApp)
    } catch { return $false }
}
$ownRegistered = $false
if ($IsWindows) { $ownRegistered = Test-NotifyOwnApp }
$appId = $ownAppId
$ps51 = if ($env:WINDIR) { Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe' } else { '' }

if ($DryRun) {
    [ordered]@{ title = $titleText; message = $messageText; xml = $xml; alarm = [bool]$Alarm; buttons = $withButtons; appId = $appId; appName = $ownAppName; appRegistered = $ownRegistered; fallbackAppId = $fallbackAppId; host = $ps51; off = ("$env:AGENTQ_NOTIFY" -ieq 'off') } | ConvertTo-Json -Compress
    exit 0
}
if ("$env:AGENTQ_NOTIFY" -ieq 'off') { exit 0 }
if (-not $IsWindows -or -not $ps51 -or -not (Test-Path -LiteralPath $ps51)) { exit 3 }
if (-not $ownRegistered) { $ownRegistered = Register-NotifyOwnApp }
if (-not $ownRegistered) { $appId = $fallbackAppId }

if ($Remove) {
    $rm = "try { [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]; [Windows.UI.Notifications.ToastNotificationManager]::History.Remove('$ApprovalId', 'approval', '$appId'); exit 0 } catch { exit 1 }"
    $null = & $ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($rm))) 2>&1
    exit 0
}

# The link behind the buttons: HKCU\Software\Classes\codwen-agentq -> the handler script, per user, no
# elevation. "%1" comes after -File, so whatever a caller puts in the link reaches the handler as
# script arguments, never as options of pwsh itself; the handler accepts one strict form only.
if ($withButtons) {
    try {
        $cmdLine = '"' + (Get-Process -Id $PID).Path + '" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $HandlerScript + '" "%1"'
        $root = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("Software\Classes\$scheme")
        try { $root.SetValue('', 'URL:Codwen agentq approval'); $root.SetValue('URL Protocol', '') } finally { $root.Dispose() }
        $ck = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("Software\Classes\$scheme\shell\open\command")
        try { if ("$($ck.GetValue(''))" -cne $cmdLine) { $ck.SetValue('', $cmdLine) } } finally { $ck.Dispose() }
    } catch { [Console]::Error.WriteLine("notify: the button link could not be registered: $($_.Exception.Message)") }
}

# The 5.1 side. The XML arrives as base64 (letters, digits, + / = only), so nothing of the caller's
# text is ever parsed as PowerShell.
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($xml))
$tagCode = if ($ApprovalId) { "`$toast.Tag = '$ApprovalId'; `$toast.Group = 'approval'" } else { '' }
$inner = @"
`$ErrorActionPreference = 'Stop'
try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    `$doc = [Windows.Data.Xml.Dom.XmlDocument]::new()
    `$doc.LoadXml([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64')))
    `$toast = [Windows.UI.Notifications.ToastNotification]::new(`$doc)
    $tagCode
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('$appId').Show(`$toast)
    exit 0
} catch { [Console]::Error.WriteLine(`$_.Exception.Message); exit 1 }
"@
$enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
try {
    $err = & $ps51 -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) { [Console]::Error.WriteLine("notify: the toast call failed (exit $code): $(@($err | ForEach-Object { "$_" }) -join ' ')"); exit 1 }
    exit 0
} catch {
    [Console]::Error.WriteLine("notify: $($_.Exception.Message)")
    exit 1
}
