# ADR 0030: with the land slot's deps stale, a docs-only land counts on a reused CLOUD own-tree verdict

Status: accepted (coordinator 56d6cfca, 2026-12-26, PRIORITY hotfix, option (b)). Amends F3 (ADR 0024, section 2).

## Context

F3 (ADR 0024 section 2): when the land slot's install cannot run in the landing process (os error 448, a host
mitigation), the install stamp stays stale and `$script:LandDepsStale` is set. A gate PASS then counts only from a cloud
run that attested the exact tree: a gate that ran in this process judged stale deps. Any other verdict gives exit 10
with nothing quarantined.

codai's land gate (`scripts/ops/cloud-land-gate.ps1`, L367-431) runs NOTHING for a land that touches only `docs/**`,
`plan/**` and root `*.md`. It credits it on the verdict a cloud run recorded for the land's OWN tree (the tree of just
the paths it changes, `scripts/ci/green-ledger.mjs owntree`). Such a gate leaves no cloud job and no attest, so agentq's
evidence reads `land-slot` and F3 refused it.

2026-12-26:
- 16:56Z: TRAIN's undici land changed `pnpm-lock.yaml`.
- Every land-slot install after that ran in an app-hosted process and hit 448 (16:57, 17:09, 17:11Z).
- The last unrestricted install was 15:47Z.
- 17:10:41Z: KI36J's docs land c0d26a4e3d exited 10 after 103 min in the queue.

Every pure docs land queued behind it would fail the same way until an unrestricted land resynced the stamp.

## Decision

In the in-lock gate's F3 check, a PASS with no exact-tree attest still counts when ALL of these hold.

1. **The gate ran nothing.**
   - It exited 0, and its own build log (the one P1 reads, ADR 0023) holds no cloud job.
   - The same log claims a reuse: `=== gate-verdict reuse: the land's own tree <T> already has a fresh verdict`,
     followed by `CLOUD-LAND-GATE: PASS (reused a green verdict ...)`.
   - `Get-GateReuse` reads both lines, so a reuse the gate DECLINED (which runs the cloud gate) never matches.
2. **The land is creditable on an own-tree verdict.**
   - The repo declares `landExactTree.<repo>`, and `Get-LandExactPaths` is empty: the land touches nothing outside
     that list.
   - A repo with no declaration fails closed.
3. **The reused verdict came from a cloud run.** agentq's own green ledger (the file codai's `green-ledger.mjs`
   shares) must hold a fresh entry (`greenTtlHours`) for (T, the gate command) that was recorded either:
   - by `cloud-land-gate`: codai writes that entry only after its evidence-judged cloud PASS (`cloud-gate-verdict.mjs
     judge` requires the runner's attest), and its reuse path writes nothing; or
   - with `verified = attest`.

When all three hold, the land is credited and journalled as `land-deps-stale-reuse` (with `ownTree`, `at`, `where`).
Otherwise F3 holds as before: `land-deps-stale-local-gate` and exit 10. Its `reuse` field now says why a claimed reuse
did not count.

Why this is safe: F3's reason is a gate that RAN on stale deps. A reuse runs nothing, and the verdict it reuses comes
from a cloud run that installed the exact lockfile. With fresh deps agentq already credits the same reuse on the gate's
exit code; here it also checks the verdict's origin itself.

## Rejected

- **(a) The gate declines the reuse while the deps are stale** (agentq would pass an env var). It costs a ~212 s cloud
  run per docs land, and needs a codai change, which would itself wait in the jammed land:codai queue.

## Consequences

- The match depends on codai's log wording and on the shared ledger key (`Get-GateKey` = `green-ledger.mjs gateKey`).
  If either changes, F3 fails closed: exit 10, as before this ADR.
- The stamp stays stale until an unrestricted land, or the owner's resync from a terminal, runs the install. Code
  lands still need the exact-tree attest; they get it from their cloud gate.
- Tests: `test-land-install.ps1` cases 11-15.
  - Red first: case 11 (a docs land with a reused cloud verdict) exited 10.
  - Green: case 11 lands.
  - Cases 12-15 (a local verdict, no verdict, no declaration, a code land) still refuse.
