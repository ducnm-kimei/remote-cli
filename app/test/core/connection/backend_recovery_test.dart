import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/backend_recovery.dart';

void main() {
  testWidgets(
    'flapping SSE backs off to the cap and coalesces duplicate failures',
    (tester) async {
      var retries = 0;
      final logs = <String>[];
      late BackendRecovery recovery;
      recovery = BackendRecovery(
        retry: () async {
          retries++;
          recovery.connected();
          recovery.failed();
        },
        onFailure: () {},
        log: logs.add,
      );
      addTearDown(recovery.close);
      recovery.failed();
      recovery.failed();
      expect(logs, hasLength(1));
      for (final seconds in [1, 2, 5, 10, 30, 30]) {
        final previous = retries;
        await tester.pump(Duration(seconds: seconds));
        expect(retries, previous + 1);
      }
      expect(logs.map((line) => line.split('delayMs=').last), [
        '1000',
        '2000',
        '5000',
        '10000',
        '30000',
        '30000',
        '30000',
      ]);
      final previous = retries;
      recovery.retryNow();
      await tester.pump();
      expect(retries, previous + 1);
      recovery.close();
      await tester.pump(const Duration(minutes: 1));
      expect(retries, previous + 1);
    },
  );

  testWidgets('a timer firing during a slow attempt does not end retrying', (
    tester,
  ) async {
    var retries = 0;
    late BackendRecovery recovery;
    recovery = BackendRecovery(
      retry: () async {
        retries++;
        // The replaced stream reports its closure while the health check is
        // slow; the new stream then fails to open.
        if (retries == 1) recovery.failed();
        await Future<void>.delayed(const Duration(seconds: 6));
        recovery.failed();
      },
      onFailure: () {},
      log: (_) {},
    );
    addTearDown(recovery.close);
    recovery.failed();
    await tester.pump(const Duration(seconds: 1));
    expect(retries, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(retries, 1, reason: 'attempts never overlap');
    for (var second = 0; second < 40; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(retries, greaterThanOrEqualTo(3));
    recovery.close();
    await tester.pump(const Duration(minutes: 1));
  });
}
