import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_forwarder.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';
import '../../support/tunnel_fixture.dart';

class _AcceptServer extends Fake implements ServerSocket {
  _AcceptServer(this.server) {
    subscription = server.listen(events.add);
  }
  final ServerSocket server;
  final events = StreamController<Socket>();
  late final StreamSubscription<Socket> subscription;

  @override
  int get port => server.port;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<ServerSocket> close() async {
    await server.close();
    await subscription.cancel();
    await events.close();
    return this;
  }
}

class _ResetSocket extends Fake implements Socket {
  final reads = StreamController<Uint8List>();
  final writes = Completer<void>();
  bool destroyed = false;

  @override
  Future<void> get done => writes.future;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => reads.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void destroy() {
    destroyed = true;
    unawaited(reads.close());
  }
}

void main() {
  late TunnelFixture fixture;
  late ConnectionForwarder tunnel;
  late OpencodeClient client;

  setUp(() async {
    fixture = TunnelFixture();
    await fixture.start();
    tunnel = ConnectionForwarder(
      FakeSshConnection()..forward = fixture.forward,
    );
    final port = await tunnel.start(4096);
    client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:$port'),
      timeout: const Duration(milliseconds: 50),
    );
  });
  tearDown(() async {
    client.close();
    await tunnel.close();
    await fixture.close();
  });

  test(
    'a reset before accept preserves existing channels and later requests',
    () async {
      final listener = _AcceptServer(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      );
      final forwarder = ConnectionForwarder(
        FakeSshConnection()..forward = fixture.forward,
        bind: (_, _) async => listener,
      );
      final port = await forwarder.start(4096);
      addTearDown(forwarder.close);
      final held = await Socket.connect(InternetAddress.loopbackIPv4, port);
      addTearDown(held.destroy);
      await fixture.waitFor(() => forwarder.openChannels == 1);
      listener.events.addError(
        const SocketException('Connection reset by peer'),
      );
      fixture.healthResponds = true;
      final next = OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:$port'));
      addTearDown(next.close);
      expect((await next.health()).healthy, isTrue);
      expect(forwarder.openChannels, greaterThanOrEqualTo(1));
      held.destroy();
      await fixture.waitFor(() => forwarder.openChannels == 0);
    },
  );

  test(
    'ten health timeouts with a hanging SSE never accumulate channels',
    () async {
      final sse = SseClient(
        baseUrl: client.baseUrl,
        connectTimeout: const Duration(seconds: 3),
        reconnectAutomatically: false,
      );
      final subscription = sse.events.listen((_) {});
      await fixture.waitFor(() => fixture.count('/global/event') == 1);
      for (var i = 0; i < 10; i++) {
        await expectLater(client.health(), throwsA(isA<TimeoutException>()));
      }
      await fixture.waitFor(() => fixture.count('/global/health') == 0);
      expect(fixture.maxHealth, 1);
      expect(fixture.maxSse, 1);
      expect(fixture.maxChannels, lessThanOrEqualTo(2));
      expect(tunnel.maxOpenChannels, lessThanOrEqualTo(2));
      client.close();
      await sse.close().timeout(const Duration(seconds: 1));
      await subscription.cancel();
      await fixture.waitFor(
        () => fixture.openChannels == 0 && fixture.sockets.isEmpty,
      );
    },
  );

  test(
    'a new health check cancels the previous check before opening another',
    () async {
      final first = expectLater(client.health(), throwsA(isA<HttpException>()));
      await fixture.waitFor(() => fixture.count('/global/health') == 1);
      await expectLater(client.health(), throwsA(isA<TimeoutException>()));
      await first;
      await fixture.waitFor(() => fixture.sockets.isEmpty);
      expect(fixture.maxHealth, 1);
      expect(fixture.maxChannels, 1);
    },
  );

  test('a write-side socket reset closes only its tunnel channel', () async {
    final listener = _AcceptServer(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    final forwarder = ConnectionForwarder(
      FakeSshConnection()..forward = fixture.forward,
      bind: (_, _) async => listener,
    );
    final port = await forwarder.start(4096);
    addTearDown(forwarder.close);
    final reset = _ResetSocket();
    listener.events.add(reset);
    await fixture.waitFor(() => forwarder.openChannels == 1);
    reset.writes.completeError(
      const SocketException('Connection reset by peer'),
    );
    await fixture.waitFor(() => reset.destroyed && forwarder.openChannels == 0);
    fixture.healthResponds = true;
    final next = OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:$port'));
    addTearDown(next.close);
    expect((await next.health()).healthy, isTrue);
  });

  test(
    'silent SSE header timeouts close each channel before automatic retry',
    () async {
      final sse = SseClient(
        baseUrl: client.baseUrl,
        connectTimeout: const Duration(milliseconds: 40),
        retryDelay: (_) => const Duration(milliseconds: 2),
      );
      final subscription = sse.events.listen((_) {});
      await fixture.waitFor(() => fixture.requests >= 6);
      await sse.close().timeout(const Duration(seconds: 1));
      await subscription.cancel();
      await fixture.waitFor(
        () => fixture.openChannels == 0 && fixture.sockets.isEmpty,
      );
      expect(fixture.maxSse, 1);
      expect(fixture.maxChannels, 1);
    },
  );

  test(
    'replacing SSE stops the old stream including its automatic retries',
    () async {
      fixture.sseResponds = true;
      final first = SseClient(
        baseUrl: client.baseUrl,
        retryDelay: (_) => Duration.zero,
      );
      final firstDone = Completer<void>();
      final subscription = first.events.listen(
        (_) {},
        onDone: firstDone.complete,
      );
      await fixture.waitFor(() => fixture.count('/global/event') == 1);
      final second = SseClient(
        baseUrl: client.baseUrl,
        reconnectAutomatically: false,
      );
      final connected = Completer<void>();
      final next = second.events.listen((event) {
        if (event.type == 'server.connected' && !connected.isCompleted) {
          connected.complete();
        }
      });
      await connected.future.timeout(const Duration(seconds: 1));
      await firstDone.future.timeout(const Duration(seconds: 1));
      expect(fixture.maxSse, 1);
      expect(fixture.openChannels, 1);
      await first.close();
      await second.close();
      await subscription.cancel();
      await next.cancel();
    },
  );

  test(
    'closing the client aborts snapshot requests and SSE before closing tunnel',
    () async {
      final pending = expectLater(
        client.projects(),
        throwsA(isA<HttpException>()),
      );
      final sse = SseClient(
        baseUrl: client.baseUrl,
        reconnectAutomatically: false,
      );
      final subscription = sse.events.listen((_) {});
      await fixture.waitFor(() => fixture.openChannels == 2);
      client.close();
      await pending;
      await sse.close().timeout(const Duration(seconds: 1));
      await subscription.cancel();
      await fixture.waitFor(() => fixture.openChannels == 0);
      await expectLater(client.projects(), throwsA(isA<HttpException>()));
      expect(fixture.requests, lessThanOrEqualTo(2));
    },
  );

  test(
    'whole-request timeout includes a partially received response body',
    () async {
      fixture.partialBody = true;
      await expectLater(client.projects(), throwsA(isA<TimeoutException>()));
      await fixture.waitFor(
        () => fixture.openChannels == 0 && fixture.sockets.isEmpty,
      );
    },
  );

  test(
    'closing the forwarder destroys all channels to a silent server',
    () async {
      final pending = expectLater(client.projects(), throwsA(anything));
      await fixture.waitFor(() => fixture.openChannels == 1);
      final port = tunnel.localPort;
      await tunnel.close();
      await pending;
      expect(fixture.openChannels, 0);
      await fixture.waitFor(() => fixture.sockets.isEmpty);
      await expectLater(
        Socket.connect('127.0.0.1', port),
        throwsA(isA<SocketException>()),
      );
    },
  );

  test(
    'channel-open timeout destroys the late channel after closing the socket',
    () async {
      final opening = Completer<SshForwardChannel>();
      final entered = Completer<void>();
      final slow = ConnectionForwarder(
        FakeSshConnection()
          ..forward = (_, _) {
            entered.complete();
            return opening.future;
          },
        channelTimeout: const Duration(milliseconds: 30),
      );
      final port = await slow.start(4096);
      final socket = await Socket.connect('127.0.0.1', port);
      await entered.future.timeout(const Duration(seconds: 1));
      await socket.drain<void>().timeout(const Duration(seconds: 1));
      final late = await fixture.forward('127.0.0.1', 4096);
      opening.complete(late);
      await fixture.waitFor(() => fixture.openChannels == 0);
      await slow.close();
    },
  );
}
