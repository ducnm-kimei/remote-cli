import 'dart:async';

import '../../features/servers/server_profile.dart';
import '../../features/servers/server_secret.dart';
import 'host_key_policy.dart';

class ExecResult {
  const ExecResult({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
  });

  final String stdout;
  final String stderr;
  final int exitCode;
}

abstract interface class RemoteExecutor {
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  });
}

abstract interface class SshForwardChannel {
  Stream<List<int>> get stream;
  StreamSink<List<int>> get sink;
  void destroy();
}

abstract interface class SshConnection implements RemoteExecutor {
  Future<void> get done;
  Future<SshForwardChannel> forwardLocal(String host, int port);
  Future<void> close();
}

typedef HostKeyVerifier = Future<bool> Function(HostKeyInfo key);

abstract interface class SshConnector {
  Future<SshConnection> connect({
    required ServerProfile profile,
    required ServerSecret secret,
    required HostKeyVerifier onVerifyHostKey,
    required ConnectionCancellation cancellation,
  });
}

class ConnectionCancelled implements Exception {
  const ConnectionCancelled();
}

class ConnectionCancellation {
  final _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }

  void check() {
    if (isCancelled) throw const ConnectionCancelled();
  }

  Future<T> bind<T>(Future<T> operation) => Future.any([
    operation,
    whenCancelled.then<T>((_) => throw const ConnectionCancelled()),
  ]);
}
