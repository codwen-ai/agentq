# ADR 0040: a tree kill never takes a console host from under a live client

Status: accepted (2026-12-29, session 367d37c0). Implemented in `ps/bin/agentq-proctree-lib.ps1`; evidence path in
`ps/bin/console-flash-catcher.ps1` v9.

## Context

The owner kept seeing modal `git.exe` / `ssh.exe` / `cmd.exe` / `python.exe - Application Error (0xc0000142)` boxes
while agents worked: the System log's `Application Popup` (id 26) records hold 222 on 2026-12-28 alone, spread
over the day, none caused by desktop heap (1.5 MB of 64 MB committed, ~0.5 KB per console - measured through the
heap view every GUI process maps) or by memory.

- **Mechanism (measured).** A console host (conhost/OpenConsole) is the PPID *child* of the process that created
  the console. `taskkill /T /F` and `Process.Kill($true)` kill by PPID, so the host dies with its owner - but an
  ORPHAN on that console (a process whose parent already exited: `cmd /c start /b ...`, a daemon a build started, a
  gcloud python whose wrapper was killed) is not in the PPID tree and survives, attached to a console nobody
  serves. Every program it starts from then on fails in kernelbase's console connect: `STATUS_DLL_INIT_FAILED`
  (0xc0000142), a MODAL box when the error mode is the default (task trees under wscript, Go daemons), a silent
  failure otherwise (`Program 'git.exe' failed to run ... 0xE9` in slot records; the 12-16/12-17 gate logs where
  every suite after `0xE9 ... No process is on the other end of the pipe` exited -1073741502 in 0-1 s).
- **Reproduced 2026-12-29.** `taskkill /T /F` of a hidden pwsh that had run `cmd /c start /b pwsh ...` killed the
  pwsh and its conhost; the orphan lived on, on a dead console. The v9 catcher logged it as `DEADCONSOLE` 7 s later,
  naming the dead host's owner, its command line and the processes that vanished with it.
- `taskkill /T` also has no start-time check: a recycled parent pid makes it kill an unrelated process.

## Decision

1. **Every agentq tree kill goes through `Stop-ProcessTree`** (`agentq-proctree-lib.ps1`). One snapshot of every
   process with its parent and its console host (the raw `ProcessConsoleHostProcess` value - only a host-written
   value, low bit 1, names a host; low bit 2 is the creator's pid, held until the client connects), then:
   the PPID tree of the root (a child counts only if it started after its parent); the consoles that tree owns and
   every client of them, orphans included; all of it terminated EXCEPT the console hosts, which exit by themselves
   when their last client is gone; a second pass 200 ms later for what started on those consoles meanwhile. The
   caller and its ancestors are never killed. When the helper type cannot be built, `taskkill /T /F` runs - a kill
   is never skipped.
2. **Sites switched:** run-build WEDGED-HARD, `jobs kill`, run-all's suite timeout, reap-terminals' signal helper,
   term-interrupt's child kill, nudge-parallel's overrun, and the timeouts of the doctor's git-autosync run,
   agentq-sync's daemon doctor, the land verdict check, dev-ssh, the autoscaler's estate tick and `agentq.ps1`'s
   cloud-gate `-ListLive` probe (switched 2026-12-29, once the uncommitted edit another session had left in that file
   was landed) - every child there owns a console (`CreateNoWindow` or a hidden `Start-Process`). Left as they are:
   kills of children that inherit the caller's console (no host in their tree: git-autosync's and agentq-v2's bounded
   git, the autoscaler's gcloud call).
3. **Evidence for the kills agentq does not own.** The console-flash catcher (v9) remembers every console host with
   its owner and the owner's command line; when one vanishes it keeps the moment and what vanished with it, and a
   client left behind is logged as `DEADCONSOLE` with `hostOwner` / `hostOwnerCmd` / `hostGoneAt` /
   `vanishedWithHost` - the identification path for tree kills in other repositories, terminal hosts (VS Code
   ptyHost, Windows Terminal) and the app.

## Consequences

- Orphans on a killed tree's console are killed with it. They were part of the work being stopped; before, they
  leaked AND broke every program they started.
- A client the helper cannot kill keeps its console alive instead of losing it.
- Cost per kill: one snapshot (~20-40 ms), the 200 ms second pass, and ~0.3 s for the cached assembly (compiled
  once per source and PowerShell edition under `%LOCALAPPDATA%\agentq\proctree`).
- Not covered by this decision: tree kills in other repositories (codai: `eval/desktop/nightly.ps1`,
  `training/kdwn/reap-scheduled.ps1`, `training/data-governance/gcloud.mjs`, `training/k4-lane-watch.ps1`,
  `ops/vscode-hooks/session-audit.ps1`, `ops/lib/gcloud-read.ps1`, ...). They can dot-source the installed helper;
  until then v9 names them when one leaves a dead console.
- Tests: `jobs` (a job's orphan is stopped by `jobs kill` - it survived `taskkill /T`), `console flash catcher`
  (an unconnected client is not a dead console; a client whose host was killed is).
