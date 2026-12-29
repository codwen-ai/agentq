# ADR 0039 - No secret-shaped file leaves the machine in a snapshot; gitleaks gates every backup push and patch upload

Status: proposed, 2026-12-28 (SECURITY P0 of coordinator 2b67e1b5, found by WS10). Decision (c) of the same day: the
fix is item 1 of the 21:00Z stack; until it is installed the interim is a names-only scan of every slot and shared
clone (0 live exposures in agentq-managed slots and clones).

## Context

- `Backup-Slot` (agentq-v2.ps1) snapshots a slot with `git add -A` on a temp index - every untracked file .gitignore
  does not cover - and pushes the commit to origin as `refs/backup/wt/<repo>/<slot>/<ts>` with `--no-verify`.
  Callers: unlease, a lease takeover's pre-reset backup, expiry/reap, `agentq backup`.
- 2026-11-24/25 it pushed `root.env.local.bak` of codai slot task-5 (a copy of the live root `.env.local`: database
  URLs with passwords, a Sentry token, Stripe secrets, auth secrets) inside two such refs. `.env.local` is ignored;
  `root.env.local.bak` is not. All 28 values were still live on 2026-12-28 (rotation goes through the owner).
  refs/backup/* (5,669 refs on codai's origin) was outside every scheduled scan.
- The same untracked-inclusive snapshot feeds five more writers: git-autosync's pre-move snapshot
  (`Save-LocalSnapshot`, pushed) and park snapshot (`Save-Snapshot`, pushed), `wip-snapshot.ps1 -Push`,
  `git-wip-snapshot.ps1` (pushed to origin or the backup repo), worktree.ps1's park backup (local, then the slot is
  REMOVED), and agentq-cloud's working-tree delta patch (uploaded to the GCS jobs bucket and applied on the VM).
- Measured while building the fix: gitleaks 8.30.1 in `git` mode reads `git log -p`, which prints no diff for a merge
  commit. A token planted in a two-parent commit - the exact shape of git-wip-snapshot's snapshot (HEAD + the previous
  snapshot) - scanned CLEAN (findings=0); with `--diff-merges=first-parent` it is found. A scan that is green on a
  merge would have been a guard that fails open.
- wip-snapshot.ps1 defines a function named `Git`; PowerShell names are case-insensitive, so a shared helper calling
  `& git` there calls that function instead. The filter resolves the git application once.

## Decision

One module, `ps/bin/agentq-secret-filter.ps1`, dot-sourced by every writer above (a missing copy stops the writer at
load - it never snapshots unfiltered). Each writer applies the same three rules:

1. **Filter.** After `add -A` on its temp index, every NEWLY ADDED path whose file name looks like a secret is removed
   from the temp index before the tree is written (`Remove-AqSecretShapedFromIndex`; it throws when it cannot list or
   drop a path, and the writer then snapshots nothing). The names: `.env*` (also `.envrc` and encrypted `.env*.enc`
   stores - the held copy keeps them), `*.env.*`, `*env*.bak`, `*.pem`, `*.key`, SSH private keys
   `id_(rsa|dsa|ecdsa|ed25519)*` (narrowed from `id_*` so `id_helpers.ts` stays in), `*credentials*.json`,
   `*service-account*.json`, `*.p12`, `*.pfx`. Tracked files are untouched (they are in history already). Removing
   ADDED paths after the add - not a `:(exclude)` pathspec - is deliberate: naming an ignored path as a pathspec makes
   `git add` exit 1 with the same tree (measured 2026-11-26).
2. **Hold before any reset.** A writer whose snapshot precedes a reset, a move or a removal (Backup-Slot,
   git-autosync's two snapshots, worktree.ps1's park backup) first copies each file it left out to
   `%LOCALAPPDATA%\agentq\held-secrets\<repo>\<slot>\<relative path>` - outside every repo and outside `~/.codai`,
   which agentq-sync mirrors to the hub DB. The copy is SHA-256-verified; a copy that cannot be verified fails the
   backup, so the caller keeps the slot as it is. worktree.ps1's per-path proof accepts that verified held copy for
   exactly those paths. `AGENTQ_HELD_SECRETS` overrides the root (tests).
3. **gitleaks before anything leaves.** The real gitleaks binary (the WinGet package path first: the WinGet link
   cannot be started from an app-hosted process, os error 448) scans exactly what would leave: the commits a push would
   send (`<tip> --not --remotes[=origin]`, plus the destination's current tip for git-wip-snapshot's force-pushed
   chain), always with `--diff-merges=first-parent`, or the patch file an upload would send. `--redact`; only rule ids
   and file names are read back. A finding, a gitleaks error, or gitleaks unavailable keeps the snapshot LOCAL:
   - Backup-Slot: the local ref plus a verified bundle (the same proof a push refused by origin gets);
   - git-autosync: the park snapshot returns nothing, so nothing is parked or moved; the pre-move snapshot stays a
     local ref (the move is protected by it, as when its push fails);
   - wip-snapshot / git-wip-snapshot: the local ref, status `PUSH-BLOCKED`;
   - agentq-cloud: the submit is refused before any upload (exit 4, nothing submitted).

Every hold and every block is a journal line - `backup-secret-held`, `backup-push-blocked`, `cloud-patch-blocked` -
naming paths, rule ids and refs, never a value; that line is the alert. The caller also gets one `SECURITY` line on
stderr. Never relax a block to "push anyway": a guard that fails open is worse than none.

## Consequences

- A host without a runnable gitleaks keeps every backup local (bundle) and refuses dirty-tree cloud submits that carry
  a patch: gitleaks is now a runtime dependency of agentq wherever backups are pushed (the brivio pool nodes included).
- A gitleaks false positive costs a local-only backup, a held park/move, or a refused dirty cloud submit - never a lost
  file. The file name and rule id in the journal line are what to look at.
- Encrypted `.wip-secrets/*.enc` copies that git-wip-snapshot adds with sops are not filtered (they are added after
  the filter and are ciphertext). Measured: gitleaks finds nothing in a sops+age JSON of a file in which it finds 3
  plaintext secrets.
- Existing refs/backup/* on origin are not rewritten here; their purge needs the owner's GO.
- Pinned by the `secret filter` suite (red on the pre-fix bin, writer by writer).
