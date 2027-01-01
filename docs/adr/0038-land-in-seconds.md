# ADR 0038: land in seconds - the land lock verifies a verdict and fast-forwards; gating moves before the lock

Status: proposed (AGENTQ-PERF r1, session 7dde91d2, 2026-12-28; coordinator 2b67e1b5). Phase 1 of the performance
program `docs/perf-program-2026-12-28.md`; every number below is from `docs/perf/baseline-2026-12-28.md` (window to
2026-12-28T06:45Z) unless it says otherwise. Labels: **V** measured, **D** derived from V numbers, **E** expected.

Amends ADR 0014 (scheduler), ADR 0019 (gate cache), ADR 0021 (cloud gate pool), ADR 0028/0029 (land hold).
Keeps ADR 0023 unchanged: a verdict is credited only to the tree its evidence attests, and the landed tree is the
gated tree. The one exception stays the one that already exists: a docs-class land credited on a cloud verdict for
its OWN tree (ADR 0030; codai's wrapper reuse). L3a moves that credit into the holder and adds no new exception.

Coordinator decisions already taken on these numbers (2026-12-28): keep the NO_PREGATE protocol as it is (D2 below
replaces it, it does not lift it); L1 Normal in-lock path is live (AGENTQ r3's holder-raise watcher, ~07:23Z); L3 fast
lane and CSV row merge: build; L2 predicted pre-gate: design here, build behind a flag, shadow first, after ticket 57.

Amendment 1 (2026-12-28, docs only; the status stays proposed):

- D4 L3a is the verdict-only own-tree lane as built (coordinator decision: option 2), with L3a-2 and the W design
  note (D4b).
- D4 L3b has landed in codai.
- D5 records L1's before and after, the stray-reaper runaway under the day's host load, and the owner's Defender
  reversal with its measurements.
- The Order table and Rejected follow.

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

Stage 1 (owner 2027-01-01: "no agent waits in a queue for more than a few seconds"; he chose "main always green,
re-verify outside the lock, keep the place at the head, then D2"). Built before D2, so the fallback above has an
alternative when the miss is only "main moved": the holder hands the lock on with nothing pushed (`land-reverify-outside`,
exit 75), the same land process re-runs its pre-gate on the new tip outside the lock, and its next ticket keeps its place
at the head through the ADR 0029 marker. It applies to one topic, the holder's own, whose pre-gate passed and whose base
really moved, with no ledger entry for the tree; a batch, a bisect, a skipped pre-gate and more than `landReverifyMax`
rounds (default 2) take the fallback, journaled `land-gate-fallback` with the reason.

- V (journal, 48 h to 2027-01-01 07:00Z): 88 in-lock gates in codai, brivio and agentq. 40 were this case (the pre-gate
  passed, main moved before the grant), 34 a pre-gate that never ran because its rented slot read as foreign (a
  host-less lander's child lease minted another session key - fixed in the same change), 10 a lockfile that differed
  between the caller's slot and the rebased result, 4 other. codai: those tickets had waited p50 197 s before the
  grant, the green-skip ones p50 1 s.
- E: with land gaps >= 5 min 91 % of the time and a codai pre-gate p50 341 s, one round usually finds main unchanged;
  what it does not buy is throughput under a deep queue - every land after the first is stale again. That is D2.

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

L2-P (2027-01-01, the first step of L2, built before it): the PREDICTION half alone, in shadow, at no gate cost. With
`landPredictGate.<repo>` = `shadow` (on for codai and agentq; absent = off), a land waiting at rank 1 behind the one holder predicts the tree it will
be granted - its topic merged onto (origin/<onto> + the holder's topic), `git merge-tree` plus one throw-away commit
object, with the land's own merge drivers - in its poll hook, once per holder or tip change, and journals `land-predict`.
At the grant the lock journals `land-predict-shadow`: predicted and actual tree, `hit`, `mainMoved`, `leadSec` (how long
before the grant the prediction existed) and why a miss missed (the holder did not land, or main moved elsewhere). Nothing
reads it back: no verdict, no gate, no change to the land. It answers the two L2 questions with the fleet's own traffic
before a single predicted gate runs - how often the prediction is right (a miss is a gate L2 would waste) and whether
the lead time would cover a gate (`leadSec` against the repo's pre-gate durations). Report, after >= 40 holds:
`Get-Content ~\.codai\coord\journal.jsonl | ConvertFrom-Json | Where-Object event -eq 'land-predict-shadow' | Group-Object repo, hit`.

### D3. Constant-time pre-push for land pushes

When agentq pushes `C` (`AGENTQ_LAND_PUSH=1`, `AGENTQ_LAND_GREEN_TREE` == the pushed tree) and the verdict file for
that tree is a PASS, the repo's pre-push hook does that one O(1) check and exits 0: no node, pnpm, turbo or shell
chains. Any mismatch runs the full hook (fail closed). For codai this is the first block of `.husky/pre-push` (a codai
ticket); agentq provides the verdict path. E: push phase p50 15 s -> < 3 s, max 1,440 s -> bounded.

### D4. Fast lanes (L3)

- **Docs lane (L3a), as built: verdict-only (option 2; coordinator 2b67e1b5, 2026-12-28).** The first design (the
  path check plus the repo's own validators, run in the holder) is dropped. codai's docs-only gate is 24 cheap gates,
  prettier on the changed files and `gate:platform` (187 `gate:chain` members): ~75-100 node processes. That would
  take minutes per land at Normal under today's load, slower than now.

  Instead, config `landOwnTreeLane.<repo>` (JSON true) lets the HOLDER credit a land without starting the gate
  wrapper when ALL of these hold:

  - (a) Every changed path is exempt under `landExactTree`. One shared classifier, `Test-LandExactTreeExempt`, is
    pinned by a test to `cloud-land-gate.ps1`'s own rule on a 30-path fixture: `^(docs|plan)/` or `^[^/]+\.md$`,
    case-insensitive. Root `*.csv` / `*.txt` stay out because that rule keeps them out. `*` now matches one or more
    characters, so a root file named just `.md` is out too, as in that rule.
  - (b) The land deletes nothing. An own tree cannot hold a deletion; with `--no-renames`, a rename is a deletion.
  - (c) The land slot's tracked files are exactly HEAD.
  - (d) The green ledger holds a fresh verdict for the land's OWN tree, under the land gate's command, recorded by a
    cloud run (`where = cloud-land-gate`) or verified `attest`. The own tree is `Get-LandOwnTree`, a port of codai
    `scripts/ci/green-ledger.mjs landOwnTree`. V: it computes the same tree on a fixture with spaces, non-ASCII, a
    nested add and a deletion, and on a real codai commit.

  That is the verdict the wrapper itself would find and reuse (`cloud-land-gate.ps1` l.395-443), with ADR 0030's
  cloud-origin condition on top: no new verdict source. The lane is evaluated only when there is no exact-tree green.
  Anything else gates exactly as before. `AGENTQ_NO_OWNTREE_LANE=1`, or `false` in the config, turns it off. Journal:

  - `land-gate-owntree-credit`: one line per credited land (verdict key, own tree, `at`, `where`, the sha the push
    sends);
  - `land-gate-owntree-miss`: why a docs-class land was not credited.

  Status (V): committed as `2fa360e58cd6` (pid 573149940f51) and focused-green (cases P, 16-22). AGENTQ r3 reviewed
  it, and it is GO'd for the 2026-12-28 21:00Z stack, where the full `land install` / `land gate attest` suites run.

  V (journal, since NO_PREGATE 12-26T02:21Z, 2.26 d): docs-class lands are 30.9/day.

  - 8.8/day already reused an own-tree verdict inside the wrapper: hold p50 90 s, of which the wrapper chain is p50
    19 s, p90 69 s. These are the lane's lands. E: each saves that chain minus the lane's own 3-10 s (V: codai's
    25,155-entry tree, Normal, under load), ~0.1 h/day of lock.
  - 22.1/day found no own-tree verdict and ran the cloud gate inside the lock: hold p50 243 s, 2.21 h/day. The lane
    alone cannot help them; L3a-2 can.

  Known gap, not widened (AGENTQ r3's review; codai backlog 64, WS5): codai's cloud `gate:land` has no `origin/main`
  in its checkout, so `check-tracker-claims` judges `landed:<sha>` claims against HEAD and `tracker-evidence` skips.
  An own-tree verdict for a plan/docs change can therefore carry a claim for a sha that is not on main. The wrapper's
  reuse has the same gap today; WS5's codai fix (fail loudly, never skip) closes both paths.

  Follow-up (AGENTQ r3's review, perf): in a lane-enabled repo, every non-green land runs `merge-base` +
  `diff --name-status` inside the lock before it learns that it is not docs-class. The fix: reuse the land's
  changed-path list, or stop at the first non-exempt path.

- **L3a-2: the own-tree verdict before the lock, for docs-class lands.** An own tree does not move with main, so a
  verdict made while the ticket waits stays valid however many lands intervene. Decision 1's 0/283 was about
  gate-tree keys, so it does not apply here.

  - (i) ACCEPTED as a fleet rule (coordinator, 2026-12-28; stated in every docs-only GO). Before queueing, the agent
    runs codai's land gate once in its own slot:
    `agentq run -Resource verify:codai -Where local -- pwsh -NoProfile -File scripts/ops/cloud-land-gate.ps1`. The
    wrapper reuses that verdict today; the lane credits it from the 21:00Z stack. Code lands stay NO_PREGATE.
  - (ii) Later: the same run made automatic in a rented slot (never the caller's: hazard 57). It needs its own GO
    with (i)'s numbers (hold p50, lock h/day, cloud runs moved), behind a flag, shadow first.

  E: the 22.1/day in-lock cloud gates of docs lands leave the lock. Hold p50 243 s -> ~90 s, ~0.9 h/day of lock
  (D: 22.1/day x (243 - 90) s). Cloud gate runs move rather than multiply; the extra runs are only for lands that
  never reach the lock.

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

  Status (V): landed on codai main as `1af715562991` (2026-12-28 13:13:56Z).

  - 3 commits, 6 files, +441/-1: `scripts/ci/csv-row-merge.mjs` with its tests, `.gitattributes`
    `plan/**/*.csv merge=csvrow`, and `gate:csv-row-merge` in `gate:chain`.
  - Landed tree == in-lock gate tree `c46f852587c5` (cloud run 20261228-131106-1e61b5, 187 members PASS).
  - Replayed on the 14 replayable CSV land conflicts of 12-21..28: 13 merge; the same-row one still conflicts.
  - It stays inert until agentq names the driver per land (`-c merge.csvrow.driver=...`), the agentq half, which is
    next.

  Lesson (V): the first land went red at `gate:census`, then a rehearsal went red at `gate:ci-crosscheck`. A new
  `gate:chain` member needs two more edits in the same commit: the census baseline (`gate-census.test.mjs`
  `PRE_PATCH_MEMBERS`) and the CI door (`gate-fast-members.mjs` `FAST_MEMBERS`). One full, non-bail rehearsal on the
  cloud pool shows every remaining red in one run.

### D4b. The thin in-lock gate wrapper (W): design note

Today (V), the in-lock gate is a chain of processes around ~100-180 s of remote work:

- the holder runs `agentq run -Resource verify:<repo>` (a queue ticket);
- that runs `run-build.ps1` (log, lock, wedge watch);
- that runs codai `cloud-land-gate.ps1` (P1 refusals, own-tree reuse through `node green-ledger.mjs`, member claim);
- that runs `agentq run -Where cloud` (bundle, upload, poll, autoscaler `-Demand` launch);
- then `node cloud-gate-verdict.mjs judge --record`, then `node green-ledger.mjs put`.

In all: 4 pwsh, 3 node, and the git calls between them. Local cost: p50 72 CPU-s and 71-150 local processes per gate
(7 d, 745 runs). The wrapper-only phases after L1 (V, land:codai holds, W1 07:23-09:17Z, n = 13): gate launch 31 s,
verify-queue wait 16 s, local work before the cloud call 48 s, the judge after it 5 s, the return 1.4 s (p50 each),
of a 494 s hold. W2 (09:17-11:13Z, n = 10): 30 / 6 / 70 / 10 / 2.3 s of 532 s.

What leaves the lock (one ticket each, red-first, before/after CPU-s and seconds from the same instrument):

- **W1, the `verify:<repo>` hop of an IN-LOCK gate.** The holder already serialises on `land:<repo>`; the verify
  ticket only adds a pwsh start and a queue. That queue can hold the lock behind an agent's own cloud gate in
  `verify:codai`: 0.51 h/day (1 d), 53.6 h over 7 d, max 42 min. Instead the holder calls `run-build.ps1` directly,
  which already short-circuits its own build ticket through `AGENTQ_HELD`. The direct gate keeps what the hop's
  `agentq run` gave its tree: a kill-on-close job object (weight 9), so a detached leftover of the gate (a hung gcloud or
  pwsh of the cloud client) dies when the gate ends, and `land-gate-direct-done` records the job's process count and CPU.
- **W2, member choice outside the lock.** The autoscaler keeps a warm claim and a live-member snapshot, instead of
  `-ListLive` inside the gate (seen: "ListLive timed out after 90 s").
- **W3, the cloud client in-process.** The wrapper's inner `agentq run -Where cloud` (the 4th pwsh) becomes a
  dot-sourced call. Polling stays in-process GCS reads.

What evidence stays (unchanged):

- the runner's attest line for the exact tree (ADR 0023);
- the remote exit;
- the PASS that `cloud-gate-verdict.mjs` records for the exact tree (the pre-push hook's `verify --tree`);
- the own-tree record in the green ledger;
- agentq's `Test-GateEvidence` on the gate's log.

codai's wrapper stays the policy owner (P1 refusals, reuse, claims, exits 64/65/66). W removes hops around it, not its
checks.

E: per in-lock gate, local processes 71-150 -> ~15 and local CPU 72 -> ~15 CPU-s. The five wrapper phases, ~102-118 s
at p50 after L1, become ~25 s. Across ~180 gates/day that is ~2.9 CPU-h/day less host load and ~75-95 s off hold p50.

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

   L1, measured (V: land:codai holds by acquire time from the journal; W0 = 03:33-07:23Z, before L1, n = 10;
   W1 = 07:23-09:17Z, L1 only, n = 13):

   - hold p50 773 -> 494 s (-36 %), p90 2,958 -> 832 s (-72 %);
   - the in-lock local gate work before the cloud call: p50 347 -> 48 s, p90 1,500 -> 74 s;
   - the judge after it: p50 51 -> 5 s.

   What grew is what L1 does not cover, and it grew with load (startProbe p50 468 -> 689 ms): prep 71 -> 103 s and
   push 32 -> 48 s (p50). Those are D3's and D4b's targets. Caveats: n = 23 post-L1 holds through 11:13Z, under the
   40 the coordinator asked for; the stray-reaper runaway (item 2) ran through all three windows, so the after-windows
   are biased against the lever, not for it.

2. **Where the CPU goes, and who owns each item.** Process churn 745/min: `git diff` from the Copilot app host 42/min
   (the app's owner); conhost 202/min (agentq starts non-interactive children with `CREATE_NO_WINDOW`, so no console
   host); hook shell processes 113/min (one node process per hook instead of sh pipelines); pwsh 60/min (agentq verbs
   become thin clients of the daemon, D7). The in-lock gate wrapper's 72 CPU-s p50 per run is ticket W (D4b).
   V (coordinator 2b67e1b5, 2026-12-28, the root cause of the day's host incident): the daily `codai-stray-reaper` run
   sized a directory with `EnumerateFiles('*', AllDirectories)`, which FOLLOWS pnpm junctions.
   - It ran from 02:50Z until it was killed at 11:27Z: 4-5 M directory handles growing ~5,000/s, ~1 core. Every handle
     was under one scratch tree's `node_modules\.pnpm`.
   - Its log has no 'done' line since 12-22.
   - No time limit could stop it. The limit was PT72H, and the task starts the reaper through `hidden-run.vbs`
     without `--wait`, so neither a limit nor IgnoreNew reaches the child.
   - The task is disabled until ticket R lands: a bounded walk that skips reparse points, `--wait`, and PT2H.
   - V (live, 13:27Z): 20 of the 70 `hidden-run.vbs` tasks run without `--wait`. `--wait` fits one-shot ticks only,
     not service launchers, so each one is classified before it changes (git-autosync's is AGENTQ r3's backlog 68).
3. **Defender: the owner reversed the 12-27 rule at ~09:05Z on 2026-12-28.** Verbatim: "But I approve Defender
   exclusions and other host protection changes to the drive to make it faster". He chose the scope: dev folders
   only.

   - Applied through his UAC click, 09:16:49-09:16:59Z (V, coordinator 2b67e1b5, from the elevated script's log):
     `Add-MpPreference -ExclusionPath` with `E:\gh`, `E:\.pnpm-store`, `C:\Users\vladu\AppData\Local\pnpm\store`,
     `C:\Users\vladu\AppData\Local\pnpm-cache` and `C:\Users\vladu\.codai` (5/5 present after), and
     `EnableLowCpuPriority = True` (scheduled scans only).
   - Left out: process exclusions; tamper protection and real-time protection, which stay on; the 22 exclusion paths
     that existed before, which were neither read nor changed. Not pursued: a Dev Drive with Defender's performance
     mode.
   - Already in place: `E:\gh` is not in the Windows Search index, last-access updates are off, and 8dot3 names are
     disabled on E:.
   - Undo, owner click only: `Remove-MpPreference -ExclusionPath` with the same 5 paths, plus
     `Set-MpPreference -EnableLowCpuPriority $false`.

   Measured, split at 09:16:49Z (V):

   - MsMpEng cores: before, spot samples only (2.2 at 07:10Z over 10 s; 1.83 at 09:07Z over 31 s). After: 1.70 avg /
     2.79 p90 (09:47-11:13Z, n = 173 samples at 30 s) and 1.63 / 2.73 after the reboot, with the stray-reaper off
     (13:12-13:23Z, n = 23). Total CPU p50 100 % in both windows.
   - land:codai hold p50: 494 s (W1, L1 only) -> 532 s (W2, L1 + Defender); startProbe p50: 689 -> 1,118 ms.
   - Git, after only: a slot's `git status` p50 2.26 s (n = 18); the shared clone's `git status -uno` 0.09-0.62 s
     after the reboot; one `git --version` spawn took 12.1 s.
   - deploy release step: p50 39.9 s (n = 4, W1); none in W2.

   Verdict: NO visible MsMpEng drop, and nothing in the land numbers is attributable to the exclusions. The host
   stayed saturated, which is the D3 class (process creation itself starves). D: MsMpEng's CPU is not the whole cost:
   an on-access scan blocks the process that opens the file, so the exclusions can shorten those waits without
   lowering MsMpEng's CPU. No file-open latency was measured before 09:16Z, so that benefit is neither shown nor
   ruled out. D: path exclusions do not cover what still costs CPU, so the candidates are process-launch scans and
   AMSI scans of every PowerShell script block (pwsh starts at ~60/min). Next: one elevated 5-min
   `New-MpPerformanceRecording` + `Get-MpPerformanceReport` (top paths, processes, extensions), owner's click. Any
   further exclusion is the owner's decision.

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

| #     | ticket                                                                           | owner                    | E effect                                               |
| ----- | -------------------------------------------------------------------------------- | ------------------------ | ------------------------------------------------------ |
| 0     | instruments: `land-phases` record, profile parser, timings log dirs, tools       | AGENTQ-PERF              | every later number from one instrument                 |
| 0b    | stable owner identity on publish/commit/backup events                            | AGENTQ-PERF              | 636 ownerless refs -> 0 new ones                       |
| L1    | Normal in-lock path (live via watcher since ~07:23Z; codified)                   | AGENTQ r3                | V: hold p50 773 -> 494 s, p90 2,958 -> 832 s           |
| L3a   | docs lane: the holder credits a cloud own-tree verdict (built, GO'd)             | AGENTQ-PERF              | ~0.1 h/day of lock alone; carries L3a-2                |
| L3a-2 | docs lands gate their own tree before queueing: (i) fleet rule, (ii) rented slot | coordinator; AGENTQ-PERF | docs hold p50 243 -> ~90 s; ~0.9 h/day of lock         |
| L3b   | CSV row merge driver: codai landed (`1af715562991`); agentq passes `-c` next     | AGENTQ-PERF              | adjacent-row conflicts -> 0                            |
| R     | stray-reaper: bounded walk that skips reparse points; `--wait`; PT2H             | AGENTQ-PERF              | no runaway walk (12-28: ~1 core, 4-5 M handles, 8.6 h) |
| W     | thin gate wrapper (D4b: 72 -> ~15 CPU-s local per gate)                          | AGENTQ-PERF              | ~2.9 CPU-h/day less load; hold p50 -75-95 s            |
| A     | ordered admission for load-held lease waiters (P1 first)                         | AGENTQ-PERF              | a P1 lease no longer waits 28.5 min                    |
| G     | agentq's own land gate under load: load-scaled suite limit or off-host           | AGENTQ-PERF              | no suite killed at 25 min with 0 failures              |
| L2    | predicted pre-gate, rank <= 2, rented slot, flag off, shadow (after 57)          | AGENTQ-PERF              | shadow report; then ~9-10 h/day of lock                |
| D3    | constant-time pre-push (codai hook)                                              | codai owner              | push p50 15 s -> < 3 s                                 |
| D1    | verdict-only lock with fallback                                                  | AGENTQ-PERF              | hold p50 -> < 10 s once D2 predicts                    |
| D2    | full train (W = pool), batch + bisect outside the lock                           | AGENTQ-PERF              | wait p90 < 5 min, then < 60 s                          |
| D6    | notify (inbox first) + D8 unlanded detector report                               | AGENTQ-PERF              | retry gap 11.8 % of r2l -> < 3 %; 0 UNKNOWN            |
| D7    | daemon (OQ-020..024) + warm slot pool (OQ-025)                                   | tbd                      | verb < 300 ms; lease-to-ready < 20 s                   |
| D9    | hub metric history + regression alerts                                           | tbd                      | regressions seen the same day                          |

## Consequences

- The lock stops being the bottleneck once the gate leaves it: E hold p50 < 10 s, land wait p90 < 5 min, then < 60 s,
  ready-to-landed p90 < 15 min. Until D2 predicts, L1 + L3 + L2 cut the lock from 23.2 to ~7-9 h/day (E).
- Cloud gate runs grow by the speculation waste (~f·W/2 per land) and the pool sizes from the live members (ADR 0021).
- The invariant is unchanged: the landed tree is the gated tree, checked in the lock; a miss falls back to today. The
  one exception is the existing docs-class own-tree credit (ADR 0030), which L3a keeps to the same evidence.
- Nothing is deleted: the unlanded detector classifies and recommends.

## Rejected

- **Lift NO_PREGATE as it is.** 0 of 283 reuses once one land intervenes; +3.2-8.6 CPU-h/day; 57 exposure.
- **A second land lock.** Two concurrent pushes to `main` race; only predicted trees let lands overlap safely.
- **Everything at Normal.** The run queue is the problem; priority without admission moves the starvation around.
- **Trusting a verdict across bases.** A verdict for main + topic says nothing about main' + topic (ADR 0023). The
  docs lane does not do this either. It credits only the own-tree verdict codai's wrapper already credits (ADR 0030),
  whose key is the content of the changed paths, not a base.
- **A paths-only check with no validators.** codai's cheap gates read exactly the docs and tracker paths (mojibake,
  tracker row loss, claims, evidence); skipping them would let a malformed tracker row reach main and fail every
  later land. The docs lane is not this: it needs a verdict in which those validators ran on the land's own tree.
- **The in-holder validator lane (L3a's first design).** It needs ~75-100 node processes per docs land at Normal
  under load: minutes per land, slower than today's reuse.
