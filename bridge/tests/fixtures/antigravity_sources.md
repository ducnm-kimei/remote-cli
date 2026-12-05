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
- `antigravity_permission.json`: synthetic ACP `session/request_permission`, with
  deliberately opaque option IDs in a different order from the UI decisions.
  Based on <https://agentclientprotocol.com/protocol/tool-calls> and
  <https://antigravity.google/docs/ide/extensions/acp.md>. Fake live ACP turns use
  this fixture and standard `session/prompt`, update and cancel envelopes.
  These are not captures of authenticated model turns.

Review follow-up rechecked the actual 1.5.25 binary without login:
`agy --settings '{"agentMode":"","toolPermission":"request-review"}' acp`
initializes successfully. Putting `--settings` after `acp` is rejected, and an
invalid `toolPermission` type is rejected before ACP initialization. No model
turn, permission action or account data was captured in this follow-up.

Fixtures use public example UUIDs, `/home/user/project`, harmless relative file
names, and no personal paths, account identifiers, signatures or credentials.
