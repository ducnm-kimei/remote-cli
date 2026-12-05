# rc-bridge

Python 3.8+; no pip packages. Run `python3 bridge/rc_bridge.py --version` or
`python3 bridge/rc_bridge.py --self-test` without credentials. Normal startup reads
the password from the first stdin line, binds only `127.0.0.1:4097`, and uses HTTP
Basic user `rc`. Use an SSH tunnel to access it remotely.

The Dart bootstrap uploads to `~/.local/share/remote-cli/bridge/rc_bridge.py`,
compares SHA-256 before any write, stores a separate password for each server in
secure storage, and passes it through SSH stdin. The Flutter bundle references
`../bridge/rc_bridge.py` directly: there is one canonical script. A Dart test
compares its bundled bytes with the server source.

State lives in `~/.local/state/remote-cli/`: private rotating `bridge.log`, a
private SQLite database for session metadata, message overlays and durable prompt
IDs, and temporary private MCP sockets/configuration. Logs contain lifecycle/error
codes only. Prompt text, CLI stdout/stderr and auth output never enter logs.

## Connection-screen login (task 029)

The SSH-only `--auth-action status|login|save --auth-backend claude|antigravity
--auth-binary /absolute/path` helpers do not expose an HTTP credential endpoint.
`save` accepts a key through stdin only. Files are atomically replaced with mode
600 under `~/.config/remote-cli/credentials/<backend>.json` (directory 700).
Neither command lines nor responses contain keys. The app retains input only in
memory and clears its fields after submission; PTY output is never logged.

Claude account login uses `claude auth login` in a no-echo SSH PTY with
`BROWSER=false`, followed by `claude auth status --json`. `setup-token` is not
used: it prints a long-lived token without saving the normal CLI login.
Reference: https://code.claude.com/docs/en/cli-reference

Antigravity uses the first-run interactive `agy` session. Because its documented
CLI has no machine-readable auth-status command, the helper reopens it without a
prompt and only accepts an explicit authenticated identity banner. An unknown
renderer remains unverified and offers retry/API key. This check never submits a
model prompt. Reference: https://antigravity.google/docs/cli/reference/

Antigravity API key login writes `GEMINI_API_KEY` into the private credential file
and merges `modelProvider: "gemini"` into the native
`~/.gemini/antigravity-cli/settings.json`, preserving other settings. Switching
to account login clears that provider override and the saved API key. The future
Antigravity adapter must use `BackendCredentials.environment("antigravity")`;
the existing Claude adapter already loads `ANTHROPIC_API_KEY` this way and
restarts idle children after credentials change. Configured API keys are not
validated using a billable model call.

The connection screen detects trusted HTTPS OAuth URLs across SSH packets,
strips terminal control sequences, masks token/code-shaped strings, sends pasted
codes with a carriage return, and checks server status before showing success.
On iOS it opens the system browser (Safari with the default iOS browser setting)
using public Foundation/UIKit APIs on the main thread, without a new dependency.
Skipping lasts until SSH reconnect; server CLI settings offer login again.
OpenCode retains its existing provider OAuth/API-key onboarding; no second
`opencode auth` PTY flow is added.

The task environment did not have `claude` or `agy` in either PATH or the login
shell PATH. Command selection was checked against the official references above;
OAuth with real accounts must still be smoke-tested on a server with those CLIs.

Run `python3 -m unittest discover bridge/tests`. Real integration is opt-in:

```sh
RC_BRIDGE_SMOKE=1 python3 -m unittest discover bridge/tests -p test_smoke.py -v
```

`bridge/tests/capture_real.py` made two short haiku turns with Claude Code
2.1.337 on 2026-12-05: `pong`, then Read of a tiny `sample.txt`. The fixtures retain
the actual emitted stream-json and user/assistant records, serialized as a jsonl
transcript compatible with Claude project history. Persistence was disabled to
keep the capture workspace isolated. Home/project paths are replaced with
`/home/user` and `/home/user/project`; account fields, signatures and plugin/skill
inventories are removed. Fragmented tool-input JSON is joined and sanitized before
being stored in its first input delta (later fragments become empty strings).
No credentials are stored. Re-running capture spends two model turns.

The fake CLI exercises real subprocess stdin/stdout, signals and the stdio MCP
helper, without using quota. Native transcripts are indexed from bounded head/tail
reads and history pages read backwards. External terminal activity appears when
sessions/history are refreshed; SSE describes turns managed by this daemon. There
is no SSE replay buffer: after reconnect the client reloads sessions, permissions
and visible history.
