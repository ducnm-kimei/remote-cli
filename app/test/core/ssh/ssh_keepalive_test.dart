import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/ssh/ssh_keepalive.dart';

void main() {
  testWidgets('15 second pings disconnect after two consecutive timeouts', (
    tester,
  ) async {
    var pings = 0;
    var losses = 0;
    final monitor = SshKeepalive(
      ping: () {
        pings++;
        return Completer<void>().future;
      },
      onLost: () => losses++,
    )..start();
    await tester.pump(const Duration(seconds: 15));
    expect(pings, 1);
    await tester.pump(const Duration(seconds: 10));
    expect(losses, 0);
    await tester.pump(const Duration(seconds: 5));
    expect(pings, 2);
    await tester.pump(const Duration(seconds: 10));
    expect(losses, 1);
    await tester.pump(const Duration(minutes: 1));
    expect(pings, 2);
    monitor.stop();
  });

  testWidgets(
    'a successful reply resets failures; stopping ignores late failures',
    (tester) async {
      var failing = true;
      var losses = 0;
      final monitor = SshKeepalive(
        ping: () async {
          if (failing) throw StateError('Ping failed');
        },
        onLost: () => losses++,
      )..start();
      await tester.pump(const Duration(seconds: 15));
      failing = false;
      await tester.pump(const Duration(seconds: 15));
      failing = true;
      await tester.pump(const Duration(seconds: 15));
      expect(losses, 0);
      monitor.stop();
      await tester.pump(const Duration(minutes: 1));
      expect(losses, 0);
    },
  );
}
