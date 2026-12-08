import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_v2_client.dart';
import 'package:remote_cli/core/opencode/semver.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/opencode_idle_archive.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/ui/shell/session_selection.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

final _at = DateTime.utc(2026, 12, 7, 12);

class _Timer implements Timer {
  _Timer(this.callback);
  final void Function() callback;
  bool active = true;
  int ticks = 0;
  @override
  bool get isActive => active;
  @override
  int get tick => ticks;
  @override
  void cancel() => active = false;
  void fire() {
    if (active) {
      ticks++;
      callback();
    }
  }
}

typedef _Request = ({
  String method,
  String path,
  Map<String, String> query,
  Map<String, dynamic>? body,
});

class _Wire {
  _Wire(this.protocol) {
    add('ses_root');
  }
  final OpencodeProtocol protocol;
  final rows = <String, Map<String, dynamic>>{};
  final calls = <_Request>[];
  final statuses = <String, Map<String, dynamic>>{};
  final permissions = <Map<String, dynamic>>[];
  final questions = <Map<String, dynamic>>[];
  final fail = <String>{};
  bool supported = true;
  bool malformedStatus = false;
  bool pagedChildren = false;
  DateTime clock = _at.add(const Duration(minutes: 5));
  Future<void> Function(_Request)? during;
  void Function()? afterPatch;

  void add(String id, {String? parent, DateTime? at, String directory = '/p'}) {
    rows[id] = OpencodeSession(
      id: id,
      parentId: parent,
      projectId: 'p',
      directory: directory,
      updatedAt: at ?? _at,
      title: 'Phiên $id',
    ).toJson();
  }

  Object envelope(Object value) =>
      protocol == OpencodeProtocol.v1 ? value : {'data': value};

  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
  }) async {
    final call = (method: method, path: path, query: query, body: body);
    calls.add(call);
    await during?.call(call);
    if (method == 'GET' && fail.contains(path)) {
      throw StateError('Unavailable metadata');
    }
    Object? response;
    if (path == '/doc') {
      response = {
        'paths': {
          '/session/{sessionID}': {
            'patch': {
              'requestBody': {
                'content': {
                  'application/json': {
                    'schema': {
                      'properties': {
                        'time': {
                          'properties': {if (supported) 'archived': {}},
                        },
                      },
                    },
                  },
                },
              },
            },
          },
        },
      };
    } else if (path == '/project') {
      response = [
        {'id': 'p', 'worktree': '/p'},
      ];
    } else if (path == '/experimental/session') {
      response = rows.values.toList();
    } else if (path == '/session') {
      final children = rows.values
          .where(
            (row) =>
                query['parentID'] == null ||
                row['parentID'] == query['parentID'],
          )
          .toList();
      if (pagedChildren && children.length > 1) {
        response = {
          'data': query['cursor'] == null
              ? children.take(1).toList()
              : children.skip(1).toList(),
          'cursor': {'next': query['cursor'] == null ? 'next-page' : null},
        };
      } else {
        response = envelope(children);
      }
    } else if (path == '/session/status' || path == '/session/active') {
      response = malformedStatus ? <Object>[] : envelope(statuses);
    } else if (path == '/permission' || path == '/permission/request') {
      response = envelope(permissions);
    } else if (path == '/question' || path == '/form') {
      response = envelope(questions);
    } else if (path.endsWith('/children')) {
      final parent = path.split('/')[2];
      response = rows.values.where((row) => row['parentID'] == parent).toList();
    } else if (path.startsWith('/session/')) {
      final id = path.split('/')[2];
      final row = rows[id]!;
      if (method == 'PATCH') {
        final archive = protocol == OpencodeProtocol.v1
            ? jsonObject(body!['time'])['archived'] as int
            : body!['archived'] == true
            ? clock.millisecondsSinceEpoch
            : 0;
        row['time'] = {
          ...jsonObject(row['time']),
          'updated': clock.millisecondsSinceEpoch,
          'archived': archive,
        };
        if (archive > 0) afterPatch?.call();
        if (protocol == OpencodeProtocol.v2) return null;
      }
      response = envelope(row);
    } else {
      throw StateError('Unexpected request: $method $path');
    }
    // HTTP responses are independent snapshots, not references to server state.
    return jsonDecode(jsonEncode(response));
  }

  List<_Request> get archives => calls
      .where(
        (row) =>
            row.method == 'PATCH' &&
            (row.body?['archived'] == true ||
                (jsonObject(row.body?['time'])['archived'] as int? ?? 0) > 0),
      )
      .toList();
}

class _V1 extends OpencodeClient {
  _V1(this.wire) : super(baseUrl: Uri.parse('http://127.0.0.1:1'));
  final _Wire wire;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) => wire.request(method, path, query: query, body: body);
}

class _V2 extends OpencodeV2Client {
  _V2(this.wire)
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final _Wire wire;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) => wire.request(method, path, query: query, body: body);
}

class _Harness {
  _Harness(OpencodeProtocol protocol) : wire = _Wire(protocol) {
    native = protocol == OpencodeProtocol.v1 ? _V1(wire) : _V2(wire);
    shared = native;
    snapshot();
    monitor = OpencodeIdleArchiver(
      client: () => shared,
      lanes: () => state,
      preferences: () => prefs,
      serverId: 'server',
      enabled: () => enabled,
      protected: blocked.contains,
      onArchived: (row) async {
        archived.add(row.id);
        state = state.copyWith(
          lanes: {
            ...state.lanes,
            row.id: state.lanes[row.id]!.copyWith(
              archivedAt: row.archivedAt,
              archivedBy: 'auto',
            ),
          },
        );
      },
      onRestored: (row) {
        state = state.copyWith(
          lanes: {
            ...state.lanes,
            row.id: state.lanes[row.id]!.copyWith(restore: true),
          },
        );
      },
      now: () => wire.clock,
      timerFactory: (interval, callback) {
        expect(interval, const Duration(minutes: 1));
        final timer = _Timer(callback);
        timers.add(timer);
        return timer;
      },
    );
    addTearDown(monitor.stop);
  }
  final _Wire wire;
  late final OpencodeClient native;
  OpencodeClient? shared;
  late final OpencodeIdleArchiver monitor;
  LaneState state = LaneState();
  SessionPreferences? prefs = const SessionPreferences();
  bool enabled = true;
  final blocked = <String>{};
  final archived = <String>[];
  final timers = <_Timer>[];

  void snapshot() {
    state = LaneState(
      hasSnapshot: true,
      lanes: {
        for (final row in wire.rows.values.where(
          (row) => row['parentID'] == null,
        ))
          row['id'] as String: Lane(
            id: row['id'] as String,
            title: row['title'] as String,
            directory: row['directory'] as String,
            projectId: 'p',
            updatedAt: OpencodeSession.fromJson(row).updatedAt!,
          ),
      },
      sessionParents: {
        for (final row in wire.rows.values)
          if (row['parentID'] != null)
            row['id'] as String: row['parentID'] as String,
      },
    );
  }

  void flags(SessionFlags value, [String id = 'ses_root']) {
    prefs = SessionPreferences({
      ...prefs!.entries,
      sessionStorageKey((serverId: 'server', sessionId: id)): value,
    });
  }
}

class _Outbox extends OutboxController {
  _Outbox(super.serverId);
  @override
  OutboxState build() => OutboxState(loaded: true);
  void set(OutboxState value) => state = value;
}

class _Handoff extends HandoffController {
  _Handoff(super.serverId);
  @override
  Map<String, LaneHandoffState> build() => {};
  @override
  Future<void> recoverPending() async {}
  void set(bool transferring) =>
      state = {'ses_root': LaneHandoffState(transferring: transferring)};
}

class _Connection extends Notifier<OpencodeClient?> {
  _Connection(this.initial);
  final OpencodeClient initial;
  @override
  OpencodeClient? build() => initial;
  void disconnect() => state = null;
}

Future<void> _settle() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final protocol in OpencodeProtocol.values) {
    test(
      '$protocol keeps 4:59 and archives at 5:00 using native PATCH',
      () async {
        final h = _Harness(protocol);
        h.wire.clock = _at.add(const Duration(minutes: 4, seconds: 59));
        await h.monitor.check();
        expect(h.wire.archives, isEmpty);
        h.wire.clock = _at.add(const Duration(minutes: 5));
        await h.monitor.check();
        expect(h.archived, ['ses_root']);
        expect(
          h.wire.archives.single.body,
          protocol == OpencodeProtocol.v1
              ? {
                  'time': {'archived': h.wire.clock.millisecondsSinceEpoch},
                }
              : {'archived': true},
        );
        expect(
          h.wire.calls.any(
            (row) =>
                row.path.contains('message') ||
                row.path.contains('todo') ||
                row.method == 'DELETE' ||
                row.path.endsWith('/abort') ||
                row.path.endsWith('/interrupt'),
          ),
          false,
        );
      },
    );

    for (final outcome in ['unfinished', 'failed', 'interrupted']) {
      test(
        '$protocol archives $outcome with pending/in-progress todos',
        () async {
          final h = _Harness(protocol);
          h.wire.rows['ses_root']!['outcome'] = outcome;
          h.state = h.state.copyWith(
            lanes: {
              'ses_root': h.state.lanes['ses_root']!.copyWith(
                status: LaneStatus.error,
                lastError: 'Cancelled or failed',
                sessionState: AgentSessionState.stopped,
                todos: const [
                  OpencodeTodo(content: 'Chưa làm'),
                  OpencodeTodo(
                    content: 'Đang làm',
                    status: TodoStatus.inProgress,
                  ),
                ],
              ),
            },
          );
          await h.monitor.check();
          expect(h.archived, ['ses_root']);
        },
      );
    }

    for (final status in ['busy', 'retry', 'running', 'error', 'unknown']) {
      test('$protocol keeps server status $status', () async {
        final h = _Harness(protocol);
        h.wire.statuses['ses_root'] = {'type': status};
        await h.monitor.check();
        expect(h.wire.archives, isEmpty);
      });
    }

    for (final request in ['permission', 'question']) {
      for (final owner in ['ses_root', 'ses_grandchild']) {
        test('$protocol keeps $request on $owner', () async {
          final h = _Harness(protocol);
          h.wire.add('ses_child', parent: 'ses_root');
          h.wire.add(
            'ses_grandchild',
            parent: 'ses_child',
            directory: '/other',
          );
          (request == 'permission' ? h.wire.permissions : h.wire.questions).add(
            {'id': 'pending', 'sessionID': owner},
          );
          await h.monitor.check();
          expect(
            h.wire.archives.where((row) => row.path == '/session/$owner'),
            isEmpty,
          );
        });
      }
    }

    test(
      '$protocol checks descendants and their latest metadata activity',
      () async {
        final h = _Harness(protocol);
        h.wire.add('ses_child', parent: 'ses_root');
        h.wire.add(
          'ses_grandchild',
          parent: 'ses_child',
          at: _at.add(const Duration(seconds: 1)),
        );
        h.wire.pagedChildren = protocol == OpencodeProtocol.v2;
        h.wire.add('ses_second_child', parent: 'ses_root');
        h.snapshot();
        await h.monitor.check();
        expect(h.archived, isEmpty);
        expect(h.wire.archives.map((row) => row.path), [
          '/session/ses_second_child',
        ]);
        h.wire.clock = _at.add(const Duration(minutes: 5, seconds: 1));
        h.wire.statuses['ses_grandchild'] = {'type': 'busy'};
        await h.monitor.check();
        expect(h.archived, isEmpty);
        h.wire.statuses.clear();
        await h.monitor.check();
        expect(h.archived, isEmpty);
        h.wire.clock = h.wire.clock.add(const Duration(minutes: 5));
        await h.monitor.check();
        expect(h.archived, isEmpty);
        h.wire.clock = h.wire.clock.add(const Duration(minutes: 5));
        await h.monitor.check();
        expect(h.archived, ['ses_root']);
      },
    );

    test(
      '$protocol keeps missing children and unreadable metadata/live state',
      () async {
        final h = _Harness(protocol);
        for (final path in [
          '/session/ses_root',
          protocol == OpencodeProtocol.v1
              ? '/session/ses_root/children'
              : '/session',
          protocol == OpencodeProtocol.v1
              ? '/session/status'
              : '/session/active',
          protocol == OpencodeProtocol.v1
              ? '/permission'
              : '/permission/request',
          protocol == OpencodeProtocol.v1 ? '/question' : '/form',
        ]) {
          h.wire.fail.add(path);
          await h.monitor.check();
          h.wire.fail.clear();
        }
        h.wire.malformedStatus = true;
        await h.monitor.check();
        h.wire.malformedStatus = false;
        h.state = h.state.copyWith(sessionParents: {'ses_missing': 'ses_root'});
        await h.monitor.check();
        h.state = h.state.copyWith(sessionParents: {});
        h.wire.rows['ses_root']!.remove('time');
        await h.monitor.check();
        expect(h.wire.archives, isEmpty);
      },
    );

    test(
      '$protocol protects local activity, pins and viewed descendants',
      () async {
        for (final guard in ['activity', 'pin', 'child-pin', 'child-view']) {
          final h = _Harness(protocol);
          h.wire.add('ses_child', parent: 'ses_root');
          switch (guard) {
            case 'activity':
              h.state = h.state.copyWith(
                lanes: {
                  'ses_root': h.state.lanes['ses_root']!.copyWith(
                    lastActivityAt: h.wire.clock,
                  ),
                },
              );
            case 'pin':
              h.flags(const SessionFlags(pinned: true));
            case 'child-pin':
              h.flags(const SessionFlags(pinned: true), 'ses_child');
            case 'child-view':
              h.monitor.noteInteraction('ses_child', h.wire.clock);
          }
          await h.monitor.check();
          expect(h.wire.archives, isEmpty, reason: guard);
        }
      },
    );

    test('$protocol keeps trees exceeding the metadata batch limit', () async {
      final h = _Harness(protocol);
      for (var i = 0; i < OpencodeIdleArchiver.maxTreeSize; i++) {
        h.wire.add('ses_child_$i', parent: 'ses_root');
      }
      await h.monitor.check();
      expect(h.wire.archives, isEmpty);
    });

    test('$protocol continues beyond the first closed child batch', () async {
      final h = _Harness(protocol);
      for (var i = 0; i < 5; i++) {
        h.wire.add('ses_child_$i', parent: 'ses_root');
      }
      h.snapshot();
      await h.monitor.check();
      expect(h.wire.archives, hasLength(4));
      expect(h.archived, isEmpty);
      await h.monitor.check();
      expect(h.wire.archives, hasLength(5));
      expect(h.archived, isEmpty);
      h.wire.clock = h.wire.clock.add(const Duration(minutes: 5));
      await h.monitor.check();
      expect(h.archived, ['ses_root']);
      expect(h.wire.archives, hasLength(6));
    });

    test(
      '$protocol rechecks remote state and local guards immediately before PATCH',
      () async {
        final statusPath = protocol == OpencodeProtocol.v1
            ? '/session/status'
            : '/session/active';
        for (final change in [
          'busy',
          'permission',
          'child',
          'pinned',
          'view',
          'outbox',
          'handoff',
        ]) {
          final h = _Harness(protocol);
          h.wire.statuses.clear();
          h.wire.permissions.clear();
          h.wire.rows.remove('ses_child');
          h.blocked.clear();
          h.prefs = const SessionPreferences();
          h.wire.calls.clear();
          var reads = 0;
          h.wire.during = (call) async {
            if (call.path != statusPath || ++reads != 2) return;
            switch (change) {
              case 'busy':
                h.wire.statuses['ses_root'] = {'type': 'busy'};
              case 'permission':
                h.wire.permissions.add({'id': 'p', 'sessionID': 'ses_root'});
              case 'child':
                h.wire.add('ses_child', parent: 'ses_root', at: h.wire.clock);
              case 'pinned':
                h.flags(const SessionFlags(pinned: true));
              case 'view':
                h.monitor.noteInteraction('ses_root', h.wire.clock);
              case 'outbox' || 'handoff':
                h.blocked.add('ses_root');
            }
          };
          await h.monitor.check();
          // Permissions/children appearing after their final read can only be
          // detected by confirmation, which must restore the native archive.
          expect(h.archived, isEmpty, reason: change);
          expect(
            h.wire.rows['ses_root']!['time']['archived'] ?? 0,
            0,
            reason: change,
          );
        }
      },
    );

    test(
      '$protocol compensates for new work or failed reads after archive',
      () async {
        for (final failRead in [false, true]) {
          final h = _Harness(protocol);
          h.wire.afterPatch = () {
            if (failRead) {
              h.wire.fail.add(
                protocol == OpencodeProtocol.v1
                    ? '/session/status'
                    : '/session/active',
              );
            } else {
              h.wire.statuses['ses_root'] = {'type': 'retry'};
            }
          };
          await h.monitor.check();
          expect(h.archived, isEmpty);
          expect(
            h.wire.calls.where((row) => row.method == 'PATCH'),
            hasLength(2),
          );
          expect(h.wire.rows['ses_root']!['time']['archived'], 0);
        }
      },
    );

    test(
      '$protocol restores when the session read after PATCH fails',
      () async {
        final h = _Harness(protocol);
        h.wire.afterPatch = () => h.wire.fail.add('/session/ses_root');
        await h.monitor.check();
        expect(h.archived, isEmpty);
        expect(
          h.wire.calls.where((row) => row.method == 'PATCH'),
          hasLength(2),
        );
        expect(h.wire.rows['ses_root']!['time']['archived'], 0);
      },
    );

    test(
      '$protocol interactions and restore hold expire after five minutes',
      () async {
        for (final flags in [
          SessionFlags(lastInteractedAt: _at.add(const Duration(minutes: 4))),
          SessionFlags(completionHoldAt: _at.add(const Duration(minutes: 4))),
        ]) {
          final h = _Harness(protocol)..flags(flags);
          h.wire.clock = _at.add(const Duration(minutes: 8, seconds: 59));
          await h.monitor.check();
          expect(h.wire.archives, isEmpty);
          h.wire.clock = _at.add(const Duration(minutes: 9));
          await h.monitor.check();
          expect(h.archived, ['ses_root']);
        }
      },
    );
  }

  test(
    'bounds batches, rotates blocked candidates and never overlaps',
    () async {
      final h = _Harness(OpencodeProtocol.v1);
      for (var i = 0; i < 9; i++) {
        h.wire.add('ses_$i');
        h.wire.statuses['ses_$i'] = {'type': 'retry'};
      }
      h.snapshot();
      final pending = Completer<void>();
      var held = false;
      h.wire.during = (call) async {
        if (call.path == '/session/ses_0' && !held) {
          held = true;
          await pending.future;
        }
      };
      final first = h.monitor.check();
      await _settle();
      final calls = h.wire.calls.length;
      await h.monitor.check();
      expect(h.wire.calls, hasLength(calls));
      pending.complete();
      await first;
      expect(
        h.wire.calls.where(
          (row) => RegExp(r'^/session/ses_[0-9]$').hasMatch(row.path),
        ),
        hasLength(8),
      );
      await h.monitor.check();
      await h.monitor.check();
      expect(h.archived, ['ses_root']);
    },
  );

  test('disconnect cancels timer and invalidates pending checks; reconnect resumes', () async {
    final h = _Harness(OpencodeProtocol.v1);
    final pending = Completer<void>();
    h.wire.during = (call) async {
      if (call.path == '/session/ses_root') await pending.future;
    };
    h.monitor.start();
    await _settle();
    h.shared = null;
    h.monitor.stop();
    pending.complete();
    await _settle();
    expect(h.timers.single.isActive, false);
    expect(h.wire.archives, isEmpty);
    h.wire.during = null;
    h.shared = h.native;
    h.monitor.start();
    await _settle();
    expect(h.archived, ['ses_root']);
  });

  test('unsupported archive and unknown preferences keep sessions', () async {
    final h = _Harness(OpencodeProtocol.v1);
    h.prefs = null;
    await h.monitor.check();
    expect(h.wire.calls, isEmpty);
    h.prefs = const SessionPreferences();
    h.wire.supported = false;
    await h.monitor.check();
    expect(h.wire.archives, isEmpty);
    expect(h.wire.calls.map((row) => row.path), ['/doc']);
  });

  test('phone routes and split selection both protect the viewed session', () {
    const key = (serverId: 'server', sessionId: 'ses_root');
    expect(
      idleArchiveOpenSessions(Uri.parse('/chat/session/server/ses_root'), null),
      {key},
    );
    expect(
      idleArchiveOpenSessions(
        Uri.parse('/servers/server/lanes/ses_root'),
        null,
      ),
      {key},
    );
    expect(idleArchiveOpenSessions(Uri.parse('/chat'), key), {key});
    expect(idleArchiveOpenSessions(Uri.parse('/chat'), null), isEmpty);
  });

  for (final protocol in OpencodeProtocol.values) {
    test(
      '$protocol manual restore and view timestamps survive restart; periodic sweep stops offline',
      () async {
        final wire = _Wire(protocol);
        final native = protocol == OpencodeProtocol.v1 ? _V1(wire) : _V2(wire);
        wire.rows['ses_root']!['time']['archived'] = _at.millisecondsSinceEpoch;
        final store = FakeSecureStore();
        final timers = <_Timer>[];
        late _Outbox outbox;
        final connection = NotifierProvider<_Connection, OpencodeClient?>(
          () => _Connection(native),
        );
        ProviderContainer create() => ProviderContainer(
          overrides: [
            autoSessionArchiveEnabledProvider.overrideWithValue(true),
            secureStoreProvider.overrideWithValue(store),
            laneClientProvider('server')
                .overrideWith((ref) => ref.watch(connection)),
            sseClientFactoryProvider.overrideWithValue(
              (uri) => FakeSseClient(uri),
            ),
            sessionCompletionSchedulerProvider.overrideWithValue((_) {}),
            staleLaneClockProvider.overrideWithValue(() => wire.clock),
            opencodeIdleArchiveTimerProvider.overrideWithValue((_, callback) {
              final timer = _Timer(callback);
              timers.add(timer);
              return timer;
            }),
            outboxControllerProvider('server')
                .overrideWith(() => outbox = _Outbox('server')),
            handoffControllerProvider('server')
                .overrideWith(() => _Handoff('server')),
          ],
        );
        var container = create();
        await container.read(sessionPreferencesProvider.future);
        var controller = container.read(
          lanesControllerProvider('server').notifier,
        );
        await _settle();
        await controller.refresh();
        await controller.archiveLane(
          container.read(lanesControllerProvider('server')).lanes['ses_root']!,
          restore: true,
        );
        final restoredAt = wire.clock;
        expect(
          container.read(sessionPreferencesProvider).requireValue.flags((
            serverId: 'server',
            sessionId: 'ses_root',
          )).completionHoldAt,
          restoredAt,
        );
        container.dispose();
        expect(timers.every((timer) => !timer.isActive), true);

        wire.clock = restoredAt.add(const Duration(minutes: 4, seconds: 59));
        container = create();
        addTearDown(() => container.dispose());
        await container.read(sessionPreferencesProvider.future);
        controller = container.read(lanesControllerProvider('server').notifier);
        await _settle();
        expect(wire.archives, isEmpty);
        final key = (serverId: 'server', sessionId: 'ses_root');
        container.read(selectedSessionProvider.notifier).select(key);
        await _settle();
        wire.clock = restoredAt.add(const Duration(minutes: 10));
        timers.last.fire();
        await _settle();
        expect(wire.archives, isEmpty);
        expect(
          container
              .read(sessionPreferencesProvider)
              .requireValue
              .flags(key)
              .lastInteractedAt,
          wire.clock,
        );
        container.read(selectedSessionProvider.notifier).select(null);
        await _settle();
        final lastView = wire.clock;
        expect(
          container
              .read(sessionPreferencesProvider)
              .requireValue
              .flags(key)
              .lastInteractedAt,
          lastView,
        );

        wire.clock = lastView.add(const Duration(minutes: 5));
        for (final guard in ['unloaded', 'outbox', 'handoff']) {
          outbox.set(
            OutboxState(
              loaded: guard != 'unloaded',
              items: guard == 'outbox'
                  ? [
                      OutboxItem(
                        serverId: 'server',
                        sessionId: 'ses_root',
                        directory: '/p',
                        messageId: 'pending',
                        text: 'Tin chờ',
                        createdAt: wire.clock,
                      ),
                    ]
                  : [],
            ),
          );
          (container.read(
            handoffControllerProvider('server').notifier,
          ) as _Handoff).set(guard == 'handoff');
          timers.last.fire();
          await _settle();
          expect(wire.archives, isEmpty, reason: guard);
        }
        outbox.set(OutboxState(loaded: true));
        (container.read(
          handoffControllerProvider('server').notifier,
        ) as _Handoff).set(false);
        timers.last.fire();
        await _settle();
        expect(wire.archives, hasLength(1));
        expect(
          container
              .read(lanesControllerProvider('server'))
              .lanes['ses_root']!
              .archivedBy,
          'auto',
        );
        container.read(connection.notifier).disconnect();
        await _settle();
        expect(timers.last.isActive, false);
      },
    );
  }
}
