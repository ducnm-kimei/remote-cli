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

### Managed release identity and deferred upgrades (task 170)

Release 1.5.5 includes the OpenCode bridge-owned permission automation and archive
fixes previously shipped with unchanged version 1.5.4. Older app bootstrap skipped
all equal-version managed daemons, leaving some installations without those fixes.
Bootstrap now checks equal versions through the existing locked guarded helper.
Python's standard-library SHA-256 compares bundled UTF-8 bytes with the startup
`scriptSha256` from authenticated `/info?auth=false&bootstrap=managed`. Never use
the compatibility SHA returned by the bare `auth=false` query: that can describe
the adjacent disposable `rc_bridge.py` rather than the serving managed process.

Same version and same runtime SHA does not prepare, write or restart. Different
SHA still requires an exact rollback, verified listener and `/upgrade/prepare`;
active turns and pending approvals defer the upgrade. Missing/unknown runtime SHA
requires investigation before manual upgrade, without replacing code or guessing
a rollback. An older bundle never downgrades a newer daemon. Health checks and
rollback remain mandatory after replacement.

Until capability discovery succeeds, Auto access stays manual and the app shows
the upgrade/deferred reason; device choices remain unconfirmed rather than being
reported as saved on the bridge. On refresh/reconnection the app rediscovers
capabilities, reads the exact session's flags and sends only unconfirmed explicit
choices. There is no device auto-reply fallback or automatic opt-in for new lanes.

The same skipped upgrade can retain pre-task-166 archive code. This explains a
possible deployment gap, not a verified cause of a newly reported Claude close
failure. Diagnose that report with the backend/session ID, action (ordinary close
or force close), exact HTTP status/error code and per-child `errors`/`warnings`,
plus authenticated managed runtime version/SHA and capability metadata. Do not
collect credentials or conversation contents, or close live sessions to probe.

## macOS startup and keychain (task 065)

The app starts macOS bridges in the logged-in user's Aqua session through
`launchctl bootstrap gui/$(id -u)` and the atomically written, mode-0600
`~/Library/LaunchAgents/dev.remotecli.bridge.plist`. HOME and PATH come from the
SSH login shell. Linux keeps the existing `nohup` startup. An old macOS `nohup`
bridge migrates on the next connection, using the existing command/executable
validation and `--stop-listener` before unloading/replacing the LaunchAgent.
Restart preserves the existing durable prompt/history recovery behavior; an
in-flight turn is interrupted and is not automatically submitted a second time.

The bridge's own Basic password travels from SSH stdin through a one-shot Unix
socket in a private directory, then back to the daemon's stdin. Socket paths and
HOME/PATH are the only handoff data written to the plist; no password or GitHub
token is placed in argv, plist, logs, app configuration or environment variables.
`RunAtLoad` and `KeepAlive.SuccessfulExit=false` allow a crash retry, but a launcher
without a live handoff exits successfully. This bounds restart attempts even if
the port is busy. A reboot/logout requires a new app connection to provide the
in-memory password; the LaunchAgent cannot start unattended without it.

At daemon startup, `/info` records `session` from `launchctl managername` and
`keychain` only when the session is Aqua and
`security show-keychain-info ~/Library/Keychains/login.keychain-db` succeeds.
Only the exit status is inspected; no keychain items are read. Non-macOS hosts
report their platform and `keychain:true` (the macOS restriction is inapplicable).
These are startup diagnostics, not a guarantee that a token remains valid.

If the GUI domain is unavailable (for example, nobody has logged into macOS),
startup falls back to `nohup`. The server/lane list and Claude/Antigravity chat
show a Vietnamese warning when `keychain:false`, with a restart button. Log in
to macOS on that machine, then restart from the app. Locked/unavailable keychains
are also reported conservatively; the app never unlocks a keychain or copies a
GitHub token. Old servers without the field show no warning.

After merging, verify on the real Mac from a Claude session opened in the app:
`launchctl managername` must print `Aqua`, `gh auth status` must succeed, and
`scripts/oc-task.sh` must pass its Git authentication preflight and `git fetch`.
This real GUI/keychain check is separate from mocked automated tests.

State lives in `~/.local/state/remote-cli/`: private rotating `bridge.log`, a
private SQLite database for session metadata, message overlays and durable prompt
IDs, and temporary private MCP sockets/configuration. Logs contain lifecycle/error
codes only. Prompt text, CLI stdout/stderr and auth output never enter logs.

On POSIX, `SIGUSR1` dumps every thread's Python stack to the same `bridge.log`
without stopping the process. When a request or a background pass stops making
progress, find the bridge PID (for example `lsof -nP -iTCP:4097 -sTCP:LISTEN`)
and run `kill -USR1 <pid>`, then inspect the newest traceback in
`~/.local/state/remote-cli/bridge.log`. The dump contains code locations and
thread names only; no prompt, password or environment value is written.

## Transport and slow request diagnostics (task 153)

Each app server uses two authenticated, host-key-pinned SSH connections. Events,
permissions, questions, prompt submission and interrupt use the urgent connection;
history, session lists, attachments and other work use the bulk connection. Bulk
opens after the app is ready and falls back to urgent while unavailable. Each
connection independently races a replacement after 30 seconds without inbound
bytes or a ping reply, retaining the existing socket for another 30 seconds.
Network changes and socket closure start that race immediately. HTTP deadlines
never disconnect SSH. The app shows “mạng chậm” after 10 seconds of silence and
keeps a bounded, content-free reconnect history in server settings.

For slow (at least 1 second) or failed HTTP requests, `http.request` retains
`duration_ms` and adds `receive_ms`, `process_ms`, `write_ms`, `request_bytes`
and `response_bytes`. Receive time includes request line, headers and body;
processing includes routing, backend work and JSON encoding; write time includes
headers, body write and flush to the socket. Request bytes include HTTP headers;
response bytes count the JSON body accepted by the writer. These are bridge-side
measurements, so write completion does not measure delivery to the phone. Routes
use literal templates such as `/sessions/:id/messages`; IDs, query strings,
credentials and content are excluded. SSE is excluded from slow request logs.

## Idle bridge resource budgets (task 163)

### Process probes and relationship traversal (task 169)

Builds before commit `80448f4` poll completed sessions unconditionally every two
seconds. **Upgrade those bridges**: restarting an old build does not fix that
polling loop. Current builds poll at most once per minute while idle (five seconds
with a managed busy turn), and skip process discovery when no sessions are watched.
For meaningful idle measurements, first view several sessions so `completion_watch`
is populated; an empty watch set immediately after restart is not equivalent.

Relationship checks use stored/native metadata and the tick's existing process
and signal observations, rather than calling the full `session()`/`inspect_session()`
path for every child. Lease/launch checks share that process snapshot as well.
The transcriptless-child fallback can rescan metadata, but does not run process,
environment or open-file discovery, nor mark old process signals as fresh.
Supersede retains its fail-closed requirement for process signals newer than 15s.
It reuses unchanged stored JSON by database generation and row fingerprint, decodes
changed rows outside `Bridge.lock`, and performs relation-ledger reads/writes outside
that lock. No rcc status sockets are queried without registered rcc terminals.

Cached lease/launch birth-time mismatches are treated as unknown, not evidence that
the lease ended: a PID may have been reused after the snapshot and before the new
lease was recorded. Old/unavailable signal snapshots also cannot disprove a lease;
PID existence checks conservatively retain live/unobservable owners without a new
`ps` per node. A direct uncached lstart retains the original PID-reuse semantics.
Newer completion metadata clears absent transient wait/error/todo fields while
pending requests and live runtimes still block closure. Codex relation checks use
native `thread/read` metadata (`includeTurns=false`) outside `Bridge.lock`: local
cache absence is not native 404, and a cached archive cannot hide native activity.
Missing native archive evidence stays unknown. Antigravity uses its existing native
metadata/status snapshots; a local miss stays unknown. See
`tests/task_169_review_report.md` for the targeted review regressions and results.

All process-snapshot callers share a five-second TTL and coalesce simultaneous
collectors. Unrelated commands are not shell-parsed. Cached snapshots still drop
departed PIDs using existence checks. Open-file/cwd probes are limited to selected
PIDs and cached by PID, process birth time and access mode for five seconds.

An SSE listener alone no longer prevents watcher backoff: unchanged full ticks
space out to 10–30 seconds, and idle supersede ticks to at least 60 seconds.
Lightweight directory/file fingerprint checks and Claude registry checks continue
between full ticks so filesystem changes wake processing promptly. Every full tick
logs `bridge.live_watch duration_ms=... delay_seconds=...` for percentile measurement.
A reaper round longer than one second logs one `bridge.reap` line with total time
and `watchdog_ms`, `completion_ms`, `automation_ms`, `runtimes_ms`, `relations_ms`,
`stop_ms` and `codex_archive_ms`; it contains no session IDs, paths or chat content.
It is also logged when the round holds `Bridge.lock` for more than 200 ms, with
`lock_held_ms`, `lock_wait_ms`, `lock_max_ms` and `<step>_lock_ms`.

`GET /permissions` never takes `Bridge.lock`; `GET /info` waits at most 200 ms for
it and otherwise answers its last value with `stale: true`.

`/info` advertises `sessionTreeSync`. `POST /session-links/tree` then accepts
`{etag, version, sessions: [changed rows], remove: [keys]}`; `final: false` stores a
partial upload. The response carries `etag` and `version`, `unchanged: true` when
the edges still match `version`, or `reset: true` when the app must resend all rows.
Since 1.5.10 an invalid row (or remove key) is skipped and logged as
`sessions.tree_row_skipped reason=…` instead of rejecting the whole upload; only a
malformed body shape (non-list `sessions`/`remove`, bad `etag`, >1024 rows) is 400.A request with only `sessions` keeps the previous behaviour.

Controlled, content-free fixture measurements can be reproduced inside this checkout:

```sh
TMPDIR="$PWD/bridge" python3 bridge/tests/idle_probe_benchmark.py --sessions 20
TMPDIR="$PWD/bridge" python3 bridge/tests/idle_probe_benchmark.py --sessions 20 --idle-seconds 300
TMPDIR="$PWD/bridge" python3 -m unittest discover -s bridge/tests -p 'test_idle_process_budget.py'
```

The idle fixture subscribes a synthetic listener, watches stored sessions, runs real
background timers, counts collector subprocesses and signals only its own process
for stack dumps. Host CLI environment/open-file/worker discovery is disabled. This
is a controlled regression measurement, **not** real-app Mac/Linux acceptance.
See `tests/task_169_report.md` for measured results and pending real-host criteria.

Session detail reads reuse a two-second snapshot. Session events invalidate that
snapshot. `GET /sessions/:id?refresh=1` requests a fresh process inspection. Send
and control operations continue to verify process ownership before acting.

The archive scanner works through small background batches and resumes at the
next candidate when a batch reaches its time budget. The worker publisher watches
up to 20 parents, expires inactive watches after ten minutes, and keeps parents
with hidden workers in the watched set. The file watcher increases its interval
from 1.5 seconds to as much as 30 seconds when idle.
HTTP has a limit of 32 concurrent connections and SSE a limit of 12 streams.
An idle SSE stream recycles after 15 minutes without an event.

`RC_CLI_STUCK_SECONDS` sets the watchdog timeout in seconds and defaults to 1,800.
The watchdog stops stalled bridge-managed turns and checks persisted process
identity before stopping a child orphaned by an earlier bridge process. Turns
with a pending tool approval are skipped.

`/info` reports OpenCode as `opencode: {installed, running, state}`. The bridge
checks `opencode --version` and the health endpoints at `RC_OPENCODE_URL`
(default `http://127.0.0.1:4096`) at most once per five minutes. Missing or
unreadable versions are `null` and yield `unknown`; otherwise the state is
`current` or `stale`. For authenticated v2, the bridge can read the app-managed
password file at `~/.local/state/remote-cli/opencode.password`. The bridge
reports the difference without restarting OpenCode.

`/info` returns aggregate counts in `diagnostics.resources`, including current
thread count, process CPU seconds, the latest archive and worker pass durations,
watched parent count, and watchdog stops. These metrics exclude session IDs,
paths, prompt text, and credentials.

Isolated macOS measurements with 1,200 synthetic sessions used the same local
HTTP workload before and after the change. Bridge and client ran in the same
benchmark process. The active-turn runs used a fixture CLI with no model calls.

| Scenario | CPU | Session detail p95 | `/info` p95 | Process snapshots |
| --- | ---: | ---: | ---: | ---: |
| Before, 30 seconds | 30.55% | 205.46 ms | 6.32 ms | 85 |
| After, 30 seconds | 0.95% | 4.38 ms | 2.68 ms | 0 |
| After, idle for five minutes | 0.97% | 4.75 ms | 4.19 ms | 5 |
| After, one active turn, 20 seconds | 2.59% | 4.22 ms | 1.15 ms | 3 |
| After, four active turns, 20 seconds | 3.02% | 9.28 ms | 8.65 ms | 3 |

The cold list of 10,000 synthetic sessions took 705 ms. In the 1,200-session
comparison, the refresh request fell from 1,159 ms to 235 ms. The measured
background archive slice took 77 ms. The five-minute sample stayed between
12 and 14 threads. Production deployments can differ with
account count, transcript layout, and CLI process activity.

## Background attach policy (task 134)

A background session (`claude --bg`) gets a detached `rcc claude attach` only
when the workflow needs typed input. The bridge reads an optional, mode-0600
`~/.config/remote-cli/attach.json`:

```json
{
  "policy": "leaders",
  "leaderDirectoryPattern": "(?i)-s\\d+$",
  "taskDirectoryPattern": "(?i)-s\\d+-[^/]+$"
}
```

`policy` is `leaders` (default), `all`, or `none`. Patterns are matched against
the basename of the session directory. With `leaders`, directories such as
`wcrm-cook2-S25` are attached while task directories such as
`wcrm-cook2-S25-07` are not; unmatched directories are treated as leaders. An
invalid file or regex falls back to the defaults and logs one line. The app can
still ask to attach one specific session with `POST /sessions/{id}/attach`
(capability `bgAttach`) and stop it with `DELETE /sessions/{id}/attach` or
`POST /sessions/{id}/detach`; detach only stops the bridge-owned attach, never
the session or its daemon.

## Bypass permissions (task 191)

One bridge-wide switch, OFF by default, that runs every session the app opens or
takes over, and their child sessions, without permission prompts.

```http
GET  /info                 -> {"bypassPermissions": false, ...}
POST /bypass-permissions   {"enabled": true} -> {"enabled": true}
```

It is stored in `bypass-permissions.json` (mode 0600) in the state directory; a
missing or damaged file means OFF.

**While ON, nothing asks for consent.** Merge, delete and network commands run
directly, the app's allow/ask rules and Auto access/Auto merge are ignored, Codex
has no sandbox, and *every* OpenCode session on that server is auto-approved,
including ones opened in a terminal. Only questions from the agent still wait.

- Claude runs with `--permission-mode bypassPermissions` (not as root without
  `IS_SANDBOX`, where the bridge allows each request instead), Antigravity with
  `--dangerously-skip-permissions`, Codex with `approvalPolicy=never` and
  `danger-full-access` (restricted as before when managed requirements forbid
  either; requests are still accepted), and OpenCode requests get `once`.
- Idle processes and Codex threads are closed on a change. A running turn is not
  interrupted; the new mode applies from the next turn.
- Child sessions get their CLI's flag through the `link-bin` wrappers. A child
  started by absolute path skips the wrapper and gets no flag, as does a command
  with no parent session, a management subcommand, `codex review`, or a command
  that already names its own permission or sandbox mode.

## Per-session permission automation (task 152)

The bridge owns automatic approvals so a closed app, background gap or failing
notification cannot leave a request waiting. Every backend advertises capability
`permissionAutomation`. Two switches are stored per session in the private
SQLite database with three states each: on, off and unset.

```http
GET  /sessions/{id}/automation
POST /sessions/{id}/automation
{"autoAccess": true, "autoMerge": null}
```

`POST` accepts either or both flags; `null` clears that switch back to unset. The
response is the effective state, with `autoAccessSource`/`autoMergeSource` set
to `session`, `parent` or `default` and `parentSessionId` from the durable
`session_links` forest. A switch follows the nearest ancestor that set it until
the user sets that switch here; unsetting a child switch resumes following the
parent. Relations recorded after a pending request was created are rechecked.

The decision table is:

| Auto access | Auto merge | Ordinary request | Merge request |
|---|---|---|---|
| off | off | ask | ask |
| on | off | allow | ask |
| off | on | ask | allow only when the request is merge-only |
| on | on | allow | allow |

Auto access allows every non-merge request, including dynamic/eval commands,
credential-looking commands and shell the bridge cannot classify. Questions
(AskUserQuestion) and explicit CLI deny rules still ask. Merge detection matches
`app/lib/features/chat/permission_automation_policy.dart` (`git merge`,
`gh pr merge`, `scripts/ship.sh`, merge tool names, nested `$(...)` and shell
heredocs); plain text containing "merge" is not a merge. Both implementations
run `bridge/tests/fixtures/permission_automation_cases.json`.

An allowed request returns immediately as a one-time permission, never enters
`/permissions` and never emits `permission.requested`. Turning a switch on
re-evaluates pending requests for that session and its inheriting descendants;
the app removes the card and notification on the resulting
`permission.resolved`. Logs contain counts only, never commands or arguments.

## Session tree (task 140)

Claude transcripts can contain a `derived-from` record. The bridge reads it from
the existing 16 KiB head/tail metadata window (never a full-file scan) and keeps
the result keyed by the file signature; `METADATA_VERSION` invalidates older
caches. A `launch`/`subprocess` entry whose `started` id equals this session is
its opener. A `fork`/`compact` entry records a continuation; the generational
chain is one tree node, so children of an old id are displayed under the newest
generation. Openers are resolved to exactly one account; missing or ambiguous
ids are ignored. Edges and continuations are durable in the same SessionLinks
SQLite ledger, remain immutable, and reject self-parenting and cycles.

Every listed session now carries `treeParentId` (always present, `null` at a
root) and the Claude backend advertises capability `sessionTree`. Automatic
closure (`completed`, inactivity, superseded, `bulk`, `handoff`) still waits for
open descendants, including queued work, prompts, background jobs and
grandchildren; continuation generations inherit that protection. A user close
(manual archive or `force`) instead closes the recorded tree from leaves to
root through the existing `force` path; a superseded older generation closes
only itself, while closing the newest generation also closes children opened by
older ones. A failed child keeps its ancestors open
while other children still close, and the response contains an `errors` list.
User-closed native ids are marked by an empty mode-0600 file under
`<state>/closed/` (directory 0700); restoring the session removes the marker so
external wrappers can open it again.

### Realtime tree and leader roots (task 147)

When the file watcher sees a new or changed Claude transcript it updates that
file's list index incrementally (no directory rescan), resolves the opener by
probing `<opener>.jsonl` directly instead of trusting a possibly stale index,
writes the edge, and only then classifies and emits the event. A new session is
therefore placed under its parent immediately, without waiting for the app to
refresh or for the 300-second scan.

Edges are synced before every single-session response (`session()`, watcher and
other `session.updated` paths). If the metadata window cannot prove a root, the
`treeParentId` key is omitted rather than sent as `null`; `null` is reserved for
a confirmed root. The list response still always carries the key. Events that are certain mark
`treeParentVerified: true`; the app only clears a known parent on a marked
event (or a full list snapshot), so an unmarked legacy `null` is ignored.

A session whose directory matches `AttachPolicy.is_leader` (from `attach.json`)
is always a root: its `treeParentId` is `null` even when the relation ledger
records an opener, and a `fork`/`compact` continuation of a leader is also a
root. Leaders may still be the display parent of a task. The durable relation
edges are unchanged, so archive protection still sees the process lineage.

A task directory always displays under the leader node of its own sprint, even
when a coordinator process (not the leader) actually launched it. The sprint is
matched from the task-142 lane code plus the parent folder and the name prefix
before that code (so two projects under the same folder with the same sprint
code are not confused), without
hard-coded project names; `fork`/`compact` generations are one node pointing at
the newest generation, and multiple leader nodes pick the most recently active
one. A phase opened by its own task keeps the task as parent. If the opener
transcript has not appeared yet, the child id is remembered (bounded) and the
child is republished as `session.updated` when the opener arrives; tasks are
likewise republished only when their displayed leader node actually changes
(a new leader/arrival or generation), never on plain content appends.

### One row per session (task 154)

A resume/compact chain is archived from its older generations, not just the
newest one. The supersede tick reads the `lineage` ledger and the transcript
index, so a chain that exists only in terminal sessions still collapses to one
row; the old generation does not need a row in the `sessions` table. An older
generation is archived with reason `superseded` once it has been idle for the
usual 30-second window and has no live process (registry, runtime, rcc or
lease). Its children do not hold it: the relation check walks the whole chain
and those children display under the newest generation instead. A generation
that receives new activity is restored by the existing rule and is not archived
again while its activity is newer than the continuation's.

A fresh session (no `fork`/`compact` record) can also replace an older sibling.
The bridge records that as lineage only when all evidence is present: the same
account and directory, the same known opener, the same display title, the new
session started after the old session's last activity, and the old session has
no live process. Missing evidence keeps the task-135 sibling rule, which may
archive the old row but never re-parents its children.

The supersede tick considers Claude terminal sessions from the transcript index
as both old and replacement candidates. It uses metadata already cached by the
scan/watcher plus `stat`, never reads transcripts, and shares the existing
per-tick batch limit. Manual/force archives, recent views, `restoreHold`, pins,
pending permissions/questions, queued input, in-flight turns and live processes
all still block archiving. Every archive emits `session.updated`; logs contain
counts only, never titles or paths.

## Coding workers as progress cards (task 157)

A headless Claude/Codex session opened by another session *in the same
workspace* (known opener edge, `autoArchiveEligible`, not app/desktop-created,
not pinned, not renamed) is a **worker**. When any condition is uncertain the
session stays a normal row.

- Workers are removed from `GET /sessions` and the tree; their children are
  re-homed to the nearest visible ancestor (`treeParentId`). The first time a
  worker is hidden the bridge emits `session.updated` with `worker: true` so an
  app can drop a row it already holds. `GET /sessions/:id` still works.
- `GET /sessions/:id/messages` of the opener also returns one item per worker
  (and per native `agent-*` subagent) with `type: "workerTask"`, a stable
  `id` (`worker:<relation key>`), `backend`, `status`
  (`running|waiting|finished|failed|stopped`), `progress` (`{done,total}` or
  `null`), `title`, `startedAt`, `updatedAt`, `sessionId` (null when the worker
  has no openable session). Legacy fields (`role: "system"`, `createdAt`,
  `parts: []`) keep older apps parsing. Cards sit in time order; on a paged
  read they fill the page's time range.
- `progress` counts completed steps of the newest Claude `TodoWrite` list or
  Codex `update_plan` plan found in the last 512 KiB of the worker transcript or
  rollout; no list (or an empty one) gives `null`. Only counts are kept; todo
  text is never logged or sent.
- Changes are pushed as `worker.updated` (same card id, replaced in place) on the
  opener's session id for openers the bridge has recently listed or served.

### Workflow `claude -p` processes without a parent edge (task 160)

A phase opened by a workflow script has no ledger `edges` and often no
transcript (`--no-session-persistence`), so the 157 rule cannot see its parent.
The bridge adds a second, still fail-open, proof from the process scan:

- the scanned process is headless (`-p`/`--print`, so `liveKind` is `headless`),
  has no transcript of its own, is not pinned, not app/desktop-created and not
  renamed;
- its cwd is a task directory (`attach_policy.is_task`);
- exactly one live **interactive** task session in that same real directory is
  alive to be the parent.

Only then is the row hidden from `GET /sessions`/the tree, `session.updated`
with `worker: true` is emitted, and a `workerTask` card is added to the task
session's messages and events. Zero or more than one interactive candidate keeps
the process visible. An interactive `claude` (with a tty) and app-created or
pinned sessions are never treated as workers. The card has no transcript, so
`progress` is always `null`, `sessionId` is `null`, and no directory/prompt is
included; logs carry only pid, backend and the folder's basename.

While the process is alive the card is `running`. When the tracked pid
disappears the card is finalized in place as `stopped` unless the bridge already
holds a trustworthy exit status; `finished` is only used for a known clean exit
(exit code `0`). A missing or unknown exit code (for example a workflow process
the bridge does not own) is never guessed as `finished`. The same card id is
kept. Evidence that disappears while the process still runs removes the card so
the session becomes visible again. A finished card ages out of the bounded
in-memory cache. Repeated scans reuse the cached worker and a short-lived
transcript-miss cache, so unchanged processes do not re-enumerate transcripts or
re-run `lsof` for a cwd.

## Other CLIs in progress cards (task 161)

The same card path now covers the other CLIs the bridge already knows:

- **OpenCode.** A session whose own storage file has a `parentID` is a worker of
  that parent (`backend: "opencode"`, edge `opencode:<parent>` →
  `opencode:<child>`). The session file is the source of the relation; a
  process-tree edge alone is not enough. `progress` comes from
  `storage/todo/<sessionID>.json` (newest list; `completed` / total), so a child
  without a todo list has `progress: null`. A pinned/app-created/renamed session
  stays visible. An unregistered `opencode run` process beside exactly one live
  task session is handled by the same fail-open process rule as `claude -p`:
  headless, in a task directory, no ledger parent, not user-owned; the card is
  `backend: "opencode"` with no `sessionId`/`progress` and the task folder's
  basename is the only path logged. The backend comes from the executable name and
  flags, never from the prompt text (a prompt may mention "claude").
- **Antigravity.** The inspected `agy` data (ACP `session/list` plus transcripts)
  exposes session metadata and history but no trustworthy parent→child relation, so
  nothing is hidden or guessed. If such a relation becomes available it can reuse
  the same card path with `backend: "antigravity"` and `progress: null` unless the
  CLI reports steps.
- Unknown backends render with a generic logo in the app and are ignored by older
  clients; no extra fields are required.

## Cross-CLI parents (task 143)

`derived-from` only describes Claude transcripts. For a direct child CLI process
the bridge also reads a small allowlist from its environment: Claude's
`CLAUDE_CODE_SESSION_ID`, Codex's `CODEX_THREAD_ID`, Antigravity's
`ANTIGRAVITY_CONVERSATION_ID`, and OpenCode's `OPENCODE_PID`/plugin `RC_OPENER`.
Every other variable is ignored, never retained and never logged. Linux reads
`/proc/<pid>/environ`; elsewhere `ps -E` is attempted and any failure simply
means "unknown". The child id comes from the CLI's own artifact: a Claude
`<pid>.json` registry entry, the Codex `rollout-*.jsonl` the process holds open,
the Antigravity conversation file, or the id the bridge already resolved for the
process.

The variable is chosen by the nearest CLI ancestor in the process tree, so a
stale variable inherited from a farther CLI never wins. A broken tree with more
than one candidate variable, or only one of parent/child known, produces no edge.
A Claude `--bg` session process is never inspected. The bridge installs a managed
`<config>/opencode/plugin/remote-cli-links.js` (`shell.env` sets
`RC_OPENER=opencode:<sessionID>`, `RC_LINK_STATE` and prepends the bridge
`link-bin` directory to `PATH`), never overwrites a user file, and removes only
its own file. OpenCode tool commands therefore go through the tracking wrappers,
so `claude --bg` records its opener from the exact launch instead of reading the
daemon's inherited environment.
OpenCode `OPENCODE_PID` is resolved through the live `pid → session` map recorded
during the scan, so full `opencode run` chains still link while the opener lives.
Environment and file-probe errors never drop sessions from the list.

### Detached children (task 181)

A child started through `nohup`/a runner script (`ppid=1`, no CLI ancestor) is
linked from its inherited ids: `RC_OPENER`, `OPENCODE_SESSION_ID` (exported by
OpenCode's tool shell) and `CLAUDE_CODE_SESSION_ID` (plus the task-143 variables
above). Only those allowlisted values are read; only session ids are logged.

- **`RC_OPENER=<backend>:<id>` is the strongest evidence.** A dispatch script
  that sets it (e.g. `RC_OPENER=opencode:ses_…` or
  `RC_OPENER=claude:<account>:<uuid>`) wins whenever that id is well-formed,
  is not the child itself and does not close a cycle. Scripts are encouraged to
  set it; the bridge never requires other repositories to change.
- Otherwise one valid inherited id (existing session, not the child, no cycle,
  same project) is accepted. Several distinct ids — such as a correct
  `OPENCODE_SESSION_ID` next to a stale `CLAUDE_CODE_SESSION_ID` inherited when
  the runner started — are never chosen by variable order: only a candidate with
  message/tool activity in the 5 minutes before the child's start qualifies, and
  the closest activity wins (OpenCode: `opencode.db` message/part times, read
  only; Claude: transcript timestamps; other CLIs: stored `updatedAt`). No
  evidence or a tie writes no edge and the opener keeps `child_unknown`.
- The edge (with the child's pid/start lease) is written on first sight to the
  shared relation ledger, so it survives the child exiting and bridge restarts.
  A child keeps its first opener; resumed processes are skipped.
- Each process environment is read once per (pid, start) — empty answers are
  remembered too — and never again once its session has an opener.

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
to account login clears that provider override and the saved API key. All
Antigravity processes (ACP, headless, discovery and auth) and Claude processes
use `BackendCredentials.environment(backend)`. Test/smoke environment overrides
are applied as the base before the credential policy, so switching to account
login also removes inherited keys. Both adapters restart idle children after
credentials change; `/info` invalidates its cache for either backend. Configured API keys are not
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

Antigravity is discovered as `agy` on PATH, `~/.local/bin/agy`, or in the login
shell. `/info` reports both backends, with separate `stream`, `resume`,
`permissions`, and `history` capabilities plus `permissionMode`. It also advertises
`sessions`, `prompt`, and `interrupt` for the app's feature gates. `models` is true
for Claude and false for Antigravity because the current app picker contains only
Claude model names. The Dart capabilities model retains map access for task 031
and typed getters for the wire flags. Missing flags in a present map are false;
an absent map preserves legacy Claude support and keeps Antigravity hidden.

The agy 1.5.25 adapter keeps an ACP process per active session. It initializes
`session/new` or `session/load`, sends turns with `session/prompt`, and translates
ACP text, thought and tool updates into bridge SSE. Conversation IDs and normalized
messages live in the private bridge database; continuation after idle/restart/model
changes loads the same native conversation. Interrupt sends `session/cancel` and
cancels pending permission requests before closing the process, with bounded
process termination if ACP does not finish. Models use ACP's model config option.
If ACP is absent from help, the adapter uses the headless stream-json protocol,
or a single JSON response when stream input is absent too.
Native sessions and their history are read through short-lived ACP clients
(`session/list` and `session/load`), without inspecting credentials or decoding
internal conversation databases. Taking over a native conversation snapshots
its prior history; later terminal edits to that same conversation are not merged
into the bridge snapshot. ACP history replay currently reads the full transcript
before applying the requested page limit.

Sign in once with interactive `agy` or `agy acp --login`. `/info.loggedIn` uses
the same `BackendCredentials.status` path as the SSH `--auth-action status`
helper: configured API keys report ready, account login is checked by
`agy_login_status` in a PTY, without a model turn. An unknown banner/probe error
leaves status unknown. ACP lists native sessions and loads history; its responses
do not override the shared login status.

Antigravity probes never run inside the session scan (`refresh_snapshot`): the login
PTY, `conversations list` and ACP `session/list` run in one coalesced background
thread (`AntigravityAdapter.refresh_async`) and the scan and HTTP handlers serve
the cached values. The PTY probe gives up after 3 s of silence (2 s after the last
byte), an inconclusive result is retried only after 10 minutes (a definite one
after 30 s), the native list is cached for 30 s, and every probe child is ended as
a whole process group and reaped. `sessions.refresh_snapshot` logs per-step timings
(`procs_ms`, `index_ms`, `children_ms`, `signals_ms`, `attach_ms`, `archive_ms`)
when a scan takes at least one second.

ACP `session/request_permission` appears in bridge `/permissions` and SSE as
`permission.requested`. Decisions select the original agy option ID by kind:
`once` → `allow_once`, `always` → `allow_always`, `reject` → `reject_once`.
The CLI owns the scope and persistence of `always`. A missing allow option returns
`agy_permission_option_unavailable` without approving. The default 30 minute
timeout rejects; interruption/shutdown cancel. `/info` reports `permissions: true`
and `permissionMode: "interactive"` for ACP. History replay always cancels requests
and never raises permission cards.

Headless fallback does not accept interactive permission replies. Configure scoped
rules in `~/.gemini/antigravity-cli/settings.json`, for example:

```json
{"permissions":{"allow":["command(git status)"],"ask":[],"deny":["write_file(.env)"]}}
```

Both paths pin `agentMode: ""` and `toolPermission: "request-review"` with the
global `--settings` flag, before the `acp` subcommand when applicable. A CLI without
that flag is rejected at `/prompt` with `agy_unsafe_permissions` and an update
instruction, before any turn starts. ACP failures never trigger a headless retry.
Configured allow/ask/deny rules remain in effect. The fallback reports
`permissions: false` and `permissionMode: "configured-rules"`; agy soft-denies
unapproved actions, which can still end in SUCCESS. Reopen a session's process
(interrupt or wait for idle reaping) to load changed permission settings.
Interactive questions via ACP elicitation and headless reasoning are not exposed.

Real agy integration, only when already logged in, is opt-in and spends one or
two model turns:

```sh
RC_BRIDGE_AGY_SMOKE=1 python3 -m unittest discover bridge/tests -p test_agy_smoke.py -v
```

Optional `RC_BRIDGE_AGY_BINARY`, `RC_BRIDGE_AGY_HOME`, and `RC_BRIDGE_AGY_MODEL`
select an isolated installation/account/model for that smoke. A missing CLI or
unknown/logged-out account skips the smoke without starting interactive login.
The survey in `docs/multi-cli/DESIGN.md` records what was actually run and what
remains unverified with an authenticated account.

## Mật khẩu theo thiết bị

Bridge chấp nhận tối đa 16 mật khẩu, lưu dưới dạng băm HMAC-SHA256 có muối trong `~/.local/state/remote-cli/passwords.json` (mode 0600, không lưu mật khẩu rõ). Mật khẩu truyền lúc khởi động cũng được thêm vào tập này. Thiết bị thêm mật khẩu mà không restart bằng `rc_bridge.py --register-password` (mật khẩu ở dòng đầu stdin). Bridge tự đọc lại tệp khi đổi và log bộ đếm xác thực thất bại theo phút (`auth.failed`).
