import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';

class SocketChannel implements SshForwardChannel {
  SocketChannel(this.socket);
  final Socket socket;
  bool destroyed = false;

  @override
  Stream<List<int>> get stream => socket;
  @override
  StreamSink<List<int>> get sink => socket;
  @override
  void destroy() {
    destroyed = true;
    socket.destroy();
  }
}

void main() {
  test('forwards concurrent HTTP requests over byte streams and closes the listener', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      expect(request.uri.path, '/global/health');
      request.response.write('{"healthy":true,"version":"1.19.6"}');
      await request.response.close();
    });
    final channels = <SocketChannel>[];
    final ssh = FakeSshConnection()
      ..forward = (host, port) async {
        expect(host, '127.0.0.1');
        expect(port, 4096);
        final channel = SocketChannel(await Socket.connect(host, server.port));
        channels.add(channel);
        return channel;
      };
    final tunnel = LocalForwarder(ssh);
    addTearDown(tunnel.close);
    final port = await tunnel.start(4096);
    final client = OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:$port'));
    final responses = await Future.wait(
      List.generate(3, (_) => client.health()),
    );
    expect(responses.map((health) => health.version), everyElement('1.19.6'));
    expect(channels, hasLength(3));
    await tunnel.close();
    expect(channels.every((channel) => channel.destroyed), isTrue);
    await expectLater(
      Socket.connect('127.0.0.1', port),
      throwsA(isA<SocketException>()),
    );
    expect(ssh.closed, isFalse);
  });

  test(
    'closing while a channel is opening destroys both late channel and client',
    () async {
      final lateChannel = Completer<SshForwardChannel>();
      final requested = Completer<void>();
      final ssh = FakeSshConnection()
        ..forward = (_, _) {
          requested.complete();
          return lateChannel.future;
        };
      final tunnel = LocalForwarder(ssh);
      final port = await tunnel.start(4096);
      final client = await Socket.connect('127.0.0.1', port);
      addTearDown(client.destroy);
      await requested.future;
      final clientDone = client.drain<void>();
      await tunnel.close();
      await clientDone.timeout(const Duration(seconds: 1));
      final endpoint = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(endpoint.close);
      final accepted = endpoint.first;
      final outgoing = await Socket.connect('127.0.0.1', endpoint.port);
      final incoming = await accepted;
      addTearDown(incoming.destroy);
      final channel = SocketChannel(outgoing);
      lateChannel.complete(channel);
      await Future<void>.delayed(Duration.zero);
      expect(channel.destroyed, isTrue);
    },
  );
}
