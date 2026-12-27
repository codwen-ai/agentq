# ADR 0037 - Cloud member liveness: a stopped member ends the wait at once, and an in-lock gate keeps its place

Status: accepted, 2026-12-27 (coordinator 56d6cfca read it in full: accepted with the amendment to item 3; it lands
together with item 1). No code before the ADR 0036 hook-fix install. Each item lands red-first, with its own GO on an
exact sha.

## Context

- 12-27, codai land ticket 934 (46be944c84, WS10) held `land:codai` from 14:32:01Z to 15:14:01Z. Its in-lock cloud gate
  20261227-143303-daa342 ended with gate exit 3 and land exit 6 (`kind=infra`). WS10 re-queued the same sha at 15:18:21Z
  and lost 119 min of queue aging.
- Root cause (V): nothing hung. GCE **stopped the member VM** under the job.
  - `ws-codai-b2` runs with `scheduling.maxRunDuration=21600s` (6 h), `instanceTerminationAction=STOP`. The clock counts
    from the last START (08:33:26Z, a resume); a reset does not restart it.
  - Audit: `compute.instances.deferredStop` by `system@google.com`, 14:33:28.7Z-14:34:19.5Z.
  - The job was claimed 20 s earlier (14:33:08.5Z). `jobs/<id>/alive` (written every 10 s) last at 14:33:58.5Z; the log
    last grew at 14:33:58Z (74,277 B, last line `gate-run: ... gate:model-numbers`); no `result.json`.
- The client saw only silence. `agentq-cloud.ps1` never reads `jobs/<id>/alive`. It waited for the stall-abort
  (`agentqCloudStallAbortSec` 2400 s live; coded default 900 s), then exited 3. The land mapped that to
  "the gate never got its turn (timed out in the queue)" (`agentq-v2.ps1` `Get-GateFailureKind`, `$infraCodes[3]`), and
  the client journalled `cloud-abandoned` "the client gave up before any runner claimed it" for a job that HAD been
  claimed, and re-wrote its spec into `ws/<ws>/queue/`.
- The heal then RESET b2 at 15:12:10Z, 21 s after it started again (15:11:49Z), for a peer job
  (20261227-134127-27467f): the workspace heartbeat was 2339 s old only because the VM had been off.
- Not isolated (V, 7 days to 12-27):
  - 8 GCE `deferredStop`s on runner VMs: b2 x4, ws-codai x3, ws-agentq-win x1. All 4 codai members carry the same
    6 h STOP.
  - The only 2 stall-aborts in 7 days were both member stops: daa342 and 20261227-103124-a76f8a (WS7's $0 v6e compile on
    ws-codai: claimed 10:31:44Z, log last 10:59:51Z, alive last 11:00:34Z, GCE stop 11:00:11Z, aborted 11:39Z).
  - No stall-abort came from a command wedged on a running VM.
- `maxRunDuration` stays: it is the cost safety net (coordinator, 12-27). agentq must live with it.

## Data for N (V, codai, 12-20..12-27)

- 3188 PASS cloud runs (`cloud-done`) on 5 hosts: ws-codai 1433, ws-codai-6 23, b2 892, b3 610, b4 230.
- A run's silence can never exceed its remote duration. Only 1 PASS run lasted more than 1200 s
  (20261227-135558-1489ed, b4, 1329 s), and its sampled max quiet was 160 s. So N = 1200 s would have aborted none of the
  3188 PASS runs.
- Measured silence: the client's 150-s beat line (`remote log silent Ns`) in tee'd logs covers 76 PASS runs (2.4 %).
  Max observed quiet: ws-codai 159 s (n=11), b2 188 s (n=30), b3 311 s (n=15), b4 233 s (n=20); land gates 188 s
  (n=45). The true longest silence is at most the observed value + 150 s: <= 461 s on any member. `gate-run` caps one
  member at 300 s.

## Decision

Each item is one change, in this order (coordinator 56d6cfca, 12-27).

### 1. (a) + (d) + (e): a lost member ends the wait at once; the in-lock gate keeps its place; the texts tell the truth

- **(a) Member-liveness watchdog** in the wait loop of `agentq-cloud.ps1`, once `$claimedAt` is set:
  - read `jobs/<id>/alive` every 30 s (it carries `at`, `host`, `pid`, `intervalSec`);
  - **member-lost** when the alive file is older than 9 x `intervalSec` (90 s) AND the member VM is not `RUNNING`
    (`STOPPING`, `STOPPED`, `TERMINATED`, `SUSPENDED`), or older than 300 s whatever the VM state (the runner is gone);
  - on member-lost: stop waiting at once, journal `cloud-member-lost` (id, host, claimedAt, lastAliveAt, lastLogAt,
    vmState), keep the evidence, park the member with the EXISTING breaker `cloud-down/<host>.json` (until now + 10 min,
    reason `member-lost`; written today by `agentq-cloud.ps1` when a submit fails, honoured by agentq's placement and by
    codai's `cloud-land-gate.ps1` `Test-CloudDown`), and exit with a NEW code **67** (documented in the `agentq-cloud.ps1` EXIT block; `agentq run` passes it through as the command's own exit code). 67 is infra:
    "the member running the job was lost (stopped by GCE or its runner died) - re-run on another member";
  - **runner-restarted** (amendment, note 7, coordinator 12-27): member-lost ALSO when the alive file is older than
    3 x `intervalSec` AND the member's own per-node heartbeat `ws/<ws>/nodes/<host>.json` is newer than `alive.at` with a
    state other than `busy` - whatever the VM state. A runner that holds a job never writes a non-busy heartbeat (its
    loop is inside `processNext` for the whole job), so a newer idle or `boot-setup` heartbeat from the same host proves
    that the agent which claimed the job is gone (killed at boot by the startup script, crashed and restarted by its
    supervisor). Both times come from the same VM clock: no skew. Journal `cause=runner-restarted`; same exit 67, same
    `cloud-down` park (on Windows the orphan job tree can still run in `C:\work\<repo>` until the follow-up reaper).
    - Why not a bare "alive older than 3 x `intervalSec`": on a RUNNING member that can cancel a HEALTHY job, because a
      runner's alive write can stall up to its upload timeout (600 s before the note-7 package bounds it at 20 s).
    - E: 20261227-174234-1e3a91 (ws-agentq-win boot race) would have ended at about 17:43:31Z instead of the cancel at
      17:58:24Z (the stall-abort was due at ~18:23Z).
  - the decision is one pure helper, `Get-CloudMemberLostDecision` (alive age, intervalSec, vmState, and the node
    heartbeat's `at` and `state`), so the suite drives the production definition;
  - a fresh alive with a silent log is NOT member-lost: that stays the silence watchdog's case (item 4).
  - E: daa342 would have ended at about 14:35:30Z instead of 15:13:58Z (38 min less `land:codai` hold); a76f8a at about
    11:02Z instead of 11:39Z.
- **(d) Keep the aging.** When the in-lock gate ends with 67 (or a stall-abort on a claimed run), the land:
  1. re-runs the gate ONCE while it still holds `land:<repo>`. The gate command picks its member itself (codai's
     wrapper claims a free one); the lost member is parked by the `cloud-down` breaker above, so it is not picked
     again;
  2. if that re-run cannot start (no free member, or 67 again), it releases the lock with the ADR 0029 head marker
     (`Invoke-LandRequeueHead`, `agentq-v2.ps1`), so the re-run of the same topic re-queues at the HEAD with its first
     queue time. One retry and one marker per topic: bounded by construction.
- **(e) Two wrong texts**, branched on `$claimedAt`:
  - the client ends a no-result wait with one machine-readable line,
    `[agentq-cloud] <id> no result: claimed=<true|false> host=<ws> cause=<deadline|stall|member-lost>`;
    `Get-GateFailureKind` reads it: unclaimed -> "the gate never got its turn (timed out in the queue)"; claimed ->
    "the gate started on <ws> and went silent for N min (member stopped or command wedged)"; 67 -> member-lost;
  - `cloud-abandoned` and the queue re-mark happen only when `$claimedAt` is unset. A claimed run that ends without a
    result journals `cloud-stall-abort` or `cloud-member-lost`, with host and claimedAt.

### 2. (f) Heal boot grace

- The heal never resets a VM whose `lastStartTimestamp` is less than 5 min old. A workspace heartbeat older than the
  VM's last start means "booting", not "frozen": journal `cloud-heal-skipped` with `reason=booting`.

### 3. (c) No member takes a job it cannot finish

- At submit, `agentq-cloud.ps1` reads the target member's `status`, `lastStartTimestamp` and
  `scheduling.maxRunDuration` (one `instances describe`, next to the existing status read).
- The job's NEED comes from its class history, not from its timeout:
  - class = (repo, lane, normalized command): shell quoting removed, `env K=V` prefixes, `K=V` assignments and leading
    `set -e;`-style statements dropped, `bash -c` / `bash -lc` unwrapped, shas and numbers removed, then the first two
    words. So `env GATE_LAND_BASE=<sha> pnpm gate:land` is the class `codai|gate|pnpm gate:land`, and one script run
    with different arguments is one class;
  - need = the class's p95 remote duration over 7 days (from `cloud-done`) x 1.5 + 10 min, when the class has at least
    5 runs. With less history, need = `TimeoutMin`;
  - V, 7 days to 12-27: `codai|gate|pnpm gate:land` has 1027 runs, p95 437 s, so need = 21 min instead of the gate's
    ~120 min timeout;
  - the p95s are read from a cache, `<coord>/perf/cloud-class-durations.json`. The first submit that finds it older
    than 1 h rebuilds it from the journal, under a mutex. A missing or unreadable cache means "no history", which is
    the conservative direction;
  - why not the timeout (coordinator, 12-27): gate timeouts (~120 min) are far above real runs (most under 10 min).
    Every member would refuse gates for the last ~2 h 10 min of each 6 h, about 36 % of capacity, and the autoscaler
    would start more VMs to cover it. A run that still outlives the budget is caught by item 1 (a) within ~2 min and
    retried by (d); this item only has to prevent the common case.
- If the member is `RUNNING` and `lastStart + maxRunDuration - now < need`, it does NOT queue the job there: it
  journals `cloud-member-budget` (ws, remainingMin, needMin, class, p95Sec) and refuses with exit 4 (cloud unavailable)
  and a reason that names the member. A STOPPED member is eligible, because starting it restarts its clock.
  `Get-GateFailureKind` has no `$infraCodes` entry for 4 today (`agentq-v2.ps1` L4826-4836), so this item adds it as
  infra: a refusal is never a verdict on the topic.
- The decision is two pure helpers, `Get-CloudJobClass` and `Get-CloudMemberBudgetDecision`, so the suite drives the
  production definitions.
- A read-only `-Budget -Json` lists `remainingMin` per member, so a picker can choose before it submits:
  - codai's `scripts/ops/cloud-land-gate.ps1` (`Select-GateMember`) filters on it. That is a codai ticket of mine,
    after this item lands, from a leased codai slot, on the coordinator's GO for its exact sha;
  - agentq's `devcloud-autoscale.ps1` counts a member with less than one gate's worth of budget as unavailable when it
    sizes demand, so a replacement is running before the stop.
- This item touches the member pick, as backlog 36 does (the pick must count queued peer jobs). The two are designed
  together; each still has its own GO.

### 4. (b) The silence watchdog is a backstop, sized from data

- The wait loop tracks the longest quiet stretch after the first streamed byte and journals `maxQuietSec` on
  `cloud-done` and `cloud-fail`.
- Static N = 1200 s (`agentqCloudStallAbortSec` in `ps/bin/agentq-config.json`, through the installer:
  `-AcceptConfigChange agentqCloudStallAbortSec`, ADR 0025). The live value stays 2400 until then: one writer per
  installed file (ADR 0036).
- Later: a nightly derivation `N = clamp(2 x the 7-day max of maxQuietSec, 600, 2400)`, as its own change.

## Tests (red-first, per item)

- (a) `agentq-cloud heal` suite (it drives the PRODUCTION helpers, extracted from `agentq-cloud.ps1` by AST, and pins
  their wiring): `Get-CloudMemberLostDecision` - alive 2 min old + VM `TERMINATED` -> member-lost; alive fresh + silent
  log -> not member-lost (the silence watchdog's case); alive 300 s old + VM `RUNNING` -> member-lost. Wiring pins: the
  wait loop reads `jobs/<id>/alive`, calls the helper, writes the `cloud-down` breaker and exits 67, and never journals
  `cloud-abandoned` for a claimed job. RED today: the helper does not exist and the loop never reads `alive`.
- (d) land suite: an in-lock gate answers 67 -> exactly one re-run under the same lock (`land-gate-retry`); a second 67
  -> head marker written and released; the next land of that topic re-queues at the head with its first queue time.
- (e) `Get-GateFailureKind`: the three causes give their three texts; `cloud-abandoned` only when unclaimed.
- (f) `agentq-cloud heal` suite: `Get-CloudHealDecision` with the VM's start age - started 2 min ago + 39-min-old
  heartbeat -> skip, `reason=booting`; control: started 20 min ago + stale heartbeat -> act.
- (c) budget suite, on `Get-CloudJobClass` and `Get-CloudMemberBudgetDecision`:
  - RUNNING member with 30 min left, class p95 8 min -> ACCEPTED (need 22 min);
  - RUNNING member with 15 min left, class p95 8 min -> refused (exit 4, `cloud-member-budget`, needMin 22);
  - a class with fewer than 5 runs -> need = `TimeoutMin`: 30 min left and a 120-min timeout -> refused;
  - a STOPPED member -> queued; `-Budget -Json` lists remainingMin for every member;
  - `env GATE_LAND_BASE=<sha> pnpm gate:land` and `pnpm gate:land` are one class; the same script with different
    arguments is one class.
- (b) `cloud-done` carries `maxQuietSec`; the config value 1200 arrives only through the installer.

## Not done

- No change to `maxRunDuration` (cost safety net).
- No live config edit: 2400 stays until item 4 is installed.

## Rollout

- This ADR lands together with item 1 ((a) + (d) + (e)), which saves a full agentq gate. The 51d395ea land, its
  install and the `install:agentq` unfreeze go first, as GO'd, and are not delayed by it.
- Then items 2, 3 and 4 in order, each red-first with its own GO on an exact sha.
- After item 3 lands: codai's `Select-GateMember` budget filter, as its own codai ticket.
