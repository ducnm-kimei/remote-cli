import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import 'dual_ssh_connection.dart';

// Own both halves of each tunnel socket. EOF from either half must destroy the
// channel: waiting for both halves leaves a hung server holding the other open.
class ConnectionForwarder implements PortForwarder {
  ConnectionForwarder(
    this._ssh, {
    this.channelTimeout = const Duration(seconds: 5),
    this.bind = ServerSocket.bind,
    this.raw = false,
  });

  final SshConnection _ssh;
  final Duration channelTimeout;
  final Future<ServerSocket> Function(InternetAddress address, int port) bind;
  final bool raw;
  final _connections = <_TunnelSocket>{};
  ServerSocket? _server;
  StreamSubscription<Socket>? _listener;
  Future<void>? _closing;
  bool _closed = false;
  int maxOpenChannels = 0;

  int get openChannels => _connections.where((c) => c.channel != null).length;

  @override
  int get localPort => _server!.port;

  @override
  Future<int> start(
    int remotePort, {
    String remoteHost = '127.0.0.1',
    int preferredLocalPort = 0,
  }) async {
    if (_closed || _server != null) {
      throw StateError('Tunnel đã đóng hoặc đang chạy.');
    }
    ServerSocket server;
    if (preferredLocalPort >= 1024 && preferredLocalPort <= 65535) {
      try {
        server = await bind(InternetAddress.loopbackIPv4, preferredLocalPort);
      } on SocketException {
        server = await bind(InternetAddress.loopbackIPv4, 0);
      }
    } else {
      server = await bind(InternetAddress.loopbackIPv4, 0);
    }
    if (_closed) {
      await server.close();
      throw const ConnectionCancelled();
    }
    _server = server;
    _listener = server.listen(
      (socket) {
        final connection = _TunnelSocket(socket);
        if (_closed) {
          connection.close();
          return;
        }
        _connections.add(connection);
        unawaited(_pipe(connection, remotePort, remoteHost: remoteHost));
      },
      onError: (Object _) {
        // A client can reset a queued socket before accept (for example while
        // replacing SSE). Keep the listener and existing SSH channels alive.
        if (!_closed) {
          developer.log('event=accept_failed step=tunnel', name: 'rc.connect');
        }
      },
    );
    return server.port;
  }

  Future<void> _pipe(
    _TunnelSocket connection,
    int remotePort, {
    String remoteHost = '127.0.0.1',
  }) async {
    // Listen immediately, including while SSH is still opening the channel, so
    // a cancelled HTTP connection also cancels ownership of a late channel.
    final pending = <List<int>>[];
    final local = connection.socket.listen(
      (bytes) {
        if (connection.closed) return;
        final channel = connection.channel;
        if (channel == null) {
          pending.add(bytes);
        } else {
          try {
            channel.sink.add(bytes);
          } catch (_) {
            connection.close();
          }
        }
      },
      onDone: connection.close,
      onError: (Object _) => connection.close(),
      cancelOnError: true,
    );
    StreamSubscription<List<int>>? remote;
    try {
      final ssh = _ssh;
      final futureChannel = raw && ssh is DualSshConnection
          ? ssh.forwardRawLocal(remoteHost, remotePort)
          : ssh.forwardLocal(remoteHost, remotePort);
      final opening = futureChannel.then((channel) {
        if (connection.closed || _closed) {
          channel.destroy();
        } else {
          connection.channel = channel;
        }
        return channel;
      });
      final channel = await Future.any([
        opening.timeout(channelTimeout),
        connection.done.future.then<SshForwardChannel>(
          (_) => throw const HttpException('Tunnel đã bị đóng.'),
        ),
      ]);
      if (connection.closed || _closed) return;
      if (openChannels > maxOpenChannels) maxOpenChannels = openChannels;
      for (final bytes in pending) {
        channel.sink.add(bytes);
      }
      pending.clear();
      remote = channel.stream.listen(
        (bytes) {
          if (!connection.closed) connection.socket.add(bytes);
        },
        onDone: connection.close,
        onError: (Object _) => connection.close(),
        cancelOnError: true,
      );
      await connection.done.future;
    } catch (_) {
      // Channel-open errors and timeouts only affect their local HTTP socket.
    } finally {
      connection.close();
      await local.cancel();
      await remote?.cancel();
      _connections.remove(connection);
    }
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    for (final connection in _connections.toList()) {
      connection.close();
    }
    await _server?.close();
    await _listener?.cancel();
    developer.log(
      'event=closed step=tunnel channelsMax=$maxOpenChannels channelsOpen=$openChannels',
      name: 'rc.connect',
    );
  }
}

class _TunnelSocket {
  _TunnelSocket(this.socket) {
    // A write-side reset can arrive independently of the read subscription.
    unawaited(
      socket.done.then<void>((_) => close(), onError: (Object _) => close()),
    );
  }

  final Socket socket;
  final done = Completer<void>();
  SshForwardChannel? channel;
  bool closed = false;

  void close() {
    if (closed) return;
    closed = true;
    socket.destroy();
    channel?.destroy();
    channel = null;
    done.complete();
  }
}
