import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/local_notifier.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/settings/app_settings.dart';

import '../../support/fake_notification_gateway.dart';
import '../../support/fake_secure_store.dart';
import '../../support/widget_helpers.dart';

void main() {
  late FakeNotificationGateway gateway;
  late FakeSecureStore store;
  late ProviderContainer container;
  final enable = find.byKey(const ValueKey('notification-permission-enable'));
  final retry = find.byKey(const ValueKey('notification-permission-retry'));

  setUp(() {
    gateway = FakeNotificationGateway();
    store = FakeSecureStore();
    container = ProviderContainer(
      overrides: [
        notificationGatewayProvider.overrideWithValue(gateway),
        secureStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(container.dispose);
  });

  testWidgets(
    'unasked OS permission can be enabled in settings despite the legacy flag',
    (tester) async {
      const saved = AppSettings(notificationPermissionRequested: true);
      store.values['settings.v1'] = saved.encode();
      await pumpTestApp(tester, container, location: '/settings');
      await tester.ensureVisible(enable);
      await tester.pumpAndSettle();
      expect(find.text('Chưa được cấp quyền'), findsOneWidget);
      expect(find.text('Bật thông báo'), findsOneWidget);
      expect(gateway.permissionRequests, 0);
      await tester.tap(enable);
      await tester.pumpAndSettle();
      expect(gateway.permissionRequests, 1);
      expect(find.text('Đã được cấp quyền'), findsOneWidget);
      expect(enable, findsNothing);
      expect(store.values['settings.v1'], saved.encode());
    },
  );

  testWidgets(
    'granted OS permission displays its real status without an enable button',
    (tester) async {
      gateway.permissionState = NotificationPermissionState.granted;
      await pumpTestApp(tester, container, location: '/settings');
      expect(find.text('Đã được cấp quyền'), findsOneWidget);
      expect(enable, findsNothing);
      expect(gateway.permissionRequests, 0);
    },
  );

  testWidgets(
    'denial opens phone settings and refreshes when the app resumes',
    (tester) async {
      gateway.permissionState = NotificationPermissionState.denied;
      await pumpTestApp(tester, container, location: '/settings');
      await tester.ensureVisible(enable);
      await tester.pumpAndSettle();
      expect(find.text('Mở Cài đặt thông báo'), findsOneWidget);
      await tester.tap(enable);
      await tester.pumpAndSettle();
      expect(gateway.permissionRequests, 0);
      expect(gateway.settingsOpened, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      gateway.permissionState = NotificationPermissionState.granted;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('Đã được cấp quyền'), findsOneWidget);
      expect(enable, findsNothing);
    },
  );

  testWidgets(
    'request failure keeps permission retryable and reports an actionable error',
    (tester) async {
      gateway.onRequest = () async => throw StateError('Request failed');
      await pumpTestApp(tester, container, location: '/settings');
      await tester.ensureVisible(enable);
      await tester.pumpAndSettle();
      await tester.tap(enable);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Không bật được thông báo. Hãy thử lại hoặc mở Cài đặt của điện thoại → Remote CLI.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Đóng'));
      await tester.pumpAndSettle();
      expect(find.text('Không đọc được quyền thông báo'), findsOneWidget);
      gateway.onRequest = null;
      await tester.ensureVisible(retry);
      await tester.pumpAndSettle();
      await tester.tap(retry);
      await tester.pumpAndSettle();
      await tester.tap(enable);
      await tester.pumpAndSettle();
      expect(gateway.permissionRequests, 2);
      expect(find.text('Đã được cấp quyền'), findsOneWidget);
    },
  );

  testWidgets(
    'repeated taps cannot overlap an outstanding OS permission request',
    (tester) async {
      final answer = Completer<bool>();
      gateway.onRequest = () => answer.future;
      await pumpTestApp(tester, container, location: '/settings');
      await tester.ensureVisible(enable);
      await tester.pumpAndSettle();
      await tester.tap(enable);
      await tester.pump();
      await tester.tap(enable);
      await tester.pump();
      expect(gateway.permissionRequests, 1);
      gateway.permissionState = NotificationPermissionState.granted;
      answer.complete(true);
      await tester.pumpAndSettle();
      expect(gateway.permissionRequests, 1);
      expect(find.text('Đã được cấp quyền'), findsOneWidget);
    },
  );
}
