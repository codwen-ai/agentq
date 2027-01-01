# ADR 0004: the shared clone becomes read-only for agents (ADR 0003 W4-1)

Status: accepted 2026-10-19 (owner decision via askQuestions: warn for 7 days, then refuse; one config flag).

## Context

- The shared clone `E:\gh\<repo>` is where every agent starts, and several agents edit there at once. Drafts left in it after the same work landed from a slot block `git-autosync` (2026-10-17: codai, brivio, dragoscatalin, dashy and vmui were 1-26 days behind on exactly that).
- Since 2026-10-17 the guard prints a non-blocking advisory (`SHARED clone`) for source edits there. Nothing measures how often it fires, and nothing ever refuses.
- Leased slots (ADR 0001), `agentq publish` (ADR 0003 W1-2) and ready slots (W1-4) now give every edit a place outside the shared clone.

## Decision

1. Config key `sharedCloneMode` in `agentq-config.json`: `warn` (default) or `refuse`. Per repo: `sharedCloneModeRepos: { "<repo>": "warn"|"refuse"|"off" }` wins over the global value.
2. Every source edit in a shared clone (same detection and exemptions as the advisory: `.copilot-tmp`, `.git`, `plan`, `docs`, `memories`, `*.md|mdx|txt|csv`, non-repo paths) is journaled as `shared-write` (repo, rel path, tool, mode) by the guard. The journal write is best effort and never blocks the tool. (Since 2027-01-01 the doc exemptions no longer apply in `refuse` mode; see 8.)
3. `warn`: today's advisory, plus the journal line.
4. `refuse`: the guard denies the edit with the lease recipe and the `agentq publish` alternative. Opt-out per call: env `CODAI_SHARED_CLONE_WRITE_OK=1` (already honoured), journaled as `shared-write` with `override=true`.
   - **2026-11-18 correction.** This refusal was a no-op in practice. `Deny-Exit` downgrades every block to `WARNING (allowed)` under axiom D-40 unless the message matches its `$hard` regex, and the shared-clone message did not - so `refuse` behaved exactly like `warn`. The journal proves it: 710 `shared-write` events for codai (mode `refuse`) between 2026-11-12 and 2026-11-18, i.e. the writes went through. That is why the shared clone kept drifting and `git-autosync` kept refusing (2026-11-18: 15 unpushed local commits, 174 dirty files). The refusal now goes through `Deny-Exit -HardBlock`, which skips the D-40 downgrade, and an `axiom-override:` in the explanation does **not** lift it - only the journaled `CODAI_SHARED_CLONE_WRITE_OK=1` does.
5. Switch date: `refuse` is set after 7 days of `warn` (on or after 2026-10-26) once `agentq slo` shows the `shared-write` count per repo. `agentq slo` gets a `sharedWrites` line per repo so the switch is decided on data.
6. Autosync keeps the shared clone current for reading. Reading, searching and running read-only commands there stay allowed.
7. **2026-11-19.** `agentq commit` and `agentq land` refuse a write only in the repo's **main working tree** (`Assert-SharedCloneWriteAllowed`; opt-out env `AGENTQ_SHARED_CLONE_COMMIT_OK=1`, journaled as `shared-clone-refused`). A leased slot is a _linked worktree_ and is exactly where those verbs are supposed to run, so it must never be refused. Production tells the two apart by construction: only the main worktree has `git rev-parse --git-dir` == `git rev-parse --git-common-dir`; the `<toplevel> == <parent of --git-common-dir>` comparison stays as a second, independent witness and a refusal needs both. Any path arithmetic over `--git-common-dir` alone answers "shared clone" for EVERY worktree of a repo (its parent is the main clone), which is how a slot got refused as `E:\gh\codai is the SHARED clone`.
8. **2027-01-01 (owner): docs are not exempt in a `refuse` repo.**
   - In a `refuse` repo that has slots, the edit rule journals and denies docs, plans, markdown and tracker CSVs (`docs\`, `plan\`, `memories\`, `*.md|mdx|txt|csv`) exactly like source. Only gitignored scratch (`.copilot-tmp\`, `.git\`) stays writable there.
   - Why: the exemption was silent, with no journal line and no advice (zero `shared-write` events in the 7 days before). It was the main way agents left files in the read-only clone, and codai's `AGENTS.md` even told them docs were "writable in place". On 2027-01-01 two untracked docs blocked `E:\gh\codai`. Each had reached only a `publish/*` topic: `agentq land` and `publish -Land` are refused in the shared clone, and `publish` without `-Land` lands nothing. A third agent then fixed one of them in place.
   - Outside `refuse` mode, and in a `refuse` repo without slots (ADR 0009 OQ-008 advisory), docs stay silent and unjournaled as before.
   - The 2026-11-22 warning for a `plan\*.csv` written in a refuse clone (the guard's "Rule B") is removed, because that write is now denied.
   - The deny names how to land a doc from the slot (`agentq publish ... -Onto main -Land`). It no longer advertises the owner-only `CODAI_SHARED_CLONE_WRITE_OK` escape.
   - The owner's manual edits never pass through the hook and are unaffected. The escape is unchanged, and an agent still cannot set it from a tool call.
   - The same day, two edit shapes turned out never to reach the edit rule, for source as much as for docs. `multi_replace_string_in_file` keeps its paths in `tool_input.replacements[].filePath`, which the guard did not read (one of the two stranded docs was edited in place with it). The Copilot CLI runtime's `create` tool was not counted as an edit tool, so it left at the no-command exit. The guard now checks every `replacements[].filePath` (one shared-clone replacement refuses the whole call) and counts `create` as an edit tool (a CLI deny is exit 2).

## Consequences

- Agents must lease a slot (or use `agentq publish` from a scratch copy) for every write. In a `refuse` repo this includes docs, plans, tracker CSVs and markdown (decision 8); only gitignored scratch stays writable in that shared clone. In `warn`/`off` repos, docs, plans and scratch stay writable as before.
- The guard reads `agentq-config.json` on edit calls only (one small JSON read).
- Rollback = set `sharedCloneMode` to `warn` or `off`.
- Known limit: the check only sees edit-tool payloads, so a write performed by a shell command (`Set-Content`, a `.mjs`/`.ps1` script, `git apply`) is not covered. The slot discipline and `git-autosync`'s park logic remain the backstop for that path.
- 2026-11-18, recovery side: `git-autosync -ParkConflictingCommits` (config `autosync.parkConflictingCommits`) parks a local commit whose patch conflicts with upstream instead of refusing until its owner rebases - backup ref + push verified with `ls-remote`, a `.patch` and a `MANIFEST.tsv` in the park root, then the branch moves. It is opt-in, so the existing refusal stays the default; the point is that a wedge now has an owner-free way out. Together with the hard denial above, no reachable path leaves the shared clone dirty again.
- 2026-11-19, agentq verbs: a repo marked `refuse` also refuses `agentq commit`/`agentq land` when the working tree being written IS the main tree and the repo has a slots root (`<parent>/.wt/<repo>`); a repo without slots is not protected (nothing to protect). The refusal writes one `shared-clone-refused` journal line and exits 3 before anything is staged.

## Verification

`test-guard-shared.ps1` gains cases: journal line written in warn mode; deny in refuse mode; per-repo override; opt-out env journaled with `override`; exempt paths stay silent in refuse mode. `test-slo.mjs` covers `sharedWrites`.
2026-11-18: the refuse cases assert a real `"permissionDecision":"deny"` (not `WARNING (allowed)`), that an `axiom-override` does not lift it, and that the same holds under Windows PowerShell 5.1 (the editor's host). Suite green 22/22; `test-guard-cloud`, `test-guard-v2` and `test-deploy-guard` unaffected.
2026-11-19: `test-agentq-shared-commit.ps1` (suite `shared commit`) builds a throwaway repo plus a linked worktree under the slots root and one outside it, and asserts: refused in the main tree with nothing committed and nothing staged (`shared-clone-refused` journaled), ALLOWED in both linked worktrees, allowed in the main tree under `AGENTQ_SHARED_CLONE_COMMIT_OK=1`, and allowed in a repo with no slots root. Mutation-checked: making the guard resolve the repo through `--git-common-dir` (the reported bug) turns the suite red on the slot case, so the suite guards the invariant rather than restating it.
2027-01-01 (decision 8), `test-guard-shared.ps1`:
- In refuse mode these are denied: a doc (also journaled as `shared-write` with mode `refuse`, and also under Windows PowerShell 5.1), a root `README.md`, a plan CSV (nested or not), a non-CSV under `plan\`, and a doc in a nested clone with managed slots.
- These stay silent or allowed: `.copilot-tmp`, a doc or plan CSV in a leased slot, a plan CSV outside a refuse clone, and a doc in a nested clone without slots.
- Mutation-checked: the same suite run against the previous guard fails exactly the 7 deny cases.
- Edit shapes: a `multi_replace_string_in_file` of a doc, a call with one shared-clone replacement among slot ones, and a CLI `create` of a doc or of source are denied; a `multi_replace_string_in_file` or CLI `create` inside a slot stays allowed. Mutation-checked: the suite run against dcf46a5f (the guard before the shape fix) fails exactly those 4 deny cases, and its 53 other checks pass.

`test-guard.ps1`: the shared-clone section asserts the plan-CSV deny and the two silent halves, and it journals into a private `AGENTQ_HOME` so the now-journaled denials stay out of the real journal.
