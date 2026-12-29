# ADR 0041: a job that must outlive an app restart asks for it - `job-start -SurviveRestart`, opt-in and hard-bounded

Status: accepted (owner, 2026-12-29: "Opt-in per job (job-start -SurviveRestart): only the jobs that ask for it
explicitly; a hard duration limit (they stop by themselves), visible in jobs list, stopped with jobs kill <id> or all at
once"). Amends ADR 0026 decision 6, which rejected escaping the host's job object for EVERY job; the default stays as
ADR 0026 left it. Reuses the WMI launch of ADR 0008 (post-land hook) and the kill-on-close job object of ADR 0003 W2-4.

## Context

- **Every tool-call shell of the Copilot app runs in a kill-on-close job object without breakaway** (ADR 0026), and a
  `job-start` runner inherits it. When the app restarts or closes a session, every job that session started dies.
- **Measured 2026-12-29 07:20**: an app restart killed the 109-suite gate-list job of the agentq integration branch,
  40 minutes into a ~42-80 minute run. The gate had to be relaunched by hand through WMI to finish.
- **ADR 0026 rejected a launcher outside the job object as the default.** Kill-on-close is the app's cleanup policy,
  and closing the app is the owner's "stop everything" for what the agents started. That stays true for every job that
  does not ask otherwise.
- **The owner asked for the escape as an explicit, bounded choice per job.** This ADR implements that choice.
- **The escape route is already measured.**
  - `CreateProcess` with `CREATE_BREAKAWAY_FROM_JOB` is refused (win32 5).
  - A process created by WMI (`Win32_Process.Create`) is a child of the WMI provider host and in none of our job
    objects (ADR 0008).
  - WMI gives a new process the user's LOGON environment. The caller's block passed in
    `Win32_ProcessStartup.EnvironmentVariables` arrives verbatim (2026-12-29: 81 of 81 variables, none added).
  - A console program created by WMI gets a new visible window. `wscript` + `hidden-run.vbs` starts it hidden, and with
    `--wait` the launcher lives exactly as long as its child. This is the guard's `cim-hide` rule.

## Decision

1. **`job-start -SurviveRestart` (opt-in) creates the runner through WMI.**
   - Command line: `wscript.exe hidden-run.vbs --wait pwsh -File job-run.ps1 -Id <id> -Escaped`.
   - `ShowWindow` 0, the job's cwd, and the caller's whole environment block.
   - job-start returns at once and prints the launcher pid.
   - The record gets `surviveRequested`, `survive`, `escape` (`wmi`), and `launcherPid`/`launcherStart`.
   - One `job-survive` journal line names the escape and the bound.
2. **The escaped runner records itself and holds its tree.**
   - `job-run -Escaped` writes its own `pid`/`pidStart` and `runnerScope` (its job-object scope, `none` when the escape
     worked).
   - It then enters a NEW kill-on-close job object of its own (`Enter-AgentqJob 0`; weight 0 = no CPU rate, so the
     weighted `agentq run` jobs nested inside keep their share).
   - Whatever kills the runner, even a bare `TerminateProcess`, takes the whole tree with it.
   - If that job object cannot be made, the runner REFUSES to run the command (failed, `refused`).
3. **A hard max-run, always for an escaped job.**
   - `-MaxMin` (0 < n <= 1440) sets it. Without it, `-SurviveRestart` gets max(30, 3 x ExpectedMin). Given explicitly,
     it also bounds an ordinary job.
   - `job-run` arms a watchdog thread (a runspace, independent of the pipeline). At `deadlineAt` it stops every child
     tree of the runner with `Stop-ProcessTree` (console hosts spared, ADR 0040). It repeats for 15 s, so a child that
     starts late is caught too.
   - The record says `killed`, exit 124, `killReason: max-run`, and the log names the bound.
   - If the job's output has not ended 15 s after the kill, a process outside those trees holds it. The watchdog then
     writes the record itself and ends the runner; the runner's own job object takes the rest.
   - A runner whose watchdog cannot be armed refuses to run the command. A bound that fails open is no bound.
4. **Visible and stoppable.**
   - `jobs list` shows `RUNNING[survive, stops in Nm]`. A bound-stopped job reads `KILLED(124)[max-run]`.
   - `jobs show` says the job survives an app restart, when it stops and how to stop it now.
   - `wait-job` names the hard bound.
   - `jobs kill <id>` stops one job. `jobs kill -SurviveRestart` stops every running one and nothing else: closing the
     app no longer does that, so this command takes its place.
5. **Readers do not misjudge an escaped job.**
   - A dead `-SurviveRestart` job is never `host-exit` or `host-exit-inferred`: it ran outside its host's job object.
     It is `unknown`, or `host-reboot` after a reboot.
   - `jobs orphans` does not report it as `job-ownerless`: outliving its owner is the point, and its bound replaces the
     owner as the limit.
   - The hub row is unchanged: the new fields are local, like `deadCause`.
6. **Fails toward the ordinary job, loudly.**
   - The escape does not happen in three cases: WMI refuses or times out (30 s), the machine is not Windows, or
     `AGENTQ_JOB_NO_ESCAPE=1` is set. The last is the machine-wide off switch.
   - In those cases job-start launches the ordinary way, warns on stderr ("-SurviveRestart NOT applied (...)") and
     records why in `escape`. The job keeps its bound.

## Consequences

- A full gate started with `-SurviveRestart` finishes across an app restart. Every other job still dies with its
  host, as ADR 0026 decided.
- Closing the app is no longer a complete stop. The escape is opt-in and journalled, every escaped job carries a
  deadline of at most 24 h, and `jobs kill -SurviveRestart` stops them all in one command.
- An escaped job does not hold its owner's slot lease beyond the existing rules. A lease stays active while a running
  job writes its log inside the slot (ADR 0003 W1-3).
- Cost: job-start + WMI create took 0.7 s on this machine (the ordinary launch stays the default). The watchdog is
  one runspace in the runner; the own job object is the cached `AgentQ.JobObj` dll that `agentq run` already loads.
- Tests (test-jobs.ps1, red on the previous tools). The decisive case starts a job from inside a kill-on-close job
  object without breakaway: `agentq-jobobject.ps1`, the only holder of its handle, models the app's tool shell. Closing
  that job kills the ordinary job started next to it. The `-SurviveRestart` one keeps running, finishes its work and
  has the caller's environment. Further cases:
  - the bound stops an escaped job and an ordinary one by itself;
  - a runner killed alone takes its command with it;
  - `jobs kill <id>` and `kill -SurviveRestart` stop exactly the jobs they name;
  - the default bound, the 24 h ceiling, the off switch, the death cause and the orphan report.
