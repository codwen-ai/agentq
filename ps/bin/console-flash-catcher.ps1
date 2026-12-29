# Console-flash catcher (permanent): names the app that opens a VISIBLE console window.
#
# Why it exists: a brief window watcher cannot catch a flash that lasts a second; this one runs
# continuously (scheduled task, restarted within 15 min if it ever dies) and, for every new console
# window it sees, records the window class/title/focus AND the console-family processes created in
# the previous ~30 s with their command lines - that is what identifies the culprit (0 processes
# are resolved from names; a stale ring is useless).
#
# Design notes (measured 2026-12-16): SetWinEventHook(EVENT_OBJECT_SHOW) misses a window whose
# first Show happens off-screen, so a sweep of visible windows of classes
# ConsoleWindowClass / CASCADIA_HOSTING_WINDOW_CLASS / PseudoConsoleWindow / #32770 runs beside it.
# Counting WindowsTerminal/OpenConsole processes proves NOTHING (a hidden console spawns them too);
# only IsWindowVisible on those classes counts. The ring is polled every 2 s because a 1 s WMI
# sweep costs more than it buys at this machine's process churn.
#
# Launched hidden by the scheduled task through wscript + hidden-run.vbs; it never opens a window
# itself and never blocks anything. Log: <script dir>\console-flash-catch.jsonl (rotated at 64 MB).
#
# v3 (2026-12-16 night): AUTO-HIDE. Recording a flash was never enough - the owner still saw every one
# of them. When a console window becomes visible and a console-subsystem process created within the
# previous 5 s explains it, the window is hidden (ShowWindow SW_HIDE) within ~120 ms and logged as
# kind=HIDE with the app it was attributed to. Exemptions, each one a measured case:
#   - no recent app process at all  -> leave it (cannot attribute; also covers a RESTORED window,
#     which re-fires SHOW with an already-seen hwnd and is skipped by the seen-set anyway)
#   - a process created in the same window whose chain reaches explorer.exe -> the user launched it
#   - title starts with 'Administrator' -> the owner's elevated session
#   - the title starts with 'Codwen approval' -> the approval flow's deliberately interactive mint
#     console (the owner is at the keyboard clicking Approve; agentq-approve-gui sets that title).
#     History: the first cut exempted any ancestor cmdline matching 'agentq-approve-gui|rules-ticket';
#     'rules-ticket' is a PARAMETER VALUE of the gate suite's fake GUIs, so the exemption covered the
#     very fixtures that flashed for seconds on every land pre-gate (measured 2026-12-17 00:27-00:37).
#   - pause file console-hide.pause next to this script, or -NoHide, disables hiding (A/B probes)
# A crash (any termination of the loop) logs kind=crash and, only after the loop had lived >60 s,
# re-launches itself hidden once, so a kill cannot leave the machine blind for up to 15 min.
#
# v3.1 (2026-12-17): the loop waits on an AutoResetEvent the win-event callback sets, so a flash is
# hidden in ~5-20 ms instead of ~120 ms (imperceptible, no lasting focus steal). The approval
# exemption is narrowed to 'agentq-approve-gui' alone - 'rules-ticket' as a substring also matched the
# gate suite's fake-GUI fixtures (they carry it as a -TicketScript value), which stayed visible for
# seconds on every land pre-gate (measured 2026-12-17 00:27-00:37).
#
# v6 (2026-12-17): HARD-ERROR DIALOGS stay VISIBLE (owner: "the error dialogs must be shown - fix the
# source instead"). The catcher only OBSERVES them: kind=APPERROR records the failing exe, the BLOCKED
# process (still in its loader while the box is up - one CIM snapshot names it, its command line and
# its whole parent chain, which is the spawner; the window itself belongs to csrss and names nothing),
# the newest processes of the last 3 s and the last resource sample. NOTHING is clicked. History: v4
# briefly dismissed them; an error-mode inheritance probe showed this shell already runs 0x8003
# (FAILCRITICALERRORS) and the boxes STILL appear, so suppression was never a lever. Measured scale:
# 118 popups/72 h (git.exe 84, cmd.exe 25) in 1-2/min pairs while land gates run - resources at the
# time (USER 4.7k / GDI 4.4k of the ~65k session quota, commit ~50%) show it is NOT desktop-heap or
# memory exhaustion, so the spawner chain from these records is the identification path.
# v7 (2026-12-17): every APPERROR record now carries the console-window count at that moment
# (visible + hidden). Measured baseline for this machine: 157 console windows / 78 conhost /
# 111 OpenConsole / 221 pwsh while 1000+ processes run - console windows live on the interactive
# desktop whose heap is SharedSection=1024,20480,768 (20 MB default), and every console app's
# USER32 init draws from it. A cluster of these events at console counts far above baseline is
# the desktop-heap signature; flat counts point at the fixed-base msys runtime instead.
# v8 (2026-12-29): DEAD CONSOLES, not desktop heap. Measured through the read-only heap view every GUI
# process maps (DesktopHeap below): the interactive heap (SharedSection raised to 65536 on 12-28) held 1.5 MB
# committed with ~530 processes, and 40 extra hidden consoles added 20 KB (~0.5 KB each) - the v7 signature
# and that raise chased the wrong resource (the 12-28 afternoon still logged 51 popups on the bigger heap).
# What the logs show instead is a console HOST dying under live clients: a land gate (12-16 19:10) and a
# pre-push gate (12-17 00:40) logged `"No process is on the other end of the pipe." 0xE9 ... console window
# title`, every later suite on that console exited -1073741502 in 0-1 s, and agentq lease records carry
# `Program 'git.exe' failed to run: ... 0xE9`. A child that inherits a dead console fails kernelbase's
# console connect -> STATUS_DLL_INIT_FAILED (cmd.exe, a top failer, loads no user32 at all). The parents that
# kept failing were ORPHANS (gcloud python 70696: `cmd /c ver` x3 in 30 s; a ProxyCommand sh.exe; the mutagen
# daemon). Whether a failure shows the box follows the parent's error mode, which children inherit: a
# node-spawned agent pwsh runs 0x8003 and its children fail SILENTLY (the gate suites above), while
# wscript/hidden-run task trees, Go daemons and the app's own git run the default mode and get the dialog.
# So each sample records deskKB/heapKB (real heap use) and deadCon, every console client found on a dead or
# recycled host is logged ONCE as kind=DEADCONSOLE (command line + parent chain), and APPERROR candidates
# carry host/hostOk (and pHost/pHostOk for the parent).
# v9 (2026-12-29): the console-host field's low bits say who wrote it (1 = a console host, 2 = the kernel's
# creation-time value = the CREATOR's pid, held until the client connects), so DeadConsoles judges host-written
# values only and skips clients younger than 10 s - v8 logged processes caught mid-connect as dead (their
# "host" was their live creator). Every console host the 2 s poll sees is remembered with its owner and the
# owner's command line; when one vanishes, the moment and the processes that vanished with it are kept, the
# dead-console check runs within 10 s, and DEADCONSOLE says hostOwner/hostOwnerCmd/hostGoneAt/vanishedWithHost -
# whose console died, when, and in which kill. APPERROR candidates carry hostState/pHostState (none/live/dead/
# unconnected - the blocked child of a failed console connect is 'unconnected').
# v10 (2026-12-29): the 120 s sample and every APPERROR record name the TOP HANDLE HOLDERS (pid, name, handles; the
# command line, read from the kernel, for a holder of 1M+). From 12-17 to 12-26 the machine sat at 16.8-17.1M handles -
# one process at Windows' 2^24 per-process ceiling - while a pwsh died with 0xe0434352 every morning, and no record
# could name the holder. It was the 04:50 stray reaper walking pnpm junctions (ticket R: 4-5 M handles by 11:27Z on
# 12-28, found by sampling it by hand); the next such leak names itself here.
param(
    [int]$PollSec = 2,
    [int]$SweepSec = 1,
    [int]$NearSec = 10,
    [switch]$NoHide,
    [string]$LogPath = (Join-Path $PSScriptRoot 'console-flash-catch.jsonl')
)
$ErrorActionPreference = 'Continue'

$cs = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class FlashCatcher {
    public delegate void WinEventDelegate(IntPtr h, uint e, IntPtr w, int o, int c, uint t, uint m);
    public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr SetWinEventHook(uint a, uint b, IntPtr m, WinEventDelegate cb, uint p, uint t, uint f);
    [DllImport("user32.dll")] public static extern bool UnhookWinEvent(IntPtr h);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h, uint f);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    public static List<string> Q = new List<string>();
    public static readonly object L = new object();
    public static readonly System.Threading.AutoResetEvent Evt = new System.Threading.AutoResetEvent(false);
    public static string Describe(IntPtr h) {
        var cls = new StringBuilder(256); GetClassNameW(h, cls, cls.Capacity);
        var t = new StringBuilder(1024); GetWindowTextW(h, t, t.Capacity);
        uint pid; GetWindowThreadProcessId(h, out pid);
        bool fg = (GetForegroundWindow() == h);
        return h.ToInt64()+"\u0001"+pid+"\u0001"+cls+"\u0001"+t.ToString().Replace("\r"," ").Replace("\n"," ")+"\u0001"+(fg?"fg":"bg");
    }
    public static void OnShow(IntPtr h, uint e, IntPtr w, int o, int c, uint t, uint m) {
        if (o != 0) return;
        if (GetAncestor(w, 2) != w) return;
        lock (L) { Q.Add(Describe(w)); }
        Evt.Set();
    }
    public static IntPtr Hook = IntPtr.Zero;
    public static WinEventDelegate Cb = new WinEventDelegate(OnShow);
    public static void Install() { Hook = SetWinEventHook(0x8002, 0x8002, IntPtr.Zero, Cb, 0, 0, 0); }
    public static void Remove() { if (Hook != IntPtr.Zero) UnhookWinEvent(Hook); }
    public static void Hide(IntPtr h) { ShowWindow(h, 0); }
    // v4 (2026-12-17): dismiss an application/system hard-error dialog ("<exe> - Application Error",
    // measured git.exe 0xc0000142 - 118 in 72 h, bursts of 30-40/h during land storms). WM_CLOSE for
    // the dialog plus a BM_CLICK on IDOK/IDCANCEL, so a dialog whose close path is unusual still goes.
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr h, int id);
    // v6: session USER/GDI object totals (the win32k resources a process storm can exhaust). Measured
    // cost of a full pass over ~900 processes: 29 ms. Used by the 120 s resource sample so the next
    // app-error event can be correlated with the state of the machine at that moment.
    [DllImport("user32.dll", SetLastError=true)] public static extern uint GetGuiResources(IntPtr h, uint flags);
    // v7: every console-class window, visible or hidden - the invisible ones still occupy desktop
    // heap on the interactive desktop (measured baseline: 157 consoles, only 2 visible).
    public static int CountConsoles() {
        int n = 0;
        EnumWindows((h, l) => {
            var cls = new StringBuilder(256); GetClassNameW(h, cls, cls.Capacity);
            var cn = cls.ToString();
            if (cn == "ConsoleWindowClass" || cn == "CASCADIA_HOSTING_WINDOW_CLASS" || cn == "PseudoConsoleWindow") n++;
            return true;
        }, IntPtr.Zero);
        return n;
    }
    public static long[] SessionObjects() {
        long u = 0, g = 0, n = 0;
        foreach (var p in System.Diagnostics.Process.GetProcesses()) {
            IntPtr h = OpenProcess(0x1000, false, p.Id);
            if (h == IntPtr.Zero) continue;
            n++;
            try {
                uint a = GetGuiResources(h, 1); if (a != 0xFFFFFFFF) u += a;
                uint b = GetGuiResources(h, 0); if (b != 0xFFFFFFFF) g += b;
            } catch { } finally { CloseHandle(h); }
        }
        return new long[] { u, g, n };
    }
    // v3.2 (2026-12-17): a CIM snapshot costs ~725 ms under load on this machine and it sat IN FRONT
    // of the hide (a flash stayed visible ~1-2 s, and a burst queued behind one CIM per window). This
    // table uses kernel32/ntdll calls only - measured 68 ms for 800+ processes: pid, ppid, name,
    // start. Command lines are deliberately NOT read here (the PEB offsets differ across Windows
    // builds: measured 0/809 on this one); the forensic record still takes ONE CIM snapshot per
    // batch, AFTER the windows have been hidden.
    [StructLayout(LayoutKind.Sequential)]
    public struct PBI { public IntPtr ExitStatus; public IntPtr Peb; public IntPtr Affinity; public IntPtr BasePriority; public IntPtr UniquePid; public IntPtr InheritedPid; }
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, ref PBI pbi, int len, out int ret);
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    public class Row { public int Pid; public int Ppid; public string Name; public DateTime Start; }
    public static List<Row> FastTable() {
        var rows = new List<Row>(1200);
        foreach (var p in System.Diagnostics.Process.GetProcesses()) {
            var r = new Row { Pid = p.Id };
            try { r.Name = p.ProcessName.ToLowerInvariant(); } catch { continue; }
            try { r.Start = p.StartTime; } catch { r.Start = DateTime.MinValue; }
            IntPtr h = OpenProcess(0x1000, false, p.Id);
            if (h != IntPtr.Zero) {
                try {
                    var pbi = new PBI(); int ret;
                    if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(PBI)), out ret) == 0) { r.Ppid = (int)pbi.InheritedPid.ToInt64(); }
                } catch { } finally { CloseHandle(h); }
            }
            rows.Add(r);
        }
        return rows;
    }
    public static List<string> Sweep() {
        var f = new List<string>();
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            var cls = new StringBuilder(256); GetClassNameW(h, cls, cls.Capacity);
            var cn = cls.ToString();
            if (cn == "ConsoleWindowClass" || cn == "CASCADIA_HOSTING_WINDOW_CLASS" || cn == "PseudoConsoleWindow" || cn == "#32770")
                f.Add(Describe(h));
            return true;
        }, IntPtr.Zero);
        return f;
    }
    // v8 (2026-12-29): the console host of a process (ProcessConsoleHostProcess = 49; the low two bits are
    // flags). 0 = no console (DETACHED_PROCESS), -1 = not readable. The kernel never clears it, so a host
    // that died leaves its clients pointing at a dead (or recycled) pid - the dead-console state.
    // v9: the low bits say WHO wrote the value (measured 2026-12-29): 1 = a console host (the value is its pid);
    // 2 = the kernel's initial value at creation = the CREATOR's pid, kept until the client connects (a suspended
    // client never does; one failing its console connect keeps it). v8 ignored them and logged every process
    // caught while connecting as a DEADCONSOLE whose "host" was its live creator (7 at 02:24:36, all children of
    // copilotapphost.exe; a 0.56 s old cmd.exe of devcloud-autoscale at 02:26:36).
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, out IntPtr val, int len, out int ret);
    public static long ConsoleHostRaw(int pid) {
        IntPtr h = OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) return -1;
        try { IntPtr v; int r; if (NtQueryInformationProcess(h, 49, out v, IntPtr.Size, out r) != 0) return -1; return v.ToInt64(); }
        finally { CloseHandle(h); }
    }
    public static long ConsoleHostPid(int pid) { long r = ConsoleHostRaw(pid); return r < 0 ? r : (r & ~3L); }
    // Console clients whose host is gone: { pid, hostPid, clientStartTicks } per process. Only the named console
    // programs are judged, only a HOST-written value (flag 1) can name a dead host, and a client younger than
    // minAgeSec is skipped. A recycled host pid is caught by start time: a live host never starts long after a
    // client that uses it.
    public static List<long[]> DeadConsoles(string[] names, int minAgeSec) {
        var want = new HashSet<string>(names, StringComparer.OrdinalIgnoreCase);
        var procs = System.Diagnostics.Process.GetProcesses();
        var byId = new Dictionary<int, System.Diagnostics.Process>();
        foreach (var p in procs) byId[p.Id] = p;
        var res = new List<long[]>();
        DateTime now = DateTime.Now;
        foreach (var p in procs) {
            string n; try { n = p.ProcessName + ".exe"; } catch { continue; }
            if (!want.Contains(n)) continue;
            DateTime st; try { st = p.StartTime; } catch { continue; }
            if ((now - st).TotalSeconds < minAgeSec) continue;
            long raw = ConsoleHostRaw(p.Id);
            if (raw <= 0 || (raw & 1) == 0) continue;
            long host = raw & ~3L;
            if (host <= 0) continue;
            bool dead = false;
            System.Diagnostics.Process hp;
            if (!byId.TryGetValue((int)host, out hp)) dead = true;
            else {
                // a host-written value naming anything but a console host is a recycled pid; a console host that
                // started long after the client is another console's (a host starts with or just after its client)
                string hn = ""; try { hn = hp.ProcessName.ToLowerInvariant(); } catch { hn = ""; }
                if (hn != "" && hn != "conhost" && hn != "openconsole" && hn != "windowsterminal") dead = true;
                else { try { dead = hp.StartTime > st.AddSeconds(120); } catch { dead = false; } }
            }
            if (!dead) continue;
            bool alive = false; try { alive = !p.HasExited; } catch { alive = true; }
            if (alive) res.Add(new long[] { p.Id, host, st.Ticks });
        }
        return res;
    }
    // v9: a process's command line straight from the kernel (ProcessCommandLineInformation = 60) - used for the
    // OWNER of every new console host, so a host that later dies under live clients names whose console it was.
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, IntPtr buf, int len, out int ret);
    public static string CmdLine(int pid) {
        IntPtr h = OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) return null;
        IntPtr buf = Marshal.AllocHGlobal(65536);
        try {
            int ret;
            if (NtQueryInformationProcess(h, 60, buf, 65536, out ret) != 0) return null;
            int len = Marshal.ReadInt16(buf) & 0xffff;
            IntPtr s = Marshal.ReadIntPtr(buf, IntPtr.Size);
            if (s == IntPtr.Zero || len == 0) return "";
            return Marshal.PtrToStringUni(s, len / 2);
        } finally { Marshal.FreeHGlobal(buf); CloseHandle(h); }
    }
    // Committed KB of this process's view of its desktop heap ({ committedKB, heapKB }; committedKB -1 when the
    // view is not found). Every GUI-connected process maps the WHOLE heap read-only and the commit state is the
    // section's, so this reads the interactive desktop's real usage with no kernel debugger.
    [StructLayout(LayoutKind.Sequential)]
    public struct MBI { public IntPtr BaseAddress; public IntPtr AllocationBase; public uint AllocationProtect; public ushort PartitionId; public IntPtr RegionSize; public uint State; public uint Protect; public uint Type; }
    [DllImport("kernel32.dll")] static extern IntPtr VirtualQuery(IntPtr addr, out MBI mbi, IntPtr len);
    [DllImport("user32.dll")] static extern IntPtr GetThreadDesktop(uint tid);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll", SetLastError=true)] static extern bool GetUserObjectInformationW(IntPtr h, int idx, out uint val, uint len, out uint need);
    public static long[] DesktopHeap() {
        uint heapKB = 0, need;
        if (!GetUserObjectInformationW(GetThreadDesktop(GetCurrentThreadId()), 5, out heapKB, 4, out need) || heapKB == 0) return new long[] { -1, 0 };
        long lo = (long)heapKB * 1024, hi = lo + 65536;
        var groups = new Dictionary<long, long[]>();
        long a = 0; MBI m;
        while (VirtualQuery(new IntPtr(a), out m, (IntPtr)Marshal.SizeOf(typeof(MBI))) != IntPtr.Zero) {
            long sz = m.RegionSize.ToInt64(); if (sz <= 0) break;
            if (m.Type == 0x40000 && m.AllocationProtect == 0x02) {
                long b = m.AllocationBase.ToInt64(); long[] e;
                if (!groups.TryGetValue(b, out e)) { e = new long[2]; groups[b] = e; }
                e[0] += sz; if (m.State == 0x1000) e[1] += sz;
            }
            a = m.BaseAddress.ToInt64() + sz;
        }
        foreach (var e in groups.Values) if (e[0] >= lo && e[0] <= hi) return new long[] { e[1] / 1024, heapKB };
        return new long[] { -1, heapKB };
    }
}
'@
if (-not ('FlashCatcher' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp | Out-Null }

function W([string]$s) {
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 64MB) {
            Move-Item $LogPath ($LogPath + '.1') -Force -ErrorAction SilentlyContinue
        }
        Add-Content -LiteralPath $LogPath -Value $s -Encoding utf8 -ErrorAction Stop
    } catch { }
}
function J($o) { W ($o | ConvertTo-Json -Compress -Depth 6) }
function Test-AppErrorTitle([string]$t) { return ($t -match ' - (Application|System) Error\s*$') }
# v10: the $N processes holding the most handles, biggest first. $rows carry pid/name/handles; the command line is
# read from the kernel (no CIM) only for a holder of $CmdMin or more - the one a leak hunt needs to name.
function Get-TopHandleHolders($rows, [int]$N = 3, [long]$CmdMin = 1000000) {
    @($rows | Sort-Object { [long]$_.handles } -Descending | Select-Object -First $N | ForEach-Object {
        $o = [ordered]@{ pid = [int]$_.pid; name = "$($_.name)"; handles = [long]$_.handles }
        if ($o.handles -ge $CmdMin) {
            $c = ''; try { $c = "$([FlashCatcher]::CmdLine($o.pid))" } catch { }
            if ($c.Length -gt 300) { $c = $c.Substring(0, 300) }
            $o.cmd = $c
        }
        $o
    })
}

$consoleNames = 'pwsh.exe','powershell.exe','cmd.exe','node.exe','conhost.exe','OpenConsole.exe','WindowsTerminal.exe','wscript.exe','cscript.exe','python.exe','pythonw.exe','python3.exe','py.exe','git.exe','bash.exe','wsl.exe','WerFault.exe'
$hosts = 'WindowsTerminal.exe','OpenConsole.exe','conhost.exe'
# v8: console programs judged by the dead-console probe (GUI programs are excluded - see DeadConsoles)
$deadConNames = [string[]]@('pwsh.exe','powershell.exe','cmd.exe','node.exe','python.exe','python3.exe','py.exe','git.exe','ssh.exe','sh.exe','bash.exe','mutagen.exe','turbo.exe','pnpm.exe','cargo.exe','go.exe','plink.exe','uv.exe','deno.exe','bun.exe')
$deadMinAgeSec = 10
$script:deadSeen = @{}
# v9: every console host the 2 s poll sees is remembered with its OWNER (the process that created the console - a
# conhost/OpenConsole is that process's child) and the owner's command line; when a host vanishes, the poll keeps
# the moment and every process that vanished in the same 2 s (a tree kill takes them together, and their parents
# name the killer's context). A DEADCONSOLE record then says whose console died, when, and with what.
$script:hostInfo = @{}
$script:hostGone = @{}
$script:prevRows = @{}
$script:lastHostVanish = [datetime]::MinValue
$script:lastDeadCheck = [datetime]::MinValue
$script:lastGonePrune = [datetime]::MinValue
function Update-ConsoleHosts($rows, [datetime]$now) {
    $cur = @{}
    foreach ($r in $rows) { $cur[[int]$r.Pid] = $r }
    foreach ($r in $rows) {
        if ($r.Name -notin 'conhost', 'openconsole') { continue }
        if ($script:hostInfo.ContainsKey([int]$r.Pid)) { continue }
        $o = $cur[[int]$r.Ppid]
        $oc = ''
        if ($o) { try { $oc = "$([FlashCatcher]::CmdLine([int]$o.Pid))" } catch { $oc = '' } }
        if ($oc.Length -gt 200) { $oc = $oc.Substring(0, 200) }
        $chain = @(); $x = [int]$r.Ppid
        for ($i = 0; $i -lt 5 -and $x -gt 0 -and $cur.ContainsKey($x); $i++) { $q = $cur[$x]; $chain += "$($q.Name):$($q.Pid)"; $x = [int]$q.Ppid }
        $script:hostInfo[[int]$r.Pid] = @{ start = $r.Start; owner = $(if ($o) { "$($o.Name):$($o.Pid)" } else { "?:$($r.Ppid)" }); ownerCmd = $oc; ownerChain = ($chain -join ' <- ') }
    }
    if ($script:prevRows.Count) {
        $goneRows = @(foreach ($k in $script:prevRows.Keys) { if (-not $cur.ContainsKey($k)) { $script:prevRows[$k] } })
        $goneHosts = @($goneRows | Where-Object { $_.Name -in 'conhost', 'openconsole' })
        if ($goneHosts.Count) {
            $vanished = @($goneRows | Where-Object { $_.Name -notin 'conhost', 'openconsole' } | Select-Object -First 40 | ForEach-Object { "$($_.Name):$($_.Pid)<-$($_.Ppid)" })
            foreach ($h in $goneHosts) {
                $info = $script:hostInfo[[int]$h.Pid]
                $script:hostGone[[int]$h.Pid] = @{ t = $now; start = $h.Start; info = $info; vanished = $vanished }
                $script:hostInfo.Remove([int]$h.Pid)
            }
            $script:lastHostVanish = $now
        }
    }
    $script:prevRows = $cur
    # a dead-console check runs within 10 s of every vanish and the sample every 120 s, so an hour of history is
    # plenty; pruned every 5 min (never per poll - at this machine's conhost churn that would walk ~10k keys/2 s)
    if (($now - $script:lastGonePrune).TotalMinutes -ge 5) {
        $script:lastGonePrune = $now
        $cut = $now.AddHours(-1)
        foreach ($k in @($script:hostGone.Keys)) { if ($script:hostGone[$k].t -lt $cut) { $script:hostGone.Remove($k) } }
    }
}
function Get-ChainText($map, [int]$x) {
    $o = @()
    for ($i = 0; $i -lt 8 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
        $q = $map[$x]
        $c = "$($q.CommandLine)"; if ($c.Length -gt 140) { $c = $c.Substring(0, 140) }
        $o += ("$($q.Name):$($q.ProcessId)[" + $c + "]")
        $x = [int]$q.ParentProcessId
    }
    return ($o -join ' <- ')
}
# v8: every console client whose host is dead/recycled is logged ONCE (one CIM snapshot, only when there is a
# new one) - these are the processes whose next child fails with 0xc0000142.
function Write-DeadConsoles($dead) {
    if ($script:deadSeen.Count -gt 5000) { $script:deadSeen.Clear() }
    $new = @($dead | Where-Object { -not $script:deadSeen.ContainsKey("$($_[0])|$($_[1])") } | Select-Object -First 20)
    if ($new.Count -eq 0) { return }
    $map = @{}
    try { foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) { $map[[int]$p.ProcessId] = $p } } catch { }
    foreach ($d in $new) {
        $script:deadSeen["$($d[0])|$($d[1])"] = $true
        $q = $map[[int]$d[0]]
        $c = if ($q) { "$($q.CommandLine)" } else { '' }; if ($c.Length -gt 220) { $c = $c.Substring(0, 220) }
        $cst = [datetime]::MinValue; try { $cst = [datetime]::new([long]$d[2]) } catch { }
        # the remembered host is this client's only if it started before the client (pids are recycled)
        $g = $script:hostGone[[int]$d[1]]
        if ($g -and $g.start -and $cst -ne [datetime]::MinValue -and $g.start -gt $cst.AddSeconds(120)) { $g = $null }
        J ([ordered]@{ ts=(Get-Date -Format o); kind='DEADCONSOLE'; pid=[int]$d[0]; name=$(if ($q) { "$($q.Name)" } else { '' }); host=[int]$d[1]
            created=$(if ($q -and $q.CreationDate) { $q.CreationDate.ToString('o') } else { '' }); ageSec=$(if ($cst -ne [datetime]::MinValue) { [int]((Get-Date) - $cst).TotalSeconds } else { -1 })
            cmd=$c; chain=(Get-ChainText $map ([int]$d[0]))
            hostGoneAt=$(if ($g) { $g.t.ToString('o') } else { '' }); hostOwner=$(if ($g -and $g.info) { $g.info.owner } else { '' })
            hostOwnerCmd=$(if ($g -and $g.info) { $g.info.ownerCmd } else { '' }); hostOwnerChain=$(if ($g -and $g.info) { $g.info.ownerChain } else { '' })
            vanishedWithHost=$(if ($g) { @($g.vanished) } else { @() }) })
    }
}
$pausePath = Join-Path $PSScriptRoot 'console-hide.pause'

$ring = New-Object System.Collections.Generic.List[object]
$lastPoll = Get-Date
$lastSweep = (Get-Date).AddSeconds(5)
$seen = @{}
$seq = 0
$script:pending = New-Object System.Collections.Generic.List[object]
$script:lastRes = $null
$lastSample = (Get-Date)

[FlashCatcher]::Install() | Out-Null
J ([ordered]@{ ts=(Get-Date -Format o); kind='start'; ver=10; pid=$PID; pollSec=$PollSec; sweepSec=$SweepSec; nearSec=$NearSec; hide=$(if ($NoHide) { 'off' } elseif (Test-Path $pausePath) { 'paused' } else { 'on' }) })

# Heartbeat: the ensure script (scheduled every 15 min) decides on THIS file's freshness instead of
# scanning process command lines - a scan cannot tell this script from its own ensure/job wrappers,
# whose command lines contain this path too (measured 2026-12-16: it counted 2-3 "instances").
$hb = Join-Path $PSScriptRoot 'console-flash-catcher.hb'
$lastHb = [DateTime]::MinValue
function Beat {
    $script:lastHb = Get-Date
    try { [IO.File]::WriteAllText($hb, $PID.ToString()) } catch { }
}
Beat

function Get-FlashDecision($fast, [string]$cls, [string]$title) {
    # v3.2 (2026-12-17): the decision runs on the FAST table (68 ms) instead of a CIM snapshot
    # (725 ms under load), and the caller HIDES straight away - the forensic record (one CIM per
    # batch) is built afterwards. The 'agentq-approve-gui' command-line exemption is GONE: matching
    # 'rules-ticket' as a substring also matched the gate suite's fake-GUI fixtures, which stayed
    # visible for seconds on every land pre-gate (measured 2026-12-17 00:27-00:37). The approval
    # flow marks its deliberately interactive console with a title instead (free to read here).
    if ($cls -notin 'CASCADIA_HOSTING_WINDOW_CLASS','ConsoleWindowClass') { return @{ act = 'skip'; why = 'no:not-console-class'; app = $null } }
    if ($NoHide) { return @{ act = 'skip'; why = 'no:disabled'; app = $null } }
    if (Test-Path $pausePath) { return @{ act = 'skip'; why = 'no:paused'; app = $null } }
    if ($title -match '^Administrator') { return @{ act = 'skip'; why = 'no:owner-title'; app = $null } }
    if ($title -match '^Codwen approval') { return @{ act = 'skip'; why = 'no:owner-approval'; app = $null } }
    $byId = @{}
    foreach ($r in $fast) { $byId[[int]$r.Pid] = $r }
    # A USER launch has exactly three measured shapes, anything else is an agent/background spawn:
    #   .bat double-clicked        parent IS explorer
    #   typed into an open console parent is the console host (the window already existed)
    #   shell in a Start-menu WT   parent WindowsTerminal, grandparent explorer
    # Anything distance-based is wrong: the first version accepted explorer within 12 levels (every
    # agent chain reaches it through Code - Insiders), the second accepted grandparent==explorer (every
    # VS Code HELPER PROCESS is Code <- Code <- explorer: measured culprit 'Code - Insiders.exe:36548').
    $isUser = {
        param([int]$x)
        $r = $byId[$x]; if (-not $r) { return $false }
        $a = $byId[[int]$r.Ppid]; if (-not $a) { return $false }
        $an = "$($a.Name)"
        if ($an -eq 'explorer') { return $true }
        if ($an -in 'windowsterminal','openconsole','conhost') { return $true }
        $b = $byId[[int]$a.Ppid]
        if ($b -and "$($b.Name)" -eq 'explorer' -and $an -eq 'windowsterminal') { return $true }
        return $false
    }
    $cutH = (Get-Date).AddSeconds(-5)
    $hostsFast = 'windowsterminal','openconsole','conhost'
    $userRecent = $false; $userWho = ''
    foreach ($r in $fast) {
        if ($r.Start -lt $cutH) { continue }
        if (& $isUser ([int]$r.Pid)) { $userRecent = $true; $userWho = "$($r.Name):$($r.Pid)"; break }
    }
    if ($userRecent) { return @{ act = 'skip'; why = ('no:user-recent(' + $userWho + ')'); app = $null } }
    $cands = @(foreach ($r in $fast) {
        if ($r.Start -lt $cutH) { continue }
        if ($r.Name -in $hostsFast) { continue }
        $r
    })
    if ($cands.Count -eq 0) { return @{ act = 'skip'; why = 'no:no-recent-app'; app = $null } }
    $app = $cands | Sort-Object Start -Descending | Select-Object -First 1
    return @{ act = 'hide'; why = 'yes'; app = $app }
}

function Invoke-FlashBatch($items) {
    # v3.2 phase 1 only: decide + HIDE per window on the fast table (68 ms), then park the item for
    # the record flush the loop runs ONCE per iteration (and only takes a CIM snapshot when something
    # was actually hidden). The hide therefore never waits on a CIM snapshot, and a burst pays ONE
    # record flush instead of N. Measured 2026-12-17: a CIM per batch still delayed the NEXT window's
    # hide by ~725 ms; this split removes that (hide <100 ms, records trail behind).
    $fast = $null
    try { $fast = [FlashCatcher]::FastTable() } catch { }
    foreach ($w in $items) {
        # v6 (2026-12-17): NEVER dismiss - the owner wants these dialogs visible (they are the signal).
        # What it does instead is CAPTURE the evidence: the failing process is BLOCKED IN ITS LOADER
        # while the dialog is up, so it is still in the process table with its command line and parent;
        # that parent chain names the spawner (the window itself belongs to csrss, useless for
        # attribution). Also logs the newest processes of the last 3 s (the storm context) and the last
        # resource sample. One CIM snapshot per EVENT (~700 ms) is fine: these are minutes apart.
        if ($w.cls -eq '#32770' -and (Test-AppErrorTitle $w.title)) {
            $acted = 'kept-visible'
            $exe = ''
            if ($w.title -match '^(.+?\.exe) - (Application|System) Error') { $exe = $Matches[1] }
            $cands = @(); $recent = @(); $topNow = @()
            try {
                $map = @{}
                foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) { $map[[int]$p.ProcessId] = $p }
                # v10: who holds the most handles right now (the crashed process is still alive behind its dialog)
                try { $topNow = @(Get-TopHandleHolders @($map.Values | ForEach-Object { [pscustomobject]@{ pid = $_.ProcessId; name = $_.Name; handles = $_.HandleCount } })) } catch { }
                $chainOf = {
                    param([int]$x)
                    $o = @()
                    for ($i = 0; $i -lt 8 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
                        $q = $map[$x]
                        $cmd = "$($q.CommandLine)"; if ($cmd.Length -gt 140) { $cmd = $cmd.Substring(0, 140) }
                        $o += ("$($q.Name):$($q.ProcessId)[" + $cmd + "]")
                        $x = [int]$q.ParentProcessId
                    }
                    return ($o -join ' <- ')
                }
                if ($exe) {
                    $cutC = (Get-Date).AddSeconds(-15)
                    # v8: each candidate and its parent carry their console host and whether it is alive -
                    # a child that inherited a dead console is what fails in kernelbase with 0xc0000142.
                    # v9: hostState = none (no console) / live / dead / unconnected (the field still holds the
                    # CREATOR - the blocked child of a failed console connect looks exactly like this).
                    $hostState = {
                        param([int]$x)
                        # only console programs are judged: for a GUI process the field holds its creator's pid
                        if (-not $map.ContainsKey($x) -or ("$($map[$x].Name)" -notin $deadConNames)) { return @($null, $null, $null) }
                        $raw = [long]-1
                        try { $raw = [FlashCatcher]::ConsoleHostRaw($x) } catch { }
                        $hp = if ($raw -ge 0) { $raw -band [long]-4 } else { [long]-1 }
                        $st = 'dead'
                        if ($raw -lt 0) { $st = 'unreadable' }
                        elseif ($hp -eq 0) { $st = 'none' }
                        elseif (($raw -band 1) -eq 0) { $st = 'unconnected' }
                        elseif ($map.ContainsKey([int]$hp) -and ("$($map[[int]$hp].Name)" -in 'conhost.exe','OpenConsole.exe','WindowsTerminal.exe')) {
                            $st = 'live'
                            try { if ($map[[int]$hp].CreationDate -gt $map[$x].CreationDate.AddSeconds(120)) { $st = 'dead' } } catch { }
                        }
                        return @($hp, ($st -ne 'dead'), $st)
                    }
                    $cands = @(foreach ($p in $map.Values) {
                        if ("$($p.Name)" -ne $exe) { continue }
                        if ($p.CreationDate -lt $cutC) { continue }
                        $cmd = "$($p.CommandLine)"; if ($cmd.Length -gt 220) { $cmd = $cmd.Substring(0, 220) }
                        $hs = & $hostState ([int]$p.ProcessId)
                        $phs = & $hostState ([int]$p.ParentProcessId)
                        [ordered]@{ pid = $p.ProcessId; ppid = $p.ParentProcessId; cmd = $cmd; chain = (& $chainOf ([int]$p.ProcessId)); host = $hs[0]; hostOk = $hs[1]; hostState = $hs[2]; pHost = $phs[0]; pHostOk = $phs[1]; pHostState = $phs[2] }
                    })
                }
                $cutR = (Get-Date).AddSeconds(-3)
                $recent = @(foreach ($p in $map.Values) {
                    if ($p.Name -in $consoleNames) { continue }
                    if ($p.CreationDate -lt $cutR) { continue }
                    $cmd = "$($p.CommandLine)"; if ($cmd.Length -gt 140) { $cmd = $cmd.Substring(0, 140) }
                    [ordered]@{ pid = $p.ProcessId; name = $p.Name; cmd = $cmd }
                })
            } catch { }
            $consoles = -1
            try { $consoles = [FlashCatcher]::CountConsoles() } catch { }
            J ([ordered]@{ ts=(Get-Date -Format o); kind='APPERROR'; hwnd=$w.hwnd; pid=$w.pid; title=$w.title; exe=$exe; acted=$acted; consoles=$consoles; cands=@($cands); recent=@($recent); top=@($topNow); res=$script:lastRes })
            continue
        }
        if (-not $fast) {
            $w | Add-Member -NotePropertyName why -NotePropertyValue 'no:no-table' -Force
            $w | Add-Member -NotePropertyName appFast -NotePropertyValue $null -Force
            $script:pending.Add($w)
            continue
        }
        $d = Get-FlashDecision $fast $w.cls $w.title
        $w | Add-Member -NotePropertyName why -NotePropertyValue $d.why -Force
        $w | Add-Member -NotePropertyName appFast -NotePropertyValue $d.app -Force
        if ($d.act -eq 'hide') {
            try {
                [FlashCatcher]::Hide([IntPtr]([int64]$w.hwnd)) | Out-Null
                $w.kind = 'HIDE'
            } catch { $w.why = 'no:hide-failed' }
        }
        $script:pending.Add($w)
    }
}

function Dump-Window([string]$kind, [string]$hwnd, [int]$wpid, [string]$cls, [string]$title, [string]$state, [string]$Pre, $AppHint, $CimMap, $FastRows) {
    # v2 (2026-12-16 evening): attribution is read from ONE process-table snapshot taken here, so a
    # parent that dies a moment later is still named - the whole reason a transient flash used to land
    # as owner=dead with an empty chain. Each near entry carries its parent chain and a src tag
    # ('vscode' when the chain reaches the editor, 'other' otherwise): an integrated terminal never
    # pops a window, so an 'other' entry next to a WINDOW event IS the suspect.
    $map = @{}
    if ($CimMap) { $map = $CimMap }
    elseif ($FastRows) {
        # no CIM for this record (the batch had no hide): synthesize the same field names from the
        # fast table so chains/near still resolve; CommandLine is the one field this source lacks.
        foreach ($r in $FastRows) {
            $nm = "$($r.Name)"; if ($nm -notmatch '\.') { $nm = $nm + '.exe' }
            $map[[int]$r.Pid] = [pscustomobject]@{ Name = $nm; ParentProcessId = [int]$r.Ppid; CommandLine = ''; CreationDate = $r.Start }
        }
    }
    elseif (-not $Pre) { foreach ($p in (Get-CimInstance Win32_Process -EA 0)) { $map[[int]$p.ProcessId] = $p } }
    $chainOf = {
        param([int]$x)
        $o = @()
        for ($i = 0; $i -lt 5 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
            $q = $map[$x]
            $o += ($q.Name + ':' + $q.ProcessId)
            $x = [int]$q.ParentProcessId
        }
        return ($o -join ' <- ')
    }
    $srcOf = {
        param([int]$x)
        for ($i = 0; $i -lt 7 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
            $nm = $map[$x].Name
            if ($nm -match '(?i)^Code( - Insiders)?\.exe$') { return 'vscode' }
            $x = [int]$map[$x].ParentProcessId
        }
        return 'other'
    }
    $owner = $map[[int]$wpid]
    $kids = @()
    if ($owner -and $owner.Name -in $hosts) {
        $kids = @(foreach ($p in $map.Values) {
            if ([int]$p.ParentProcessId -eq $wpid) { @{ pid = $p.ProcessId; name = $p.Name; cmd = ($p.CommandLine -replace '\s+',' '); created = $p.CreationDate } }
        })
    }
    $cutN = (Get-Date).AddSeconds(-$NearSec)
    $near = @(foreach ($p in $map.Values) {
        if ($p.Name -in $consoleNames -and $p.CreationDate -gt $cutN) {
            @{ pid = $p.ProcessId; ppid = $p.ParentProcessId; name = $p.Name; cmd = ($p.CommandLine -replace '\s+',' '); created = $p.CreationDate; chain = (& $chainOf ([int]$p.ProcessId)); src = (& $srcOf ([int]$p.ProcessId)) }
        }
    })
    $nowT = Get-Date
    $recent = @(foreach ($r in $ring.ToArray()) {
        if ($r.t -gt $nowT.AddSeconds(-5)) {
            @{ at = $r.t.ToString('HH:mm:ss.fff'); pid = $r.pid; name = $r.name; cmd = $r.cmd; chain = (& $chainOf ([int]$r.pid)); src = (& $srcOf ([int]$r.ppid)) }
        }
    })
    if ($Pre) {
        # v3.2: the caller already DECIDED and HID on the fast table; this branch only shapes the
        # record (the legacy decision below stays as the fallback for a caller that passes no -Pre).
        $hide = $Pre
        $app = $null
        if ($AppHint -and $map.ContainsKey([int]$AppHint.Pid)) {
            $ap = $map[[int]$AppHint.Pid]
            $app = @{ pid = $AppHint.Pid; name = "$($ap.Name)"; cmd = ("$($ap.CommandLine)" -replace '\s+',' '); chain = (& $chainOf ([int]$AppHint.Pid)) }
        }
    } else {
    # ---- v3 hide decision (only console window classes; #32770 stays watch-only) ----------------
    $hide = 'no:not-console-class'
    $app = $null
    if ($cls -in 'CASCADIA_HOSTING_WINDOW_CLASS','ConsoleWindowClass') {
        $cutH = $nowT.AddSeconds(-5)
        # A USER launch has exactly three measured shapes, anything else is an agent/background spawn:
        #   .bat double-clicked        parent IS explorer
        #   typed into an open console parent is the console host (the window already existed)
        #   shell in a Start-menu WT   parent WindowsTerminal, grandparent explorer
        # Anything distance-based is wrong: the first version accepted explorer within 12 levels (every
        # agent chain reaches it through Code - Insiders), the second accepted grandparent==explorer
        # (every VS Code HELPER PROCESS is Code <- Code <- explorer: measured culprit
        # 'Code - Insiders.exe:36548' on the A/B probe, 2026-12-16 night).
        $isUserLaunched = {
            param([int]$x)
            if (-not $map.ContainsKey($x)) { return $false }
            $a = [int]$map[$x].ParentProcessId
            if ($a -le 0 -or -not $map.ContainsKey($a)) { return $false }
            $an = "$($map[$a].Name)"
            if ($an -eq 'explorer.exe') { return $true }
            if ($an -in 'WindowsTerminal.exe','OpenConsole.exe','conhost.exe') { return $true }
            if ($an -eq 'WindowsTerminal.exe') { return $true }
            $b = [int]$map[$a].ParentProcessId
            if ($b -gt 0 -and $map.ContainsKey($b) -and $map[$b].Name -eq 'explorer.exe' -and $an -eq 'WindowsTerminal.exe') { return $true }
            return $false
        }
        # Candidates come from the near snapshot taken HERE (the fresh process table), not from the
        # 2 s ring poll: the poll can lag a flash by up to 2 s and decided 'no-recent-app' on a
        # window whose app had just been spawned (measured on the A/B probe, 2026-12-16 night).
        $cands = @(foreach ($n in $near) {
            if ($n.name -in $hosts) { continue }
            if (& $isUserLaunched ([int]$n.pid)) { continue }
            $n
        })
        $userRecent = $false
        $userWho = ''
        foreach ($p in $map.Values) {
            if ($p.CreationDate -lt $cutH) { continue }
            if (& $isUserLaunched ([int]$p.ProcessId)) { $userRecent = $true; $userWho = "$($p.Name):$($p.ProcessId)"; break }
        }
        $exempt = ''
        foreach ($c in $cands) {
            $x = [int]$c.pid
            for ($i = 0; $i -lt 8 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
                $cmd = "$($map[$x].CommandLine)"
                if ($cmd -match 'agentq-approve-gui') { $exempt = "$($map[$x].Name):$($map[$x].ProcessId)"; break }
                $x = [int]$map[$x].ParentProcessId
            }
            if ($exempt) { break }
        }
        if ($NoHide) { $hide = 'no:disabled' }
        elseif (Test-Path $pausePath) { $hide = 'no:paused' }
        elseif ($title -match '^Administrator') { $hide = 'no:owner-title' }
        elseif ($exempt) { $hide = 'no:exempt(' + $exempt + ')' }
        elseif ($cands.Count -eq 0) { $hide = 'no:no-recent-app' }
        elseif ($userRecent) { $hide = 'no:user-recent(' + $userWho + ')' }
        else {
            $app = $cands | Sort-Object created -Descending | Select-Object -First 1
            $hide = 'yes'
            try { [FlashCatcher]::Hide([IntPtr]([int64]$hwnd)) | Out-Null } catch { $hide = 'no:hide-failed' }
            if ($hide -eq 'yes') { $kind = 'HIDE' }
        }
    }
    }
    J ([ordered]@{ ts=$nowT.ToString('o'); kind=$kind; hwnd=$hwnd; pid=$wpid; owner=$(if($owner){$owner.Name}else{'dead'}); ownerChain=$(& $chainOf ([int]$wpid)); ownerSrc=$(& $srcOf ([int]$wpid)); ownerCmd=$(if($owner){($owner.CommandLine -replace '\s+',' ')}else{''}); class=$cls; title=$title; state=$state; hide=$hide; app=$(if ($app) { @{ pid=$app.pid; name=$app.name; cmd=$app.cmd; chain=(& $chainOf ([int]$app.pid)) } } else { $null }); children=$kids; near=$near; recent=$recent })
}

$startedAt = Get-Date
try {
    while ($true) {
        try {
        $now = Get-Date
        if (($now - $lastPoll).TotalSeconds -ge $PollSec) {
            # v3.2: the ring comes from the FAST table too - the filtered CIM query cost ~725 ms every
            # 2 s and, when it landed between a show and the queue drain, it sat in front of the hide.
            $fastPoll = $null
            try { $fastPoll = [FlashCatcher]::FastTable() } catch { }
            if ($fastPoll) {
                foreach ($r in $fastPoll) {
                    if ($r.Start -gt $lastPoll.AddSeconds(-1)) {
                        $ring.Add([ordered]@{ t=$now; pid=$r.Pid; ppid=$r.Ppid; name=$r.Name; cmd='' })
                        $seq++
                    }
                }
                try { Update-ConsoleHosts $fastPoll $now } catch { }
            }
            $lastPoll = $now
            $cut = $now.AddSeconds(-60)
            while ($ring.Count -gt 0 -and $ring[0].t -lt $cut) { $ring.RemoveAt(0) }
            if ($ring.Count -gt 400) { $ring.RemoveRange(0, $ring.Count - 400) }
            # v9: a console host vanished in the last minute -> look for the clients it left behind now (every 10 s at
            # most), while the vanish record still names its owner, instead of at the next 120 s sample
            if (($now - $script:lastHostVanish).TotalSeconds -le 60 -and ($now - $script:lastDeadCheck).TotalSeconds -ge 10) {
                $script:lastDeadCheck = $now
                $dead = @(); try { $dead = @([FlashCatcher]::DeadConsoles($deadConNames, $deadMinAgeSec)) } catch { }
                if ($dead.Count -gt 0) { Write-DeadConsoles $dead }
            }
        }

        $batch = $null
        if (((Get-Date) - $lastHb).TotalSeconds -ge 20) { Beat }
        # v6: a light resource sample every 120 s (cost measured: 128 ms) so an APPERROR record can be
        # read against the state of the machine at that minute.
        if (($now - $lastSample).TotalSeconds -ge 120) {
            $lastSample = $now
            try {
                $procs = @(Get-Process -ErrorAction SilentlyContinue)
                $threads = 0; $handles = 0
                foreach ($p in $procs) { $threads += $p.Threads.Count; $handles += $p.Handles }
                $so = [FlashCatcher]::SessionObjects()
                # v8: the desktop heap's REAL use and the dead-console count (see header)
                $dh = @(-1, 0); try { $dh = [FlashCatcher]::DesktopHeap() } catch { }
                $dead = @(); try { $dead = @([FlashCatcher]::DeadConsoles($deadConNames, $deadMinAgeSec)) } catch { }
                # v10: the top handle holders, from the same Get-Process snapshot
                $top = @(); try { $top = @(Get-TopHandleHolders @($procs | ForEach-Object { [pscustomobject]@{ pid = $_.Id; name = $_.ProcessName; handles = $_.Handles } })) } catch { }
                $script:lastRes = [ordered]@{ ts = (Get-Date -Format o); procs = $procs.Count; threads = $threads; handles = $handles; user = $so[0]; gdi = $so[1]; inaccessible = ($procs.Count - $so[2]); deskKB = $dh[0]; heapKB = $dh[1]; deadCon = $dead.Count; top = $top }
                J ([ordered]@{ ts=$script:lastRes.ts; kind='sample'; procs=$script:lastRes.procs; threads=$script:lastRes.threads; handles=$script:lastRes.handles; user=$script:lastRes.user; gdi=$script:lastRes.gdi; deskKB=$dh[0]; heapKB=$dh[1]; deadCon=$dead.Count; top=$top })
                if ($dead.Count -gt 0) { Write-DeadConsoles $dead }
            } catch { }
        }
        [System.Threading.Monitor]::Enter([FlashCatcher]::L)
        try { if ([FlashCatcher]::Q.Count -gt 0) { $batch = [FlashCatcher]::Q.ToArray(); [FlashCatcher]::Q.Clear() } } finally { [System.Threading.Monitor]::Exit([FlashCatcher]::L) }
        if ($batch) {
            $sel = New-Object System.Collections.Generic.List[object]
            foreach ($row in $batch) {
                $f = $row.Split([char]1)
                $cls = $f[2]
                if ($cls -notin 'ConsoleWindowClass','CASCADIA_HOSTING_WINDOW_CLASS','PseudoConsoleWindow','#32770') { continue }
                $key = 'S|' + $f[0] + '|' + $f[3]
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                # v4 fix: Describe emits h,pid,cls,title,fg - this row read $f[4] (the fg flag), so
                # WINDOW records carried title='fg'/'bg' and the title exemptions never matched on the
                # event path (a record logged earlier today read "title":"bg").
                $sel.Add([pscustomobject]@{ kind = 'WINDOW'; hwnd = $f[0]; pid = [int]$f[1]; cls = $cls; title = $f[3]; state = '' })
            }
            if ($sel.Count -gt 0) { Invoke-FlashBatch $sel }
        }

        if (($now - $lastSweep).TotalSeconds -ge $SweepSec) {
            $lastSweep = $now
            $sel2 = New-Object System.Collections.Generic.List[object]
            foreach ($row in [FlashCatcher]::Sweep()) {
                $f = $row.Split([char]1)
                $key = 'S|' + $f[0] + '|' + $f[3]
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                $sel2.Add([pscustomobject]@{ kind = 'SWEEP'; hwnd = $f[0]; pid = [int]$f[1]; cls = $f[2]; title = $f[3]; state = $(if ($f.Count -gt 4) { $f[4] } else { '' }) })
            }
            if ($sel2.Count -gt 0) { Invoke-FlashBatch $sel2 }
        }
        } catch {
            # a transient CIM/property failure must never end the watch: log and keep going
            J ([ordered]@{ ts=(Get-Date -Format o); kind='error'; msg=$_.Exception.Message })
        }
        # v3.3 record flush: the loop NEVER takes a CIM snapshot any more. A batch with hides goes to
        # the hidden record runner (console-flash-record.ps1: one CIM, off this loop), and a batch
        # without hides is written here straight from the fast table (cost ~0). The hide stays <50 ms
        # even mid-burst.
        if ($script:pending.Count -gt 0) {
            $anyHide = $false
            foreach ($w in $script:pending) { if ($w.kind -eq 'HIDE') { $anyHide = $true; break } }
            if ($anyHide) {
                try {
                    $inFile = Join-Path $PSScriptRoot ('console-flash-rec-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
                    $pack = @(foreach ($w in $script:pending) {
                        [pscustomobject]@{ kind = $w.kind; hwnd = $w.hwnd; pid = $w.pid; cls = $w.cls; title = $w.title; state = $w.state; why = $w.why; appPid = $(if ($w.appFast) { $w.appFast.Pid } else { 0 }) }
                    })
                    [IO.File]::WriteAllText($inFile, ($pack | ConvertTo-Json -Depth 4))
                    $psi = [Diagnostics.ProcessStartInfo]::new()
                    $psi.FileName = (Get-Command pwsh -ErrorAction Stop).Source
                    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'console-flash-record.ps1') + '" -In "' + $inFile + '"'
                    $psi.UseShellExecute = $true
                    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
                    [Diagnostics.Process]::Start($psi) | Out-Null
                } catch {
                    J ([ordered]@{ ts=(Get-Date -Format o); kind='error'; msg=('record handoff: ' + $_.Exception.Message) })
                }
            } else {
                $fastRec = $null
                try { $fastRec = [FlashCatcher]::FastTable() } catch { }
                foreach ($w in $script:pending) {
                    Dump-Window $w.kind $w.hwnd $w.pid $w.cls $w.title $w.state $w.why $w.appFast $null $fastRec
                }
            }
            $script:pending.Clear()
        }
        # v3.1: a new console window signals Evt from the win-event callback, so this wakes at once and
        # the hide lands in ~5-20 ms instead of ~120 ms; the 40 ms timeout keeps the poll/sweep cadences.
        [FlashCatcher]::Evt.WaitOne(40) | Out-Null
    }
} catch {
    J ([ordered]@{ ts=(Get-Date -Format o); kind='crash'; msg=$_.Exception.Message; stack="$($_.ScriptStackTrace)" })
    # self-heal: only if the loop had actually lived (a deterministic startup crash must not spin)
    if (((Get-Date) - $startedAt).TotalSeconds -gt 60) {
        try {
            $psi = [Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = (Get-Command pwsh -ErrorAction Stop).Source
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
            $psi.UseShellExecute = $true
            $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
            [Diagnostics.Process]::Start($psi) | Out-Null
        } catch { }
    }
} finally {
    [FlashCatcher]::Remove() | Out-Null
    J ([ordered]@{ ts=(Get-Date -Format o); kind='stop'; polls=$seq })
}
