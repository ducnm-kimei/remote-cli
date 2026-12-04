import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/servers/server_repository.dart';
import '../../features/settings/settings_controller.dart';
import '../opencode/bootstrap.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_connection.dart';
import '../ssh/dartssh_connector.dart';
import '../ssh/host_key_policy.dart';
import '../ssh/ssh_connector.dart';
import 'connection_failure.dart';
import 'reconnect_backoff.dart';

enum ConnectionStatus {
  idle,
  connecting,
  verifyingHostKey,
  locatingOpencode,
  startingServer,
  openingTunnel,
  ready,
  reconnecting,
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
    this.reconnectAttempt = 0,
    this.nextRetryAt,
    this.lastError,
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
  final int reconnectAttempt;
  final DateTime? nextRetryAt;
  final String? lastError;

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

typedef ReopenOpencode = Future<OpencodeConnection> Function(
  SshConnection ssh, {
  String? knownBinary,
  void Function(BootstrapStage)? onStage,
});

final openOpencodeProvider = Provider<OpenOpencode>(
  (ref) => OpencodeConnection.open,
);

final reopenOpencodeProvider = Provider<ReopenOpencode>(
  (ref) => OpencodeConnection.reopen,
);

final connectivityEventsProvider = Provider<Stream<List<ConnectivityResult>>>(
  (ref) => Connectivity().onConnectivityChanged,
);

// Kept alive for the lifetime of the app, including when no screen watches it.
final connectionManagerProvider =
    NotifierProvider<ConnectionManager, Map<String, ServerConnection>>(
      ConnectionManager.new,
    );

class ConnectionManager extends Notifier<Map<String, ServerConnection>> {
  final _attempts = <String, _ConnectionAttempt>{};
  final _backoff = const ReconnectBackoff();
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  _ConnectionLifecycleObserver? _lifecycleObserver;
  Set<ConnectivityResult>? _lastConnectivity;
  bool _networkAvailable = true;
  bool _disposed = false;

  @override
  Map<String, ServerConnection> build() {
    final observer = _ConnectionLifecycleObserver(_checkAllHealth);
    _lifecycleObserver = observer;
    WidgetsBinding.instance.addObserver(observer);
    try {
      _connectivitySubscription = ref
          .read(connectivityEventsProvider)
          .listen(_onConnectivityChanged, onError: (Object _) {});
    } catch (_) {
      // Platform connectivity is optional; SSH/SSE monitoring remains active.
    }
    ref.onDispose(() {
      _disposed = true;
      WidgetsBinding.instance.removeObserver(observer);
      unawaited(_connectivitySubscription?.cancel());
      _lifecycleObserver = null;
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
    final active = _attempts[serverId];
    if (active != null) {
      if (active.reconnecting && !active.running) retryNow(serverId);
      return;
    }
    await _runConnect(serverId, _ConnectionAttempt(), reconnecting: false);
  }

  Future<void> _runConnect(
    String serverId,
    _ConnectionAttempt attempt, {
    required bool reconnecting,
    int reconnectAttempt = 0,
  }) async {
    if (_disposed) return;
    attempt.retryTimer?.cancel();
    attempt.retryTimer = null;
    attempt.running = true;
    attempt.reconnecting = reconnecting;
    attempt.reconnectAttempt = reconnectAttempt;
    _attempts[serverId] = attempt;
    final prior = state[serverId];
    _set(
      serverId,
      attempt,
      reconnecting
          ? ServerConnection(
              status: ConnectionStatus.reconnecting,
              reconnectAttempt: reconnectAttempt,
              nextRetryAt: prior?.nextRetryAt,
              lastError: prior?.lastError,
              version: prior?.version,
              localPort: prior?.localPort,
            )
          : const ServerConnection(status: ConnectionStatus.connecting),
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

      await _openAttempt(
        serverId,
        attempt,
        ssh,
        knownBinary: reconnecting ? attempt.knownBinary : null,
      );
      if (_isCurrent(serverId, attempt)) unawaited(_rememberConnected(serverId));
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
        if (reconnecting) {
          await _queueReconnect(
            serverId,
            attempt,
            ConnectionFailure(failure.code, failure.message, details: details),
            reconnectAttempt + 1,
          );
        } else {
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
      }
      if (!reconnecting && failure.code != ConnectionErrorCode.opencodeMissing) {
        await attempt.close();
      }
    } finally {
      attempt.running = false;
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
    {String? knownBinary}
  ) async {
    final onStage = (stage) {
      attempt.cancellation.check();
      final current = state[serverId];
      _set(
        serverId,
        attempt,
        ServerConnection(
          status: attempt.reconnecting
              ? ConnectionStatus.reconnecting
              : switch (stage) {
                  BootstrapStage.locatingOpencode =>
                    ConnectionStatus.locatingOpencode,
                  BootstrapStage.startingServer =>
                    ConnectionStatus.startingServer,
                  BootstrapStage.openingTunnel => ConnectionStatus.openingTunnel,
                },
          reconnectAttempt: attempt.reconnectAttempt,
          nextRetryAt: current?.nextRetryAt,
          lastError: current?.lastError,
          operationBusy: current?.operationBusy ?? false,
          operationLog: current?.operationLog ?? '',
        ),
      );
    };
    final opened = knownBinary == null
        ? await ref.read(openOpencodeProvider)(
            ssh,
            onStage: onStage,
          )
        : await ref.read(reopenOpencodeProvider)(
            ssh,
            knownBinary: knownBinary,
            onStage: onStage,
          );
    if (attempt.cancellation.isCancelled) {
      await opened.close();
      attempt.cancellation.check();
    }
    attempt.opencode = opened;
    attempt.knownBinary = opened.binaryPath ?? attempt.knownBinary;
    attempt.reconnecting = false;
    attempt.reconnectAttempt = 0;
    attempt.lossHandled = false;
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
    attempt?.retryTimer?.cancel();
    if (!_disposed) state = {...state, serverId: const ServerConnection()};
    await attempt?.close();
  }

  Future<void> _connectionLost(String id, _ConnectionAttempt attempt) async {
    if (!_isCurrent(id, attempt) || attempt.lossHandled) return;
    attempt.lossHandled = true;
    await _queueReconnect(
      id,
      attempt,
      const ConnectionFailure(
        ConnectionErrorCode.connectionLost,
        'Mất kết nối. Đang thử kết nối lại…',
      ),
      1,
    );
  }

  Future<void> _queueReconnect(
    String id,
    _ConnectionAttempt previous,
    ConnectionFailure failure,
    int attemptNumber,
  ) async {
    if (!_isCurrent(id, previous)) return;
    final knownBinary = previous.knownBinary;
    final current = state[id];
    await previous.close();
    if (!_disposed && identical(_attempts[id], previous)) _attempts.remove(id);
    if (_disposed) return;

    final retry = _ConnectionAttempt()
      ..reconnecting = true
      ..reconnectAttempt = attemptNumber
      ..knownBinary = knownBinary;
    _attempts[id] = retry;
    final delay = _backoff.delayFor(attemptNumber);
    final retryAt = DateTime.now().toUtc().add(delay);
    state = {
      ...state,
      id: ServerConnection(
        status: ConnectionStatus.reconnecting,
        reconnectAttempt: attemptNumber,
        nextRetryAt: retryAt,
        lastError: failure.message,
        error: failure,
        version: current?.version,
        localPort: current?.localPort,
      ),
    };
    retry.retryTimer = Timer(delay, () {
      if (_isCurrent(id, retry) && !retry.running) {
        unawaited(
          _runConnect(
            id,
            retry,
            reconnecting: true,
            reconnectAttempt: attemptNumber,
          ),
        );
      }
    });
  }

  void retryNow(String serverId) {
    final attempt = _attempts[serverId];
    if (attempt == null || !attempt.reconnecting || attempt.running) return;
    attempt.retryTimer?.cancel();
    attempt.retryTimer = null;
    unawaited(
      _runConnect(
        serverId,
        attempt,
        reconnecting: true,
        reconnectAttempt: attempt.reconnectAttempt,
      ),
    );
  }

  void reportSseFailure(String serverId) {
    final attempt = _attempts[serverId];
    if (attempt != null) unawaited(_connectionLost(serverId, attempt));
  }

  Future<void> checkHealth(String serverId) async {
    final attempt = _attempts[serverId];
    if (attempt == null || attempt.reconnecting || attempt.running) return;
    final client = attempt.opencode?.client;
    if (client == null) return;
    try {
      final health = await client.health();
      if (!health.healthy) throw const FormatException('Health unavailable.');
    } catch (_) {
      await _connectionLost(serverId, attempt);
    }
  }

  Future<void> _checkAllHealth() async {
    for (final id in _attempts.keys.toList()) {
      await checkHealth(id);
    }
  }

  void _onConnectivityChanged(List<ConnectivityResult> results) {
    final current = results.toSet();
    final changed = _lastConnectivity != null &&
        !_sameConnectivity(_lastConnectivity!, current);
    final available = current.any((result) => result != ConnectivityResult.none);
    final restored = available && !_networkAvailable;
    _lastConnectivity = current;
    _networkAvailable = available;
    if (!changed && !restored) return;
    for (final entry in _attempts.entries.toList()) {
      if (entry.value.reconnecting) {
        if (available) retryNow(entry.key);
      } else {
        unawaited(checkHealth(entry.key));
      }
    }
  }

  bool _sameConnectivity(Set<ConnectivityResult> a, Set<ConnectivityResult> b) =>
      a.length == b.length && a.containsAll(b);

  Future<void> _rememberConnected(String serverId) async {
    try {
      await ref
          .read(settingsControllerProvider.notifier)
          .markServerConnected(serverId);
    } catch (_) {
      // Persistence must not interrupt a healthy server connection.
    }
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
  Timer? retryTimer;
  String? knownBinary;
  int reconnectAttempt = 0;
  bool reconnecting = false;
  bool running = false;
  bool lossHandled = false;

  Future<void> close() async {
    retryTimer?.cancel();
    retryTimer = null;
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

class _ConnectionLifecycleObserver with WidgetsBindingObserver {
  _ConnectionLifecycleObserver(this.onResume);

  final Future<void> Function() onResume;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(onResume());
  }
}
