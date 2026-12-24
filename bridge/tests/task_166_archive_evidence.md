# Task 166 — archive tree investigation

Investigation on 2026-12-13 (Asia/Ho_Chi_Minh). Native session stores and bridge
SQLite files were opened read-only. No live archive, process stop, relationship
rewrite, deployment or conversation copy was performed. IDs below are identifiers,
not transcript contents. Paths are shortened to avoid copying personal data.

## Findings from the Mac

The three screenshot entries are not three children of a common parent. There is
no incoming ledger edge for any of them. No matching native parent hint was found.
The lineage table also has no entry for any of the three IDs. The cached Claude
metadata has `derivedScanned=false`, with no opener/previous hint: that cache
cannot prove an entirely known native root. A screenshot alone cannot establish
which previous parent action included them.

| Label | Backend / native ID | Current evidence |
| --- | --- | --- |
| C1 | Claude `6fa70e78-2433-4ae8-882f-0318257b09d0` | `.claude`, stopped, not archived; 38 outgoing edges: 33 missing AGY records, four native subagents, one archived OpenCode session |
| C2 | Claude `be106e40-033e-4d48-994b-61d4deb1924d` | `.claude`, finished, not archived; seven outgoing AGY edges, all missing records |
| X | Codex `01a2680f-09f4-76e2-82dc-339ead93ba36` | idle, not archived; no incoming/outgoing ledger edge; native source `vscode`, originator `codex-tui`, CLI 0.177.3; native parent fields absent |

Claude bridge IDs have account prefix `e65f284b896fccb1:`; the Codex bridge ID has
prefix `cdx:`. Both Claude transcripts still exist. None of these three roots has a
ledger lease; neither Claude root appears in the current `.claude/sessions`
registry. This is current evidence, not proof of process/approval state at the time
of the screenshot: in-memory pending approvals, process snapshots and request
bodies were not retained historically.

Sources inspected: `~/.local/state/remote-cli/bridge.sqlite3` (`sessions`,
`claude_metadata`, `session_flags`), `links/relations.sqlite3` (`edges`, `leases`,
`native_children`), redacted wrapper records in `links/*.json`, Claude transcript
metadata/registry, native OpenCode `opencode.db`, Codex thread databases (including
the bridge fallback database) and the one matching rollout's structural event
types only, Antigravity conversation filenames and `conversation_summaries.db`,
and the three retained `bridge.log*` files. No auth configuration was inspected.

The AGY IDs below have neither a bridge session row nor a native conversation
file/summary row, no archive flag and no ledger lease. Their source is the durable
legacy ledger: it does not retain provenance per edge, so distinguishing native
import versus a removed wrapper record would be speculation. No `rcParent` or
native AGY parent row can be recovered for a missing conversation.

| Parent | Backend | Missing native ID | State / lease | Error reproduced against original code |
| --- | --- | --- | --- | --- |
| C1 | Antigravity | `09c21580-3228-4540-8f69-8fa432dbc01e` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `366c2734-d2e9-4039-9483-45462222e106` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `39ea46df-9f25-4db2-a977-df1bf7cf949d` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `527af497-3e2a-4810-8c7b-1180471057e3` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `55851e23-fb84-491c-a542-4be230dcb9be` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `595906c9-64c7-496d-a5f6-2fb6ae5b6b46` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `5f48f7f4-5266-43e0-bda2-599a3a325c45` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `603e81fa-4d3f-4adb-b586-9c134e96bd87` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `6a1234a0-6d19-4de0-82bd-7710c219075b` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `6cd9ad60-b6a4-40f1-867e-88bd975a7b45` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `7f11bbf7-1444-4a7f-9e70-84974b8d8460` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `81e11312-6970-4f49-8be6-acd0514de427` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `898aa1e9-838f-4c44-ae32-e6bb56b335b3` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `92a14936-67f6-4307-8b4d-8535e1276e61` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `98c25abd-8bb7-4bed-a4f3-d22fd94ffecc` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `98cefbc5-18cf-4b79-9875-1233a2ed8d3f` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `a463764b-a608-4d85-a4a1-d0913bcc60ec` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `a59a37e2-8b6a-41e2-b1ce-998b75093579` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `ad9e984a-dcdf-489d-b686-27a792d1d392` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `b7fe0256-365b-416e-8c36-ca1c849e67ff` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `b837f262-d6ee-4079-b58e-c47448a28793` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `b90870ec-7957-4641-91e8-86364a9d19ff` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `be753d4a-3b44-49aa-ac42-7f0eed2fdb3d` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `c4952158-8dfd-4399-99a7-3c3ac0a8bc35` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `cede4858-af1a-49f9-b827-472de9cc966f` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `d15abaf4-9bbc-4fe5-aa2d-8fdb6a87cf21` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `d7e25634-4b35-4df5-8840-b8e0fcc3ae6b` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `e043c892-7cbb-455a-8bd2-02ae637dbf17` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `e401ddd3-3425-44cb-b668-c324be53fd50` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `e465574d-af6d-4113-87bf-74388cfd9b1e` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `f24e8e83-457a-452f-ba00-4807742d8963` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `f2db94fd-e9b9-4b6a-aec2-90f9cff4b421` | missing / none | `session_not_found`: Không tìm thấy session. |
| C1 | Antigravity | `f33d605a-d48c-4e44-a9c5-d98ec707508e` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `187b4b4f-0f18-43f9-8560-3166a11d61cf` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `40a371a5-8919-4ed4-bd40-46d44628b683` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `7d62a116-abb8-48a1-85ea-4d9846ec2bd8` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `b3392623-e8f4-47dd-aa99-70ff01e4f11f` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `c5996fe2-7aef-40e3-8952-66d5046577ef` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `da9a9f5b-314e-42fc-ace5-768c3f772fb3` | missing / none | `session_not_found`: Không tìm thấy session. |
| C2 | Antigravity | `f829f8c5-61bf-4b3b-aa6d-512c1ad456bb` | missing / none | `session_not_found`: Không tìm thấy session. |

C1's real OpenCode child is `ses_d9ccb1b91ffeVfW0hJYw8979UI`, recorded by wrapper
`7349f36461df4ce48e848eb424ddd653.json` (PID 63003, start 1796960739).
Its native `parent_id` is null; the edge is supplied by the wrapper/ledger. Its
native archive time is 1796963567480; the bridge already marks it manually
archived. It belongs to `remote-cli/.worktrees/155`, the same project. It is not
the failing child. C1's four `:agent-*` children are native Claude subagents with
transcript paths in `native_children`; they share the parent lifecycle, not
independent CLI sessions, and are skipped by the existing force-close behavior.

### Errors and causal limits

Original manual archive used strict descendant lookup: each missing AGY session
raised `session_not_found`; the bridge returned HTTP 200 with `errors` and the
parent's `archived=false`. This exact response is reproduced by synthetic 7/33-edge
fixtures against the original HEAD source. The app replaced each real reason with
`Còn phiên con chưa đóng được nên thao tác chưa hoàn tất.` The explicit force path
introduced earlier already tolerated these missing records; the ordinary manual
path did not. The same strict-lookup weakness reproduces for missing Claude and
Codex descendants, so the repair is shared by all four CLIs.

Retained logs contain these exact Codex errors:

- 2026-12-12 22:23:42.603: PATCH `/sessions/:id`, HTTP 502,
  `codex_protocol_unsupported`, response_bytes=103.
- 2026-12-13 10:51:31.345: same route/code/status, response_bytes=103.

The public message for this code is `Giao thức Codex chưa được hỗ trợ`.
Routes omit IDs and request bodies; these lines cannot be conclusively attributed
to X. Native and bridge fallback DBs both contain X, archived=0, with source
`vscode` and CLI 0.177.3. Archive previously called `Codex.session()` which parsed
full conversation history before it could send `thread/archive`. A metadata-read
plus archive fixture with incompatible history reproduces 502 on the old code and
passes after the change. This proves an unnecessary archive dependency and its
repair; the logs alone do not prove which history frame or handshake caused X's
historical 502. Genuine unsupported handshakes remain an explicit failure, not a
successful archive fabricated from stale data.

### Hypotheses (a)–(e)

- (a) Not needed to explain the Claude failures: the request only needs the root;
  its children are already in the server ledger. Traversal does not use app pages.
  There is no retained request body to rule out every historical client behavior.
- (b) Missing edges / backend traversal do not explain C1/C2: their outgoing edges
  exist, including cross-CLI children; the missing *session records* cause strict
  lookup failures. X has no recorded tree, so no common parent is inferred. The
  ledger is local to this server; no second server is contacted.
- (c) Not the cause of the missing-record failures: they reproduce with no live
  processes, runtimes, approvals or leases. Historical process state is unknown.
  Existing exact-PID/registry protections are preserved; PID integration needs an
  unrestricted runner for final verification.
- (d) AGY/Claude/OpenCode close support exists. X has a distinct native protocol
  problem. Removing archive's history dependency addresses one confirmed failure
  mode; actual handshake failures now remain correctly identified.
- (e) The Claude failures are real partial responses, not a false error on an
  entirely archived tree. However, the UI discarded details, and force responses
  discarded failing descendant IDs. Both paths now preserve identity and reason;
  process warnings on archived sessions are separate from archive failures.

## Changes

Manual archive with recorded descendants and explicit force-close share one
server traversal, bottom-up, across all four CLIs. A manual leaf archive retains
ordinary flag/native-archive behavior without stopping external processes or
runtimes; missing records remain archivable. Missing descendants get bridge archive tombstones without
inventing session records or rewriting edges. Other branches continue if a native
backend fails. Failures include backend, exact ID, code and Vietnamese reason.
Archived sessions with uncertain process termination return warnings separately.
Known foreign-project branches and their descendants are preserved; linked task
worktrees resolve to their containing project. Unrelated sessions are untouched.

Codex archive reads identity/status without parsing conversation history. Normal
chat/history parsing remains strict. The app uses the shared tree operation for
manual OpenCode roots too, avoids a second native PATCH after bridge success, and
displays backend errors and per-child details instead of a generic error.

## Verification

- Baseline source from `git show HEAD:bridge/rc_bridge.py`, evaluated in memory
  with synthetic fixtures: four regression methods RED (five failed subcases,
  two errors): 7/33 missing AGY records, missing Claude/Codex/AGY descendants,
  Codex history dependency, lost force-child failure identity.
- Updated bridge: 20 tests GREEN, including the full 4×4×4 parent/child/grandchild
  matrix (terminal origin, running children, pending permissions), missing
  descendants for every CLI, child-first order, foreign-project preservation,
  native OpenCode v1/v2, warning vs failure and stale Codex records.
- The force-archive unit fixture now stubs the unused permission socket server;
  archive behavior itself is exercised without socket privileges.
- Full force-archive file was attempted: two existing real-process integration
  tests fail because process start-time inspection is unavailable in the sandbox
  (`process_started=None`); the stop test consequently times out. The 20-test
  successful run excludes only those two, preserving their implementations.
- Related `SessionLinksTest`: 11 tests passed; its real-nohup integration case
  is blocked by `PermissionError: Operation not permitted: ps`.
- Dart format completed for the five edited Dart files. Formatter warns that
  `package:flutter_lints/flutter.yaml` cannot resolve: this worktree has no
  `.dart_tool/package_config.json`.
- `flutter test test/features/lanes/cleanup_test.dart` and `flutter analyze` were
  attempted, but SDK startup cannot write `/opt/homebrew/share/flutter/bin/cache`.
  Escalation failed with `approval request failed`. Dart tests now include
  per-CLI manual shared-tree routing, no duplicate native archive, warnings and
  child error detail, but they have not run in this environment.
- Review correction: `scripts/verify.sh` is now run; final result is recorded below.

## Review corrections

- Ordinary manual archive only enters force-close when the ledger has recorded
  descendants. Leaf archives use metadata-only Codex reads and missing-record
  fallback; they do not call external-process stop, background stop, or runtime
  stop. Explicit `force=true` keeps its confirmed force-close semantics.
- App cleanup applies the returned parent session and clears the local archive
  preference before reporting descendant failures, for manual, force and bulk
  responses. The adapter normalizes/cache-invalidates partial responses and
  carries the returned session in `BridgeArchiveException`; the lanes controller
  applies it before rethrowing. Failure messages retain child backend/ID/reason.
- Assertion audit: the sole removed `assertNotIn("errors", result)` was in
  `test_force_continues_up_tree_when_native_child_cannot_be_stopped`. It is
  deliberately replaced by exact grandchild ID/code assertions: that Codex
  grandchild is NOT archived, so absence of errors would hide a real failure.
  Success and warning-only cases still assert no errors. No other original
  error assertion was removed.
- Related bridge run after review fixes: 22 tests passed (including four-CLI leaf
  process/runtime preservation and missing-leaf cases). Two existing PID tests
  cannot run correctly under sandbox `ps` restrictions: start time is unavailable,
  causing a stop timeout / `None - 100`. Test subprocesses are reaped and temporary
  fixture directories cleaned by registered test cleanups.
- Related Flutter tests, analyze and Dart formatter are blocked by denied writes
  to the Flutter SDK cache. Escalated attempts fail with `approval request failed`.
  Added assertions cover partial parent state/preferences for all four backends,
  both archived values for force responses, adapter cache invalidation, and the
  real lanes-controller partial-response path. These Dart tests remain unrun.

## Remaining acceptance / risk

No live parent or child was archived, stopped or rewritten: the task explicitly
restricts writes to this worktree. The actual iPhone acceptance therefore remains
unverified, and this is not a claim that all criteria are green. The real stores
currently have 329 archive flags, not the screenshot's 163, so that historical
snapshot cannot be reconstructed exactly. Deploy/retest on the iPhone, the two
PID integration tests, Flutter analyze and the edited Flutter tests remain needed.
No secrets, real prompts or assistant answers were copied into this repository.


## Final verification after review

- `bash scripts/verify.sh`: **FAIL**. Bridge discovery ran 980 tests in 477.107s:
  45 failures, 729 errors, 4 skipped. 718 errors are `PermissionError: [Errno 1]
  Operation not permitted`; additional process-dependent assertions/timeouts fail
  under these restrictions. This is not a green full-suite result.
- Within `test_force_archive.py`, the full verify run has exactly the two known
  PID-inspection errors named above; all other 22 tests pass. The later added
  repeated missing-leaf archive assertion also passes in its focused run.
- Flutter cannot initialize: writes to SDK `engine.stamp.tmp.*` / `engine.realm`
  are denied, preventing pub get, format, analyze and tests. Separate related
  test/analyze/formatter attempts hit the same restriction. Requests to execute
  those checks and full verify with escalation return `approval request failed`.
- `git diff --check`: passed. No dependency was added, no commit/push was made,
  and no real session was stopped or archived during this correction.
- Test-owned subprocesses in the focused fixtures have registered kill/wait
  cleanups. The one subprocess reported as still running by full verify (84592)
  was confirmed exited. Fixture directories from full verify were cleaned at
  process exit; the stale `h-*` fixture in this worktree and the captured verify
  log were removed explicitly. Only `bridge/tests` remains as a bridge directory.
- Coordinator follow-up: rerun formatter, Flutter checks and full verify with
  SDK-cache/socket/process-inspection access; perform the real iPhone acceptance.
