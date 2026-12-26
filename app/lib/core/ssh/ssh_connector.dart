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

abstract interface class RemoteStreamExecutor {
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  });
}

extension RemoteExecutorStreaming on RemoteExecutor {
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  }) async {
    final executor = this;
    if (executor is RemoteStreamExecutor) {
      return (executor as RemoteStreamExecutor).execStreaming(
        command,
        timeout: timeout,
        stdin: stdin,
        onOutput: onOutput,
      );
    }
    if (stdin != null && stdin.isNotEmpty) {
      throw UnsupportedError('SSH executor không hỗ trợ gửi stdin.');
    }
    final result = await exec(command, timeout: timeout);
    if (result.stdout.isNotEmpty) onOutput(result.stdout);
    if (result.stderr.isNotEmpty) onOutput(result.stderr);
    return result;
  }
}

abstract interface class RemoteSftp {
  Future<bool> exists(String path);
  Future<String> readText(String path);
  Future<void> writeText(String path, String value, {int mode = 0x180});
  Future<void> writeBytes(String path, List<int> value, {int mode = 0x180});
  Future<void> createDirectory(String path, {bool recursive = true});
  Future<void> rename(String oldPath, String newPath);
  Future<void> delete(String path);
  Future<List<String>> listDirectory(String path);
  Future<void> close();
}

abstract interface class RemoteSftpConnection {
  Future<RemoteSftp> openSftp();
}

extension RemoteSftpAccess on SshConnection {
  Future<RemoteSftp> openRemoteSftp() {
    final connection = this;
    if (connection is RemoteSftpConnection) {
      return (connection as RemoteSftpConnection).openSftp();
    }
    throw UnsupportedError('SSH connection không hỗ trợ SFTP.');
  }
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

abstract interface class SshHealthProbe {
  Future<void> ping();
}

/// Raw inbound socket activity, including SSH control packets and partial data.
abstract interface class SshReceiveActivity {
  Stream<void> get received;
}

extension SshHealth on SshConnection {
  Future<void> probe() async {
    final connection = this;
    if (connection is SshHealthProbe) {
      await (connection as SshHealthProbe).ping();
    } else {
      // Compatibility for alternate connectors: opening an exec channel proves
      // SSH responded, independently of every HTTP backend's state.
      await exec('true', timeout: const Duration(seconds: 3));
    }
  }
}

/// Interactive channels never accumulate output in ExecResult or operation logs.
abstract interface class SshPtySession {
  Stream<List<int>> get output;
  Future<int> get exitCode;
  Future<void> write(List<int> bytes);
  Future<void> close();
}

abstract interface class SshPtyConnection {
  Future<SshPtySession> openPty(
    String command, {
    int width = 120,
    int height = 40,
    String term = 'xterm-256color',
  });
}

/// Optional capability so existing CLI login sessions need not implement resize.
abstract interface class SshResizablePtySession implements SshPtySession {
  Future<void> resize(int width, int height);
}

/// The actual transport may be retired independently of a dual SSH connection.
abstract interface class SshPtyTransport {
  Future<void> get transportDone;
}

extension SshPtyAccess on SshConnection {
  Future<SshPtySession> openInteractive(
    String command, {
    int width = 120,
    int height = 40,
    String term = 'xterm-256color',
  }) {
    final connection = this;
    if (connection is SshPtyConnection) {
      return (connection as SshPtyConnection).openPty(
        command,
        width: width,
        height: height,
        term: term,
      );
    }
    throw UnsupportedError('Kết nối SSH không hỗ trợ đăng nhập tương tác.');
  }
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
