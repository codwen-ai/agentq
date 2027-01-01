# ADR 0042: the decision log - an answered ask-the-user round is recorded before the agent sees it, and comes back on resume

Status: accepted (owner, 2027-01-01: "vreau sa se salveze/memoreze imediat deciziile si apoi sa continue sa lucreze",
in VS Code Insiders, the Copilot app and the Codwen apps; the owner chose the parallel rollout). Extends the
crash-recovery hook of 2026-12-31 (hooks README round 25). The Codwen product harnesses implement the same record
(agent-core `decision_log`); this ADR covers the machine hooks agentq installs.

## Context

- **An agent asks a decision and acts on it at once; nothing writes the answer down.** When the chat is cut right
  after the answer, a "continua" resumes without it. Owner report, 2027-01-01.
- **Measured the same day:**
  - VS Code's transcript logs an askQuestions call with its arguments and `tool.execution_complete {success:true}`,
    never the answers. The recovery hook (round 25) therefore rebuilt a lost turn with the questions and no decisions.
  - The chat store keeps the answers only in the `questionCarousel` part of its kind:0 snapshot, a 64 MB line no hook
    can parse within its budget.
  - The postToolUse payload carries them: VS Code `tool_response` = `{"answers":{"<header>":{"selected":[..],
    "freeText":..,"skipped":..}}}` plus appended `<PreToolUse-context>` blocks; Copilot CLI / app `toolResult` =
    `User selected: X` / `User responded: X` with the raw answer in `toolTelemetry`.
  - `hookc-post.exe` dropped every ask tool in C, so no script ever saw one.
  - The Copilot app runs the Copilot CLI runtime with its own `COPILOT_HOME`; it never reads `~/.copilot/hooks` and
    loads `<COPILOT_HOME>\hooks\*.json` at session start. A probe session: sessionStart `additionalContext`,
    userPromptTransformed `modifiedTransformedPrompt` and postToolUse `additionalContext` reach the model;
    userPromptSubmitted output is dropped; preCompact is notification-only.
  - Process start on this machine under load: powershell.exe 0.8-2.2 s, pwsh 2-5 s, node ~0.1 s.

## Decision

1. **Record at postToolUse, before the model sees the answer.** `hooks/capture-decisions.ps1` writes one record per
   answered round to `~/.codai/decisions/<session>.jsonl`, written through to disk, numbered D1, D2, ... per chat,
   deduplicated by tool call; a cancelled or fully skipped round records nothing. It re-renders `<session>.md`, the
   block every resume path injects. Record and block are agent-core's `decision_log` (codai
   `packages/agent-core/spec/agent-core.json`), the one the Codwen harnesses write: the same record plus harness,
   session, cwd and tool, and the block byte for byte (newest 20 records, 6000 characters, older ones named; the
   spec's samples are a case of the suite). Store, parser and renderer live in `hooks/lib/Decisions.ps1`. The store
   is outside `~/.codai/coord` on purpose: coord is mirrored to the hub, the owner's answers stay on the machine.
2. **VS Code and the standalone CLI capture through the existing dispatcher.** `capture-decisions.ps1` is the first
   child of `hook-post.ps1`; `hookc4.c` forwards the ask tools. No new registration: `codai-hooks.json` stays
   hand-managed.
3. **They come back where the harness allows it.**
   - VS Code, a lost turn: `user-prompt-recover.ps1` prints the answers under each askQuestions step.
   - VS Code, a resume word: `user-prompt-resume.ps1` injects this chat's block before its plan and note, keyed by
     `session_id` only (the sibling-chat rule of 2026-12-17), with or without a workspace memory root.
   - The Copilot app: `hooks/decisions-hook.mjs` (node: it sits on every prompt) gives the block back on sessionStart,
     on a resume word (the app wraps prompts in `<tag>` blocks first) and on the first prompt after a preCompact,
     ahead of the prompt (agent-core's `reinject` rule).
4. **The app gets its own registration file, written by a registrar, never by the install.**
   `bin/install-app-hooks.ps1` writes exactly `<COPILOT_HOME>\hooks\codai-decisions.json`: postToolUse (matcher
   `ask_user|...`) -> capture, plus the node entries. No preToolUse entry, because the runtime turns a preToolUse hook
   error into a deny and every event used here fails open. It refuses `~/.copilot`, since VS Code and the CLI read
   every `*.json` there and would capture twice. `ps/install.ps1` only keeps an EXISTING registration current
   (`-IfRegistered`).

## Consequences

- A decision survives a crash, a restart, a lost turn and a "continua" in both harnesses, and is readable by the
  owner in `~/.codai/decisions/<session>.md`.
- A compaction in the middle of a VS Code turn is not covered deterministically: the summary is model-written and
  VS Code ignores a PreCompact hook's output. The capture note asks the agent to keep decisions verbatim in summaries,
  and the next resume word brings the block back.
- A new app install (a new `CopilotCodingHome\<id>`) needs the registrar run once more.
- `hook-post.ps1` now runs one more child. Its cost for a non-ask payload is a single regex test, before the library
  is loaded.

## Alternatives rejected

- **Put it in AXIOM.** AXIOM is a write gate. Its fast path drops non-write tools, it registers no prompt or session
  hooks in any harness, and its `decisions.jsonl` is a redacted, attested log of gate verdicts. Plaintext user answers
  do not belong there.
- **Read the answers from the chat store at recovery time.** They live only in the 64 MB kind:0 snapshot line.
- **A PowerShell hook on the app's userPromptTransformed.** It would add 0.8-2.2 s to every prompt; node adds ~0.1 s.
- **Ask agents in the instructions to write decisions down.** That is advisory. The owner's report is exactly that
  they do not.
