import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/lanes/bridge_health_monitor.dart';

void main() {
  test(
    'three consecutive timeouts notify once and a success clears it',
    () async {
      final reported = <bool>[];
      var healthy = false;
      final monitor = BridgeHealthMonitor(
        probe: () async => healthy,
        onUnresponsive: reported.add,
        timerFactory: (_, _) => Timer(const Duration(days: 1), () {}),
      );
      addTearDown(monitor.stop);
      for (var index = 0; index < 3; index++) {
        expect(await monitor.check(), isFalse);
      }
      expect(reported, [true]);
      healthy = true;
      expect(await monitor.check(), isTrue);
      expect(reported, [true, false]);
      healthy = false;
      for (var index = 0; index < 3; index++) {
        await monitor.check();
      }
      expect(reported, [true, false, true]);
    },
  );

  test(
    'a thrown probe counts as a timeout and never restarts the bridge',
    () async {
      var calls = 0;
      final monitor = BridgeHealthMonitor(
        probe: () async {
          calls++;
          throw StateError('timeout');
        },
        onUnresponsive: (_) {},
        threshold: 2,
        timerFactory: (_, _) => Timer(const Duration(days: 1), () {}),
      );
      addTearDown(monitor.stop);
      await monitor.check();
      await monitor.check();
      expect(calls, 2);
    },
  );
}
