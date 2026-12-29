import 'dart:async';
import 'dart:developer' as developer;

import '../connection/connection_failure.dart';
import '../connection/connection_forwarder.dart';
import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import 'bootstrap.dart';
import 'opencode_client.dart';
import 'opencode_v2_client.dart';
import 'semver.dart';

class OpencodeConnectionOptions {
  const OpencodeConnectionOptions({
    this.cancellation,
    this.recovery,
    this.forceRestart = false,
    this.onRestart,
    this.healthTimeout = const Duration(seconds: 5),
    this.recoveryTimeout = const Duration(seconds: 20),
    this.pollInterval = const Duration(milliseconds: 500),
    this.ensureV2Password,
  });

  final ConnectionCancellation? cancellation;
  final OpencodeRecoveryBudget? recovery;
  final bool forceRestart;
  final void Function()? onRestart;
  final Duration healthTimeout;
  final Duration recoveryTimeout;
  final Duration pollInterval;
  final Future<String> Function()? ensureV2Password;
}

class OpencodeConnection {
  const OpencodeConnection({
    required this.tunnel,
    required this.client,
    required this.version,
    this.protocol = OpencodeProtocol.v1,
    this.binaryPath,
    this.installedVersion,
    this.update = OpencodeUpdateStatus.unknown,
    this.serverPassword,
  });

  final PortForwarder tunnel;
  final OpencodeClient client;

  /// Version the running server reports.
  final String version;
  final OpencodeProtocol protocol;
  final String? binaryPath;

  /// Version of the CLI on disk, which may be newer than [version].
  final String? installedVersion;
  final OpencodeUpdateStatus update;

  /// In-memory only; used to read the v2 server before a restart.
  final String? serverPassword;

  int get localPort => tunnel.localPort;

  static Future<OpencodeConnection> open(
    SshConnection ssh, {
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  }) => _open(ssh, onStage: onStage, reconnecting: false, options: options);

  static Future<OpencodeConnection> reopen(
    SshConnection ssh, {
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  }) => _open(
    ssh,
    knownBinary: knownBinary,
    onStage: onStage,
    reconnecting: true,
    options: options,
  );

  static Future<OpencodeConnection> _open(
    SshConnection ssh, {
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    required bool reconnecting,
    OpencodeConnectionOptions? options,
  }) async {
    final settings = options ?? const OpencodeConnectionOptions();
    final recovery = settings.recovery ?? OpencodeRecoveryBudget();
    final cancellation = settings.cancellation ?? ConnectionCancellation();
    final bootstrap = OpencodeBootstrap(
      ssh,
      recoveryTimeout: settings.recoveryTimeout,
      pollInterval: settings.pollInterval,
      cancellation: cancellation,
    );
    var binaryPath = knownBinary;
    ConnectionForwarder? tunnel;
    OpencodeClient? client;
    Future<void> closeTransport() async {
      client?.close();
      await tunnel?.close();
      client = null;
      tunnel = null;
    }

    final cancelled = cancellation.whenCancelled.asStream().listen((_) {
      client?.close();
      unawaited(tunnel?.close());
    });
    Future<void> ensure({bool forceRestart = false}) async {
      binaryPath = await cancellation.bind(
        bootstrap.ensureServer(
          onStage: onStage,
          knownBinary: binaryPath,
          recovery: recovery,
          forceRestart: forceRestart,
          ensureV2Password: settings.ensureV2Password,
          onRestart: settings.onRestart,
        ),
      );
      cancellation.check();
    }

    Future<OpencodeHealth> openTunnel() async {
      cancellation.check();
      onStage?.call(BootstrapStage.openingTunnel);
      final forwarder = ConnectionForwarder(ssh);
      tunnel = forwarder;
      final localPort = await cancellation.bind(
        forwarder.start(opencodeRemotePort),
      );
      cancellation.check();
      final baseUrl = Uri.parse('http://127.0.0.1:$localPort');
      final timeout = recovery.used
          ? settings.recoveryTimeout
          : settings.healthTimeout;
      client = bootstrap.protocol == OpencodeProtocol.v2
          ? OpencodeV2Client(
              baseUrl: baseUrl,
              password: bootstrap.serverPassword ?? '',
              timeout: timeout,
            )
          : OpencodeV1Client(baseUrl: baseUrl, timeout: timeout);
      return cancellation.bind(_checkHealth(client!));
    }

    try {
      if (!reconnecting || settings.forceRestart) {
        await ensure(forceRestart: settings.forceRestart);
      } else {
        // Follow the server that is up now: opencode may have been updated
        // while the app was disconnected.
        try {
          binaryPath = await cancellation.bind(
            bootstrap.inspect(
              knownBinary: binaryPath,
              ensureV2Password: settings.ensureV2Password,
            ),
          );
        } on ConnectionCancelled {
          rethrow;
        } catch (_) {
          // The tunnel's health check below reports the actual failure.
        }
        if (bootstrap.update.upgrade) await ensure();
      }
      OpencodeHealth health;
      try {
        health = await openTunnel();
      } catch (error) {
        await closeTransport();
        cancellation.check();
        if (error is TimeoutException && !bootstrap.update.stale) {
          await ensure(forceRestart: true);
        } else if (reconnecting) {
          await ensure();
        } else {
          rethrow;
        }
        health = await openTunnel();
      }
      return OpencodeConnection(
        tunnel: tunnel!,
        client: client!,
        version: health.version,
        protocol: bootstrap.protocol,
        binaryPath: binaryPath,
        installedVersion: bootstrap.detectedVersion?.value,
        update: OpencodeUpdateStatus.compare(
          installed: bootstrap.detectedVersion?.value,
          running: health.version,
        ),
        serverPassword: bootstrap.serverPassword,
      );
    } catch (error) {
      await closeTransport();
      if (error is OpencodeProtocolMismatchException) {
        throw OpencodeBootstrap.protocolMismatchFailure(
          installedVersion: bootstrap.detectedVersion?.value,
        );
      }
      if (error is OpencodeHttpException && error.statusCode == 401) {
        throw const ConnectionFailure(
          ConnectionErrorCode.opencodeV2PasswordMismatch,
          'Cổng 4096 có opencode v2 với mật khẩu khác.',
          step: ConnectionStep.health,
        );
      }
      if (error is ConnectionCancelled) rethrow;
      if (error is ConnectionFailure &&
          error.code == ConnectionErrorCode.opencodeUnhealthy &&
          recovery.used) {
        throw ConnectionFailure(
          ConnectionErrorCode.opencodeUnresponsive,
          'opencode trên server không phản hồi',
          step: ConnectionStep.health,
          detail:
              'Thời gian chờ: ${settings.recoveryTimeout.inMilliseconds}ms\n${recovery.diagnostics}\n${error.detail}',
        );
      }
      if (error is ConnectionFailure) rethrow;
      throw ConnectionFailure(
        error is TimeoutException && recovery.used
            ? ConnectionErrorCode.opencodeUnresponsive
            : ConnectionErrorCode.opencodeUnhealthy,
        'opencode trên server không phản hồi',
        step: ConnectionStep.health,
        detail:
            'Thời gian chờ: ${(recovery.used ? settings.recoveryTimeout : settings.healthTimeout).inMilliseconds}ms\n${recovery.diagnostics}\n${error.runtimeType}: $error',
      );
    } finally {
      await cancelled.cancel();
    }
  }

  static Future<OpencodeHealth> _checkHealth(OpencodeClient client) async {
    final watch = Stopwatch()..start();
    developer.log('event=start step=health', name: 'rc.connect');
    try {
      final health = await client.health();
      if (!health.healthy) {
        throw const ConnectionFailure(
          ConnectionErrorCode.opencodeUnhealthy,
          'opencode không phản hồi.',
          step: ConnectionStep.health,
          detail: 'GET /global/health returned healthy=false.',
        );
      }
      developer.log(
        'event=ok step=health elapsedMs=${watch.elapsedMilliseconds}',
        name: 'rc.connect',
      );
      return health;
    } catch (error) {
      developer.log(
        'event=error step=health elapsedMs=${watch.elapsedMilliseconds} errorType=${error.runtimeType}',
        name: 'rc.connect',
        level: 1000,
      );
      rethrow;
    }
  }

  Future<void> close() async {
    client.close();
    await tunnel.close();
  }
}
