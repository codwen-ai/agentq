# Cloud placement baseline (2027-01-01): where heavy work runs, and the levers that moved it

Owner ask this round: find why work that CAN run on the agentq cloud lanes still runs locally (the machine
was saturated - 255 pwsh processes, CPU 100 % for 18 h+), repair what is broken, warn agents with
recommendations, and leave metrics/baselines so "is it faster?" is a number. This file is the state of
record; the raw evidence is the five audit reports under `E:\gh\.scratch\clip-audit` (A placement,
B portability, C metrics, D fleet, E notification), each with its raw data beside it.

## 1. What was actually wrong (measured, not assumed)

1. **The gate that blocks every agentq land ran `-LocalOnly`.** `landGate.agentq` was
   `ps/devcloud/gate.ps1 -LocalOnly` (the suite list grew 26 -> 110 on the workstation, 60-90 min at 100 %
   CPU), while the pool path was proven (validation #5: `TOTAL sec=1137 suites=110 failed=0`, 19-22 min on
   `ws-agentq-win`). One pre-gate held `verify:agentq` (cap 1) for **2 h 27 m** (07:21Z-09:48Z) and two
   lands waited behind it.
2. **The remaining local leak is HABIT, not silent fallback.** Placement has ONE decision point
   (`Resolve-Placement`, `ps/bin/agentq.ps1`): explicit `-Where local` / `AGENTQ_WHERE=local` wins; the
   machine default is `cloud` with `cloudStrict=true` (fail-closed). Measured 12-30 -> 01-01: **622
   `-Where local` + 34 `AGENTQ_WHERE=local` rows vs 0 auto-decided local ones**. And when an agent pinned
   local for a whole suite, nothing told it a lane was awake: `build:agentq` ticket `6f489af6` held
   **284 min** ("the whole suite before commit", `-Where local`) while lanes sat idle.
3. **The pool validation failures were infrastructure, not suites.** #1: runner heartbeat frozen 15 h
   (55,147 s) on a RUNNING VM -> heal reset -> the claimed job was lost. #3/#4: `devcloud-cost-watch`
   suspended the VM **mid-job** (the watcher counts a runner busy only while its heartbeat is a `busy`
   one younger than 3 min - the runner writes that once, at claim). One BOX red was real: no gitleaks on
   the pool box failed 6 backup-pushing suites closed (23 FAIL "gitleaks is not available").
4. **The autoscaler's demand scale-up is dead under the janitor pass lock.** One `-All -Apply` pass holds
   the machine-wide lock ~99 min (state writes 08:20-09:59Z); 24 h of journal: **345 `autoscale-skip` vs
   22 applied passes**. The placement loadmap is written only at pass END (cadence ~100 min vs the 15 min
   freshness window) -> most of the hour placement falls back to the session hash over lane lists that can
   contain dead members (**11 of 23 registry entries have no VM**).

## 2. Fixed and verified today (2027-01-01)

- **agentq's land gate runs on the pool again**: live config (both the repo copy and the installed one)
  carries `landGate.agentq = pwsh -NoProfile -File ps/devcloud/gate.ps1 -Workspace agentq-win`; an agentq
  land is now ~20 min off-host instead of 60-90 min on the workstation. `land:agentq` hold p50 0.2 m /
  p90 0.4 m (n=12, 3d) after the switch. (Landed by the successor of session 7a526f62; verified by
  content here.)
- **gitleaks provisioned on the pool box** (pinned 8.30.1, SHA-256 verified; `9278da1d`): the six
  backup-pushing suites that failed "for the box" pass there.
- **`agentq doctor` gains `cloud-placement`** (this change): warns when a repo's cloud-eligible local
  placements are at/over `doctorPlacementWarnMin` (default 3) in `doctorPlacementWindowHours` (default 24)
  AND a lane of that repo is live now; never fails; skips with `AGENTQ_DOCTOR_NO_QUEUE=1`. This is the
  visibility link between "heavy work ran local" and "a lane was awake" that did not exist.
- **Lessons recorded for the fleet** (`agentq lesson`, read back with `agentq lessons -Repo agentq`):
  the WEDGED-vs-reaper evidence split, the 622/34/0 habit finding, the pool infra classes, and the
  autoscaler pass-lock coupling.
- **`ws-agentq-lx` validation ran - NEGATIVE verdict (measured, job `20270101-131642-b5c7a4`, exit 1):**
  the full 110-suite gate on the Linux lane fails for PLATFORM, not product: ~30 suites assume Windows
  (`cmd`/`cmd.exe` cleanup, `$env:TEMP`/`$env:USERPROFILE` null, `git.exe` on PATH,
  `Start-Process -WindowStyle`, `Split-Path -Qualifier` on POSIX paths), while `ws-agentq-win` runs the
  same list 110/110 green. So `ws-agentq-lx` is NOT a gate fallback until the suites get a portability
  pass; `landGate.agentq` stays on `agentq-win` (the landed config). Log:
  `runs/20270101-131642-b5c7a4.log` next to the caller.

## 3. Baseline numbers (first measurement; 7 days 2026-12-26 -> 2027-01-01)

### 3.1 The split

| day   | cloud share of executions |
| ----- | ------------------------- |
| 12-26 | 79.0 %                    |
| 12-27 | 75.9 %                    |
| 12-28 | 73.9 %                    |
| 12-29 | 19.4 %                    |
| 12-30 | 25.4 %                    |
| 12-31 | 42.1 %                    |
| 01-01 | 32.7 %                    |

agentq's OWN work is the worst case: 0-5 cloud placements/day vs 9-40 local rows; on 01-01:
`placement cloud=215 (agentq 5) / local=271 (agentq 29)`.

### 3.2 The load

- Largest 7-day holder: `verify:codai,gate:machine` - **78.9 h over 893 runs**.
- `suite-seconds.json`: 182 suites, **78,931 s ~ 21.9 h per full local pass**.
- Saturation: peak **17 held tickets** concurrently (12-31T12:42Z); hourly grants up to 292 (01-01T05Z);
  CPU 100 % for 18 h+ on 12-30/31; RAM floor 9.06 GB free; 255 pwsh processes at 09:45Z today.
- Cloud jobs (7d): `codai|gate` n=559 fail=112 dur p50 132.5 s / p90 402.8 s; `agentq|gate` n=4 fail=2
  dur p50 ~1148 s; submit->claim wait p50 2 s / p90 50.5 s / max 876 s; resume p50 9-10 s.

### 3.3 The fleet

- 12 live `ws-*` VMs; **11 of 23 registry entries have no VM** (money, titi, metu, mmo, notai, caelia,
  caelia-android, adonivo, vitals-win x2, old agentq). The Azure estate is enrolled (2 subs x 8 cells) and
  **idle** - no Azure member registered; burst allowed only for stems `agentq-lx`/`frontiers`/`watch-faces`.
- agentq lane ceilings: `maxNodesPerStem.agentq-win = 1` (Windows never bursts - bursts clone the Linux
  boot image). Capacity math: 2 lanes cover 1-3 lands/day; 3 for headroom.

## 4. Steer metrics (the five) and how to re-measure

| metric                | definition                                                               | source                                                      |
| --------------------- | ------------------------------------------------------------------------ | ----------------------------------------------------------- |
| `heavy_cloud_share`   | cloud-done / (cloud-done + local done) for build:/verify: kinds, per day | journal `cloud-done` / `perf` `done` rows                   |
| `queue_wait_p90`      | per resource family (build:_, verify:_, gate:machine, land:*)            | journal `queued`->`acquired` deltas; LAND ETA lines         |
| `local_cpu_hours_day` | local suite+gate CPU hours per day                                       | `suite-seconds.json` + `perf` rows                          |
| `lane_utilization`    | busy minutes / running minutes per lane                                  | `autoscale/_map/loadmap.json` + heartbeats                  |
| `fallback_to_local`   | count + reasons (cloud-refused, cloud-down, strict fail-closed)          | `cloud-refused/`, `cloud-down/`, journal `cloud-failclosed` |

Instrumentation gaps to close (audit C): persist LAND depth samples; sample peak process concurrency;
record `cpuSec` on cloud jobs; write a daily rollup file; keep a dated history of `suite-seconds`.
Re-measure with: `agentq-profile.ps1` (workspace sharing + land p50/p90), `sat-report.ps1`,
`cloud-queue-report.ps1`, `agentq timings`, and the replay scripts under `E:\gh\.scratch\clip-audit\C`.

## 5. Remaining work, ranked (owners/anchors in the reports)

1. **Runner busy-heartbeat** (successor ticket `c0351f39`): closes the cost-watch mid-job suspend class
   (audit B §5, D §2). Then: record pooled gate verdicts in the gate cache (the pool half always runs
   `-Only` -> "no verdict recorded"), one auto-retry on infra death. `ws-agentq-lx` validation: DONE
   2027-01-01 with a NEGATIVE verdict (Windows-bound suites, see §2) - a portability pass over the ~30
   failing suites is the prerequisite for ever using the Linux lane as a fallback.
2. **Autoscaler pass lock** (audit D R1/R3/R4): scope the lock so the demand tick is not dead; write the
   loadmap on every pass and prune ghost entries; delete the stale top-level `autoscale/loadmap.json`
   (12-17) the hub still reads as a lane row.
3. **Guard warn-tier / CLOUDHEAVYROUTE**: proposal `CLOUDHEAVYROUTE20261217` is PENDING (owner applies;
   audit E M1). The doctor row (M2) is live; the daily-report section (M3) is open.
4. **Placement observability** (audit A): journal auto-decided placements too (today only explicit ones
   are journaled); unify the WEDGED sidecar evidence with the stall reaper.
5. **Dead primaries** (audit D R3): money/titi/metu/mmo/notai/adonivo still list their dead own-VM ahead
   of the codai group; caelia + vitals have no live lane at all.

## 6. Traps paid (do not re-pay)

- `agentq status` WEDGED comes ONLY from run-build's `<ticket>.wedged` sidecar: a plain `agentq run` that
  wedges shows nothing, and a ticket can read WEDGED while the reaper (different evidence) never touches it.
- A pool lane's heartbeat freezes while a job runs; "no live runner" on a lane mid-gate is not evidence of
  death (read the job's own trailer / last log line instead).
- cost-watch counts a runner busy only while its heartbeat is a `busy` one younger than 3 min - the runner
  writes that once, at claim, so a long healthy job looks idle to it.
- `gate.ps1` without `-LocalOnly` still falls back to a LOCAL run when no lane can be woken: "cloud gate"
  in the config is not by itself a guarantee the gate left the machine - read the run's own log.

## 7. Evening update (2027-01-01, owner-ticked round closed)

- **Full gate on the pool, after today's lands**: job `20270101-183837-e20ddf` on ws-agentq-win -
  `TOTAL sec=1415 suites=112 failed=0 skipped=0` / ALL SUITES PASS (exit 0, ~24 min). The land gate
  path (pool, narrowed by input change) is the state of record as of this run.
- **ws-agentq-lx portability slice 1**: 5 Windows-only gate suites now SKIP cleanly on Linux
  (console flash catcher, hook post, agentq v3, agentq approve, lease spawns) using the
  `run-all.ps1:657` `$isWinHost` idiom; Linux re-run job `20270101-174617-289546` = 5/5 PASS (was
  exit 1); Windows full suite unchanged-green. The lx verdict itself is unchanged: NOT a gate
  fallback until the remaining 69 suites are ported (top cause: `cmd /c rmdir` cleanup tails, 21
  suites; the platform-aware cleanup idiom at `run-all.ps1:1061` is the cheap next slice).
- **Hub placement section**: landed (`e2dc4c49df25`) and DEPLOYED live (revision
  `codai-hub-00006-628`, `/api/health` version = the sha); the deploy needed the Cloud Build clamp
  escape (local build + `CODAI_DEPLOY_USE_EXISTING_IMAGE=1`) - see docs/runbooks/platform-cutover.md 4a.
- **Visual QA**: the post-deploy run 53156994188 failed on its 15-min cap; re-dispatched as
  53182186899 for hub (546b73c30 -> e2dc4c49d).

- **ws-agentq-lx portability slice 2 — cleanup + spawn (2027-01-02)**: the `cmd /c rmdir` cleanup tail
  of the 17 gate suites became `Remove-Item -Recurse -Force -LiteralPath` (the run-all.ps1:1061 idiom),
  and every `Start-Process -WindowStyle Hidden` in the touched suites is now conditional at runtime
  (Windows keeps the flag; POSIX gets `-NoNewWindow` - the form the `start process hidden` lint accepts,
  which caught the first POSIX branch without a marker in the same evening). Evidence: live Windows run
  of the FULL suite (170 suites; only the two known non-gate liveness reds, cloud heal / cloud evidence)
  plus a narrowed re-run of every touched suite + the lint: 24/24 ALL PASS; lx via pool-suites on
  ws-agentq-lx (job `20270102-025641-42a58c`, full 112 suites, gitleaks provisioned by the wrapper):
  **14 of the 23 touched suites green** - agentq v2, shared commit, land precheck, land batch, land
  finalize, land stale base, land reclaim, land default gate, land release slot, land pregate, land
  pregate quarantine, land pregate reverify, land pregate stale ref, land topic ref (the pre-gate parts
  were exit=1 in the morning run; land batch crashed at 0 s). The 9 that remain red carry the
  documented next families, each with its suite: fixture hook scripts as `.cmd` (land batch faults),
  literal backslash fixture paths (release slot exclusive), fake-gate config resolution `NO GATE`
  (land flakes, land holder reap H3, post-land 9), Windows job-object semantics (post-land 3, land gate
  attest W1d/H1), Get-MemInfo TTL sampling on Linux (land share lock), pre-gate timing/text assertions
  (land pregate slots), backup-hook fixture (land changelog). lx gate overall: 55 of 112 red (74 before
  slice 1, 69 after it). Also red OUTSIDE this slice: `worktree v2` (asserts deploy-clean's old fetch
  failure message; the hook gained its bounded-fetch path today - not a gate member) and `land capacity`
  (the same Windows-only spawn form at test-land-capacity.ps1:71).

---

State of record for the 2027-01-01 placement round. Companion audits: `E:\gh\.scratch\clip-audit\{A,B,C,D,E}`.
