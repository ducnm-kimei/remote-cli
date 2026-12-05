import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/settings/app_settings.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_secure_store.dart';
import '../../support/widget_helpers.dart';

void main() {
  testWidgets(
    'stale lane settings expose the default switch and all thresholds',
    (tester) async {
      final store = FakeSecureStore();
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      await pumpTestApp(tester, container, location: '/settings');
      final autoStop = find.byKey(const ValueKey('auto-stop-stale-lanes'));
      await Scrollable.ensureVisible(tester.element(autoStop), alignment: .5);
      await tester.pumpAndSettle();
      expect(find.text('LANE TREO'), findsOneWidget);
      expect(tester.widget<CupertinoSwitch>(autoStop).value, isTrue);
      await tester.tap(autoStop);
      await tester.pumpAndSettle();
      final threshold = find.byKey(const ValueKey('stale-lane-threshold'));
      await Scrollable.ensureVisible(tester.element(threshold), alignment: .5);
      await tester.pumpAndSettle();
      expect(find.text('60 phút'), findsOneWidget);
      await tester.tap(threshold);
      await tester.pumpAndSettle();
      for (final minutes in [15, 30, 60, 120]) {
        expect(
          find.descendant(
            of: find.byType(CupertinoActionSheet),
            matching: find.text('$minutes phút'),
          ),
          findsOneWidget,
        );
      }
      await tester.tap(find.text('30 phút'));
      await tester.pumpAndSettle();
      final saved = AppSettings.decode(store.values['settings.v1']!);
      expect(saved.autoStopStaleLanes, isFalse);
      expect(saved.staleLaneThresholdMinutes, 30);
    },
  );

  testWidgets(
    'settings gear opens screen, toggles persist and restore after restart',
    (tester) async {
      final store = FakeSecureStore();
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      await pumpTestApp(tester, container);
      await tester.tap(find.byTooltip('Cài đặt'));
      await tester.pumpAndSettle();
      expect(find.text('Cài đặt'), findsWidgets);
      for (final kind in NotificationKind.values) {
        if (kind == NotificationKind.permission) continue;
        final finder = find.byKey(ValueKey('notification-${kind.name}'));
        await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
        await tester.pumpAndSettle();
        final enabled = kind != NotificationKind.progress;
        expect(tester.widget<CupertinoSwitch>(finder).value, enabled);
        await tester.tap(finder);
        await tester.pumpAndSettle();
        expect(tester.widget<CupertinoSwitch>(finder).value, !enabled);
      }
      final keeper = find.byKey(const ValueKey('keep-background-connection'));
      await Scrollable.ensureVisible(tester.element(keeper), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(keeper);
      await tester.pumpAndSettle();
      final autoConnect = find.byKey(const ValueKey('auto-connect-on-launch'));
      await Scrollable.ensureVisible(
        tester.element(autoConnect),
        alignment: .5,
      );
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(autoConnect).value, isTrue);
      await tester.tap(autoConnect);
      await tester.pumpAndSettle();
      final saved = AppSettings.decode(store.values['settings.v1']!);
      expect(
        saved.disabledKinds,
        NotificationKind.values.toSet().difference(
          AppSettings.defaultDisabledKinds,
        ),
      );
      expect(saved.keepBackgroundConnection, isTrue);
      expect(saved.autoConnectOnLaunch, isFalse);
      final progress = find.byKey(const ValueKey('agent-step-progress'));
      await Scrollable.ensureVisible(tester.element(progress), alignment: .5);
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(progress).value, isTrue);
      await tester.tap(progress);
      await tester.pumpAndSettle();
      expect(
        AppSettings.decode(store.values['settings.v1']!).agentStepProgress,
        isFalse,
      );
      final restarted = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(restarted.dispose);
      final restored = await restarted.read(settingsControllerProvider.future);
      expect(
        restored.encode(),
        saved.copyWith(agentStepProgress: false).encode(),
      );
    },
  );

  testWidgets(
    'failed settings write keeps previous switch and shows retry message',
    (tester) async {
      final store = FakeSecureStore()..failNextWriteForKey = 'settings.v1';
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      await pumpTestApp(tester, container, location: '/settings');
      final idle = find.byKey(const ValueKey('notification-idle'));
      await Scrollable.ensureVisible(tester.element(idle), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(idle);
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoSwitch>(idle).value, isTrue);
      expect(find.text('Không lưu được cài đặt. Hãy thử lại.'), findsOneWidget);
    },
  );

  test('global defaults, server overrides and simultaneous settings writes are retained', () async {
    final store = FakeSecureStore();
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    await container.read(settingsControllerProvider.future);
    final controller = container.read(settingsControllerProvider.notifier);
    await Future.wait([
      controller.setKind(NotificationKind.idle, false),
      controller.setKeepBackground(true),
      controller.markNotificationPermissionRequested(),
    ]);
    await controller.setKind(NotificationKind.question, false, serverId: 'a');
    final settings = AppSettings.decode(store.values['settings.v1']!);
    expect(settings.disabledFor('a'), {
      ...AppSettings.defaultDisabledKinds,
      NotificationKind.idle,
      NotificationKind.question,
    });
    expect(settings.disabledFor('b'), {
      ...AppSettings.defaultDisabledKinds,
      NotificationKind.idle,
    });
    expect(settings.keepBackgroundConnection, isTrue);
    expect(settings.notificationPermissionRequested, isTrue);
    await controller.useDefaults('a');
    expect(
      container.read(settingsControllerProvider).requireValue.disabledFor('a'),
      {...AppSettings.defaultDisabledKinds, NotificationKind.idle},
    );
  });
}
