import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/settings/app_settings.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_secure_store.dart';

void main() {
  test('fresh settings enable new lanes, requests, errors, completion and handoff; progress is off', () {
    const settings = AppSettings();
    expect(settings.disabledFor('server'), {NotificationKind.progress});
    expect(settings.needsNotificationDefaultsMigration, false);
  });

  test('legacy global and server notifications migrate once; subsequent choices survive reload', () async {
    final store = FakeSecureStore();
    store.values[SettingsController.storageKey] = jsonEncode({
      'disabledKinds': ['created', 'question', 'error'],
      'serverDisabledKinds': {
        'a': [],
        'b': ['created', 'idle', 'permission'],
      },
      'keepBackgroundConnection': true,
      'notificationPermissionRequested': true,
      'autoConnectOnLaunch': false,
      'agentStepProgress': false,
      'lastConnectedServerIds': ['a', 'b'],
    });
    ProviderContainer open() => ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    final first = open();
    addTearDown(first.dispose);
    final migrated = await first.read(settingsControllerProvider.future);
    for (final id in ['a', 'b', 'new']) {
      expect(migrated.disabledFor(id), AppSettings.defaultDisabledKinds);
      expect(
        migrated.disabledFor(id),
        isNot(contains(NotificationKind.created)),
      );
    }
    expect(store.writeCount, 1);
    expect(migrated.keepBackgroundConnection, true);
    expect(migrated.notificationPermissionRequested, true);
    expect(migrated.autoConnectOnLaunch, false);
    expect(migrated.agentStepProgress, false);
    expect(migrated.lastConnectedServerIds, {'a', 'b'});
    expect(migrated.needsNotificationDefaultsMigration, false);

    final controller = first.read(settingsControllerProvider.notifier);
    await controller.setKind(NotificationKind.created, false);
    await controller.setKind(NotificationKind.progress, true, serverId: 'a');
    await controller.setKind(NotificationKind.question, false, serverId: 'b');
    final saved = store.values[SettingsController.storageKey];
    final writes = store.writeCount;
    final restarted = open();
    addTearDown(restarted.dispose);
    final restored = await restarted.read(settingsControllerProvider.future);
    expect(restored.encode(), AppSettings.decode(saved!).encode());
    expect(store.writeCount, writes);
    expect(restored.disabledKinds, {
      NotificationKind.created,
      NotificationKind.progress,
    });
    expect(restored.disabledFor('a'), isEmpty);
    expect(restored.disabledFor('b'), {
      ...AppSettings.defaultDisabledKinds,
      NotificationKind.question,
    });
  });

  test('version 1 settings enable new lanes once while preserving other notification choices', () async {
    final store = FakeSecureStore();
    store.values[SettingsController.storageKey] = jsonEncode({
      'notificationDefaultsVersion': 1,
      'disabledKinds': ['created', 'progress', 'error'],
      'serverDisabledKinds': {
        'a': ['created', 'progress', 'idle'],
        'b': [],
      },
    });
    ProviderContainer open() => ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    final first = open();
    addTearDown(first.dispose);
    final migrated = await first.read(settingsControllerProvider.future);
    expect(migrated.disabledKinds, {
      NotificationKind.progress,
      NotificationKind.error,
    });
    expect(migrated.disabledFor('a'), {
      NotificationKind.progress,
      NotificationKind.idle,
    });
    expect(migrated.disabledFor('b'), isEmpty);
    expect(
      migrated.notificationDefaultsVersion,
      AppSettings.currentNotificationDefaultsVersion,
    );
    expect(store.writeCount, 1);

    final controller = first.read(settingsControllerProvider.notifier);
    await controller.setKind(NotificationKind.created, false);
    await controller.setKind(NotificationKind.created, false, serverId: 'a');
    final writes = store.writeCount;
    final restarted = open();
    addTearDown(restarted.dispose);
    final restored = await restarted.read(settingsControllerProvider.future);
    expect(restored.disabledKinds, {
      ...migrated.disabledKinds,
      NotificationKind.created,
    });
    expect(restored.disabledFor('a'), {
      ...migrated.disabledFor('a'),
      NotificationKind.created,
    });
    expect(restored.disabledFor('b'), isEmpty);
    expect(store.writeCount, writes);
  });

  test('a failed migration is retried without marking the legacy settings migrated', () async {
    final store = FakeSecureStore()
      ..failNextWriteForKey = SettingsController.storageKey;
    store.values[SettingsController.storageKey] = '{}';
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await expectLater(
      container.read(settingsControllerProvider.future),
      throwsStateError,
    );
    expect(store.values[SettingsController.storageKey], '{}');
    container.invalidate(settingsControllerProvider);
    final retried = await container.read(settingsControllerProvider.future);
    expect(retried.disabledKinds, AppSettings.defaultDisabledKinds);
    expect(retried.needsNotificationDefaultsMigration, false);
  });
}
