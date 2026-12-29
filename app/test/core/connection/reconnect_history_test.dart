import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/reconnect_history.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/ssh_path.dart';
import 'package:remote_cli/core/storage/secure_store.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_connection_manager.dart';

void main() {
  test(
    'resume and full resync persist foreground, duration and safe reason',
    () async {
      final store = FakeSecureStore();
      final manager = FakeConnectionManager({
        'server': const ServerConnection(status: ConnectionStatus.ready),
      });
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(store),
          connectionManagerProvider.overrideWith(() => manager),
        ],
      );
      container.read(connectionManagerProvider);
      final history = container.read(
        reconnectHistoryProvider('server').notifier,
      );
      container.read(appForegroundProvider.notifier).set(false);
      history.record(
        SshPathEvent(SshPathKind.bulk, 'socket_closed', DateTime.now()),
      );
      container.read(appForegroundProvider.notifier).set(true);
      manager.appResumed(const Duration(seconds: 42));
      await manager.resyncAll(reason: 'manual_retry');
      history.record(
        SshPathEvent(
          SshPathKind.urgent,
          'server_reconnect',
          DateTime.now(),
          trigger: 'PRIVATE_DATA',
        ),
      );
      await history.saved;
      final rows = container.read(reconnectHistoryProvider('server'));
      expect(rows.first.inForeground, isFalse);
      expect(rows[1].reason, 'app_resumed');
      expect(rows[1].backgroundMilliseconds, 42000);
      expect(rows[1].inForeground, isTrue);
      expect(rows[2].reason, 'server_reconnect');
      expect(rows[2].trigger, 'manual_retry');
      expect(store.values.values.join(), isNot(contains('PRIVATE_DATA')));
      container.dispose();
      final restored = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(restored.dispose);
      restored.read(reconnectHistoryProvider('server'));
      await Future<void>.delayed(Duration.zero);
      final saved = restored.read(reconnectHistoryProvider('server'));
      expect(saved.first.inForeground, isFalse);
      expect(saved[1].backgroundMilliseconds, 42000);
      expect(saved[2].trigger, 'manual_retry');
    },
  );

  test(
    'reconnect history persists only bounded path, reason and timestamp',
    () async {
      final store = FakeSecureStore();
      ProviderContainer container() => ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      final first = container();
      final history = first.read(reconnectHistoryProvider('server').notifier);
      for (var index = 0; index < 110; index++) {
        history.record(
          SshPathEvent(
            SshPathKind.urgent,
            'silent_30s',
            DateTime.utc(2026, 12, 11, 0, 0, index),
          ),
        );
      }
      history.record(
        SshPathEvent(SshPathKind.bulk, 'PRIVATE_CONTENT', DateTime.utc(2026)),
      );
      await history.saved;
      expect(first.read(reconnectHistoryProvider('server')), hasLength(100));
      final raw = store.values['rc.connection.history.server']!;
      expect(raw, isNot(contains('PRIVATE_CONTENT')));
      first.dispose();
      final second = container();
      addTearDown(second.dispose);
      second.read(reconnectHistoryProvider('server'));
      for (var tick = 0; tick < 5; tick++) {
        await Future<void>.delayed(Duration.zero);
      }
      final restored = second.read(reconnectHistoryProvider('server'));
      expect(restored, hasLength(100));
      expect(restored.first.at, DateTime.utc(2026, 12, 11, 0, 0, 10));
      expect(restored.last.reason, 'silent_30s');
    },
  );
}
