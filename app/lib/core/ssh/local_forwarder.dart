import 'dart:async';
import 'dart:io';

import 'ssh_connector.dart';

abstract interface class PortForwarder {
  int get localPort;
  Future<int> start(int remotePort);
  Future<void> close();
}

class LocalForwarder implements PortForwarder {
  LocalForwarder(this._ssh);

  final SshConnection _ssh;
  final _connections = <_ForwardedSocket>{};
  ServerSocket? _server;
  StreamSubscription<Socket>? _subscription;
  bool _closed = false;

  @override
  int get localPort => _server!.port;

  @override
  Future<int> start(int remotePort) async {
    if (_closed || _server != null) {
      throw StateError('Tunnel đã đóng hoặc đang chạy.');
    }
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close();
      throw const ConnectionCancelled();
    }
    _server = server;
    _subscription = server.listen((socket) {
      final connection = _ForwardedSocket(socket);
      _connections.add(connection);
      unawaited(_pipe(connection, remotePort));
    });
    return server.port;
  }

  Future<void> _pipe(_ForwardedSocket connection, int remotePort) async {
    try {
      final channel = await _ssh.forwardLocal('127.0.0.1', remotePort);
      connection.channel = channel;
      if (_closed || connection.closed) return;
      await Future.wait([
        connection.socket.cast<List<int>>().pipe(channel.sink),
        channel.stream.cast<List<int>>().pipe(connection.socket),
      ], eagerError: true);
    } catch (_) {
      // Close just this client socket; a failed channel must not leak sockets
      // or tear down other HTTP connections using the same tunnel.
    } finally {
      connection.close();
      _connections.remove(connection);
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    for (final connection in _connections.toList()) {
      connection.close();
    }
    _connections.clear();
    await _server?.close();
    await _subscription?.cancel();
  }
}

class _ForwardedSocket {
  _ForwardedSocket(this.socket);

  final Socket socket;
  SshForwardChannel? channel;
  bool closed = false;

  void close() {
    closed = true;
    socket.destroy();
    channel?.destroy();
  }
}
