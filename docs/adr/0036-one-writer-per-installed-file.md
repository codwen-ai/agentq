# ADR 0036 - One writer per installed file: agentq never installs a destination another installer owns

Status: accepted, 2026-12-27 (coordinator 56d6cfca; WS10 r4 95ea3469 agreed the single source).

## Context

- 2026-11-29: agentq mirrored the Stop-hook family into `ps/` and into `install.ps1`'s map, because it then
  "lived only in `~\.copilot\hooks`": `hooks\no-permission-stop.ps1`, `hooks\lib\StopClassifier.psm1` and
  `tests\test-no-permission-stop.ps1` (installed as `hooks\test-no-permission-stop.ps1`).
- Since then codai owns that family in `scripts/ops/vscode-hooks`, with its own installer and its own CI. WS10's P0
  fix against the Stop-hook loop (codai c16cfad109, R1 + R2) was installed by codai's installer on 12-27 at
  06:37:31Z.
- 12-27 13:45:59Z: agentq's GO'd hotfix install (fb90f810, from slot `task-2`) overwrote those 3 live files with
  agentq's 12-20 copies (blobs f2bca8801a / c83ba6691f / aa35782dd4). The old block -> job_wait -> block loop could
  recur. WS10 re-installed codai 1d0fe9c96b's blobs (0a539c43a8 / 812866b788 / 2f4eed3b39) at 14:15Z.
- The mechanism: `install.ps1` treats every map file whose live bytes differ from the source as drift, backs the
  live copy up and copies the source over it. It cannot tell "agentq changed the source" from "another owner changed
  the live file". agentq had not changed these 3 files since 12-20: `git diff 99d1623c fb90f810` is empty for all 3.
- The install procedure did not catch it either. Its prepare listed 31 drifted files, and nobody checked each one
  against the source change set (installed sha .. source sha). These 3 were not in it.

## Decision

1. **One writer per installed file.** A destination that another installer owns is never in `install.ps1`'s `$map`.
2. `install.ps1` declares those destinations in `$externalOwned` (agentq source path -> destination) together with
   their owner (`codai scripts/ops/vscode-hooks`). An install, or a `-Check`, whose map (or `$outMap`) names one of
   them is REFUSED with exit 5 before anything is gated or written. The declaration sits after the `$dst =` line on
   purpose: the map parsers in the suites read `$map` up to that line, so the declaration can never be mistaken for a
   map entry.
3. What follows from the map, with no other change:
   - the manifest no longer records them, so `agentq doctor` install-drift and install-proof stop expecting agentq's
     hashes for them;
   - `install.ps1 -Check` and `test-install-drift.ps1` no longer report them;
   - `install.ps1` has no orphan removal, so the fixed installer leaves the owner's files alone; it never deletes
     them.
4. The agentq copies under `ps/` stay, for now, ONLY as the test subject of the `stop hook` suite, which runs them
   from the checkout (`-HookRoot ps/hooks`). The `install wiring` suite reads `$externalOwned` from the installer:
   a suite file listed there needs no map key, is printed on every run, and the suite fails if any externally owned
   source becomes a map key again.
5. The install procedure's prepare checks every drifted file against the source change set. A drifted file the
   source did not change is FOREIGN drift: the prepare refuses it unless that file is explicitly accepted.

## Tests (red-first)

- `install` suite, case 10. The source snapshot still carries agentq's stale copies, and the destination is seeded
  with the owner's 3 files:
  - 10a: the install exits 0, the 3 files stay byte-identical, and none of them is reported as installed;
  - 10b: the manifest records none of them;
  - 10c: `-Check` right after is in sync;
  - 10d: a map that names one of them again is refused with exit 5, naming the owner, and nothing is written;
  - 10e: `-Check` from that map is refused too.
  - Against the installer before this change: 10a, 10b, 10d and 10e are RED.
- `install wiring`: the ADR 0036 check (no externally owned source is a map key), plus the `stop hook` suite
  accepted without a map key and printed on every run.

## Phase 2 (agreed with WS10 r4 on 12-27; it goes to the coordinator before any change)

- Retire agentq's `ps/` copies of the 3 files: they are a stale fork of codai's. Either delete them, or let the
  `stop hook` suite read codai's blobs at test time.
- `test-stop-mutations.ps1` stays agentq's while it only READS the live files (it copies them into `%TEMP%`) and
  never writes `~\.copilot\hooks`.

## Rollout

- The fix is stacked on `fix/agentq-deps-pnpm` (b95723d1). Then CI, a GO request, and the land after "host free".
- Then ONE install of the landed tip, on the coordinator's GO. WS10 then checks that the 3 live hashes are unchanged
  and that `-Check` no longer names them.
- Only then is `install:agentq` unfrozen. Until then the `agentq-install-sync` scheduled task stays Disabled: its
  `-Apply` runs `install.ps1 -SkipTests` on any drift, and the installed copy (b95723d1) would overwrite the 3 files
  again.
