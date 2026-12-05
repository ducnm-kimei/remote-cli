# Antigravity fixture provenance (2026-12-05)

The survey installed real agy **1.5.25 darwin_arm64** into a temporary HOME inside
the task worktree. It did not authenticate an account or spend a model turn.

- `antigravity_acp_init.json`: actual ACP initialize response from that binary,
  reduced to fields the adapter uses and public auth method names. Removed
  duplicated snake_case capability aliases and optional capability metadata.
- `antigravity_auth_required.json`: actual response from `session/list` and
  `session/load` without cached login. No OAuth URL, nonce or credentials retained.
- `antigravity_stream.jsonl` and `antigravity_json.json`: synthetic responses
  following the documented 1.5.25 envelope, incremental ACTIVE/DONE text, and
  `run_command` tool example at
  <https://antigravity.google/docs/cli/headless.md>. Text shortened to `pong`,
  usage counters simplified. These are **not authenticated runtime captures**.
- `antigravity_history.jsonl`: synthetic standard ACP replay for text and tool
  history, as advertised by the real initialize response's `loadSession: true`.
  Based on <https://agentclientprotocol.com/protocol/session-setup> and
  <https://antigravity.google/docs/cli/acp.md>. Authenticated native replay has
  not been captured in this worktree.

Fixtures use public example UUIDs, `/home/user/project`, harmless relative file
names, and no personal paths, account identifiers, signatures or credentials.
