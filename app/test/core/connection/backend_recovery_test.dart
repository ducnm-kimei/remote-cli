import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/backend_recovery.dart';

void main() {
  testWidgets('an attempt whose stream stays silent is tried again', (
    tester,
  ) async {
    var retries = 0, failures = 0;
    final recovery = BackendRecovery(
      retry: () async => retries++,
      onFailure: () => failures++,
      log: (_) {},
    );
    addTearDown(recovery.close);
    recovery.failed();
    await tester.pump(const Duration(seconds: 1));
    expect(retries, 1);
    await tester.pump(const Duration(seconds: 20));
    expect(failures, 2);
    expect(recovery.stalled, isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(retries, 2);
    recovery.connected();
    await tester.pump(const Duration(minutes: 1));
    expect(retries, 2);
  });

  testWidgets('an attempt that never returns does not end retrying', (
    tester,
  ) async {
    var retries = 0;
    final recovery = BackendRecovery(
      retry: () {
        retries++;
        return Completer<void>().future;
      },
      onFailure: () {},
      log: (_) {},
    );
    addTearDown(recovery.close);
    recovery.failed();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 20));
    await tester.pump(const Duration(seconds: 2));
    expect(retries, 2);
    recovery.close();
    await tester.pump(const Duration(minutes: 1));
  });

  test('a refused cleanup backs off until something changes', () {
    final backoff = RetryBackoff();
    for (final seconds in [5, 10, 20, 40, 80, 160, 300, 300]) {
      expect(backoff.current, Duration(seconds: seconds));
      backoff.advance();
    }
    backoff.reset();
    expect(backoff.current, const Duration(seconds: 5));
  });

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
      for (final seconds in [1, 2, 5, 10, 10, 10]) {
        final previous = retries;
        await tester.pump(Duration(seconds: seconds));
        expect(retries, previous + 1);
      }
      expect(logs.map((line) => line.split('delayMs=').last), [
        '1000',
        '2000',
        '5000',
        '10000',
        '10000',
        '10000',
        '10000',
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
