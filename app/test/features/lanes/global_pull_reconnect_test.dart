import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

class _RefreshManager extends FakeConnectionManager {
  _RefreshManager(super.initial, this.events);
  final List<String> events;
  final resyncCalls = <({String id, bool force})>[];
  final gates = <String, Completer<void>>{};
  final failures = <String>{};
  void Function(String)? onReady;

  @override
  Future<void> resync(
    String serverId, {
    String reason = 'manual_retry',
    bool force = false,
  }) async {
    resyncCalls.add((id: serverId, force: force));
    events.add('resync:$serverId');
    await disconnect(serverId);
    await gates[serverId]?.future;
    if (failures.contains(serverId)) {
      emit(serverId, const ServerConnection(status: ConnectionStatus.failed));
      throw StateError('Fixture reconnect failed');
    }
    await connect(serverId);
    onReady?.call(serverId);
    emit(serverId, const ServerConnection(status: ConnectionStatus.ready));
    events.add('ready:$serverId');
  }
}

class _RefreshLanes extends FakeLanesController {
  _RefreshLanes(String serverId, this.trace) : super(serverId, LaneState());
  final List<String> trace;
  int scans = 0;
  bool throwScan = false;
  bool scanError = false;
  bool nextRefreshError = false;
  Completer<void>? scanGate;

  @override
  Future<void> scanAndRefresh() async {
    scans++;
    trace.add('scan:$serverId');
    await scanGate?.future;
    if (throwScan) throw StateError('Fixture scan failed');
    if (scanError) {
      emit(state.copyWith(error: 'Không quét được danh sách.'));
      return;
    }
    await refresh();
  }

  @override
  Future<void> refresh({bool silent = false}) async {
    refreshCalls++;
    trace.add('refresh:$serverId');
    if (nextRefreshError) {
      nextRefreshError = false;
      emit(state.copyWith(error: 'Không tải được danh sách.'));
    } else {
      emit(state.copyWith(clearError: true));
    }
  }
}

void main() {
  late ProviderContainer container;
  late _RefreshManager manager;
  late Map<String, _RefreshLanes> lanes;
  late List<String> events;
  late Map<String, int> bridgeBuilds;
  final scroll = find.byKey(const PageStorageKey('global-lanes-scroll'));

  Future<void> show(
    WidgetTester tester, {
    String? filter = 'mac',
    Map<String, ConnectionStatus>? statuses,
    Set<String> brokenBridge = const {},
  }) async {
    events = [];
    bridgeBuilds = {};
    final broken = {...brokenBridge};
    manager = _RefreshManager({
      for (final entry
          in (statuses ??
                  {
                    'mac': ConnectionStatus.ready,
                    'vps': ConnectionStatus.ready,
                  })
              .entries)
        entry.key: ServerConnection(status: entry.value),
    }, events)..onReady = broken.remove;
    lanes = {
      for (final id in ['mac', 'vps']) id: _RefreshLanes(id, events),
    };
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        for (final id in lanes.keys) ...[
          lanesControllerProvider(id).overrideWith(() => lanes[id]!),
          bridgeBackendsProvider(id).overrideWith((ref) async => null),
          bridgeTransportProvider(id).overrideWith((ref) async {
            bridgeBuilds.update(id, (count) => count + 1, ifAbsent: () => 1);
            events.add('bridge.open:$id');
            ref.onDispose(() => events.add('bridge.close:$id'));
            if (broken.contains(id)) {
              throw const BridgeOpenException(BridgeOpenStage.tunnel, 'tunnel');
            }
            return null;
          }),
        ],
      ],
    );
    addTearDown(container.dispose);
    for (final id in lanes.keys) {
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            testServer(id: id, name: id),
            secret: testPasswordSecret,
          );
      container.listen(bridgeTransportProvider(id), (_, _) {});
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: GlobalLanesScreen(initialServerId: filter)),
      ),
    );
    await tester.pumpAndSettle();
    for (final controller in lanes.values) {
      controller.refreshCalls = 0;
    }
    events.clear();
  }

  Future<void> pull(WidgetTester tester) async {
    await tester.drag(scroll, const Offset(0, 600));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  void expectRecovery(String id) {
    expect(manager.resyncCalls, contains((id: id, force: true)));
    expect(bridgeBuilds[id], 2);
    expect(lanes[id]!.refreshCalls, greaterThanOrEqualTo(1));
    expect(
      events.indexOf('ready:$id'),
      lessThan(events.indexOf('bridge.close:$id')),
    );
    expect(
      events.indexOf('bridge.close:$id'),
      lessThan(events.lastIndexOf('refresh:$id')),
    );
  }

  testWidgets(
    'empty healthy list can be pulled without reconnecting or rebuilding bridge',
    (tester) async {
      await show(tester);
      expect(find.text('Chưa có session nào'), findsOneWidget);
      await pull(tester);
      await tester.pumpAndSettle();
      expect(lanes['mac']!.scans, 1);
      expect(lanes['mac']!.refreshCalls, 1);
      expect(lanes['vps']!.scans, 0);
      expect(manager.resyncCalls, isEmpty);
      expect(manager.disconnectCalls, isEmpty);
      expect(bridgeBuilds, {'mac': 1, 'vps': 1});
    },
  );

  for (final status in [
    ConnectionStatus.failed,
    ConnectionStatus.reconnecting,
  ]) {
    testWidgets(
      'pull reconnects a filtered $status server even with no sessions',
      (tester) async {
        await show(
          tester,
          statuses: {'mac': status, 'vps': ConnectionStatus.ready},
        );
        await pull(tester);
        await tester.pumpAndSettle();
        expectRecovery('mac');
        expect(lanes['mac']!.scans, 0);
        expect(manager.resyncCalls, [(id: 'mac', force: true)]);
        expect(lanes['vps']!.refreshCalls, 0);
      },
    );
  }

  testWidgets(
    'ready server with bridge error reconnects instead of scanning a stale bridge',
    (tester) async {
      await show(tester, brokenBridge: {'mac'});
      expect(container.read(bridgeTransportProvider('mac')).hasError, isTrue);
      await pull(tester);
      await tester.pumpAndSettle();
      expectRecovery('mac');
      expect(lanes['mac']!.scans, 0);
      expect(container.read(bridgeTransportProvider('mac')).hasError, isFalse);
    },
  );

  for (final failure in ['scan throws', 'scan error', 'refresh error']) {
    testWidgets(
      'ready server reconnects when $failure is discovered during pull',
      (tester) async {
        await show(tester);
        lanes['mac']!
          ..throwScan = failure == 'scan throws'
          ..scanError = failure == 'scan error'
          ..nextRefreshError = failure == 'refresh error';
        await pull(tester);
        await tester.pumpAndSettle();
        expectRecovery('mac');
        expect(lanes['mac']!.scans, 1);
        expect(container.read(lanesControllerProvider('mac')).error, isNull);
      },
    );
  }

  for (final statuses in [
    {'mac': ConnectionStatus.idle, 'vps': ConnectionStatus.idle},
    <String, ConnectionStatus>{},
  ]) {
    testWidgets(
      'unfiltered empty list reconnects saved profiles when connections are $statuses',
      (tester) async {
        await show(tester, filter: null, statuses: statuses);
        await pull(tester);
        await tester.pumpAndSettle();
        expectRecovery('mac');
        expectRecovery('vps');
        expect(manager.resyncCalls, hasLength(2));
        expect(
          lanes.values.every((controller) => controller.scans == 0),
          isTrue,
        );
      },
    );
  }

  testWidgets(
    'slow reconnect does not block healthy server and repeated pull cannot start another round',
    (tester) async {
      await show(
        tester,
        filter: null,
        statuses: {
          'mac': ConnectionStatus.failed,
          'vps': ConnectionStatus.ready,
        },
      );
      final pending = manager.gates['mac'] = Completer<void>();
      await pull(tester);
      expect(lanes['vps']!.scans, 1);
      expect(lanes['vps']!.refreshCalls, 1);
      expect(lanes['mac']!.refreshCalls, 0);
      await tester
          .widget<RefreshIndicator>(
            find.byKey(const ValueKey('refresh-sessions')),
          )
          .onRefresh();
      await pull(tester);
      expect(manager.resyncCalls, [(id: 'mac', force: true)]);
      expect(lanes['vps']!.scans, 1);
      pending.complete();
      await tester.pumpAndSettle();
      expectRecovery('mac');
    },
  );

  testWidgets(
    'a failed reconnect cannot abort another server or lock future pulls',
    (tester) async {
      await show(
        tester,
        filter: null,
        statuses: {
          'mac': ConnectionStatus.failed,
          'vps': ConnectionStatus.ready,
        },
      );
      manager.failures.add('mac');
      await pull(tester);
      await tester.pumpAndSettle();
      expect(lanes['vps']!.refreshCalls, 1);
      manager.failures.clear();
      await pull(tester);
      await tester.pumpAndSettle();
      expect(manager.resyncCalls, hasLength(2));
      expect(lanes['vps']!.refreshCalls, 2);
      expectRecovery('mac');
    },
  );
}
