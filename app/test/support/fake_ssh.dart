import 'dart:async';

import 'package:remote_cli/core/ssh/host_key_policy.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_secret.dart';

const testFingerprint = 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const otherFingerprint = 'SHA256:AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE';

class FakeExecutor implements RemoteExecutor {
  FakeExecutor(this.handle);

  final FutureOr<ExecResult> Function(String) handle;
  final commands = <String>[];
  final timeouts = <Duration>[];

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    commands.add(command);
    timeouts.add(timeout);
    return await handle(command);
  }
}

class FakeSshConnection implements SshConnection {
  final ended = Completer<void>();
  bool closed = false;
  Future<SshForwardChannel> Function(String host, int port)? forward;

  @override
  Future<void> get done => ended.future;

  @override
  Future<void> close() async {
    closed = true;
    if (!ended.isCompleted) ended.complete();
  }

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) => throw UnimplementedError();

  @override
  Future<SshForwardChannel> forwardLocal(String host, int port) =>
      forward!(host, port);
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
    return ssh;
  }
}

ExecResult execOutput(String stdout, {int exitCode = 0, String stderr = ''}) =>
    ExecResult(stdout: stdout, stderr: stderr, exitCode: exitCode);
