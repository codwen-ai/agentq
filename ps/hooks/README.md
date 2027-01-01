# Crash-proof user hooks (`ps/hooks`, `ps/tests`, `ps/bin`)

The hooks VS Code runs on **every turn** live in `~/.copilot/hooks` (+ `~/.copilot/bin`). This
directory is their source in this repo, installed by `ps/install.ps1`. They are the safety net that
keeps an agent from ending a turn with work outstanding, so a defect here is paid for by **every
session at once** — that has happened twice, and this file records what was learned.

> **Not installed by agentq (ADR 0036, 2026-12-27):** `no-permission-stop.ps1`, `lib/StopClassifier.psm1`
> and `ps/tests/test-no-permission-stop.ps1` are **owned by codai** (`scripts/ops/vscode-hooks`, with its
> own installer and CI). Change them there. The copies here are only the test subject of agentq's
> `stop hook` suite, and they are a stale fork: on 2026-12-27 an agentq install wrote them over codai's
> live P0 fix. `ps/install.ps1` now lists them in `$externalOwned` and refuses (exit 5) a map that names
> them again.

## Round 15 — a dangling comma killed the hook for every session

`lib/StopClassifier.psm1` had a **trailing comma** before the closing `)` of a pattern list.
**PowerShell has NO trailing comma in an array literal** (measured: `@('a','b',)` = 1 parse error,
`@('a','b')` = 0). `Import-Module` then threw, and every turn of every session ended with
`stop-hook error: ParserError: Missing expression after ','`.

Three defences were added, because "fixed once" is not a property:

1. `test-no-permission-stop.ps1` **parses** the classifier before importing it and names file, line,
   column and message. A syntax error is now a red suite, not a live outage.
2. `no-permission-stop.ps1` loads the classifier in `try/catch` and **fails OPEN**: one line appended
   to `<stateDir>\classifier-load-error.txt`, a stderr diagnostic, `exit 0`. Allowing one turn is
   recoverable; erroring on every turn is not. The marker is the sentinel the mutation harness
   anchors on.
3. The weekly report (`bin/stop-miss-report-task.ps1`) counts those markers and fails the task if the
   module does not parse.

## Round 16 — `$PSScriptRoot` in a param DEFAULT is broken under PowerShell 5.1

Measured on this machine: with `[CmdletBinding()]`, Windows PowerShell 5.1 — the shell
`codai-hooks.json` registers (`"powershell"`) — leaves `$PSScriptRoot`/`$PSCommandPath` **EMPTY while
evaluating a param default**. A plain reference binds `''` silently; a cmdlet call in the default
(e.g. `[string]$X = (Join-Path $PSScriptRoot '..\x.ps1')`) **throws at bind time** and the script dies
before its first line. Without `[CmdletBinding()]` both work.

Found live: `session-start.ps1` never started its 12-hourly configuration audit, and
`test-no-permission-stop.ps1` could not be run under 5.1 at all — the suite that proves the hook was
never proved in the shell that runs it. **Rule: resolve it in the BODY.**

```powershell
if (-not $X) { $X = $PSScriptRoot }
```

`test-hook-hygiene.ps1` enforces the rule for `~/.copilot/hooks` **and** `~/.copilot/bin` (223
scripts) and has a `-SelfTest` that mutation-checks its own detector: without that, a detector which
silently stopped working would report `PASS 0 / 0` forever.

## Round 18 — a suite must never discard its own verdict

`test-no-permission-stop.ps1` had `if ($script:LastHookTimedOut) { return }` in its perf case. At
script scope a `return` ends the script with **exit code 0**, so it threw away every `$script:Fail`
recorded so far and skipped every case below. Measured: with `CODAI_HOOK_TEST_TIMEOUT_MS=1` the suite
exited 0 while its own case had just failed — which is how the mutation harness reported a **false
SURVIVED**, and how a real regression would hide on a loaded machine. The assertion is now skipped
with `if (-not $script:LastHookTimedOut) { ... }` and the suite continues.

## Invariants to keep

- **Fail open, leave a marker.** A hook must never be able to break a session it cannot classify.
  - The resident client `hookc` keeps only the guard's own answers: 0 (allow, or a JSON decision on stdout)
    and 2 (its deny).
  - Any other outcome is a host that did not decide: a missing guard, no temp file, USERPROFILE unset, out
    of memory, a crashed classic guard (exit 1), or a crashed script in the resident (which reports exit 1,
    never the deny code). Each one becomes exit 0, a stderr warning and one `hook-infra-error` journal line.
  - Why (2026-12-25): the Copilot app runtime denies the call on a preToolUse hook's ERROR exit (copilot
    1.0.57+). A fail-closed client would stop every app session at once after one broken install.
    Suite: `hookc infra`.
  - App sessions (A18, 2027-01-01) reach hookc through `codai-guard.json` in the app's `COPILOT_HOME\hooks`
    (`ps/bin/install-app-guard.ps1`). The `cmd.exe` wrapper there keeps exit 2 and turns every other exit into 0,
    so even a MISSING `hookc.exe` allows the call. A running app session keeps the hooks it started with, so the
    wrapper, not the rollback, is what protects it. Suite: `app guard install`.
- **A CLI/app deny is JSON.** For a payload without `hook_event_name`, `hook-pre.ps1` denies with
  `{"permissionDecision":"deny","permissionDecisionReason":...}` on stdout and exit 0. That runtime honours exit 2
  too, but then shows the model only "hook exited with code 2", not the remedy. The runtime sends `toolArgs` as an
  object, and the dispatcher normalizes it to `toolInput` for the guards (suite `hook pre`).
- **Verdicts are sacred.** A suite ends with `exit $(if ($script:Fail) { 1 } else { 0 })` and nothing
  may end it earlier with 0.
- **Mutation-check the check.** A green suite proves nothing on its own; every rule here has a mutant
  or a `-SelfTest` arm that goes red when the guard is removed.
- **Run it under `powershell.exe` too.** `pwsh` 7 accepting a script says nothing about the shell VS
  Code spawns; the config gate now runs the Stop suite under both.
- **Never pipe a git blob through PowerShell** for a content proof (re-encoding makes it lie): use
  `git hash-object --path <rel> -- <file>` against `git rev-parse origin/main:<rel>`.
- **No literal fence inside a double-quoted string.** In `"```text"` PowerShell reads a backtick,
  then `` `t `` (a TAB), then `ext`. Single-quote it (`'```text'`); the reason-rendering case proves it.
- **Bytes in, UTF-8 out, BOM on non-ASCII.** A hook started as a fresh `powershell.exe` reads its stdin
  as UTF-8 BYTES (never `[Console]::In`, which decodes with the console code page) and writes through
  UTF-8 writers; a `ps\hooks` script with any non-ASCII byte starts with a UTF-8 BOM (Round 24).

## Evidence (2026-11-30)

- Stop suite: **PASS 147 FAIL 0** under pwsh 7 and under Windows PowerShell 5.1.
- Mutation harness: **30/30 killed**, including the dangling comma and the fail-closed loader.
- Hygiene gate: `PASS 0 wildcard deletes, 0 param-default quirks, detector mutation-checked`.
- `session-start.ps1` starts its audit again (stub fixture marker + real audit lease).

## Round 22 — the askQuestions CLOSING STEP is enforced at the call (owner, 2026-11-30)

He reported the same thing twice: a round should end by offering him **the two options** — whether he
has anything to add, or _finish the work and the ticked ideas and stop after this turn_ — plus a box
where he types what else he has.

**Why it kept happening (measured):** the always-on rule files prescribe the opposite shape.
`~/.claude/rules/agent-behavior.md:61` says _"Never send a round without a free-form question, LAST
... (`type: 'text'`, or an option-less question with `allowFreeformInput: true`)"_ and
`~/.copilot/instructions/core.instructions.md:196` says _"An askQuestions round ALWAYS ends with a
free-form question"_. A fresh chat reads those, not the memory note that was already correct, so every
agent produced the bare text box. The product contract was right all along
(`packages/agent-core/spec/tools-v2.json`, `ask_user`).

**What this repo now enforces:** `ps/hooks/guard-tooluse.ps1` inspects the `askQuestions` payload on
the call, before the round is shown, and advises when the LAST question is not that checklist —
fewer than two options, no option that finishes and stops, `allowFreeformInput: false`, or the ideas
`multiSelect` left last. Advisory, never a deny; throttled to one reminder per session per 10 minutes.
`ps/tests/test-guard-ask-closing.ps1` (13 cases + a mutant; PASS on pwsh 7 and Windows PowerShell 5.1)
is the proof, and the config gate runs it.

**The rule text is FIXED (2026-11-30)** — with the owner's ticket the two files now carry the closing
checklist (see `~/.claude/rules/agent-behavior.md` §"Every round ends with the CLOSING CHECKLIST" and
`~/.copilot/instructions/core.instructions.md`); the wrong "free-form question, always last / option-less
question" wording is gone from both. The guard remains the enforcement layer.

**Two gate findings from the same day are worth remembering** — both were REAL and the land gate was
right to refuse the first attempt: a fail-open fixture that made its own `%TEMP%` root littered the
machine and broke `check-stop-suite-litter`'s pin of two roots (fixed by nesting the fixture in the
per-run state dir), and the live `session-start.ps1` announced _"the Kodwen gateway"_, a legacy-brand
string on a display surface.

## Round 23 — what the block told agents, and a DONE that handed the work back (owner, 2026-12-19)

One VS Code ending, reported by the owner with a screenshot, showed three defects.

**1. The block text was corrupted.** Five reasons in `lib/StopClassifier.psm1` (`status` twice,
`closure`, `prompt`, `handoff`) wrote ` ```text ` inside a **double-quoted** string, which PowerShell
reads as a literal backtick, a TAB and `ext`. Agents were told to ship a "fenced `<TAB>ext prompt" and
never saw the fence tag the classifier requires: `^\s*`, then the fence, then `\s*text\s*$`. Every such literal is
now single-quoted; the suite renders the reason of **every** kind and asserts no control character and
an intact ` ```text `, and a mutant that turns one back into a double-quoted string is killed.

**2. DONE accepted the user's own choice as the "next prompt".** He picked _integration + real
benchmark, 100 USD_ in `vscode_askQuestions`, no tool ran after the answer, and the turn closed
`Stare: INCHEIAT` with that very work as the fenced prompt: `kind=done`, allowed, because the contract
offered the prompt for "a deeper pass on this one". **Owner decision, same day:** the prompt beside DONE
is for OTHER subjects only, and a DONE after an **answered** askQuestions round with **no tool since**
is blocked as kind **`act`** (their answer is the instruction: do it now). `no-permission-stop.ps1`
reads the fact from the transcript: the ask's `toolCallId` from its `tool.execution_start`, its
`tool.execution_complete` (`success=false` = dismissed = no answer), and whether any
`tool.execution_start` follows it. A user who chose to stop or to wait is honoured with
`Status: BLOCKED - <that fact>`. A status-less ending after such a round (already blocked as `status`
at 3+ tool calls) now gets the `act` reason instead; nothing below that threshold is newly blocked.

**3. "No status line" was sometimes false.** Of the 88 `no status line` blocks in the six days before,
at least 5 carried a status-shaped line whose value the contract does not know (`Stare: PARȚIAL.`,
`STATUS: ÎN CURS — …`, `Stadiu: …`; the block log keeps a 200-character tail, so 5 is a floor), and
were told the line was missing, so the agent rewrote it and was blocked again. `Stadiu` is now a
status label, `in curs` is IN PROGRESS, and an unknown value is named in the reason. (The other 112
`status` blocks of that window were `DONE` without the prompt decision: the contract working as
designed, unchanged.)

Evidence: Stop suite **PASS 217 FAIL 0** under pwsh 7; under Windows PowerShell 5.1 every new case
passes, unit and end-to-end through `powershell.exe`. Mutation harness: **47/47 killed**, 9 of them new:
the `act` rule at both sites, the dismissed-ask and tool-after-the-answer facts, the flag plumbing, the
unknown-value note, `in curs`, `Stadiu`, and a fence turned back into a double-quoted string.

**4. The 5.1 run of the suite stopped half-way (fixed in the agentq consolidation, same day).** The
long-plan fixture appended 1,260 events with one `Add-Content -Encoding utf8` per event; under Windows
PowerShell 5.1 that threw `Stream was not readable` and ended the run there, identically on the
installed suite, so every case after it had never run in the engine VS Code launches the hooks with.
The suite now appends through `Add-TranscriptEvents` (one .NET `AppendAllText`, UTF-8 without BOM):
**PASS 217 FAIL 0 under both pwsh 7 and powershell.exe 5.1**.

## Round 24 — the classic path read every payload in code page 437, and no guard advice reached the model (2026-12-29)

Reported by codai's configuration-integrity test: `guard-tooluse.ps1` is not ASCII and has no BOM, so
Windows PowerShell 5.1 reads it as Windows-1252, and its stop-option regex (`opre[sș]te[- ]te dup[ăa]
acest tur`) never matched the spelling WITH diacritics. Plus six param defaults naming `$PSScriptRoot`.

**1. A BOM alone did not fix it.** Measured through the dispatcher, the diacritic stop option was
still reported with and without a BOM on the guard. The classic path - VS Code's own spawn and hookc's
fallback, a fresh `powershell.exe` per call - read the payload through `[Console]::In`, which decodes a
redirected stdin with the console code page (437 here), so every guard compared mangled text. The answer
left through the same code page, the bytes round-tripped, and nothing that only echoed text could see it.
`hook-pre.ps1` and `hook-post.ps1` now read the stdin BYTES as UTF-8 and answer through new UTF-8 writers
on the raw handles (not `[Console]::OutputEncoding`, whose setter changes a console other processes share).
The resident host already hands over decoded UTF-8 and is unchanged. A `hook-post` child looked for the
touched file under the mangled name.

**2. The resident host sent `blocked/??a.txt` to the AXIOM gate** for `blocked/șță.txt` whenever the
daemon did not answer: `$OutputEncoding = [Console]::InputEncoding` was right only while the payload had
been decoded per byte with that same code page, and the host's hidden console is on 437. The gate
answered `ERR_PATH_INVALID_CHAR`, and its answer was decoded as 437 too (an em dash came back as three
characters). The pipe to `axiom.cmd` is UTF-8 now, and a single-byte decode of the answer is undone.

**3. BOM on the non-ASCII hooks:** `guard-tooluse.ps1` and `resident/verify-resident.ps1`;
`run-build.ps1` is ASCII again. `text encoding` fails on a `ps\hooks` script with a non-ASCII byte and
no BOM (under 5.1 a comment survives the misreading; a string or a regex does not).

**4. Round 16 was wider than its detector.** codai's hygiene test matches the literal
`[CmdletBinding()]`; 5.1 does the same for `[CmdletBinding(PositionalBinding = $false)]` and for a
script whose only advanced marker is a `[Parameter()]` attribute. 12 sites in `ps/` (3 in tools, 9 in 7
suites), all resolved in the body now; `script scope` rule D (AST, every `.ps1` under `ps/`) reports a new one.

**5. Every Copilot CLI closing step drew the advisory** (found while measuring 1): the CLI's `ask_user`
names its options `choices`, the guard read only `options`, and `@($null)` has one element, so two
correct choices were reported as "the closing step has 1 option(s)". It reads `choices` too now.

**6. No guard advice reached the model through the dispatcher** (found while measuring 5). On exit 0
VS Code gives the model stdout's `additionalContext`, not stderr. A guard that allows says what it has
that way - the D-40 soft-rule `WARNING (allowed)`, the closing step, `NO LEASE` on a slot, the shared
clone - but `hook-pre.ps1` relayed only a child's DENY, so since it took over (2026-11-12) all of that
stopped at stderr; the `hook pre` case for a soft rule even expected a bare `allow`. The dispatcher now
relays it as ONE object, merged into the AXIOM gate's answer when both speak (VS Code reads only the first
JSON document); the soft-rule case expects the warning on stdout.

Evidence: red on the previous code, green now - `hook pre` (the diacritic stop option on the classic
path; a non-ASCII path through `axiom.cmd` in a resident host on a unique pipe, which the old code
answered with `ERR_PATH_INVALID_CHAR`; the closing-step advice on stdout; a guard advisory and the gate's
warning in one object), `hook post` (a child finds a file named with diacritics),
`guard ask closing` (under `powershell.exe` with a `\u`-escaped payload, so only the BOM is tested; and
the CLI's `choices`), `text encoding` (exactly the 3 files) and `script scope` (exactly the 12 sites). A
mutant without the undo of the gate's answer fails 3 `hook pre` cases. Every Romanian case of `guard ask
closing` had been ASCII, which is why the diacritic branch was never exercised.

## Round 25 — a turn the extension host lost is rebuilt on the next prompt (owner, 2026-12-31)

**Symptom.** When the VS Code extension host restarts, every running chat stops at once with no
Try Again button, and a typed "@agent Try Again" made the agent redo work it had already done.

**Cause (measured on this machine, 2026-12-28..31).** Copilot keeps a turn's tool calls only in the
`metadata` of that turn's result and rebuilds the next request's history from it. A turn the extension
host never finished has none: VS Code closes it with `{"errorDetails":{"message":"Canceled"}}`. All 11
requests cut by the 3 crashes in `main.log` (exit 134 twice, -36861 once; 9 chats of one window at
06:14:14) carry exactly that signature, each within 2 s of a crash; 106 of 106 normal ends and
transport errors (Copilot's own Try Again) kept their metadata. The chat's transcript
(`GitHub.copilot-chat\transcripts\<session>.jsonl`, flushed before every hook) still holds the whole
lost turn, minus tool results.

**Fix.** `user-prompt-recover.ps1`, run by `user-prompt-resume.ps1` - the `userPromptSubmitted` entry
`codai-hooks.json` already registers - **in that same process**, on every prompt. A separate entry
would cost one more `powershell.exe` start on every prompt of every chat (0.4-1.0 s measured here, up
to 5 s under load) for a path that matters a few times a week; the fast path in-process is one 256 KB
tail read. It also needs no change to the registration, which is hand-managed and protected. The
resume hook answers ONCE: the rebuilt turn first, then this chat's plan and note.

What the recovery does: it exits after one tail read when the previous turn ended normally; otherwise
it takes the verdict of the chat store's last result (with metadata = intact = silent) and, for a lost
turn, injects the turn rebuilt from the transcript: the request, every round's text and tool calls
marked ok / FAILED / INTERRUPTED / NOT RUN, the subagents it launched (never their own steps), the
output tail of the last terminal commands (from the chat store), the last reasoning, and what to do
next. Up to 3 consecutive lost turns, mapped to their requests by completion time; bounded by
`AGENTQ_RECOVER_MAX_CHARS` (24000), intro and instructions always kept. It gets what is left of the
resume hook's 10 s timeout minus 1.5 s (`-BudgetMs`; skipped under 1 s) and stays silent when it runs
out: a hook the editor kills answers nothing, the resume note included. Replayed on the 10 real cut
requests: every digest correct, 0.8-2.0 s inside the script (plus a 0.4-1.0 s process start) on this
loaded machine.

**Found on the way.**

1. **A subagent's prompt fires `UserPromptSubmit` too**, under the PARENT chat's `session_id` and
   `transcript_path` (Hooks.log, 12 subagent prompts of one chat), while the parent's own request has
   no result yet - so after a lost turn the chat store still says "lost". The first version injected
   the parent's lost turn into the subagent: replayed on the real launch of 06:12:23 with the previous
   request marked lost, it handed 12 790 characters to a subagent. The prompt of a subagent is the
   `prompt` argument of the tool call that started it, so a match in the transcript now means silence.
2. Windows PowerShell spawned by Node - the way VS Code runs every hook - writes stdout in the OEM
   code page: a-breve came out as `a`, i-circumflex as byte 0x8C (U+FFFD after UTF-8 decoding), s- and
   t-comma as `?` - in every Romanian handoff note the resume hook injected, too. Its one answer is now
   pure-ASCII JSON (`\uXXXX`), with lone surrogates (a clip at N characters can leave one; the model API
   rejects them) dropped. `fleet-stop-notice.ps1` still answers through the raw path; it is not
   registered since 2027-01-01 (the resume hook carries the same notice).
3. `lib\FleetStop.ps1` reads the latch with `ConvertFrom-Json -AsHashtable`, which 5.1 does not have:
   under VS Code's engine an armed latch reads as **not armed** (`Get-FleetStop` returns `$null`; pwsh 7
   sees it), so neither the fleet-stop notice nor the resume hook's fleet branch reaches a VS Code chat
   from the latch alone. The recovery reads the latch itself (unreadable = armed) and, while it is armed,
   keeps the record but tells the agent not to resume. The module was fixed on 2027-01-01
   (`ConvertFrom-FleetJson`, `hook stop` case 6).

Evidence: `recover hook` suite, 49 checks green under pwsh 7 and powershell.exe 5.1, spawned exactly
as VS Code does, nine mutations caught (metadata verdict, subagent exclusion, chat-store gate on earlier
turns, size budget, surrogate filter, ASCII output, fleet-stop latch, subagent prompt, time budget);
`resume hook` suite, 8 new checks for the in-process recovery (any prompt, order before the note, intact
turn, no time left, an ASCII answer with a Romanian note intact) and a mutation that drops the call,
beside an unmodified control.

## Round 26 — the user's answers are recorded before the agent sees them (owner, 2027-01-01)

**Symptom.** An agent asks a decision (VS Code `askQuestions`, Copilot `ask_user`), starts working at
once without writing the answer down, and when the chat is cut right after the answer, a "continua"
resumes WITHOUT it - the last part of the conversation, questions and answers included, is gone. Same
in the Copilot app (Code tab).

**Cause (measured 2027-01-01).**

1. VS Code's transcript logs the askQuestions call with its arguments and `tool.execution_complete
   {success:true}` - never the answers - so Round 25's rebuilt turn had the questions and no decisions.
   The chat store keeps them only in the `questionCarousel` part of its kind:0 snapshot (a 64 MB line),
   which no hook can parse inside its budget.
2. `hookc-post.exe` dropped every ask tool in C (`post_wanted`), so no postToolUse script ever saw an
   answer - although the payload carries them: `tool_response` = `{"answers":{"<header>":{"selected":[..],
   "freeText":..,"skipped":..}}}` plus appended `<PreToolUse-context>` blocks.
3. The Copilot app runs the Copilot CLI runtime with its OWN `COPILOT_HOME`
   (`%LOCALAPPDATA%\Microsoft\Copilot\User Data\CopilotCodingHome\<id>`) and never reads
   `~/.copilot/hooks` (no app session ever reached hook-pre's cost log). It loads
   `<COPILOT_HOME>\hooks\*.json` at session start; a probe session showed `sessionStart` additionalContext,
   `userPromptTransformed` modifiedTransformedPrompt and `postToolUse` additionalContext all reach the
   model, while `userPromptSubmitted` output is dropped and `preCompact` is notification-only.

**Fix.**

- `capture-decisions.ps1` (postToolUse) writes every answered round to the DECISION LOG before the
  result goes back to the model: `~\.codai\decisions\<session>.jsonl` (one record per round, `D1`, `D2`, ...
  per chat, written through to disk, deduplicated by tool call) and the rendered block `<session>.md`.
  Outside `~\.codai\coord` on purpose (the coord dir is mirrored to the hub). Format, store and renderer:
  `lib\Decisions.ps1` - the agent-core `decision_log` record (codai `packages/agent-core/spec/agent-core.json`)
  the Codwen harnesses write too, and its `block`, byte for byte: the renderer is a line-for-line port of the
  desktop one, and the spec's 9 normative samples render identically under 5.1 and 7 (suite case 13). The log
  path is named beside the block, never inside it.
  - VS Code and the standalone Copilot CLI: a child of `hook-post.ps1` (first in `$children`);
    `hookc4.c` now forwards the ask tools. The answer tells the agent the decision is already saved.
  - The Copilot app: `bin\install-app-hooks.ps1` writes ONE file, `<COPILOT_HOME>\hooks\codai-decisions.json`
    (postToolUse matcher `ask_user|...` -> capture, `-Harness copilot-app`). It refuses `~/.copilot`:
    VS Code and the CLI read every `*.json` there and VS Code already captures through hook-post.
    `ps/install.ps1` keeps an existing registration current (`-IfRegistered`) and never registers one.
- The decisions come back:
  - VS Code, a lost turn (`user-prompt-recover.ps1`): under each askQuestions step, `the user answered
    (decision Dn): ...`, and the instructions say such a step is done.
  - VS Code, a resume word (`user-prompt-resume.ps1`): this chat's block, before its plan and note, keyed
    by `session_id` only (never a sibling's), even where the workspace has no memory root.
  - The Copilot app (`decisions-hook.mjs`, node - `userPromptTransformed` runs on every prompt and a
    powershell.exe start cost 0.8-2.2 s under load here, node ~0.1 s): the block on `sessionStart` (a
    resumed session), on a resume word (inside the app's `<tag>` wrappers), and on the first prompt after
    a `preCompact` - ahead of the prompt, as agent-core's `reinject` rule says, so the user's own words stay
    the last thing the model reads.

**Found on the way.**

1. Under **PowerShell 7** - the resident host's engine, where VS Code calls normally land -
   `Add-Type System.Web.Extensions` and the `JavaScriptSerializer` constructor succeed and EVERY
   `DeserializeObject` then throws (`System.Web.UI.WebResourceAttribute`). The first version picked it
   there and captured nothing; every 5.1 check was green. The lib now takes it on the Desktop edition only,
   after a probe parse, and the suite runs the dispatcher under both engines.
2. Two PowerShell traps in one smoke run: a local `$question` silently overwrote the `$Question`
   parameter (names are case-insensitive), and `return ,$list` into a caller's `@()` made the read-back
   one element - the list itself - so dedupe and numbering saw nothing. List functions now emit plainly.
3. The app wraps every prompt in `<browser_selection>`-style blocks before hooks see it, so a whole-prompt
   resume-word match has to strip them first.
4. PowerShell 7's `ConvertFrom-Json` turns every ISO-looking string into a `[DateTime]`: the block showed
   `02:45Z` for an answer given at 04:45Z (this machine is +02:00), and a typed answer `2027-01-15T10:00:00`
   was written back as `01/15/2027 10:00:00`. The lib parses with `-DateKind String` (7.5+; an older 7.x falls
   back) and the stamp takes a `[DateTime]` as it is (cases 10c, 14; a mutation turns both red).

**What this does not cover.** A compaction in the middle of a VS Code turn: the summary is model-written
and VS Code ignores a PreCompact hook's output; the capture's note asks the agent to keep the decisions
verbatim in any summary, and the next resume word brings the block back. Codwen's own harnesses implement
the same record in the product code (agent-core `decision_log`).

Evidence: `decision capture` suite (VS Code + Copilot shapes under 5.1, the dispatcher under 5.1 and 7,
the node hook, the registrar, the agent-core samples under both engines, a mutation that drops the write);
`recover hook` case Q; `resume hook` decision cases; `hookc infra` P1-P3 (post mode forwards the ask tools,
drops a read in C).

## Round 27 — a question left for the user in prose goes through the ask tool (owner decision D3, 2027-01-01)

**Symptom.** Agents ended turns on questions written in prose ("... sunt ale tale?") followed by
`Stare: BLOCAT - ...`, so the owner had to type a new prompt to answer, and a cut chat lost the question.
One VS Code chat ended SIX times in a row on the same prose question.

**Cause.** In VS Code, codai's Stop classifier returned `legit` for any BLOCKED status line with a reason
before any ask check ran. The Copilot app had no stop rule at all.

**Fix.** The rule lives in codai (`scripts/ops/vscode-hooks/lib/StopClassifier.psm1`: kind `question`,
`Get-ProseUserQuestion`, checked before the closing contract). Here, `app-stop.ps1` is the Copilot app's
`agentStop` entry in `codai-decisions.json` (`bin\install-app-hooks.ps1`). It reads the session's
`events.jsonl`, takes the last assistant message of the turn, asks the INSTALLED codai classifier
(`~\.copilot\hooks\lib\StopClassifier.psm1`; `CODAI_STOP_CLASSIFIER` overrides) for a question left in
its prose and, when there is one, answers `{"decision":"block","reason":...}`: ask it through `ask_user`,
then act on the answer in the same turn. Silent for a subagent's stop, for `stop_hook_active` (one forced
turn per natural stop), for a stopReason other than `end_turn`, when the turn's last ask round was
dismissed with nothing run after it, when the session's `session.tool_baseline` offers no `ask_user` (it
does in interactive and autopilot sessions alike, measured), and whenever the classifier is missing or
older than the rule.

**Found on the way.** `Get-Content -Tail 4000` under Windows PowerShell 5.1 took 26.5 s on a 15 MB
`events.jsonl` (the runtime allows 20); a raw read of the last 4 MB takes 129 ms, the whole hook 1.3 s.

Evidence: `app stop` suite (a stub classifier isolates the plumbing; a mutation that drops the classifier
call turns the block case silent; with the installed codai rule, the verbatim VS Code ending blocks).
