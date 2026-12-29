import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_preferences.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

final _archived = DateTime.utc(2026, 12, 23, 9, 33);
final _now = DateTime.utc(2026, 12, 23, 9, 40);

class _Client extends FakeLaneClient {
  _Client({DateTime? updatedAt, this.stillArchived = false}) {
    projectList = [OpencodeProject(id: 'p', worktree: '/fixture')];
    sessionLists['/fixture'] = [
      OpencodeSession(
        id: 'ses_leader',
        directory: '/fixture',
        projectId: 'p',
        title: 'Leader',
        updatedAt: updatedAt ?? _archived,
        archivedAt: _archived,
      ),
    ];
  }
  final bool stillArchived;
  bool failRestore = false;
  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    final value = await super.updateSession(
      id,
      directory: directory,
      title: title,
      archivedAt: archivedAt,
      restore: restore,
    );
    if (failRestore) throw StateError('network');
    if (!stillArchived) sessionLists[directory] = [value];
    return stillArchived
        ? OpencodeSession(
            id: id,
            directory: directory,
            projectId: 'p',
            title: value.title,
            updatedAt: value.updatedAt,
            archivedAt: _archived,
          )
        : value;
  }
}

String _flags(Map<String, dynamic> flags) => jsonEncode({
  sessionStorageKey((serverId: 'server', sessionId: 'ses_leader')): flags,
});

Future<(ProviderContainer, _Client)> _start(
  _Client client, {
  Map<String, dynamic>? flags,
  FakeSecureStore? store,
}) async {
  store ??= FakeSecureStore();
  if (flags != null) store.values['ui.sessions.v1'] = _flags(flags);
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(store),
      laneClientProvider('server').overrideWithValue(client),
      sseClientFactoryProvider.overrideWithValue(
        (uri) => FakeSseClient(Uri.parse('http://127.0.0.1:1')),
      ),
      staleLaneClockProvider.overrideWithValue(() => _now),
    ],
  );
  addTearDown(container.dispose);
  await container.read(sessionPreferencesProvider.future);
  container.read(lanesControllerProvider('server'));
  await Future<void>.delayed(Duration.zero);
  await container.read(lanesControllerProvider('server').notifier).refresh();
  for (var i = 0; i < 40; i++) {
    await Future<void>.delayed(Duration.zero);
  }
  return (container, client);
}

Iterable<bool> _restores(_Client client) =>
    client.updates.where((row) => row.restore).map((row) => row.restore);

void main() {
  test('auto-archived session that is busy again is restored', () async {
    final client = _Client()
      ..statuses['ses_leader'] = const OpencodeSessionStatus(type: 'busy');
    final (container, _) = await _start(
      client,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
      },
    );
    expect(_restores(client), hasLength(1));
    expect(
      container
          .read(lanesControllerProvider('server'))
          .lanes['ses_leader']!
          .archivedAt,
      isNull,
    );
    final flags = container.read(sessionPreferencesProvider).requireValue.flags(
      (serverId: 'server', sessionId: 'ses_leader'),
    );
    expect(flags.autoArchived, isFalse);
    expect(flags.autoRestoreAttempts, 0);
  });

  test('a message newer than the archive time restores it', () async {
    final client = _Client(
      updatedAt: _archived.add(const Duration(minutes: 2)),
    );
    await _start(
      client,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
      },
    );
    expect(_restores(client), hasLength(1));
  });

  test('without an archive mark only live activity restores', () async {
    final client = _Client(
      updatedAt: _archived.add(const Duration(minutes: 2)),
    );
    await _start(client, flags: {'autoArchived': true});
    expect(_restores(client), isEmpty);
  });

  test('the archive own update does not count as new activity', () async {
    final client = _Client(
      updatedAt: _archived.add(const Duration(seconds: 1)),
    );
    await _start(
      client,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
      },
    );
    expect(_restores(client), isEmpty);
  });

  test('a manual archive (no auto flag) is never restored', () async {
    final client = _Client(updatedAt: _archived.add(const Duration(minutes: 2)))
      ..statuses['ses_leader'] = const OpencodeSessionStatus(type: 'busy');
    await _start(client);
    await _start(
      _Client(updatedAt: _archived.add(const Duration(minutes: 2))),
      flags: {'archived': true, 'autoArchived': false},
    );
    expect(_restores(client), isEmpty);
  });

  test('retries are bounded and survive an app restart', () async {
    final store = FakeSecureStore();
    final client = _Client(updatedAt: _archived.add(const Duration(minutes: 2)))
      ..failRestore = true;
    // Backoff blocks an immediate second try within one app run.
    var (container, _) = await _start(
      client,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
      },
      store: store,
    );
    expect(_restores(client), hasLength(1));
    var flags = container.read(sessionPreferencesProvider).requireValue.flags((
      serverId: 'server',
      sessionId: 'ses_leader',
    ));
    expect(flags.autoRestoreAttempts, 1);
    expect(flags.autoRestoreAt, _now);
    expect(
      jsonDecode(store.values['ui.sessions.v1']!)
          .values
          .single['autoRestoreAttempts'],
      1,
    );
    // Exhausted attempts persisted by a previous run: no further PATCH.
    final exhausted = _Client(
      updatedAt: _archived.add(const Duration(minutes: 2)),
    );
    await _start(
      exhausted,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
        'autoRestoreAttempts': 3,
      },
    );
    expect(_restores(exhausted), isEmpty);
    // An attempt long ago (past the backoff) is retried.
    final later = _Client(updatedAt: _archived.add(const Duration(minutes: 2)));
    await _start(
      later,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
        'autoRestoreAttempts': 2,
        'autoRestoreAt': _now
            .subtract(const Duration(minutes: 5))
            .toIso8601String(),
      },
    );
    expect(_restores(later), hasLength(1));
  });

  test('a restore the server ignores counts as a failed attempt', () async {
    final client = _Client(
      updatedAt: _archived.add(const Duration(minutes: 2)),
      stillArchived: true,
    );
    final (container, _) = await _start(
      client,
      flags: {
        'autoArchived': true,
        'autoArchiveMark': _archived.toIso8601String(),
      },
    );
    final flags = container.read(sessionPreferencesProvider).requireValue.flags(
      (serverId: 'server', sessionId: 'ses_leader'),
    );
    expect(flags.autoArchived, isTrue);
    expect(flags.autoRestoreAttempts, 1);
  });
}
