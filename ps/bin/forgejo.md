# forgejo.ps1 - talk to the Forgejo server on homepi

Small tool for the owner and for agents: version, whoami, list repositories, and a
**ticket-gated** repository delete. Live copy:

    %USERPROFILE%\.copilot\bin\forgejo.ps1

The source is mirrored at `E:\gh\agentq\ps\bin\forgejo.ps1` (the agentq install-map
source tree). It is not a key in `ps\install.ps1`'s `$map` yet: the install-wiring
suite requires every map key to be a git-TRACKED file, and the files above were
delivered without a commit. Add the two lines to `$map` in the same commit that
tracks them:

    'bin\forgejo.ps1' = 'bin\forgejo.ps1'
    'bin\forgejo.md'  = 'bin\forgejo.md'

Keep the live copy and the mirror byte-identical.

## API base (discovered 2027-01-01)

    http://homepi.taild1532d.ts.net:3000

What answered at discovery:

| probe | result |
|---|---|
| `http://homepi.taild1532d.ts.net:3000/api/v1/version` | **403**, body `{"message":"Only signed in user is allowed to call APIs."}` = the Forgejo API; this instance gates even `/version` behind sign-in, so every verb needs the token |
| `https://homepi.taild1532d.ts.net:3000/api/v1/version` | curl 35, schannel `SEC_E_INVALID_TOKEN` - port 3000 is plain HTTP, not TLS |
| `https://homepi.taild1532d.ts.net/api/v1/version` (443) | 404 |
| `http://homepi.taild1532d.ts.net/api/v1/version` (80) | 404 |
| TCP 2222 | OPEN (the SSH git transport, `ssh://git@homepi.taild1532d.ts.net:2222/`) |

The same base is the default of `E:\gh\vmui\scripts\forge-init.ps1`. Override per
call with `-BaseUrl <url>` or the `FORGEJO_URL` env var.

## Verbs

    forgejo.ps1 -Version                  GET /api/v1/version
    forgejo.ps1 -Whoami                   GET /api/v1/user
    forgejo.ps1 -List                     repositories of the token's owner
    forgejo.ps1 -DeleteRepo <owner/name>  DELETE /api/v1/repos/<owner>/<name>   (ticket required)
    forgejo.ps1 -SetToken                 store the API token, interactively (owner only)
    forgejo.ps1 -SelfTest                 parse-level checks; no network, no token

Exit codes: `0` ok - `1` no verb given / self-test failed - `2` no usable token -
`3` no command ticket - `4` bad `-DeleteRepo` spec or HTTP 404 - `5` the API
refused / curl failed.

## One-time setup (the OWNER runs these)

1. In the Forgejo web UI: **Settings -> Applications -> Generate New Token**, name it
   e.g. `agents-delete`, scopes **`write:repository`** and **`read:repository`**.
   (A token generated with `--scopes all` on the host, as vmui's
   `scripts/forge-init.ps1` does, also works.)
2. In your own console - not an agent terminal:

       pwsh -NoProfile -File "$env:USERPROFILE\.copilot\bin\forgejo.ps1" -SetToken

   Paste the token at the hidden prompt. It is stored DPAPI-protected (CurrentUser)
   at `%USERPROFILE%\.codai\forgejo.token`. Any process running as YOU (agents
   included) can then use it through this script; nothing else can read it.

Verify with `forgejo.ps1 -Whoami` (expect `whoami: dragos (id 1)`).

## The delete gate

`-DeleteRepo` consults `~\.copilot\hooks\lib\CommandTicket.ps1` - the same
`Test-CommandTicketCovers` the PreToolUse guard calls - against the delete command
text. Without a valid, unexpired ticket whose `-Match` regex covers it, the script
refuses with exit 3 and prints the exact owner command, e.g. for
`dragos/uvocash-w19`:

    pwsh -NoProfile -File "$env:USERPROFILE\.copilot\hooks\command-ticket.ps1" -Issue -Hours 1 -Reason 'delete the stale side repository dragos/uvocash-w19' -Match 'forgejo\.ps1.*-DeleteRepo dragos/uvocash-w19|DELETE .*/api/v1/repos/dragos/uvocash-w19'

The owner types `YES` on a real console (`command-ticket.ps1` refuses redirected
stdin, so an agent cannot mint one). While it is valid, the same delete succeeds and
the ticket is recorded in the audit line.

Every delete **attempt** (refused or performed) appends one line to
`%USERPROFILE%\.codai\coord\forgejo-deletes.jsonl`:

    {"ts":"...","repo":"dragos/uvocash-w19","ticket":null,"outcome":"refused-no-ticket"}

Outcomes: `refused-no-ticket`, `refused-no-token`, `deleted`, `http-404`,
`http-<status>`, `curl-error`. `ticket` is `{issued_at, expires_at, reason}` or null.

## Security notes

- The token never goes into argv / the process list: curl receives it through a
  `-K` config file in `%TEMP%`, which is deleted in a `finally` block.
- The token is never printed by any verb, and no verb echoes it in an error.
- `-SetToken` refuses when stdin is redirected or the session is non-interactive,
  so an agent terminal cannot create it; the store is created ONLY there.
- A missing store fails cleanly (exit 2, one line) naming the exact command to run.

## Env hooks (test isolation, also handy for one-offs)

- `FORGEJO_URL` - base URL, overridden by `-BaseUrl`.
- `FORGEJO_TOKEN_FILE` - token store path (default `%USERPROFILE%\.codai\forgejo.token`).
- `FORGEJO_DELETES_LOG` - audit log path (default `%USERPROFILE%\.codai\coord\forgejo-deletes.jsonl`).

`-SelfTest` uses these to prove the refusal paths in child processes without ever
reading the real token or touching the network.

## Typical session

    forgejo.ps1 -Version        # forgejo version: 14.x.y  (base http://homepi...:3000)
    forgejo.ps1 -Whoami         # whoami: dragos (id 1)
    forgejo.ps1 -List           # dragos/uvocash  (private) ...
    forgejo.ps1 -DeleteRepo dragos/uvocash-w19   # refuses until the owner issues the ticket

`-List` asks `/api/v1/user` for the login, then lists `/api/v1/users/<login>/repos`
(50 per page; a larger account needs paging).
