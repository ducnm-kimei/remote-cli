import 'dart:async';
import 'dart:io';

import 'ssh_connector.dart';

abstract interface class PortForwarder {
  int get localPort;
  Future<int> start(int remotePort);
  Future<void> close();
}

class LocalForwarder implements PortForwarder {
  LocalForwarder(this._ssh, {this.bind = ServerSocket.bind});

  final SshConnection _ssh;
  final Future<ServerSocket> Function(InternetAddress address, int port) bind;
  final _connections = <_ForwardedSocket>{};
  ServerSocket? _server;
  StreamSubscription<Socket>? _subscription;
  bool _closed = false;
  Future<int>? _starting;
  Future<void>? _closing;

  @override
  int get localPort => _server!.port;

  @override
  Future<int> start(int remotePort) async {
    if (_closed || _server != null || _starting != null) {
      throw StateError('Tunnel đã đóng hoặc đang chạy.');
    }
    final opening = _start(remotePort);
    _starting = opening;
    try {
      return await opening;
    } finally {
      _starting = null;
    }
  }

  Future<int> _start(int remotePort) async {
    final server = await bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close();
      throw const ConnectionCancelled();
    }
    _server = server;
    _subscription = server.listen((socket) {
      if (_closed) {
        socket.destroy();
        return;
      }
      final connection = _ForwardedSocket(socket);
      _connections.add(connection);
      unawaited(_pipe(connection, remotePort));
    });
    return server.port;
  }

  Future<void> _pipe(_ForwardedSocket connection, int remotePort) async {
    try {
      final channel = await _ssh.forwardLocal('127.0.0.1', remotePort);
      if (_closed || connection.closed) {
        channel.destroy();
        return;
      }
      connection.channel = channel;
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
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    final starting = _starting;
    for (final connection in _connections.toList()) {
      connection.close();
    }
    _connections.clear();
    await _server?.close();
    await _subscription?.cancel();
    try {
      // A bind that completes after cancellation must release its port before
      // the transport owner can open the next generation.
      await starting;
    } catch (_) {
      // A cancelled/failed bind has already closed its late listener.
    }
  }
}

class _ForwardedSocket {
  _ForwardedSocket(this.socket);

  final Socket socket;
  SshForwardChannel? channel;
  bool closed = false;

  void close() {
    if (closed) return;
    closed = true;
    socket.destroy();
    channel?.destroy();
    channel = null;
  }
}
