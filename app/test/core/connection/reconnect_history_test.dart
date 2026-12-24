import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/reconnect_history.dart';
import 'package:remote_cli/core/connection/ssh_path.dart';
import 'package:remote_cli/core/storage/secure_store.dart';

import '../../support/fake_secure_store.dart';

void main() {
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
