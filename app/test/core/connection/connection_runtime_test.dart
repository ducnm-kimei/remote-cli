import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/connection_runtime.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class RuntimeManager extends FakeConnectionManager {
  final networks = <List<ConnectivityResult>>[];
  @override
  void networkChanged(List<ConnectivityResult> results) =>
      networks.add(results);
}

void main() {
  testWidgets(
    'foreground probes immediately, network changes forward, all ready servers retain lanes',
    (tester) async {
      final network = StreamController<List<ConnectivityResult>>.broadcast();
      final manager = RuntimeManager();
      final retained = <String>[];
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          connectivityEventsProvider.overrideWithValue(network.stream),
          lanesControllerProvider.overrideWith2((id) {
            retained.add(id);
            return FakeLanesController(id, LaneState());
          }),
        ],
      );
      container.read(connectionRuntimeProvider);
      await tester.pump();
      network.add([ConnectivityResult.mobile]);
      await tester.pump();
      expect(manager.networks, [
        [ConnectivityResult.mobile],
      ]);
      manager.emit('a', const ServerConnection(status: ConnectionStatus.ready));
      manager.emit('b', const ServerConnection(status: ConnectionStatus.ready));
      await tester.pump();
      expect(retained.toSet(), {'a', 'b'});
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(manager.healthChecks, 1);
      container.dispose();
      expect(network.hasListener, isFalse);
      await network.close();
    },
  );
}
