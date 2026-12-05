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
