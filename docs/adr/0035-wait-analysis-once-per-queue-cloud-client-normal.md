# ADR 0035: a waiting queue pays for one holder analysis per 30 s, and a cloud client or a lane holder never runs below Normal

Status: accepted (coordinator 56d6cfca, 2026-12-27, URGENT land-waiter spin: "GO to build the hotfix as ONE sha on
5f527b5ae9"). Built as a hotfix on batch 4+5; batch 6 (ADR 0031) keeps its rank-based poll intervals on top of it.

## Context

Measured on 2026-12-27, 05:07Z, 11 land:codai waiters behind one holder, the host at 100 % CPU:

- **Waiting cost CPU.** Each waiter used 0.5-0.75 core, about 7 cores in total, only to wait. BelowNormal work starved
  meanwhile: `git --version` took 53,277 ms at BelowNormal against 487 ms at Normal.
- **The poll is not a tight loop.** Wait-All sleeps 1.5 s between polls. The cost is the HOLDER ANALYSIS each poll
  runs:
  - `Invoke-LandWedgeReap` (the WaitPoll hook): the hold alert and hold timeout (ADR 0028, 0029), then the wedge,
    futile and stalled branches;
  - `Invoke-StalledHolderReap`: the priority preemptor and the generic stalled-holder reaper.
- **It grows with the hold.** Once the holder has held for `landFutileMin` (25 min), the analysis calls
  `Read-Journal 0 <since>` about twice per poll (Test-GateDeclaredActive over 6 h, the futile branch since the grant).
  Each call reads and splits the WHOLE journal (48.7 MB, 104,915 lines) and loops over it in PowerShell: 2-3 s of CPU,
  every 1.5 s, in every waiter. At the handoff from a 3-hour holder to a fresh one, the head waiter's cost fell from
  0.67 to 0.07 core.
- **Every waiter repeated the same answer.** The analysis is about the HOLDER, so all waiters of a queue compute the
  same verdict. Eleven waiters computed it eleven times every 1.5 s.
- **A cloud client inherited its caller's class.** `agentq run -Where cloud` only bundles, uploads and polls, but it
  kept the class of whoever called it. An agent shell or a hook at BelowNormal (the 12-27 rule for local checks)
  starved it.

## Decision

1. **The holder analysis runs once per `waitHooksEverySec` per queue** (default 30 s; `0` = every poll, the old
   behaviour; `AGENTQ_WAIT_HOOKS_EVERY_SEC` overrides for one call):
   - A waiter's FIRST poll always runs it, so a new waiter still gives every reaper its verdict at once. The existing
     suites pin that: each of their waiters makes one poll (`-TimeoutMin 0`) and expects the reap.
   - After that, a poll runs it only when the queue's `hooks.ran` stamp (in the queue folder) is at least
     `waitHooksEverySec` old. The poll that runs it sets the stamp BEFORE the work, so the queue's other waiters skip it
     from that moment. A whole queue pays about one analysis per 30 s, whatever its depth.
   - A multi-ticket run is due when any of its queues is due, and then stamps them all.
   - An unreadable stamp means "due": fail closed. Analysing too often costs load, never a lock.
   - Admissibility (Test-Admissible under the scheduler mutex) is still judged on EVERY 1.5 s poll, so a freed lock is
     taken as fast as before.
   - The stamp is not a ticket (`Test-TicketFileName`): no reader of the queue takes it for one.
2. **`AGENTQ_POLL_TRACE=<file>`** appends one line per poll: `<iso> <pid> hooks=<0|1>`. It is an opt-in diagnostic that
   never changes a decision. The suite counts polls and analyses with it.
3. **A cloud client runs at least at Normal.** Invoke-CloudRun raises its own process from Idle or BelowNormal to Normal.
   A higher class is kept, and `AGENTQ_RUN_PRIORITY` still names the class exactly. The bundle, upload and poll
   children inherit it.
4. **A process that holds a quick lane runs at Normal.** A local `agentq run` whose held resources include `commit:*` or
   `push:*` runs Normal, like a land run, instead of the quick lane's BelowNormal. `agentq commit` raises itself the
   same way the moment it holds commit:<repo> (it keeps the class through its push:<repo> phase), so its hooks run
   Normal too. Every other commit or push of the repo waits on that lane. Measured 12-27: `agentq run -Resource push`
   sat at BelowNormal holding push:codai 05:30-05:34Z until its 7 processes were raised by hand (KI36J), and a commit
   started BelowNormal held commit:codai while its launcher took 51 s to spawn (EB1). `AGENTQ_RUN_PRIORITY` still
   overrides; one helper (`Set-LaneHolderPriority`) serves the cloud client and the commit verb.

## Consequences

- **CPU.** With N waiters, the analysis goes from N per 1.5 s to about one per 30 s plus one per new waiter: for the
  12-27 queue, from about 7 cores to about 0.1 (an estimate, to be measured after the install).
- **Reaping latency.** A reaper's verdict on a holder that wedges WHILE waiters wait comes up to 30 s later. Every
  reaper's threshold is minutes (stale 10, futile 25, stall 30), and the preemptor already waits `preemptGraceMin`.
- **Hold alert.** It still fires once per `everyMin`, now judged at 30 s granularity.
- **Tests.** `land holder reap` case HW is causal: with `landHoldAlert.everyMin` 0, each analysis journals one
  `land-hold-long`, so the alert count IS the analysis count, on the old code and the new alike. Two waiters, one
  minute each, behind a live holder:
  - the old code ran it on every poll (dozens);
  - the new code runs it 2-6 times, while the trace shows at least 10 polls.
    `cloud place` case 2b checks that a child of a BelowNormal parent inherits BelowNormal (the precondition), then
    reads the cloud client's own class: Normal, or exactly `AGENTQ_RUN_PRIORITY`. `job object` case 7b runs push and
    commit lanes from a BelowNormal caller and reads the command's class: Normal; case 7c commits from a BelowNormal
    caller and reads the class its pre-commit hook got: Normal.
- **Test hygiene, same hotfix.** A killed run of `jobs` left its flat-log CPU burner spinning about 2 h (12-27, parent
  gone, 0.5-0.6 core). The burner is now bounded by itself: it leaves when its owner process (pid and start time) is
  gone, or after 300 s. Case a2 kills an owner that started one and requires the burner to exit within 20 s. The whole
  suite runs in try/finally: every process that names the run's temp root is killed by literal pid, and the temp root
  is removed (guarded to the minted leaf). Two final checks turn a leftover process or temp root red.
- **Not done here.** The journal is still read whole by `Read-Journal 0 <since>`. That is the scaling bug underneath,
  and its fix (rotation, or a tail read bounded by `since`) is proposed separately. Batch 6 (ADR 0031) adds
  rank-based poll intervals and a fail-closed scheduler mutex on top of this.
