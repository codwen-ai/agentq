# ADR 0038: land in seconds - the land lock verifies a verdict and fast-forwards; gating moves before the lock

Status: proposed (AGENTQ-PERF r1, session 7dde91d2, 2026-12-28; coordinator 2b67e1b5). Phase 1 of the performance
program `docs/perf-program-2026-12-28.md`; every number below is from `docs/perf/baseline-2026-12-28.md` (window to
2026-12-28T06:45Z) unless it says otherwise. Labels: **V** measured, **D** derived from V numbers, **E** expected.

Amends ADR 0014 (scheduler), ADR 0019 (gate cache), ADR 0021 (cloud gate pool), ADR 0028/0029 (land hold).
Keeps ADR 0023 unchanged: a verdict is credited only to the tree its evidence attests, and the landed tree is the
gated tree.

Coordinator decisions already taken on these numbers (2026-12-28): keep the NO_PREGATE protocol as it is (D2 below
replaces it, it does not lift it); L1 Normal in-lock path is live (AGENTQ r3's holder-raise watcher, ~07:23Z); L3 fast
lane and CSV row merge: build; L2 predicted pre-gate: design here, build behind a flag, shadow first, after ticket 57.

## Context

### The lock is full, and the gate is what fills it (V)

`land:codai` is a capacity-1 lock. In the 24 h to 06:45Z it was held **23.16 h (96.5 %)**; on 12-27, 24.02 h. The
queue in front of it waited **284.9 h** (p50 50.5 min, p90 3.9 h, max 4.5 h), 79 % of every land's ready-to-landed
time. A hold, split by the journal events around it (181 holds, `land-decomp.mjs`):

| phase inside the lock                                    | p50 s | p90 s | h/day | share |
| -------------------------------------------------------- | ----- | ----- | ----- | ----- |
| lease the land slot                                      | 2     | 8     | 0.37  | 1.6 % |
| merge / pick / install prep                              | 41    | 81    | 2.89  | 12.5% |
| gate launch (`agentq run` spawn to verify queued)        | 9     | 18    | 0.57  | 2.4 % |
| verify:codai queue                                       | 2     | 9     | 0.20  | 0.8 % |
| gate wrapper, local, before the cloud placement          | 28    | 158   | 3.01  | 13.0% |
| cloud submit                                             | 3     | 21    | 0.48  | 2.1 % |
| cloud queue (member claim)                               | 2     | 142   | 1.79  | 7.7 % |
| **cloud remote run (`pnpm gate:land`)**                  | 108   | 425   | 8.76  | 37.8% |
| gate wrapper, local, after the cloud run (verdict judge) | 5     | 49    | 0.99  | 4.3 % |
| push incl. `.husky/pre-push`                             | 15    | 46    | 1.84  | 7.9 % |
| finalize (post-land detach, unlease)                     | 6     | 21    | 0.69  | 3.0 % |
| unattributed                                             | 0     | 89    | 1.49  | 6.4 % |

The gate is 15.8 h/day, **68 % of the lock**. Only 8.76 h of it is the remote run; local process overhead on the
lock's path is 11.96 h/day.

### Why it got this way (V)

On 2026-12-26T02:21Z the fleet protocol became "NO_PREGATE in the foreground with landed tree == gated tree" (after
the ADR 0023 attest incident and the os error 448 environment blocks). Per day, 12-24/25 -> 12-27: pre-gates 314/390
-> 29; in-lock skipped-green 89/49 -> 0; hold p50 46/92 s -> 360 s; lock busy 9.5/13.1 h -> 24.0 h; lands 294 -> 179.

Lifting the protocol would not help. In 7 d, a pre-gate's verdict was reused in the lock in 149 of 189 holds (78.8 %)
where no land landed between the pre-gate and the grant, and in **0 of 283** holds where at least one land did. The
pre-gate runs only before the ticket is taken and is never refreshed while the ticket waits (agentq-v2.ps1, the
pre-gate comment block); at a queue depth of 10-15, main moves 10-15 times first. A pre-gate costs 64 CPU-s p50 on
this host. The coordinator kept the protocol (Decision 1).

### The host multiplies every local step (V, 07:10Z)

CPU 100 % (idle ~0), **processor run queue 189 threads** (max 341) on 32 logical cores, kernel time 44.7 %, 614 k
context switches/s, **745 new processes/min** (git 288, of which 76 `git diff`/min and 42 of those from the Copilot
app host; conhost 202; hook shell processes sh/env/dirname/basename 113; pwsh and powershell 60), Defender 2.2 cores.
With ~189 Normal threads always runnable, a BelowNormal thread runs only on the scheduler's anti-starvation boost:
`git symbolic-ref` took 218 ms at Normal and did not finish in 300 s at BelowNormal. An in-lock gate costs **72 CPU-s
p50 locally** although its work is remote.

## Decision

### D1. The lock does a verdict lookup and one fast-forward push, at Normal, and nothing else

Under `land:<repo>` the holder:

1. reads `origin/<onto>`;
2. takes the candidate commit `C` that was built BEFORE the grant (D2) and checks that its parent is that tip;
3. looks up a PASS verdict for `tree(C)` in the verdict store (`<coord>/cloud-gate-verdicts/<repo>/<tree>.json`, one
   file read), with ADR 0023's evidence rule unchanged, or applies the fast-lane rule (D4);
4. pushes `C` to `<onto>` as a plain fast-forward;
5. journals `land` and one `land-phases` record (D9), and releases; post-land work runs after the release.

The holder raises itself and its process tree to Normal at the grant (L1; codified by an AGENTQ r3 ticket). Nothing on
this path runs below Normal.

Fallback: if step 2 or 3 fails (prediction missed, main moved outside the train, no verdict yet), the land runs
today's in-lock gate on the exact tree, journaled `land-gate-fallback` with the reason. So D1 can never make a land
less safe than today; at worst it is today's land.

E: hold p50 337 s -> < 10 s, p90 < 30 s; at today's 183 lands/day the lock is busy ~0.5 h/day (2 %).

### D2. Gate the predicted tree before the lock (the land train)

The tickets of `land:<repo>` form a train in rank order. For the ticket at rank k, the predicted base is the candidate
commit of rank k-1 (for rank 1, the holder's `C`). The predictor builds `C_k` = the topic picked onto `C_(k-1)`
without a worktree, with the same resolver rules the land applies today. A topic that conflicts fails at prediction
time (exit 5), not after its wait. The gate for `tree(C_k)` runs in the cloud gate pool (ADR 0021) as soon as
`C_(k-1)` exists, for k <= W.

At the grant: if `origin/<onto>` == `C_(k-1)` and the verdict for `tree(C_k)` is PASS, D1 lands in seconds. Otherwise
the ticket re-predicts from the new tip; a verdict whose tree did not change is reused (verdicts are keyed by tree);
else D1's fallback. A failing gate takes its ticket out of the train (quarantine as today) and re-predicts the ones
behind it; its agent is notified (D6).

Invariant, checked in the lock: the tree of the verdict used == the tree pushed. Else the in-lock gate runs.

Stages:

- **L2 (W <= 2), behind `landPredictGate` (default off), SHADOW first:** when a ticket reaches rank <= 2, gate the
  predicted tree (main + the holder's gated commit) in a RENTED gate slot, never in the caller's slot (no exposure to
  ticket 57's detached checkout). In shadow mode the verdict is recorded and never used; the report is the hit rate
  and the wasted cloud runs over >= 40 holds. Turning it on is a separate GO. It lands after AGENTQ r3's 57 (same
  code block). E, simulated on the 1-d samples: mean hold 480 s -> 273-301 s; the speculative gate finishes before the
  holder releases in 59 % of pairs; +1 cloud gate per land, ~90 % of them used.
- **Full train (W = live members + 1):** after D1, D3 and the shadow report. Batching (`landBatch`) becomes a train
  entry that carries several topics; bisect runs outside the lock.

### D3. Constant-time pre-push for land pushes

When agentq pushes `C` (`AGENTQ_LAND_PUSH=1`, `AGENTQ_LAND_GREEN_TREE` == the pushed tree) and the verdict file for
that tree is a PASS, the repo's pre-push hook does that one O(1) check and exits 0: no node, pnpm, turbo or shell
chains. Any mismatch runs the full hook (fail closed). For codai this is the first block of `.husky/pre-push` (a codai
ticket); agentq provides the verdict path. E: push phase p50 15 s -> < 3 s, max 1,440 s -> bounded.

### D4. Fast lanes (L3)

- **Docs/tracker lane (L3a):** a land whose diff onto `origin/<onto>` touches only the repo's fast-lane paths
  (`landFastLane.<repo>`; codai: `docs/**`, `plan/**`, root `*.md|*.csv|*.txt`) skips the full gate: no verify
  ticket, no gate wrapper, no turbo. It is NOT ungated: the repo's own validators for those paths still judge the exact
  merged tree, because they read exactly these files. V (codai `scripts/ci/prepush-cheap-gates.mjs`): ~25 cheap node
  gates, among them `check-tracker-claims`, `-evidence`, `-row-loss`, `check-mojibake`, `check-glossary`,
  `check-brand`, `check-research-refs`, plus `gate-land.mjs`'s prettier check on changed files ("13 of those 29 were
  .md"); for a docs-only land `gate-land.mjs` already skips the turbo step (`resolveScope`). The paths-only gate is
  therefore: the path check, then the repo's declared fast-lane check command (`landFastLaneGate.<repo>`; none
  declared = lane off, fail closed), run on the exact tree; journaled `land-gate-fastlane` with the paths, the tree,
  the command and its duration. Where it runs (in the holder at Normal, or the cloud via a thin in-process client
  when the slot's deps are stale, ADR 0030) is decided with the coordinator. V: 18 docs-only holds/day still ran the
  full wrapper (no cloud job), hold p50 155 s, p90 1,091 s. E: < 60 s each.
- **Row-keyed CSV merge (L3b):** a merge driver for tracker CSVs (codai `plan/*.csv`) keyed by the row id, so two
  lands that touch different rows merge; two different edits of the same row still conflict, loudly, with markers
  around that row only. V: 17 CSV conflicts in 7 d (`plan/kodwen-serving-plan.csv` 16, `plan/kodwen-infra-plan.csv`
  9, `plan/codwen-compute-CANONICAL.csv` 3, `plan/kdwn-pool-plan.csv` 3); those lands had waited p50 767 s, p90
  8,443 s before they failed. V (git 2.53, scratch probe): a `.gitattributes` `merge=csvrow` driver runs in
  cherry-pick, rebase, merge AND `git merge-tree --write-tree` (attributes from the worktree, or `--attr-source`);
  `-c merge.csvrow.driver=...` on the command line is enough, so agentq enables it per land without writing any
  clone's config; with no `merge.csvrow` config at all git falls back to its text merge (today's behaviour); a
  `merge.csvrow` section with a name and no driver is fatal (exit 128), so agentq never writes a partial one. The key
  is not always the first column (`kodwen-serving-plan.csv` keys on `item`), fields are quoted and rows run to
  ~3.6 KB: the driver parses CSV, keys on a header named `id` or `item`, else the first column unique in all three
  versions, and falls back to git's text merge on anything it cannot key (duplicate ids, header change).

### D5. The host-load budget

1. **Priority.** The critical path runs at Normal: the land holder and everything it spawns, the gate wrapper's local
   phases while a land waits on them, the pre-push hook, lease renew and heartbeat, the guard hooks, the commit and
   push lane holders. Background work (builds, tests, research, these analyses) runs BelowNormal or Idle and is
   admitted by load (OQ-004): work that cannot finish is not started, because a starved BelowNormal job holds slots,
   leases and memory while it waits. Raising everything to Normal is rejected: the run queue is the problem.
   Admission is ORDERED: today a lease held by the load hold has no queue (each waiter polls the probe every 5 s on
   its own clock and is admitted after `maxHoldMin` from its own first hold; `agentq bump` covers tickets, not
   leases). V (AGENTQ r3, 12-28): brivio's P1 lease (OS-CORE) waited 28.5 min behind the hold with 5 brivio leases
   waiting at once. Load-held lease waiters get a rank (priority, then FIFO), and a coordinator-designated P1 is
   admitted first, not around the hold.
2. **Where the CPU goes, and who owns each item.** Process churn 745/min: `git diff` from the Copilot app host 42/min
   (the app's owner); conhost 202/min (agentq starts non-interactive children with `CREATE_NO_WINDOW`, so no console
   host); hook shell processes 113/min (one node process per hook instead of sh pipelines); pwsh 60/min (agentq verbs
   become thin clients of the daemon, D7). The in-lock gate wrapper's 72 CPU-s p50 per run is its own ticket
   (target < 10 CPU-s: bundle, submit, poll at a long interval, judge on the runner).
3. **Defender (2.2 cores avg, 3.2 max): no change.** The owner's standing rule (program brief, HOST LOAD,
   2026-12-27 ~00:45Z): "NO Defender exclusions or other host-protection changes to make tests faster." The default
   is therefore no change to host protection; the host relief comes from this section's other levers (Normal priority
   on the critical path with ordered admission, and the process churn). Listed for completeness only: (a) a Dev Drive
   (ReFS) for `E:\gh\.wt`, `E:\gh\.scratch` and the pnpm stores with Defender's performance mode (asynchronous
   scanning; files are still scanned) is also a host-protection change, so it exists only if the owner reopens the
   rule; (b) path exclusions for `E:\gh\.wt`, `E:\gh\.scratch`, `%USERPROFILE%\.codai`, `E:\.pnpm-store`,
   `%LOCALAPPDATA%\pnpm\store` (no on-access scan in those trees) are excluded by the rule; (c) process exclusions for
   git, node and pwsh are excluded by the rule and too broad in any case. The 2.2 cores are the service's own CPU;
   the synchronous scan time inside each process's file opens is extra and would need an admin
   `New-MpPerformanceRecording` to attribute.
4. **Off the host vs. on it.** Off: every gate (codai land gates and pre-commit hooks already are), the verdict
   judgement (the runner), the predictor's gates. On, by necessity: git object and ref work for the merge and the
   push, lease bookkeeping, the guard decisions, the agents' own editors and terminals.

### D6. Notify and wake-up

`agentq notify -When job:<id>|land:<ticket>|ref:<repo>:<ref>|at:<iso> -To <session> [-Message ...]` is registered with
agentq and fires on the event. Delivery, in order: the Copilot app's cross-session message if a CLI or API path to it
exists (none found yet: today only an agent can send one); the agentq inbox, printed on the session's next agentq call
or guard hook. An idle session cannot be woken without an app-side path; until one exists agentq prepares the batched
wake list (who, why, since when) so the coordinator sends one message per session. V: 11.8 % of ready-to-landed time
is the gap between a failed attempt and the retry; 30 % of lands needed more than one attempt.

### D7. Resident daemon and warm slots (OQ-020..025)

The train (D2), the verdict index (D1) and notify (D6) live in the resident process; the PowerShell verbs become thin
clients (OQ-022). V: `agentq note` takes 11.9 s at Normal on this host (agentq.ps1 + agentq-v2.ps1 = 0.94 MB parsed per
call). The warm slot pool (OQ-025) removes slot preparation from the lease (brivio p50 205 s; codai 77
`slot-prep-failed`/day).

### D8. Unlanded detector (classification only)

`agentq unlanded` (daily and on demand; the phase-0 inventory as a tool, incremental) classifies every ref: landed (by
sha, content, patch-id or subject), superseded (pointer), waiting (ticket), quarantined, owner active or idle, UNKNOWN;
and names, per owner, the one action that closes each item (land, supersede with a pointer, abandon, recover). It is
delivered through D6. **It deletes and archives nothing** (owner order 2026-12-24); archiving is an owner decision,
batched. Prerequisite: a stable owner on every publish, commit and backup event (the chat or agent id, not a per-call
`nostable-<pid>-<n>` session). V: of 2,979 codai refs <= 14 d not on main, 636 (21 %) have no owner and 357 are
UNKNOWN.

### D9. Measurement as a product

One `land-phases` journal record per land (the D1 steps, or today's phases) replaces reconstruction; a daily SLO and
perf snapshot goes to the hub (`agentq_*`), with an alert when a p90 exceeds 1.5x its 7-day baseline. The instruments
that drifted are fixed first (ticket 0): `agentq-profile -Compare` reads depth 0 for a queue of 11; `agentq timings`
cannot find land gate logs; perf records carry no phase inside a hold.

### D10. Scaling model

A cap-1 lock with service time S and λ lands/day has utilisation ρ = λS/86,400. Today λ = 183, mean S = 461 s, ρ =
0.98: the queue has no bound. With S = 10 s: ρ = 0.02 at today's rate, 0.12 at 1,000 lands/day, 0.58 at 5,000 (M/M/1
mean wait ~14 s); beyond ~8,000 lands/day per repo, S <= 5 s or train entries of k topics (S/k per topic). The gate
pool needs λ·G·(1 + w)/86,400 members busy, with G ~ 108 s and w the speculation waste (~ f·W/2, f = 7.3 %): ~1.5
members at 1,000 lands/day, ~7.5 at 5,000. The host must spend O(1) local processes per land; agent count beyond that
is bounded by admission, not by the lock.

### D11. Cloud agentq (Codwen, per user and project)

The hub's server-authoritative queue `agentq_queue_items` (codai DSC-0061: per `project_id`, lanes, priority,
capacity, claim, heartbeat and silence sweep) is a ticket queue with no land engine. D1 and D2 apply as a server-side
train per project (the server is the natural single writer); D3 for pushes from devcloud workspaces; D6 through the
hub's push channel (`apps/gateway/src/push`), a direct fit for wake-ups; D8 and D9 per project. D5's Windows priority
policy does not apply (per-user VMs: admission is per-VM concurrency plus the autoscaler); D7 is the server itself;
OQ-025's analogue is a warm devcloud workspace.

## Order

Each item is one ticket, red-first, measured before and after with the same instrument, landed on an exact-sha GO.

| #   | ticket                                                                     | owner       | E effect                                    |
| --- | -------------------------------------------------------------------------- | ----------- | ------------------------------------------- |
| 0   | instruments: `land-phases` record, profile parser, timings log dirs, tools | AGENTQ-PERF | every later number from one instrument      |
| 0b  | stable owner identity on publish/commit/backup events                      | AGENTQ-PERF | 636 ownerless refs -> 0 new ones            |
| L1  | Normal in-lock path (live via watcher; codified)                           | AGENTQ r3   | ~4-6 h/day of lock (measured at ~12:00Z)    |
| L3a | docs/tracker fast lane (path check + the repo's own validators)            | AGENTQ-PERF | ~2 h/day of lock; docs land < 60 s          |
| L3b | CSV row merge driver (codai `plan/*.csv`)                                  | AGENTQ-PERF | adjacent-row conflicts -> 0                 |
| W   | thin gate wrapper (72 -> < 10 CPU-s local per gate)                        | AGENTQ-PERF | ~3.5-4 CPU-h/day less load; shorter gate    |
| A   | ordered admission for load-held lease waiters (P1 first)                   | AGENTQ-PERF | a P1 lease no longer waits 28.5 min         |
| G   | agentq's own land gate under load: load-scaled suite limit or off-host     | AGENTQ-PERF | no suite killed at 25 min with 0 failures   |
| L2  | predicted pre-gate, rank <= 2, rented slot, flag off, shadow (after 57)    | AGENTQ-PERF | shadow report; then ~9-10 h/day of lock     |
| D3  | constant-time pre-push (codai hook)                                        | codai owner | push p50 15 s -> < 3 s                      |
| D1  | verdict-only lock with fallback                                            | AGENTQ-PERF | hold p50 -> < 10 s once D2 predicts         |
| D2  | full train (W = pool), batch + bisect outside the lock                     | AGENTQ-PERF | wait p90 < 5 min, then < 60 s               |
| D6  | notify (inbox first) + D8 unlanded detector report                         | AGENTQ-PERF | retry gap 11.8 % of r2l -> < 3 %; 0 UNKNOWN |
| D7  | daemon (OQ-020..024) + warm slot pool (OQ-025)                             | tbd         | verb < 300 ms; lease-to-ready < 20 s        |
| D9  | hub metric history + regression alerts                                     | tbd         | regressions seen the same day               |

## Consequences

- The lock stops being the bottleneck once the gate leaves it: E hold p50 < 10 s, land wait p90 < 5 min, then < 60 s,
  ready-to-landed p90 < 15 min. Until D2 predicts, L1 + L3 + L2 cut the lock from 23.2 to ~7-9 h/day (E).
- Cloud gate runs grow by the speculation waste (~f·W/2 per land) and the pool sizes from the live members (ADR 0021).
- The invariant is unchanged: the landed tree is the gated tree, checked in the lock; a miss falls back to today.
- Nothing is deleted: the unlanded detector classifies and recommends.

## Rejected

- **Lift NO_PREGATE as it is.** 0 of 283 reuses once one land intervenes; +3.2-8.6 CPU-h/day; 57 exposure.
- **A second land lock.** Two concurrent pushes to `main` race; only predicted trees let lands overlap safely.
- **Everything at Normal.** The run queue is the problem; priority without admission moves the starvation around.
- **Trusting a verdict across bases.** A verdict for main + topic says nothing about main' + topic (ADR 0023); the
  fast lane does not do this either: its validators run on the exact merged tree.
- **A paths-only check with no validators.** codai's cheap gates read exactly the docs and tracker paths (mojibake,
  tracker row loss, claims, evidence); skipping them would let a malformed tracker row reach main and fail every
  later land.
