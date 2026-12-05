import 'dart:async';
import 'dart:developer' as developer;

import '../connection/connection_failure.dart';
import '../connection/connection_forwarder.dart';
import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import 'bootstrap.dart';
import 'opencode_client.dart';

class OpencodeConnectionOptions {
  const OpencodeConnectionOptions({
    this.cancellation,
    this.recovery,
    this.forceRestart = false,
    this.onRestart,
    this.healthTimeout = const Duration(seconds: 5),
    this.recoveryTimeout = const Duration(seconds: 20),
    this.pollInterval = const Duration(milliseconds: 500),
  });

  final ConnectionCancellation? cancellation;
  final OpencodeRecoveryBudget? recovery;
  final bool forceRestart;
  final void Function()? onRestart;
  final Duration healthTimeout;
  final Duration recoveryTimeout;
  final Duration pollInterval;
}

class OpencodeConnection {
  const OpencodeConnection({
    required this.tunnel,
    required this.client,
    required this.version,
    this.binaryPath,
  });

  final PortForwarder tunnel;
  final OpencodeClient client;
  final String version;
  final String? binaryPath;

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
      client = OpencodeClient(
        baseUrl: Uri.parse('http://127.0.0.1:$localPort'),
        timeout: recovery.used
            ? settings.recoveryTimeout
            : settings.healthTimeout,
      );
      return cancellation.bind(_checkHealth(client!));
    }

    try {
      if (!reconnecting || settings.forceRestart) {
        await ensure(forceRestart: settings.forceRestart);
      }
      OpencodeHealth health;
      try {
        health = await openTunnel();
      } catch (error) {
        await closeTransport();
        cancellation.check();
        if (error is TimeoutException) {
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
        binaryPath: binaryPath,
      );
    } catch (error) {
      await closeTransport();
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
