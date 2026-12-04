import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/router.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/widget_helpers.dart';

void main() {
  late ProviderContainer container;
  late FakeConnectionManager manager;

  setUp(() {
    manager = FakeConnectionManager();
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
      ],
    );
    addTearDown(container.dispose);
  });

  testWidgets(
    'banner expires after four seconds and a new notice resets the timer',
    (tester) async {
      await pumpTestApp(tester, container);
      final banners = container.read(notificationBannerProvider.notifier);
      banners.show(const InAppNotice(title: 'Agent hoàn tất', body: 'Đã xong'));
      await tester.pump();
      expect(find.text('Đã xong'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      banners.show(const InAppNotice(title: 'Agent hỏi', body: 'Bạn chọn gì?'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Bạn chọn gì?'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(NotificationBanner), findsNothing);
    },
  );

  testWidgets(
    'tap banner connects correct server and opens correct lane; close dismisses',
    (tester) async {
      await pumpTestApp(tester, container);
      final banners = container.read(notificationBannerProvider.notifier);
      banners.show(
        const InAppNotice(
          title: 'Xin quyền',
          target: NotificationPayload(serverId: 'server-2', sessionId: 'ses_2'),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Xin quyền'));
      await tester.pumpAndSettle();
      expect(
        container.read(routerProvider).routeInformationProvider.value.uri.path,
        '/servers/server-2/lanes/ses_2',
      );
      expect(manager.connectCalls, contains('server-2'));
      expect(find.byType(NotificationBanner), findsNothing);
      banners.show(const InAppNotice(title: 'Có lỗi'));
      await tester.pump();
      await tester.tap(find.byTooltip('Đóng thông báo'));
      await tester.pump();
      expect(find.byType(NotificationBanner), findsNothing);
    },
  );
}
