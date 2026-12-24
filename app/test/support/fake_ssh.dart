import 'dart:async';

import 'package:remote_cli/core/ssh/host_key_policy.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_secret.dart';

const testFingerprint = 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const otherFingerprint = 'SHA256:AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE';

class FakeExecutor implements RemoteExecutor, RemoteStreamExecutor {
  FakeExecutor(this.handle);

  final FutureOr<ExecResult> Function(String) handle;
  final commands = <String>[];
  final timeouts = <Duration>[];
  String? streamedCommand;
  List<int>? streamedInput;
  final streamedCommands = <String>[];
  final streamedInputs = <List<int>?>[];

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    commands.add(command);
    timeouts.add(timeout);
    final result = await handle(command);
    if (command.endsWith(' --version') && result.stdout.trim().isEmpty) {
      return execOutput('opencode v1.19.6');
    }
    return result;
  }

  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  }) async {
    commands.add(command);
    timeouts.add(timeout);
    streamedCommand = command;
    streamedInput = stdin;
    streamedCommands.add(command);
    streamedInputs.add(stdin);
    final result = await handle(command);
    if (result.stdout.isNotEmpty) onOutput(result.stdout);
    if (result.stderr.isNotEmpty) onOutput(result.stderr);
    return result;
  }
}

class FakeSshConnection
    implements
        SshConnection,
        SshHealthProbe,
        SshReceiveActivity,
        RemoteStreamExecutor,
        RemoteSftpConnection {
  final ended = Completer<void>();
  bool closed = false;
  int pings = 0;
  Future<void> Function()? onPing;
  final activity = StreamController<void>.broadcast(sync: true);
  @override
  Stream<void> get received => activity.stream;
  void receiveBytes() => activity.add(null);

  @override
  Future<void> ping() async {
    pings++;
    if (closed || ended.isCompleted) throw StateError('SSH closed');
    await onPing?.call();
  }

  Future<SshForwardChannel> Function(String host, int port)? forward;
  FutureOr<ExecResult> Function(String command)? execHandler;
  FakeRemoteSftp? sftp;
  String? streamedCommand;
  List<int>? streamedInput;

  @override
  Future<void> get done => ended.future;

  @override
  Future<void> close() async {
    closed = true;
    if (!activity.isClosed) unawaited(activity.close());
    if (!ended.isCompleted) ended.complete();
  }

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final result = await execHandler?.call(command) ?? execOutput('');
    if (command.endsWith(' --version') && result.stdout.trim().isEmpty) {
      return execOutput('opencode v1.19.6');
    }
    return result;
  }

  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  }) async {
    streamedCommand = command;
    streamedInput = stdin;
    final result = await execHandler?.call(command) ?? execOutput('');
    if (result.stdout.isNotEmpty) onOutput(result.stdout);
    if (result.stderr.isNotEmpty) onOutput(result.stderr);
    return result;
  }

  @override
  Future<RemoteSftp> openSftp() async => sftp ??= FakeRemoteSftp();

  @override
  Future<SshForwardChannel> forwardLocal(String host, int port) =>
      forward!(host, port);
}

class FakeRemoteSftp implements RemoteSftp {
  final files = <String, String>{};
  final binaryFiles = <String, List<int>>{};
  final byteWrites = <String>[];
  final modes = <String, int>{};
  final directories = <String>{};
  bool closed = false;

  @override
  Future<bool> exists(String path) async =>
      files.containsKey(path) ||
      binaryFiles.containsKey(path) ||
      directories.contains(path);

  @override
  Future<String> readText(String path) async {
    final value = files[path];
    if (value == null) throw StateError('Missing fake file.');
    return value;
  }

  @override
  Future<void> writeText(String path, String value, {int mode = 0x180}) async {
    files[path] = value;
    modes[path] = mode;
  }

  @override
  Future<void> writeBytes(
    String path,
    List<int> value, {
    int mode = 0x180,
  }) async {
    byteWrites.add(path);
    binaryFiles[path] = List.of(value);
    modes[path] = mode;
  }

  @override
  Future<void> createDirectory(String path, {bool recursive = true}) async {
    directories.add(path);
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    final value = files.remove(oldPath);
    final bytes = binaryFiles.remove(oldPath);
    if (value == null && bytes == null) {
      throw StateError('Missing fake rename source.');
    }
    if (value != null) files[newPath] = value;
    if (bytes != null) binaryFiles[newPath] = bytes;
    final mode = modes.remove(oldPath);
    if (mode != null) modes[newPath] = mode;
  }

  @override
  Future<void> delete(String path) async {
    files.remove(path);
    binaryFiles.remove(path);
    modes.remove(path);
  }

  @override
  Future<List<String>> listDirectory(String path) async => files.keys
      .where((file) => file.startsWith('$path/'))
      .map((file) => file.substring(path.length + 1))
      .where((name) => !name.contains('/'))
      .toList();

  @override
  Future<void> close() async => closed = true;
}

class FakeSshConnector implements SshConnector {
  FakeSshConnector(this.ssh);

  final FakeSshConnection ssh;
  String fingerprint = testFingerprint;
  Object? error;
  int calls = 0;

  @override
  Future<SshConnection> connect({
    required ServerProfile profile,
    required ServerSecret secret,
    required HostKeyVerifier onVerifyHostKey,
    required ConnectionCancellation cancellation,
  }) async {
    calls++;
    if (error != null) throw error!;
    await cancellation.bind(
      onVerifyHostKey(
        HostKeyInfo(
          host: profile.host,
          port: profile.port,
          keyType: 'ssh-ed25519',
          fingerprint: fingerprint,
        ),
      ),
    );
    cancellation.check();
    if (calls == 1) return ssh;
    return _ReplicaSsh(ssh)..onPing = ssh.onPing;
  }
}

// Distinct sockets share the fake remote host, including subclass installers
// and their mutable state. Closing a replica must not close another path.
class _ReplicaSsh extends FakeSshConnection {
  _ReplicaSsh(this.source);
  final FakeSshConnection source;
  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) => source.exec(command, timeout: timeout);
  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  }) => source.execStreaming(
    command,
    timeout: timeout,
    stdin: stdin,
    onOutput: onOutput,
  );
  @override
  Future<SshForwardChannel> forwardLocal(String host, int port) =>
      source.forwardLocal(host, port);
  @override
  Future<RemoteSftp> openSftp() => source.openSftp();
}

ExecResult execOutput(String stdout, {int exitCode = 0, String stderr = ''}) =>
    ExecResult(stdout: stdout, stderr: stderr, exitCode: exitCode);
