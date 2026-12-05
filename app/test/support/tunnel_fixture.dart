import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

// Raw sockets expose EOF even when the HTTP server never writes headers/body.
class TunnelFixture {
  late final ServerSocket server;
  final sockets = <Socket>{};
  final paths = <Socket, String>{};
  final channels = <TrackedChannel>{};
  bool healthResponds = false;
  int failHealthTimes = 0;
  bool sseResponds = false;
  bool partialBody = false;
  int maxHealth = 0;
  int maxSse = 0;
  int maxChannels = 0;
  int requests = 0;

  int count(String path) => paths.values.where((value) => value == path).length;
  int get openChannels => channels.where((c) => !c.destroyed).length;

  Future<void> start() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      sockets.add(socket);
      var buffer = '';
      socket.listen(
        (bytes) {
          if (paths.containsKey(socket)) return;
          buffer += utf8.decode(bytes, allowMalformed: true);
          if (!buffer.contains('\r\n\r\n')) return;
          final path = buffer.split(' ')[1];
          paths[socket] = path;
          requests++;
          final health = count('/global/health');
          final sse = count('/global/event');
          if (health > maxHealth) maxHealth = health;
          if (sse > maxSse) maxSse = sse;
          if (path == '/global/health' && failHealthTimes > 0) {
            failHealthTimes--;
            // Leave the probe unanswered so the client sees a timeout, like a
            // busy opencode that is still working.
          } else if (path == '/global/health' && healthResponds) {
            const body = '{"healthy":true,"version":"1.19.6"}';
            socket.write(
              'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body',
            );
            unawaited(socket.flush().then((_) => socket.close()));
          } else if (path == '/global/event' && sseResponds) {
            socket.write(
              'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {"type":"server.connected"}\n\n',
            );
          } else if (partialBody) {
            socket.write('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{');
          }
        },
        onDone: () => _remove(socket),
        onError: (Object _) => _remove(socket),
      );
    });
  }

  void _remove(Socket socket) {
    paths.remove(socket);
    sockets.remove(socket);
    socket.destroy();
  }

  Future<SshForwardChannel> forward(String host, int port) async {
    expect(host, '127.0.0.1');
    expect(port, 4096);
    final channel = TrackedChannel(await Socket.connect(host, server.port));
    channels.add(channel);
    if (openChannels > maxChannels) maxChannels = openChannels;
    return channel;
  }

  Future<void> waitFor(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!condition() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(condition(), isTrue, reason: 'Timed out waiting for tunnel IO.');
  }

  Future<void> close() async {
    for (final channel in channels) {
      channel.destroy();
    }
    for (final socket in sockets.toList()) {
      _remove(socket);
    }
    await server.close();
  }
}

class TrackedChannel implements SshForwardChannel {
  TrackedChannel(this.socket);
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
