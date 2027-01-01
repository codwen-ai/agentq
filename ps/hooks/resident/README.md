# resident hook host

The resident hook host removes the per-call `powershell.exe` spawn from the preToolUse path: instead of
VS Code starting a fresh interpreter for every tool call, `hookc.exe` (the client the harness runs)
connects to a named pipe served by `resident-server.ps1` (the host), which runs the guard **in its own
process** and answers over the pipe. Measured 2026-11-25 in the acceptance rig: 1535 ms classic vs
433 ms resident, 3.55x, installed form ~520 ms.

| file                      | role                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `resident-server.ps1`     | the host: owns `\\.\pipe\codai-hookc`, runs the guard text in-process, replies with the binary frame the C client expects.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `hookc.exe`               | the client the harness invokes (built from `hookc4.c`). Connects to the pipe; on ANY failure it falls back to `powershell.exe -File hook-pre.ps1`, i.e. exactly what ran before this existed.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| `hookc4.c`                | the client source.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `build-client.ps1`        | builds the client from `hookc4.c` (needs a C compiler, e.g. mingw `gcc`). `-Check` byte-compares against the client **on disk** (installed `hookc.exe` first) and refuses loudly when there is none.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `ensure-client.ps1`       | rebuilds `hookc.exe` and `hookc-post.exe` from `hookc4.c` when the source they were built from (`hookc.src-sha256`) differs; `install.ps1` runs it after every copy. A running client is moved aside and removed once nothing runs it. Without gcc it prints a WARNING and touches nothing. Suite: `hookc infra` (G0-G5).                                                                                                                                                                                                                                                                                                                                                                                           |
| `verify-resident.ps1`     | the acceptance check: corpus parity between the classic and resident paths, deny-is-deny, the installed bare-argv form, the rude-client recovery, the deadline. Run after ANY change to the server or the client. It owns the production pipe name while it runs (it stops every resident server, holds `verify.lock` beside the installed copy so the keeper stays out) and restarts the live servers through the installed `resident-ensure.ps1 -Restart` when it ends. It stops only script hosts (`-File`), never a shell that merely mentions the pipe. Its captures go to `%TEMP%\verify-resident-<pid>`, created once the measurement starts and removed when every case passed (`-KeepScratch` keeps them). |
| `resident-ensure.ps1`     | start the host if it is not at full strength (silent), or `-Restart` replace a running one. Called by `install.ps1` after a code change, by the `axiom-daemon` scheduled task every 10 minutes (through `axiom-daemon-ensure.ps1`) and, where the owner wired it, by `session-start.ps1`. Full strength = every role's pipe holds `count x HOOKC_POOL` instances; servers are launched through WMI so they belong to no client's job (see below).                                                                                                                                                                                                                                                                   |
| `axiom-daemon-ensure.ps1` | keeps the AXIOM gate daemon (`axiom serve --hook`) answering for `hook-pre.ps1`; run by the `axiom-daemon` scheduled task. Exit 0 = it answers; 3 = AXIOM CLI not installed (or a link to a gone target), 4 = no node, 5 = started but not answering. The reason goes to `daemon-ensure.err` beside `daemon.json` and is removed on the next success. It runs itself and the daemon at AboveNormal priority (see below), never restarts one that answers health, asks a live one twice before stopping it, and runs `resident-ensure.ps1` first. Suite: `tests/test-axiom-daemon-ensure.ps1`.                                                                                                                       |

## Why it is in the repository now

Until 2026-11-26 these files existed **only** in `~\.copilot\hooks\resident\` — outside version control
and outside `install.ps1`'s map. That is how a defect survived: `hook-pre.ps1` computed `startMs` from
`GetCurrentProcess().StartTime`, but on this path that is the **host's uptime**, not the call's start,
so `agentq slo` summed the server's uptime into `hook cost` and printed **318 162 h/day**.

Two consequences are baked into the code and the comments:

1. **A host must pass the request's receipt time.** `resident-server.ps1` sets `CODAI_HOOK_RESIDENT=1`
   once, and `CODAI_HOOK_REQUEST_MS=<epoch ms>` around each request; `hook-pre.ps1` turns that into
   `startMs`. Hosted **without** a number the field is written `null` — the header's contract is
   _"without a number the field is null, not a lie"_ — never the host's uptime.
2. **The host reads the guard text ONCE at startup.** Editing `hook-pre.ps1` (or the server) changes
   nothing until the host is replaced. `install.ps1` now restarts it via `resident-ensure.ps1 -Restart`;
   do the same by hand after editing either file.

`agentq slo` also flags (never clamps) a `hook cost` line whose `startMs` exceeds 1 h, naming this
directory, so the defect cannot be silently mis-read again.

## Who owns the servers' lifetime

A server started with `Start-Process` is a child of whoever ran the launcher, so it sits in that program's
job object. The Copilot app's job is `KILL_ON_JOB_CLOSE` with no breakaway (measured 2027-01-01), so the
app restarting, or the editor that ran `session-start.ps1` going away, took the fleet's hook servers with it.
2026-12-29/30: all three servers vanished inside one hour with nothing in their logs. For two days every
postToolUse then paid the classic ~900 ms fallback, and every preToolUse queued behind the single server a
session start had brought back (pre p50 792 ms, call p50 1.2 s). Three changes close that:

1. `resident-ensure.ps1` launches through `Win32_Process.Create`, so the parent is WMI and the server is in
   no client's job (`Start-Process` stays the fallback).
2. Its fast path counts pipe **instances**, not names: one live pre server keeps the name listed while the
   second is dead.
3. The `axiom-daemon` scheduled task (logon + every 10 minutes, outside every client) runs it, so a lost
   server is back within ten minutes instead of at the next install.

Synthetic check of the full set (2027-01-01, idle box): pre p50 141 ms sequential and 157 ms with four
concurrent callers, post p50 85 ms, against 526 / 399 ms for the classic fallback.

## Priority

The hook servers and the AXIOM gate daemon run at **AboveNormal**. Both answer every agent's tool calls, one
request at a time, on a machine that ran at 100 % CPU in 12 of 16 active hours on 2026-12-31. At Normal they wait
for the CPU behind build and test pools, and the wait shows up as a tail, not a median. A sandbox daemon under
40 Normal busy loops on 32 cores had p90 100-594 ms and max 1 213 ms at Normal, against p90 7-14 ms and max 22 ms
at AboveNormal (p50 ~5 ms both). Their own work is a few ms (the daemon: ~3.4 ms of CPU per request), so nothing
else loses measurably. `resident-server.ps1` raises itself; `axiom-daemon-ensure.ps1` raises the daemon on every
run. Restarting a slow daemon does not help, because it is the CPU it waits for, not its state: 18 000 requests
kept a flat p50 of ~6 ms, and five restarts did not lower the timeout share that followed.

The keeper raises itself too. The task started it at priority 7 (BelowNormal) until 2027-01-01 (now 5, Normal,
with the owner's approval), and a BelowNormal process on a saturated host runs only on the scheduler's
anti-starvation boost, so its 3 s health probe timed out on a daemon that was answering hook clients in 18-45 ms, and
it replaced that daemon (2027-01-01 04:53:38Z). A live process that
misses the first probe is also asked a second time, for 10 s, before it is stopped.

## Installing / building

`install.ps1` copies the text files above (the map under `hooks\resident\`). `hookc.exe` is a compiled
artifact and is **not** in the map: build it once per machine with `build-client.ps1` (or copy an
existing one), then `resident-ensure.ps1` will start the host on its next run (install, the `axiom-daemon`
task, or a session start that calls it).
