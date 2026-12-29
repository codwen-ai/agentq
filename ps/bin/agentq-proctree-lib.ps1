# agentq process-tree kill that never leaves a DEAD CONSOLE behind (2026-12-29). Dot-source it, then call
# Stop-ProcessTree -Id <pid> wherever `taskkill /T /F` or Process.Kill($true) used to stop a tree.
#
# Why: a conhost/OpenConsole is the CHILD of the process that created the console, so a PPID tree kill takes the
# console host down with its owner - but an ORPHAN on that console (a process whose parent already exited:
# `cmd /c start /b ...`, a daemon a build started, a gcloud python whose wrapper was killed) is not in the PPID
# tree and survives, attached to a console nobody serves. Every program it starts from then on fails in
# kernelbase's console connect with 0xc0000142 (STATUS_DLL_INIT_FAILED) - a MODAL "Application Error" when its
# error mode is the default (task trees, Go daemons), a silent failure otherwise ("Program 'git.exe' failed to
# run ... 0xE9" in agentq slot records). Reproduced 2026-12-29: `taskkill /T /F` of a hidden pwsh that had run
# `cmd /c start /b pwsh ...` killed the pwsh and its conhost; the orphan lived on, on a dead console.
#
# What it does instead (Windows): one snapshot of every process with its parent and its console host (the raw
# ProcessConsoleHostProcess value: only a host-written value, low bit 1, names a host), then
#   1. the PPID tree of the root - a child counts only if it started after its parent (pids are recycled;
#      taskkill /T has no such check);
#   2. the consoles that tree OWNS (a conhost/OpenConsole inside the tree) and every client of them, orphans
#      included - they are part of the work being stopped;
#   3. everything in 1+2 is terminated EXCEPT the console hosts themselves, which exit on their own once their
#      last client is gone. A client that cannot be killed keeps its console alive instead of losing it;
#   4. a second pass 200 ms later catches what was started on those consoles meanwhile.
# The caller and its ancestors are never killed. When the helper type cannot be built, the old
# `taskkill /T /F` runs - a kill is never skipped. Returns one line per process (killed / could not kill).

function Get-AgentqProcTreeSource {
  return @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
namespace AgentQ {
public static class ProcTree {
  [StructLayout(LayoutKind.Sequential)] struct PBI { public IntPtr ExitStatus; public IntPtr Peb; public IntPtr Affinity; public IntPtr BasePriority; public IntPtr UniquePid; public IntPtr InheritedPid; }
  [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, ref PBI pbi, int len, out int ret);
  [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, out IntPtr val, int len, out int ret);
  [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(int access, bool inherit, int pid);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr h, uint code);
  class P { public int Pid; public int Ppid; public long Host; public string Name; public DateTime Start; }
  static bool IsHost(string n) { return n == "conhost" || n == "openconsole"; }
  static Dictionary<int, P> Snapshot() {
    var all = new Dictionary<int, P>();
    foreach (var p in Process.GetProcesses()) {
      var x = new P();
      x.Pid = p.Id;
      try { x.Name = p.ProcessName.ToLowerInvariant(); } catch { p.Dispose(); continue; }
      try { x.Start = p.StartTime; } catch { x.Start = DateTime.MinValue; }
      p.Dispose();
      IntPtr h = OpenProcess(0x1000, false, x.Pid);
      if (h != IntPtr.Zero) {
        try {
          var pbi = new PBI(); int ret;
          if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(PBI)), out ret) == 0) x.Ppid = (int)pbi.InheritedPid.ToInt64();
          IntPtr v;
          if (NtQueryInformationProcess(h, 49, out v, IntPtr.Size, out ret) == 0) { long raw = v.ToInt64(); if ((raw & 1) == 1) x.Host = raw & ~3L; }
        } finally { CloseHandle(h); }
      }
      all[x.Pid] = x;
    }
    return all;
  }
  static bool Terminate(int pid) {
    IntPtr h = OpenProcess(0x0001, false, pid);
    if (h == IntPtr.Zero) return false;
    try { return TerminateProcess(h, 1); } finally { CloseHandle(h); }
  }
  // a client of one of the tree's consoles: host-written field naming that host, and not older than the host
  // (an older process pointing at that pid was on an earlier console whose host pid was recycled)
  static bool OnOwned(P q, Dictionary<long, DateTime> owned) {
    DateTime hs;
    if (q.Host <= 0 || !owned.TryGetValue(q.Host, out hs)) return false;
    return hs == DateTime.MinValue || q.Start == DateTime.MinValue || q.Start >= hs.AddSeconds(-1);
  }
  public static List<string> Kill(int root, int caller) {
    var log = new List<string>();
    var all = Snapshot();
    P r;
    if (!all.TryGetValue(root, out r)) { log.Add("pid " + root + " is not running"); return log; }
    var spare = new HashSet<int>();
    int x = caller;
    for (int i = 0; i < 64 && x > 0 && all.ContainsKey(x) && spare.Add(x); i++) x = all[x].Ppid;
    if (spare.Contains(root)) { log.Add("refused: pid " + root + " is this process or one of its ancestors"); return log; }
    var kids = new Dictionary<int, List<P>>();
    foreach (var q in all.Values) { List<P> l; if (!kids.TryGetValue(q.Ppid, out l)) { l = new List<P>(); kids[q.Ppid] = l; } l.Add(q); }
    var order = new List<P>(); var tree = new HashSet<int>(); var queue = new Queue<P>();
    tree.Add(root); queue.Enqueue(r);
    while (queue.Count > 0) {
      var cur = queue.Dequeue(); order.Add(cur);
      List<P> l;
      if (!kids.TryGetValue(cur.Pid, out l)) continue;
      foreach (var c in l) {
        if (tree.Contains(c.Pid)) continue;
        if (c.Start != DateTime.MinValue && cur.Start != DateTime.MinValue && c.Start < cur.Start) continue;
        tree.Add(c.Pid); queue.Enqueue(c);
      }
    }
    var owned = new Dictionary<long, DateTime>();
    foreach (var q in order) if (IsHost(q.Name)) owned[q.Pid] = q.Start;
    var victims = new List<P>();
    foreach (var q in order) if (!IsHost(q.Name) && !spare.Contains(q.Pid)) victims.Add(q);
    foreach (var q in all.Values) if (!tree.Contains(q.Pid) && !IsHost(q.Name) && !spare.Contains(q.Pid) && OnOwned(q, owned)) victims.Add(q);
    var done = new HashSet<int>();
    foreach (var q in victims) {
      if (Terminate(q.Pid)) { done.Add(q.Pid); log.Add("killed " + q.Pid + " " + q.Name + (tree.Contains(q.Pid) ? "" : " (orphan on the tree's console)")); }
      else log.Add("could not kill " + q.Pid + " " + q.Name);
    }
    if (owned.Count > 0) {
      System.Threading.Thread.Sleep(200);
      var again = Snapshot();
      var still = new Dictionary<long, DateTime>();
      foreach (var kv in owned) { P hp; if (again.TryGetValue((int)kv.Key, out hp) && hp.Start == kv.Value) still[kv.Key] = kv.Value; }
      foreach (var q in again.Values) {
        if (done.Contains(q.Pid) || IsHost(q.Name) || spare.Contains(q.Pid) || !OnOwned(q, still)) continue;
        if (Terminate(q.Pid)) { done.Add(q.Pid); log.Add("killed " + q.Pid + " " + q.Name + " (started on the tree's console during the kill)"); }
      }
    }
    return log;
  }
}
}
'@
}

function Import-AgentqProcTree {
  if ('AgentQ.ProcTree' -as [type]) { return $true }
  $src = Get-AgentqProcTreeSource
  # compiled once per source+edition and cached (Add-Type costs ~0.7 s in pwsh, more in Windows PowerShell)
  $hash = ''
  try {
    $sha = [Security.Cryptography.SHA256]::Create()
    $hash = (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($src)) | Select-Object -First 6 | ForEach-Object { $_.ToString('x2') }))
    $sha.Dispose()
  } catch { $hash = '' }
  $base = $env:LOCALAPPDATA
  if (-not $base) { $base = $env:TEMP }
  if ($hash -and $base) {
    $dir = Join-Path $base 'agentq\proctree'
    $dll = Join-Path $dir ("AgentQ.ProcTree.{0}.{1}.dll" -f $PSVersionTable.PSEdition, $hash)
    if (-not (Test-Path -LiteralPath $dll)) {
      try {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $tmp = Join-Path $dir ("tmp-{0}-{1}.dll" -f $PID, [guid]::NewGuid().ToString('N'))
        Add-Type -TypeDefinition $src -OutputAssembly $tmp -OutputType Library -ErrorAction Stop
        # concurrent compilers race here; the first rename wins, the loser drops its copy
        try { Move-Item -LiteralPath $tmp -Destination $dll -ErrorAction Stop } catch { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
      } catch { }
    }
    if (Test-Path -LiteralPath $dll) {
      try { Add-Type -Path $dll -ErrorAction Stop; return $true } catch { }
    }
  }
  try { Add-Type -TypeDefinition $src -ErrorAction Stop; return $true } catch { return [bool]('AgentQ.ProcTree' -as [type]) }
}

function Stop-ProcessTree {
  param([Parameter(Mandatory = $true)][int]$Id)
  if (Import-AgentqProcTree) {
    try { return @([AgentQ.ProcTree]::Kill($Id, $PID)) } catch { }
  }
  @(& taskkill.exe /T /F /PID $Id 2>&1 | ForEach-Object { "$_" })
}
