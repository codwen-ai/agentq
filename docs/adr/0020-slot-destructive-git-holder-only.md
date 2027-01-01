# ADR 0020: a slot's destructive git operations belong to its current lease holder

Status: accepted (coordinator ba444d3f, 2026-12-25). The ask: "refuse destructive git ops (reset --hard, checkout -f,
clean -fd, branch -f) in a slot unless the caller's own session holds its CURRENT lease", with a red test,
post-install. "GO with B: only the verified current holder may reset its own slot; everyone else is hard-refused,
with the reason and a journal line." Identity: "lease.session or lease.chat == the payload's session id, or a term-*
lease bound to a chat before this call."

Implemented in ps/hooks/guard-tooluse.ps1 (the preToolUse guard). Pairs with B1 (ADR 0017: agentq's own
slot-writing verbs refuse a non-holder, `Assert-SlotWriter`).

## Context

- **Raw git kept rewriting slots that had changed hands.**
  - 2026-12-24: WS2 ran `git reset --hard` and a commit in codai/task-8 after WS9 had leased it, and 7 of WS9's
    tracked files were lost. WS5 ran a checkout in WS3's task-5.
  - 2026-12-25 01:34Z: fda77477's codai/task-2 lease had been re-leased to WS4 (term-70088). fda77477 then ran
    `git reset --hard origin/main` there and moved WS4's fresh branch. Nothing was lost, VERIFIED.
  - B1 makes agentq's own verbs refuse a non-holder, but a raw git command never reaches agentq.
- **The guard had a hole in its own patterns.** Every destructive git rule was written `git\s+<sub>`, so the
  subcommand had to follow `git` directly. `git -C <slot> reset --hard origin/main` matched none of them. That is the
  natural form for an agent whose tool calls all run from one fixed cwd. Only the two stash rules accepted `-C`
  (2026-09).
- **App sessions do not run this guard at all** (VERIFIED 2026-12-25).
  - The Copilot app runs its CLI runtime (copilot 1.0.120-1) with `COPILOT_HOME` set to its profile directory.
  - The runtime loads user hooks from `<COPILOT_HOME>\hooks` (cli-main.js L1705, `userHooksDir`, and L36, `Ms`) and
    repo hooks from `<git root>\.github\hooks`.
  - Our registration, `~\.copilot\hooks\codai-hooks.json`, is in neither place, and codai's `.github\hooks` has an
    empty preToolUse list.
  - Measured in an app session: 2,638 preToolUse dispatches, p50 2 ms, none with output.
  - So the guard protects VS Code and standalone-CLI callers only. Every raw-git incident above came from an app
    session.
  - Covering app sessions is the owner's decision (item A18), with a prepared hook file, a scratch-home probe plan,
    a latency budget and a one-file rollback. Until then the fleet rule is agentq verbs only in slots (fleet note
    2026-12-25 13:41Z). A18 was decided YES on 2027-01-01; see the addendum of that date.

## Decision

**D1. One prefix for git's global options.** Every git rule in the guard starts with `$script:GitPreG`. That is
`git`, or `git.exe`, possibly closing a quoted path, then any of:

- `-C <path>` and `-c <k>=<v>`, quoted values included;
- `--git-dir[=]<p>` and `--work-tree[=]<p>`;
- `--namespace`, `--no-pager`, `-P`, `-p`, `--paginate`, `--no-optional-locks`, `--literal-pathspecs`,
  `--no-replace-objects`.

The rule then appends its subcommand. There is one copy, so the rules cannot drift.

**D2. In a slot, destructive git belongs to the current lease holder (HARD).**

- The ops:
  - reset (any form) and clean with `-f`;
  - checkout with any argument, and switch: a plain branch switch was WS5's incident;
  - restore;
  - stash push/save/pop/apply/drop/clear/branch, and a bare `stash`;
  - branch with `-f/-d/-D/-m/-M/-c/-C` or their long forms;
  - update-ref.
- The target, in order:
  - the `-C` chain (cumulative), `--work-tree`, and `--git-dir` (a slot's `.git` file, or
    `<clone>\.git\worktrees\<x>` via its `gitdir`);
  - else the last `cd`/`Set-Location`/`Push-Location` before the invocation in the same command;
  - else the payload cwd.
  - A `$name` assigned a literal earlier in the same command is resolved. Any other variable or computed path next to
    a slot is refused: "cannot tell whose slot it rewrites".
- Slots under the rule are task-N, scratch-N and the configured pinned slots. agentq's machinery slots (land,
  release*, pregate-N) keep the generic rules.
- The caller is the payload's `session_id` / `sessionId`.
  - This hook may run inside the resident host, so no process or environment can say who called.
  - The lease file (`<coord>\leases\<repo>\<slot>.json`) says who holds the slot:
    1. `lease.session == caller`: an app or CLI session, i.e. a stable GUID.
    2. A window-keyed lease (`term-<pid>`, `nostable-*`: a VS Code window):
       - `lease.chat == caller`, the chat that rented it;
       - or, VS Code dialect only, a chat bound to THIS lease by an earlier call (`<lease>.json.chat`, same leaseId).
       - The check runs before the guard's chat binding, so a refused call never binds itself.
    3. A lease under a stable id is that conversation's alone (agentq P1). Its `chat` may be a VS Code chat the pre-P1
       machine-wide hint adopted: live on 2026-12-25, eight app leases carried chat 6230a33b. That chat is never its
       holder.
  - No session id, no lease, an unreadable lease, or a quarantined slot: refused. The quarantine message gives the
    hand-back: `agentq lease -Repo <r> -Slot <s>` returns it to its holder as it is.
- **Option B:** the verified holder MAY run these ops in its own slot. Its invocation's span is blanked out of the
  text the generic `$blocked` rules read (`$script:CmdRulesG`), so the shared-clone rules (reset --hard, clean -f,
  checkout --, restore) do not fire on it. Two limits:
  - It only applies when the target is written out (`-C`, `--work-tree`, `cd`) and the slot exists. A VS Code payload's
    bare cwd never vouches: its terminal persists, and an earlier `cd` may have moved it. A failed `cd` leaves
    PowerShell in the previous directory.
  - The stash traps stay in force for the holder too, because refs/stash is shared by every worktree of a repo.
- Every refusal is journalled `slot-git-refused`: the session, the slot, the holder session and lease, the op, the
  reason, and the command cut to 300 characters. Every reset or clean the holder is allowed is journalled
  `slot-git-holder`; that is the audit of what B newly permits.
- The owner's command-ticket, the one override of a HARD block, covers a D2 refusal as it covers any other.

**D3. Outside slots nothing changes.** The shared clone and any other checkout keep the existing rules, now with
D1's prefix: `git -C <clone> reset --hard` is HARD-blocked like `git reset --hard`.

**D4. The machine-wide chat hint is VS Code's.**

- The guard writes `<coord>\chats\.last.json` (and the per-window hint) only for a VS Code-dialect payload (one with
  `hook_event_name`).
- An agentq call in a VS Code window resolves its chat from that hint, and the lease records it as its renting chat.
- If an app or CLI payload wrote it, an app session's id would become a VS Code lease's renting chat, and D2 would
  take that session for the holder.
- This must ship before the guard is ever registered for app sessions (A18).

Out of scope, documented:

- commit, merge, rebase, pull, cherry-pick and am. They refuse to overwrite uncommitted work, their result is a new
  commit the holder can see, and B1 covers agentq's own commit and publish.
- git run from a script file the command only names. The guard reads the command text.
- A slot's refs are shared with every worktree of its repo, and git itself refuses to force or delete a branch that is
  checked out elsewhere.

## Alternatives rejected

- **A git `reference-transaction` hook as a backstop.**
  - It would need hooks in every slot's repo config: codai's, another repo.
  - It sees ref moves only: never `clean`, `restore` or `checkout -- <path>`.
  - It fires after `reset --hard` and `checkout` have already rewritten the working tree (unpack_trees runs before
    the ref update).
  - It runs on every ref update, fetch included.
- **Asking agentq for the verdict (`agentq slot-writer -Path`)** from the hook.
  - agentq's identity is its process: its session comes from the environment or the agent host. The hook's identity is
    the payload.
  - The verdict would have needed a second identity model plus a pwsh start (0.5-3 s under load) and fail-closed
    timeouts on every destructive op.
  - The lease file is the shared truth both read.
- **Option A (strict):** keep the generic hard rules for the holder too, so it needs an owner ticket or a future
  `agentq slot-reset` verb. The coordinator chose B.

## Consequences

- In a slot, a destructive git op is refused for everyone but its holder, whatever its spelling. In the shared clone
  and everywhere else, D1 closes the `-C`/`-c`/`--git-dir`/quoted-path gap of every existing git rule.
- The holder's raw `git -C <own slot> reset --hard <ref>` and `clean -f` work by rule, journalled. Before, they worked
  only through the gap.
- VS Code callers lean on the lease's recorded chat. If an earlier hint named a sibling chat, the holder chat is
  refused; the message gives the remedy (`agentq unlease -LeaseId <id>`, then lease again from this chat).
- Cost: nothing unless the command names git AND a D2 subcommand. Then the cost is regex work plus one or two small
  file reads, and no process start.
- App sessions are covered only once A18 registers the guard for them.

## Tests (red first)

- `guard forms` (ps/tests/test-guard.ps1): eight HARD forms must exit 2. On the previous guard, 7 of 8 got through
  (`-C`, `-c`, `--no-pager -C "<quoted>"`, `--git-dir= --work-tree=`, `-C ... push --force`, a quoted git.exe path,
  `git.exe -C`). Five soft forms must be stopped; five were holes before. Six everyday `-C` forms must pass.
- `guard` (ps/tests/test-guard-v2.ps1) builds a fixture of leases: an app lease, a window lease with a bound sibling
  chat, an unleased slot, a quarantined slot, the land slot, and the incident replay (task-7 re-leased to term-70088
  for WS4's chat). It checks:
  - foreign checkout, switch, restore, stash, `branch -f`/`-D`, and an assigned-variable path: refused;
  - an unresolvable path: refused;
  - the P1 adopted chat: refused;
  - the window lease's renting chat and its bound chat (VS Code): allowed. A CLI caller as a bound chat: refused;
  - CLI cwd: the holder may reset, a foreigner may not switch;
  - VS Code cwd never vouches;
  - unleased, quarantined and no-session-id cases: refused;
  - the land slot keeps the generic rule;
  - own slot plus an outside path: still refused;
  - the holder's bare stash pop keeps its warning;
  - the replay: fda77477 refused (naming term-70088), WS4's chat allowed;
  - nine read-only git commands in a foreign slot: allowed;
  - journal lines `slot-git-refused` and `slot-git-holder`;
  - a refused chat stays unbound;
  - a CLI payload does not write the chat hint, a VS Code payload does;
  - the owner ticket covers a refusal.
- On the previous guard, 30 of these checks fail. Mutants: D2's refusal disabled lets every D2-only case through;
  B's approval disabled refuses the holder's own reset again.

## Addendum (2026-12-25): hook infrastructure errors fail OPEN

Decision (coordinator ba444d3f; the coordinator's recommendation to the owner for A18): the resident client
`hookc` keeps only the guard's own answers, 0 (allow, or a JSON decision on stdout) and 2 (its deny).

- Any other outcome becomes exit 0, a stderr warning and ONE journal line `hook-infra-error` (agentq's journal,
  under agentq's journal mutex). The cases:
  - the client's own infrastructure errors: guard missing, no temp path or file, USERPROFILE unset, out of memory;
  - a classic guard that crashed (powershell `-File` exits 1);
  - a script that crashed in the resident host, which now reports exit 1 instead of the deny code 2.
- A reply without a decision never reaches stdout: the app runtime parses a hook's stdout as its JSON answer, and
  stray text there would itself be an error. (2027-01-01, probe P9: copilot 1.0.120 ignores stray stdout text.)
- Why: the Copilot app runtime denies the call on a preToolUse hook's ERROR exit (copilot 1.0.57, "preToolUse hook
  errors now deny the tool call instead of silently allowing execution"). The resident's old crash code 2 is a
  DENY there (1.0.70). Registered for app sessions, one broken install would stop every app session at once,
  the coordinator included. The guard catches agent mistakes, not adversaries.
- VS Code is unchanged: there every one of those exits was already a non-blocking error and the tool ran. App
  sessions are unaffected until A18 registers the guard for them.
- Tests: suite `hookc infra` builds hookc4.c with gcc and drives it with no server, classic guards (missing,
  crashing, denying, allowing) and a real resident host running a crashing script. On the previous client, 12 of
  16 checks fail; the deliberate deny and the allow pass before and after.

## Addendum (2027-01-01): A18 - the guard covers Copilot app sessions

Decision (owner, 2027-01-01): YES. Register the guard for app sessions, probe it first in a scratch `COPILOT_HOME`,
and keep it fail-open.

How the runtime runs a preToolUse hook. VERIFIED with copilot 1.0.120-1, the app's own binary
(`CopilotCodeTabRuntime\0.1.828.0\copilot.exe`). It ran offline against a local provider that scripts the tool
calls, with a scratch `COPILOT_HOME`, so no live profile was touched.

- One hook invocation per tool call, parallel calls included. The stdin is
  `{sessionId, timestamp, cwd, toolCallId, toolName, toolArgs}`, with no `hook_event_name`, and `toolArgs` is an
  OBJECT.
- The batched `{sessionId, cwd, toolCalls:[{id, name, args}]}` is only the runtime's own `hook.start` record: one per
  batch, in the session's `events.jsonl`.

| probe  | hook answer                                    | result                                           |
| ------ | ---------------------------------------------- | ------------------------------------------------ |
| P2     | JSON `permissionDecision: deny`, exit 0        | denied; the reason reaches the model             |
| P1     | exit 2                                         | denied; the model sees "hook exited with code 2" |
| P3, P4 | exit 3; a missing exe (`powershell` or `exec`) | denied ("hook errored"): fail-closed             |
| P5     | slower than `timeoutSec`                       | allowed after the timeout                        |
| P8, P9 | exit 0 with VS Code JSON or plain text         | allowed: stray stdout is ignored, not an error   |
| PX     | the `exec`/`args` form                         | works, and no shell is started                   |
| P7     | hook file renamed away mid-session             | still called: hooks load at session start only   |

What the probes found. `hook-pre.ps1` turned only a STRING `toolArgs` into `toolInput`. Every guard was therefore
blind to this runtime. Through the dispatcher, an app-shaped `create` of a doc in the shared clone and a raw
`git commit` there were ALLOWED. With a string `toolArgs` they were denied. The standalone CLI on this machine is
1.0.120-1 too.

What changed:

- `hook-pre.ps1` turns an object `toolArgs` into `toolInput` as well.
- A CLI/app deny is now the runtime's JSON answer with exit 0, so the guard's remedy reaches the agent.
  - The AXIOM gate's CLI deny follows the same path.
  - Its other non-zero exits no longer propagate, because the runtime would turn them into a deny.
- Should a batch ever reach the hook, each call is judged on its own.
  - The first deny names the call.
  - A batch that does not parse is allowed.
- The app runtime's read tools (`view`, `grep`, `glob`, ...) skip the AXIOM round trip, like VS Code's reads (F1).
- `ps/bin/install-app-guard.ps1` writes `<COPILOT_HOME>\hooks\codai-guard.json`. That file registers preToolUse only,
  with `exec` `cmd.exe /d /s /v:on /c "<hookc.exe> & if !errorlevel! equ 2 (exit /b 2) else (exit /b 0)"` and
  `timeoutSec` 20.
  - The wrapper is the fail-open layer: a deliberate exit 2 stays a deny, and any other exit becomes 0.
  - "Any other exit" covers a crashed client and a missing or half-installed `hookc.exe`.
  - Measured through the runtime: a JSON deny and exit 2 still deny, while exit 3 and a missing client are allowed.

Prerequisites, all honoured:

- D4: the chat hint is written for VS Code payloads only, and app payloads carry no `hook_event_name`.
- Infrastructure errors fail open: hookc's (2026-12-25), plus the wrapper.
- D2 identity: the payload's `sessionId` is the app session id, which agentq records as the lease's `session`.

P6 ran the real runtime through the wrapper and the installed `hookc.exe` into a probe resident on a private pipe.
That resident hosted this `hook-pre.ps1` against a scratch fixture: a `refuse` shared clone, a slot leased by another
session, and its own coord and config.

| call (parallel batches)                                  | result                                          |
| -------------------------------------------------------- | ----------------------------------------------- |
| `view`, `git status`, `grep`, `glob` in the shared clone | allowed                                         |
| `create` in the slot                                     | allowed (written)                               |
| `create` of a doc, `edit` of README in the shared clone  | denied with the guard's reason; nothing written |
| raw `git commit` in the shared clone                     | denied; no commit                               |
| `git -C <slot> checkout` by a non-holder                 | denied (D2, `slot-git-refused`)                 |

Latency: 20 single-call dispatches, `hook.start` to `hook.end`, with the CPU at 100 %.

- p50 321-333 ms, p95 473-615 ms, max 720 ms. `hook-pre` itself: p50 27 ms.
- The wrapper costs about 18 ms: a direct `exec` of hookc measured p50 315 ms.
- The rest is the runtime starting the hook process, plus the resident round trip.
- Budget: p50 250 ms, p95 1 s, p99 2 s. p50 is over it while the machine is saturated; p95 and the maximum are inside.

What newly applies to app agents: every guard rule, hard blocks included.

- The shared-clone edit rule (ADR 0004, docs included) and the raw-commit rule A.
- D2 in slots.
- Destructive git: force-push, `reset --hard`, `clean -f`, `worktree remove --force`.
- Deploy from a dirty tree, destructive SQL, cloud deletes, and visible console spawns.
- The freeze marks, the stale-script trap and the rules-surface guard.
- In codai, the AXIOM gate in-process. Its profile is `warn`, and its four `hard` house rules duplicate the guard's.

Rollback: `install-app-guard.ps1 -Remove`, or delete the file. New sessions start without the guard at once; a running
session keeps it until it is restarted (P7).

Live verification (2027-01-01 11:08Z). agentq 262816d4 was installed (drift 0, resident hosts restarted 11:03Z) and
`codai-guard.json` was registered in the app's `COPILOT_HOME` at 11:06Z. A NEW app session (310438ea, cwd
`E:\gh\codai`) then made eight scripted calls:

| call                                                                 | result                                       |
| -------------------------------------------------------------------- | -------------------------------------------- |
| `view`, `grep`, `glob`, `git status` in the shared clone; `Get-Date` | allowed                                      |
| `create` and `edit` of `AGENTS.md` in the shared clone               | denied (ADR 0004); the model read the reason |
| `git -C <codai task-1> checkout --`, a slot another session holds    | denied (D2); `slot-git-refused` journaled    |

- Latency, `hook.start` to `hook.end`, CPU at 100 %: p50 506 ms, min 311 ms, max 4.5 s (n = 8).
- `hook-pre` itself took 24-369 ms. The two slow calls (2.5 s and 4.5 s) spent under 80 ms in it; the rest was
  process start on the saturated host.
- Found live: both `shared-write` lines carried an empty `session`, because the guard read `session_id` only. Fixed
  in the follow-up: `$script:GuardSid` takes `session_id`, else `sessionId`.
