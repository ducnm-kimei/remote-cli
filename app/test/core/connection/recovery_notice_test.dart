import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/recovery_notice.dart';

import '../../support/fake_connection_manager.dart';

void main() {
  testWidgets('resume without connection UI does not retain a timer', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(resumeGraceProvider.notifier).start();
    expect(container.read(resumeGraceProvider), isNotNull);
    await tester.pump();
  });

  testWidgets('leaving connection UI cancels the grace refresh timer', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(
          () => FakeConnectionManager({
            'server': const ServerConnection(status: ConnectionStatus.ready),
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(resumeGraceProvider.notifier).start();
    var recovering = false;
    final notice = UncontrolledProviderScope(
      container: container,
      child: Consumer(
        builder: (context, ref, child) {
          recovering = ref.watch(recoveryNoticeProvider('server'));
          return const SizedBox();
        },
      ),
    );
    await tester.pumpWidget(notice);
    expect(recovering, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    // The app-lifetime deadline survives navigation; only the UI timer is gone.
    expect(container.read(resumeGraceProvider), isNotNull);
    await tester.pumpWidget(notice);
    expect(recovering, isTrue);
    await tester.pump(const Duration(seconds: 10));
    expect(recovering, isFalse);
  });

  testWidgets('resume hides only temporary errors for ten seconds', (
    tester,
  ) async {
    final manager = FakeConnectionManager();
    final container = ProviderContainer(
      overrides: [connectionManagerProvider.overrideWith(() => manager)],
    );
    addTearDown(container.dispose);
    container.read(connectionManagerProvider);
    container.listen(recoveryNoticeProvider('server'), (_, _) {});
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    final grace = container.read(resumeGraceProvider.notifier);
    grace.start();
    bool recovering() => container.read(recoveryNoticeProvider('server'));
    const error =
        'rc-bridge: luồng sự kiện của CLI bị gián đoạn. Đang thử lại…';
    expect(hideRecoveryError(error, recovering()), isTrue);
    expect(
      hideRecoveryError(
        'Không tải được danh sách: xác thực thất bại',
        recovering(),
      ),
      isFalse,
    );
    await tester.pump(const Duration(seconds: 9));
    expect(hideRecoveryError(error, recovering()), isTrue);
    await tester.pump(const Duration(seconds: 1));
    expect(hideRecoveryError(error, recovering()), isFalse);
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.reconnecting),
    );
    expect(hideRecoveryError(error, recovering()), isTrue);
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.ready),
    );
    expect(hideRecoveryError(error, recovering()), isFalse);
    grace.start();
    manager.emit(
      'server',
      const ServerConnection(status: ConnectionStatus.failed),
    );
    expect(recovering(), isFalse);
    await tester.pump(const Duration(seconds: 10));
  });
}
