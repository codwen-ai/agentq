# agentq performance program - 2026-12-28

Owner's mandate (2026-12-28, summarised): agentq is fast; lands happen in seconds and never wait in a queue for
minutes; pre-lands, gates, tests, slots and queues run as efficiently as possible; nothing stays blocked, unsaved or
unlanded, and branches that should reach main do; agents and agentq recommend the fix and drive work to main; repos
stay clean; it scales to hundreds and thousands of agents, for the local agentq and for Codwen's per-user cloud
agentq; with profiling, baselines, measurement and history, and better agent-to-agent communication through agentq.

This program follows `docs/perf-program-2026-11-23.md`. Design: ADR 0038 (land in seconds). Baseline:
`docs/perf/baseline-2026-12-28.md`. Owner of the program: AGENTQ-PERF (session 7dde91d2); operations, live config and
installs stay with AGENTQ r3 (session f312fb43); every land needs the coordinator's exact-sha GO (session 2b67e1b5).

## Goals (SLOs) and where they stand

| SLO                         | 2026-12-28 (V)       | step 1      | goal      |
| --------------------------- | -------------------- | ----------- | --------- |
| land:codai wait p90         | 3.9 h                | < 5 min     | < 60 s    |
| land:codai hold p50         | 5.5 min (337 s)      | < 60 s      | < 30 s    |
| readyToLanded p90           | 178.3 min            | < 45 min    | < 15 min  |
| queue wait total            | 297.9 h/day          | < 10 h/day  | < 1 h/day |
| UNKNOWN items in `unlanded` | 357 (codai, <= 14 d) | ownerless 0 | 0         |
| lost work                   | 0                    | 0           | 0         |
| startProbe buckets < 500 ms | 79.8 %               | >= 90 %     | >= 95 %   |

## Measurement protocol

- Every change reports before and after from the SAME instrument, side by side, with n.
- Instruments: `agentq-slo.mjs`, `agentq perf`, the land-phase decomposition (`land-decomp.mjs`, becomes the
  `land-phases` record in ticket 0), the ready-to-landed decomposition, the host counters (run queue, context switches,
  privileged time, Defender) and the process-churn probe, and the BelowNormal-vs-Normal pair on one command.
- Analysis runs BelowNormal through agentq's job path; a Normal-priority exception needs the coordinator's GO, a CPU
  budget, a Job Object meter and a journal note (phase 0: 626.5 CPU-s against a 600 CPU-s cap, 4.4 % over, accepted).

## Decisions taken (coordinator 2b67e1b5, 2026-12-28)

1. **Keep NO_PREGATE as it is.** V: 0 of 283 in-lock reuses once one land lands between a pre-gate and the grant;
   +3.2-8.6 CPU-h/day; ticket 57's detached-checkout exposure.
2. **L1 Normal in-lock path:** live via AGENTQ r3's holder-raise watcher (~07:23Z); measured before/after at ~12:00Z;
   the codified version is an AGENTQ r3 ticket.
3. **L3 fast lane + CSV row merge:** build (AGENTQ-PERF), red-first, AGENTQ r3 reviews the engine part.
4. **L2 predicted pre-gate:** design in ADR 0038, build behind `landPredictGate` (off), shadow first, after 57.
5. **No deletes and no archive moves** by anyone (owner order 2026-12-24): the inventory classifies; archiving is an
   owner decision, batched.
6. **L3a redirected to option 2** (verdict-only own-tree lane): the in-holder validator lane would cost ~75-100 node
   processes per docs land at Normal under load. W gets a design note first (ADR 0038 D4b).
7. **L3a-2 (i) is a fleet rule:** a docs-only land (`docs/**`, `plan/**`, root `*.md`) runs codai's cloud land gate
   once in its own slot before queueing; code lands stay NO_PREGATE.
8. **Defender:** the owner reversed the 12-27 rule at ~09:05Z ("But I approve Defender exclusions and other host
   protection changes to the drive to make it faster"), scope dev folders only; applied 09:16:49-59Z (ADR 0038 D5).

## Tickets, in order

Each ticket is red-first, measured before/after with the same instrument, and lands on an exact-sha GO.

| #     | ticket                                                                                                                                           | E effect (D/E from the baseline)                           | cost                       | risk   |
| ----- | ------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------- | -------------------------- | ------ |
| 0     | instruments: `land-phases` record; `agentq-profile -Compare` parser; `agentq timings` finds land-gate logs; phase-0 scripts as tools with suites | every later number from one instrument                     | ~1 day                     | low    |
| 0b    | stable owner on publish/commit/backup events (chat/agent id)                                                                                     | 636 ownerless refs -> no new ones                          | small                      | low    |
| L1    | Normal in-lock path (AGENTQ r3)                                                                                                                  | V: hold p50 773 -> 494 s, p90 2,958 -> 832 s (n = 10 / 13) | live                       | low    |
| L3a   | docs lane, verdict-only (option 2): the holder credits a cloud own-tree verdict; `2fa360e58cd6`, GO'd for the 12-28 21:00Z stack                 | ~0.1 h/day of lock alone; carries L3a-2                    | engine + config            | low    |
| L3a-2 | docs-only lands gate their own tree before queueing: (i) fleet rule since 12-28, (ii) rented-slot automation later (own GO, shadow first)        | docs hold p50 243 -> ~90 s; ~0.9 h/day of lock             | agent time; (ii) engine    | low    |
| L3b   | CSV row merge driver: codai landed `1af715562991`; agentq passes it per land next (`-c merge.csvrow.driver`)                                     | adjacent-row conflicts -> 0 (17 in 7 d)                    | codai script + agentq flag | low    |
| R     | stray-reaper: bounded size walk that skips reparse points (also `agentq-prune`); task `--wait`, PT2H                                             | no runaway walk (12-28: ~1 core, 4-5 M handles, 8.6 h)     | helper + installer         | low    |
| W     | thin gate wrapper (ADR 0038 D4b): 72 -> ~15 CPU-s local per gate                                                                                 | ~2.9 CPU-h/day less load; hold p50 -75-95 s                | wrapper + agentq-cloud     | medium |
| A     | ordered admission for load-held lease waiters (P1 first)                                                                                         | a P1 lease no longer waits 28.5 min                        | engine                     | low    |
| G     | agentq's own land gate under load: load-scaled suite limit, gate cache, or off-host                                                              | no suite killed at 25 min with 0 failures                  | config or engine           | low    |
| L2    | predicted pre-gate, rank <= 2, rented slot, flag off, shadow report (after 57)                                                                   | shadow hit rate; then ~9-10 h/day of lock                  | engine                     | medium |
| D3    | constant-time pre-push (codai hook, verdict-file check)                                                                                          | push p50 15 s -> < 3 s                                     | codai hook                 | low    |
| D1    | verdict-only lock with fallback                                                                                                                  | hold p50 < 10 s once D2 predicts                           | engine                     | medium |
| D2    | full train (W = pool); batch and bisect outside the lock                                                                                         | wait p90 < 5 min, then < 60 s                              | engine (daemon)            | high   |
| D6    | notify (inbox first) + unlanded detector daily report                                                                                            | retry gap 11.8 % of r2l -> < 3 %; 0 UNKNOWN                | engine                     | low    |
| D7    | resident daemon (OQ-020..024) + warm slot pool (OQ-025)                                                                                          | verb < 300 ms; lease-to-ready < 20 s                       | large                      | medium |
| D9    | hub metric history + regression alerts                                                                                                           | regressions seen the same day                              | hub + sync                 | low    |
| C     | cloud agentq parity (hub `agentq_queue_items`): server-side train, notify, SLOs                                                                  | same SLOs per project                                      | hub                        | medium |

## Host-load budget (ADR 0038 D5), owners

| item                                         | V                                                   | action                                                                             | owner                               |
| -------------------------------------------- | --------------------------------------------------- | ---------------------------------------------------------------------------------- | ----------------------------------- |
| BelowNormal on the critical path             | x10-x1,000 wall time                                | Normal for the land path; ordered admission                                        | AGENTQ r3 / PERF                    |
| conhost per console child                    | 202/min                                             | `CREATE_NO_WINDOW` for agentq's children                                           | AGENTQ-PERF                         |
| hook shell processes (sh, env, dirname, ...) | 113/min                                             | one node process per hook                                                          | codai hooks                         |
| `git diff` from the Copilot app host         | 42/min                                              | report to the app's owner                                                          | owner                               |
| agentq verb spawn + parse                    | 11.9 s per call                                     | daemon thin clients (D7)                                                           | tbd                                 |
| in-lock gate wrapper local CPU               | 72 CPU-s p50 per gate                               | ticket W                                                                           | AGENTQ-PERF                         |
| Defender                                     | 2.2 cores avg (max 3.2) before; 1.63-1.70 avg after | 5 dev-folder path exclusions (owner, 09:16:49Z); next: 5-min performance recording | owner                               |
| stray-reaper walk through pnpm junctions     | ~1 core, 4-5 M handles, 8.6 h (12-28)               | ticket R; the task is disabled until it lands                                      | AGENTQ-PERF                         |
| `hidden-run.vbs` tasks without `--wait`      | 20 of 70 (13:27Z)                                   | classify; `--wait` for one-shot ticks only                                         | AGENTQ-PERF; git-autosync AGENTQ r3 |

Defender: the owner reversed his 12-27 rule at ~09:05Z on 2026-12-28 ("But I approve Defender exclusions and other
host protection changes to the drive to make it faster"). Scope: dev folders only.

- Applied 09:16:49-09:16:59Z (owner's UAC click): path exclusions for `E:\gh`, `E:\.pnpm-store`, the two pnpm
  store/cache dirs under `%LOCALAPPDATA%\pnpm`, and `%USERPROFILE%\.codai`, plus `EnableLowCpuPriority`.
- Not changed: process exclusions, tamper and real-time protection.
- Measured (ADR 0038 D5 item 3): NO visible MsMpEng drop (1.70 avg after, 1.63 after the reboot). The next step is
  the owner's 5-min `New-MpPerformanceRecording`.

## Lessons

- **A new `gate:chain` member in codai** needs, in the same commit, the census baseline (`gate-census.test.mjs`
  `PRE_PATCH_MEMBERS`) and the CI door (`gate-fast-members.mjs` `FAST_MEMBERS`). L3b's first land went red at
  `gate:census`, then a rehearsal went red at `gate:ci-crosscheck`. A full, non-bail rehearsal on the cloud pool
  (`GATE_LAND_FULL=1`) shows every remaining red in one run.
- **A tree walk must not follow reparse points.** `EnumerateFiles('*', AllDirectories)` follows pnpm junctions, and
  one such walk held 4-5 M handles for 8.6 h (ticket R). A scheduled task that launches through `hidden-run.vbs`
  without `--wait` escapes IgnoreNew and the time limit.
