# OpenCode v2 wire fixtures

Captured from an isolated OpenCode **2.4.4** release process by
`app/tool/capture_v2_fixtures.py`, with HOME/XDG/cwd inside the task worktree.
These are server responses and native SSE frames, not hand-written schemas.

- `events.json`: unwrapped JSON data frames from `/api/event`, in arrival order.
- `all_messages`, `messages`, `older_messages`, `message_*`: native history and
  opaque cursors from a real `opencode/big-pickle` turn (`shell` → `pwd` → `pong`).
- `permissions`, `global_permissions`, `permission_created`: requests created
  via the session permission API. `model_permission` is the real permission
  requested by the model's `shell` call, including its source message/call ID;
  the same request appears in the captured SSE and belongs to the main session.
- `forms`, `global_forms`, `form_created`, `form_reply`, `conditional_form`:
  API-created forms, including typed values, options whose label differs from
  their value, hidden defaults, conditions, and an external URL.
- `failed_messages`, `interrupted_messages`: real unavailable-model and
  interrupted executions; corresponding events are in `events.json`.
- Remaining files: info, session/archive, active/idle, agent/model/provider
  catalogs, config discovery, queued/idempotently retried prompt responses.

The free model needs no credentials. No developer provider key or v1 config was
read. Native provider payloads and header/body/credential fields are removed;
runtime home and project paths are replaced with `/home/user` and
`/home/user/workspace`. Numeric timestamps and opaque server IDs/cursors remain
unchanged. Catalog snapshots are captured after plugin settlement.

Not every native type is forced by this turn (for example tool failure, retries
and compaction). Their mappings follow the checked-in component schemas; an
inventory test accounts for every alternative of `V2Event`, while reducer/API
tests replay the actual captured frames. Unknown native event types are ignored.
