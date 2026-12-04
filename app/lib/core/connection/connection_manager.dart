import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/servers/server_repository.dart';
import '../opencode/bootstrap.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_connection.dart';
import '../ssh/dartssh_connector.dart';
import '../ssh/host_key_policy.dart';
import '../ssh/ssh_connector.dart';
import 'connection_failure.dart';

enum ConnectionStatus {
  idle,
  connecting,
  verifyingHostKey,
  locatingOpencode,
  startingServer,
  openingTunnel,
  ready,
  failed,
}

class ServerConnection {
  const ServerConnection({
    this.status = ConnectionStatus.idle,
    this.failedAt,
    this.error,
    this.hostKey,
    this.version,
    this.localPort,
    this.operationBusy = false,
    this.operationLog = '',
    this.operationError,
  });

  final ConnectionStatus status;
  final ConnectionStatus? failedAt;
  final ConnectionFailure? error;
  final HostKeyInfo? hostKey;
  final String? version;
  final int? localPort;
  final bool operationBusy;
  final String operationLog;
  final String? operationError;

  bool get isBusy =>
      status != ConnectionStatus.idle &&
      status != ConnectionStatus.ready &&
      status != ConnectionStatus.failed;
}

final sshConnectorProvider = Provider<SshConnector>(
  (ref) => const DartSshConnector(),
);

typedef OpenOpencode = Future<OpencodeConnection> Function(
  SshConnection ssh, {
  void Function(BootstrapStage)? onStage,
});

final openOpencodeProvider = Provider<OpenOpencode>(
  (ref) => OpencodeConnection.open,
);

// Kept alive for the lifetime of the app, including when no screen watches it.
final connectionManagerProvider =
    NotifierProvider<ConnectionManager, Map<String, ServerConnection>>(
      ConnectionManager.new,
    );

class ConnectionManager extends Notifier<Map<String, ServerConnection>> {
  final _attempts = <String, _ConnectionAttempt>{};
  bool _disposed = false;

  @override
  Map<String, ServerConnection> build() {
    ref.onDispose(() {
      _disposed = true;
      for (final attempt in _attempts.values) {
        unawaited(attempt.close());
      }
      _attempts.clear();
    });
    return const {};
  }

  OpencodeClient? clientFor(String serverId) =>
      _attempts[serverId]?.opencode?.client;

  SshConnection? sshFor(String serverId) => _attempts[serverId]?.ssh;

  Future<void> connect(String serverId) async {
    if (_attempts.containsKey(serverId)) return;
    final attempt = _ConnectionAttempt();
    _attempts[serverId] = attempt;
    _set(
      serverId,
      attempt,
      const ServerConnection(status: ConnectionStatus.connecting),
    );
    ServerSecret? secret;
    try {
      final repository = ref.read(serverRepositoryProvider.notifier);
      final profile = await repository.get(serverId);
      attempt.cancellation.check();
      if (profile == null) {
        throw const ConnectionFailure(
          ConnectionErrorCode.serverMissing,
          'Không tìm thấy server. Hãy quay về danh sách server.',
        );
      }
      secret = await repository.readSecret(serverId);
      attempt.cancellation.check();
      if (secret == null) {
        throw const ConnectionFailure(
          ConnectionErrorCode.authenticationFailed,
          'Thiếu thông tin xác thực. Hãy sửa server và nhập lại.',
        );
      }
      final ssh = await ref
          .read(sshConnectorProvider)
          .connect(
            profile: profile,
            secret: secret,
            cancellation: attempt.cancellation,
            onVerifyHostKey: (key) async {
              attempt.cancellation.check();
              _set(
                serverId,
                attempt,
                const ServerConnection(
                  status: ConnectionStatus.verifyingHostKey,
                ),
              );
              final decision = const HostKeyPolicy().evaluate(
                profile.hostKeyFingerprint,
                key.fingerprint,
              );
              if (decision == HostKeyDecision.changed) {
                throw _changedKey(profile.hostKeyFingerprint!, key.fingerprint);
              }
              if (decision == HostKeyDecision.trusted) return true;

              final answer = Completer<bool>();
              attempt.hostKeyAnswer = answer;
              attempt.hostKey = key;
              _set(
                serverId,
                attempt,
                ServerConnection(
                  status: ConnectionStatus.verifyingHostKey,
                  hostKey: key,
                ),
              );
              final accepted = await attempt.cancellation.bind(answer.future);
              attempt.hostKeyAnswer = null;
              attempt.hostKey = null;
              if (!accepted) {
                throw const ConnectionFailure(
                  ConnectionErrorCode.hostKeyRejected,
                  'Đã huỷ xác minh host key. Server chưa được tin cậy.',
                );
              }
              attempt.cancellation.check();
              // Merge into the latest profile so TOFU cannot overwrite form edits.
              final latest = await repository.get(serverId);
              attempt.cancellation.check();
              if (latest == null ||
                  latest.host != profile.host ||
                  latest.port != profile.port) {
                throw const ConnectionFailure(
                  ConnectionErrorCode.serverMissing,
                  'Thông tin server đã thay đổi. Hãy kết nối lại.',
                );
              }
              if (latest.hostKeyFingerprint != null &&
                  latest.hostKeyFingerprint != key.fingerprint) {
                throw _changedKey(latest.hostKeyFingerprint!, key.fingerprint);
              }
              try {
                await repository.save(
                  latest.withHostKeyFingerprint(key.fingerprint),
                );
              } catch (_) {
                throw const ConnectionFailure(
                  ConnectionErrorCode.storageFailed,
                  'Không lưu được host key. Vui lòng thử lại.',
                );
              }
              attempt.cancellation.check();
              _set(
                serverId,
                attempt,
                const ServerConnection(
                  status: ConnectionStatus.verifyingHostKey,
                ),
              );
              return true;
            },
          );
      attempt.ssh = ssh;
      attempt.cancellation.check();
      unawaited(
        ssh.done.then<void>(
          (_) => _connectionLost(serverId, attempt),
          onError: (Object _) => _connectionLost(serverId, attempt),
        ),
      );

      await _openAttempt(serverId, attempt, ssh);
    } on ConnectionCancelled {
      await attempt.close();
    } catch (error) {
      final failure = error is ConnectionFailure
          ? error
          : const ConnectionFailure(
              ConnectionErrorCode.unknown,
              'Không thể kết nối server. Vui lòng thử lại.',
            );
      if (_isCurrent(serverId, attempt)) {
        var details = failure.details;
        for (final value in [
          secret?.password,
          secret?.privateKey,
          secret?.passphrase,
        ]) {
          if (value != null && value.isNotEmpty) {
            details = details?.replaceAll(value, '[đã ẩn]');
          }
        }
        _set(
          serverId,
          attempt,
          ServerConnection(
            status: ConnectionStatus.failed,
            failedAt: state[serverId]?.status,
            error: ConnectionFailure(
              failure.code,
              failure.message,
              details: details,
            ),
          ),
        );
      }
      if (failure.code != ConnectionErrorCode.opencodeMissing) {
        await attempt.close();
      }
    } finally {
      if (attempt.cancellation.isCancelled &&
          identical(_attempts[serverId], attempt)) {
        _attempts.remove(serverId);
      }
    }
  }

  Future<void> installOpencode(
    String serverId, {
    void Function(String chunk)? onOutput,
  }) async {
    final attempt = _attempts[serverId];
    final ssh = attempt?.ssh;
    if (attempt == null || ssh == null || !_isCurrent(serverId, attempt)) {
      throw StateError('SSH chưa sẵn sàng để cài opencode.');
    }
    _beginOperation(serverId, attempt);
    try {
      final bootstrap = OpencodeBootstrap(ssh);
      await bootstrap.install(
        onOutput: (chunk) {
          _appendOperationLog(serverId, attempt, chunk);
          onOutput?.call(chunk);
        },
      );
      await _openAttempt(serverId, attempt, ssh);
    } catch (error) {
      _operationFailed(
        serverId,
        attempt,
        error,
        fallbackCode: ConnectionErrorCode.opencodeInstallFailed,
        fallbackMessage: 'Cài opencode thất bại. Kiểm tra log cuối và thử lại.',
      );
      rethrow;
    }
  }

  Future<void> updateOpencode(
    String serverId, {
    void Function(String chunk)? onOutput,
  }) async {
    final attempt = _attempts[serverId];
    final ssh = attempt?.ssh;
    if (attempt == null || ssh == null || !_isCurrent(serverId, attempt)) {
      throw StateError('SSH chưa sẵn sàng để cập nhật opencode.');
    }
    _beginOperation(serverId, attempt);
    try {
      final bootstrap = OpencodeBootstrap(ssh);
      await bootstrap.upgrade(
        onOutput: (chunk) {
          _appendOperationLog(serverId, attempt, chunk);
          onOutput?.call(chunk);
        },
      );
      final previous = attempt.opencode;
      attempt.opencode = null;
      await previous?.close();
      await _openAttempt(serverId, attempt, ssh);
    } catch (error) {
      final reconnectRequired =
          state[serverId]?.status != ConnectionStatus.ready;
      _operationFailed(
        serverId,
        attempt,
        error,
        fallbackCode: ConnectionErrorCode.opencodeUpgradeFailed,
        fallbackMessage: 'Cập nhật opencode thất bại. Kiểm tra log cuối.',
        preserveReady: true,
      );
      if (reconnectRequired && identical(_attempts[serverId], attempt)) {
        _attempts.remove(serverId);
        await attempt.close();
      }
      rethrow;
    }
  }

  Future<void> _openAttempt(
    String serverId,
    _ConnectionAttempt attempt,
    SshConnection ssh,
  ) async {
    final opened = await ref.read(openOpencodeProvider)(
      ssh,
      onStage: (stage) {
        attempt.cancellation.check();
        final current = state[serverId];
        _set(
          serverId,
          attempt,
          ServerConnection(
            status: switch (stage) {
              BootstrapStage.locatingOpencode =>
                ConnectionStatus.locatingOpencode,
              BootstrapStage.startingServer => ConnectionStatus.startingServer,
              BootstrapStage.openingTunnel => ConnectionStatus.openingTunnel,
            },
            operationBusy: current?.operationBusy ?? false,
            operationLog: current?.operationLog ?? '',
          ),
        );
      },
    );
    if (attempt.cancellation.isCancelled) {
      await opened.close();
      attempt.cancellation.check();
    }
    attempt.opencode = opened;
    _set(
      serverId,
      attempt,
      ServerConnection(
        status: ConnectionStatus.ready,
        version: opened.version,
        localPort: opened.localPort,
        operationLog: state[serverId]?.operationLog ?? '',
      ),
    );
  }

  void _beginOperation(String id, _ConnectionAttempt attempt) {
    final current = state[id] ?? const ServerConnection();
    _set(
      id,
      attempt,
      ServerConnection(
        status: current.status,
        failedAt: current.failedAt,
        error: current.error,
        hostKey: current.hostKey,
        version: current.version,
        localPort: current.localPort,
        operationBusy: true,
        operationLog: '',
      ),
    );
  }

  void _appendOperationLog(
    String id,
    _ConnectionAttempt attempt,
    String chunk,
  ) {
    final current = state[id];
    if (current == null) return;
    final lines = '${current.operationLog}$chunk'.split('\n');
    if (lines.length > 500) lines.removeRange(0, lines.length - 500);
    _set(
      id,
      attempt,
      ServerConnection(
        status: current.status,
        failedAt: current.failedAt,
        error: current.error,
        hostKey: current.hostKey,
        version: current.version,
        localPort: current.localPort,
        operationBusy: true,
        operationLog: lines.join('\n'),
      ),
    );
  }

  void _operationFailed(
    String id,
    _ConnectionAttempt attempt,
    Object error, {
    required ConnectionErrorCode fallbackCode,
    required String fallbackMessage,
    bool preserveReady = false,
  }) {
    final current = state[id];
    if (current == null) return;
    final failure = error is ConnectionFailure
        ? error
        : ConnectionFailure(fallbackCode, fallbackMessage);
    final details = failure.details ?? _lastLines(current.operationLog, 20);
    final displayFailure = ConnectionFailure(
      failure.code,
      failure.message,
      details: details.isEmpty ? null : details,
    );
    _set(
      id,
      attempt,
      ServerConnection(
        status: preserveReady && current.status == ConnectionStatus.ready
            ? ConnectionStatus.ready
            : ConnectionStatus.failed,
        failedAt: current.failedAt,
        error: displayFailure,
        version: current.version,
        localPort: current.localPort,
        operationLog: current.operationLog,
        operationError: displayFailure.message,
      ),
    );
  }

  static String _lastLines(String text, int count) => text
      .split('\n')
      .where((line) => line.isNotEmpty)
      .toList()
      .reversed
      .take(count)
      .toList()
      .reversed
      .join('\n');

  void answerHostKey(String serverId, HostKeyInfo key, bool accepted) {
    final attempt = _attempts[serverId];
    if (attempt == null || !identical(attempt.hostKey, key)) return;
    final answer = attempt.hostKeyAnswer;
    if (answer != null && !answer.isCompleted) answer.complete(accepted);
  }

  Future<void> disconnect(String serverId) async {
    final attempt = _attempts.remove(serverId);
    if (!_disposed) state = {...state, serverId: const ServerConnection()};
    await attempt?.close();
  }

  Future<void> _connectionLost(String id, _ConnectionAttempt attempt) async {
    if (!_isCurrent(id, attempt)) return;
    _set(
      id,
      attempt,
      ServerConnection(
        status: ConnectionStatus.failed,
        failedAt: state[id]?.status,
        error: const ConnectionFailure(
          ConnectionErrorCode.connectionLost,
          'Mất kết nối SSH. Kiểm tra mạng và bấm Thử lại.',
        ),
      ),
    );
    _attempts.remove(id);
    await attempt.close();
  }

  bool _isCurrent(String id, _ConnectionAttempt attempt) =>
      !_disposed &&
      identical(_attempts[id], attempt) &&
      !attempt.cancellation.isCancelled;

  void _set(
    String id,
    _ConnectionAttempt attempt,
    ServerConnection connection,
  ) {
    if (_isCurrent(id, attempt)) state = {...state, id: connection};
  }

  ConnectionFailure _changedKey(String oldKey, String newKey) =>
      ConnectionFailure(
        ConnectionErrorCode.hostKeyChanged,
        'Host key đã thay đổi. Kết nối bị chặn. Kiểm tra server trước khi quên host key trong màn hình sửa server.',
        details: 'Fingerprint cũ: $oldKey\nFingerprint mới: $newKey',
      );
}

class _ConnectionAttempt {
  final cancellation = ConnectionCancellation();
  SshConnection? ssh;
  OpencodeConnection? opencode;
  HostKeyInfo? hostKey;
  Completer<bool>? hostKeyAnswer;

  Future<void> close() async {
    cancellation.cancel();
    final answer = hostKeyAnswer;
    if (answer != null && !answer.isCompleted) answer.complete(false);
    hostKeyAnswer = null;
    final opened = opencode;
    final connected = ssh;
    opencode = null;
    ssh = null;
    try {
      await opened?.close();
    } catch (_) {
      // Continue closing SSH even if a tunnel has already failed.
    }
    try {
      await connected?.close();
    } catch (_) {
      // A disconnected transport may already have closed its socket.
    }
  }
}
