import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/connection_owner.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';

import '../../support/fake_ssh.dart';

class _Ports {
  final active = <int>{};
  int peak = 0;
}

class _Forwarder implements PortForwarder {
  _Forwarder(this.ports);
  final _Ports ports;
  final delegate = LocalForwarder(FakeSshConnection());
  int closeCalls = 0;

  @override
  int get localPort => delegate.localPort;
  @override
  Future<int> start(int remotePort) async {
    final port = await delegate.start(remotePort);
    ports.active.add(port);
    if (ports.active.length > ports.peak) ports.peak = ports.active.length;
    return port;
  }

  @override
  Future<void> close() async {
    closeCalls++;
    await delegate.close();
    ports.active.remove(localPort);
  }
}

class _SlowClient extends RcBridgeClient {
  _SlowClient(Uri url, this.gate) : super(baseUrl: url, password: 'fixture');
  final Completer<void> gate;
  @override
  Future<void> close() async {
    await gate.future;
    await super.close();
  }
}

Future<void> _flush() async {
  for (var tick = 0; tick < 10; tick++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late BridgeConnectionOwner owner;
  late _Ports ports;
  late List<_Forwarder> forwarders;
  late List<RcBridgeConnection> connections;
  Future<RcBridgeConnection> create({Completer<void>? closeGate}) async {
    final forwarder = _Forwarder(ports);
    forwarders.add(forwarder);
    final port = await forwarder.start(rcBridgeRemotePort);
    final url = Uri.parse('http://127.0.0.1:$port');
    final connection = RcBridgeConnection(
      closeGate == null
          ? RcBridgeClient(baseUrl: url, password: 'fixture')
          : _SlowClient(url, closeGate),
      forwarder,
      BridgeInfo.fromJson({'version': '1.6.4', 'pid': 1, 'backends': []}),
    );
    connections.add(connection);
    return connection;
  }

  setUp(() {
    owner = BridgeConnectionOwner();
    ports = _Ports();
    forwarders = [];
    connections = [];
  });
  tearDown(() async {
    for (final connection in connections) {
      await owner.close(connection);
    }
    expect(ports.active, isEmpty);
  });

  test('200 overlapping retry requests keep at most one actual listening port', () async {
    var generation = 0;
    for (var round = 0; round < 20; round++) {
      final pending = [
        for (var retry = 0; retry < 10; retry++)
          () {
            final ticket = ++generation;
            return owner.open(create, isCurrent: () => ticket == generation);
          }(),
      ];
      final opened = (await Future.wait(pending)).nonNulls.toList();
      expect(opened, hasLength(1));
      expect(ports.active, {opened.single.forwarder.localPort});
      expect(ports.peak, 1);
      expect(
        await owner.open(
          () async => throw StateError('Stale open ran'),
          isCurrent: () => false,
        ),
        isNull,
      );
      expect(ports.active, {opened.single.forwarder.localPort});
    }
    // The first idle open starts immediately; that superseded result is closed
    // before the final request in its burst. Later queued stale opens are skipped.
    expect(connections, hasLength(21));
    await owner.close(connections.last);
    expect(ports.active, isEmpty);
    expect(
      forwarders.map((forwarder) => forwarder.closeCalls),
      everyElement(1),
    );
  });

  test('slow client shutdown closes its listener immediately and delays the next open', () async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final first = (await owner.open(
      () => create(closeGate: gate),
      isCurrent: () => true,
    ))!;
    final port = first.forwarder.localPort;
    final closing = owner.close(first);
    final next = owner.open(create, isCurrent: () => true);
    await _flush();
    expect(ports.active, isEmpty);
    expect(connections, hasLength(1));
    await expectLater(
      Socket.connect('127.0.0.1', port),
      throwsA(isA<SocketException>()),
    );
    gate.complete();
    await closing;
    final fresh = (await next)!;
    expect(ports.active, {fresh.forwarder.localPort});
    expect(ports.peak, 1);
    await owner.close(
      first,
    ); // A late duplicate release cannot close the new one.
    expect(ports.active, {fresh.forwarder.localPort});
    expect(forwarders.first.closeCalls, 1);
  });

  test('an invalidated pending open closes its late port before the next generation', () async {
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    var current = true;
    final late = owner.open(() async {
      final connection = await create();
      await gate.future;
      return connection;
    }, isCurrent: () => current);
    await _flush();
    expect(ports.active, hasLength(1));
    final oldPort = connections.single.forwarder.localPort;
    current = false;
    final next = owner.open(create, isCurrent: () => true);
    await _flush();
    expect(connections, hasLength(1));
    gate.complete();
    expect(await late, isNull);
    final fresh = (await next)!;
    expect(ports.peak, 1);
    expect(ports.active, {fresh.forwarder.localPort});
    // Binding the released port proves the old listener no longer owns it.
    if (fresh.forwarder.localPort != oldPort) {
      final rebound = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        oldPort,
      );
      await rebound.close();
    }
  });
}
