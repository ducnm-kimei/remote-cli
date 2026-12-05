import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/settings/app_settings.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_secure_store.dart';

void main() {
  test('stale lane protection defaults on at sixty minutes', () {
    const settings = AppSettings();

    expect(settings.autoStopStaleLanes, isTrue);
    expect(settings.staleLaneThresholdMinutes, 60);
    expect(
      settings.disabledFor('server'),
      isNot(contains(NotificationKind.stale)),
    );
    expect(AppSettings.decode('{}').staleLaneThresholdMinutes, 60);
  });

  test(
    'stale lane controls persist and reject unsupported thresholds',
    () async {
      final store = FakeSecureStore();
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      final controller = container.read(settingsControllerProvider.notifier);
      await container.read(settingsControllerProvider.future);

      await controller.setAutoStopStaleLanes(false);
      await controller.setStaleLaneThresholdMinutes(30);
      final restored = AppSettings.decode(store.values['settings.v1']!);

      expect(restored.autoStopStaleLanes, isFalse);
      expect(restored.staleLaneThresholdMinutes, 30);
      expect(
        () => controller.setStaleLaneThresholdMinutes(45),
        throwsArgumentError,
      );
    },
  );
}
