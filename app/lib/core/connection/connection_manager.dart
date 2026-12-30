import 'dart:async';
import 'dart:developer' as developer;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/servers/server_repository.dart';
import '../agents/agent_backend.dart';
import '../agents/cli_operation_log.dart';
import '../agents/codex_backend.dart';
import '../agents/installable_backend.dart';
import '../agents/opencode_backend.dart';
import '../util/redact.dart';
import '../../features/settings/settings_controller.dart';
import '../opencode/bootstrap.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_connection.dart';
import '../opencode/semver.dart';
import '../ssh/dartssh_connector.dart';
import '../ssh/host_key_policy.dart';
import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import 'connection_failure.dart';
import 'connection_diagnostics.dart';
import 'reconnect_backoff.dart';
import 'dual_ssh_connection.dart';
import 'history_client.dart';
import 'reconnect_history.dart';

export '../agents/agent_backend.dart' show OpenOpencode, ReopenOpencode;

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

enum OpencodeRestartStatus { none, running, succeeded, failed }

class ServerConnection {
  const ServerConnection({
    this.status = ConnectionStatus.idle,
    this.failedAt,
    this.error,
    this.hostKey,
    this.version,
    this.protocol = OpencodeProtocol.v1,
    this.localPort,
    this.operationBusy = false,
    this.operationLog = '',
    this.operationError,
    this.reconnectAttempt = 0,
    this.nextRetryAt,
    this.lastError,
    this.restartStatus = OpencodeRestartStatus.none,
    this.backends = const {},
    this.cliSetup = CliSetupPhase.none,
    this.enabledBackends = const {AgentBackendId.opencode},
    this.slowNetwork = false,
    this.transportRecovering = false,
    this.lostPaths = const {},
    this.reconnectEvents = const [],
    this.opencodeUpdate,
  });

  final ConnectionStatus status;
  final ConnectionStatus? failedAt;
  final ConnectionFailure? error;
  final HostKeyInfo? hostKey;
  final String? version;
  final OpencodeProtocol protocol;
  final int? localPort;
  final bool operationBusy;
  final String operationLog;
  final String? operationError;
  final int reconnectAttempt;
  final DateTime? nextRetryAt;
  final String? lastError;
  final OpencodeRestartStatus restartStatus;
  final Map<AgentBackendId, AgentBackendState> backends;
  final CliSetupPhase cliSetup;
  final Set<AgentBackendId> enabledBackends;
  final bool slowNetwork;
  final bool transportRecovering;
  final Set<SshPathKind> lostPaths;
  final List<SshPathEvent> reconnectEvents;

  /// Installed versus running opencode, as last observed over SSH.
  final OpencodeUpdateStatus? opencodeUpdate;

  Set<AgentBackendId> get readyBackends => status != ConnectionStatus.ready
      ? const {}
      : backends.isEmpty
      ? enabledBackends.intersection(const {AgentBackendId.opencode})
      : backends.entries
            .where(
              (entry) =>
                  enabledBackends.contains(entry.key) && entry.value.ready,
            )
            .map((entry) => entry.key)
            .toSet();

  ServerConnection _withCliData(_ConnectionAttempt attempt) => ServerConnection(
    status: status,
    failedAt: failedAt,
    error: error,
    hostKey: hostKey,
    version: version,
    protocol: protocol,
    localPort: localPort,
    operationBusy: operationBusy,
    operationLog: operationLog,
    operationError: operationError,
    reconnectAttempt: reconnectAttempt,
    nextRetryAt: nextRetryAt,
    lastError: lastError,
    restartStatus: restartStatus,
    opencodeUpdate: opencodeUpdate,
    backends: Map.unmodifiable(attempt.backends),
    cliSetup: attempt.cliSetup,
    enabledBackends: Set.unmodifiable(attempt.enabledBackends),
    slowNetwork:
        attempt.routes?.urgent.slow == true ||
        attempt.routes?.bulk.slow == true,
    transportRecovering: attempt.routes?.urgent.recovering == true,
    lostPaths: {
      if (attempt.routes?.urgent.lost == true) SshPathKind.urgent,
      if (attempt.routes?.bulk.lost == true) SshPathKind.bulk,
    },
    reconnectEvents: List.unmodifiable(attempt.reconnectEvents),
  );

  bool get isBusy =>
      status != ConnectionStatus.idle &&
      status != ConnectionStatus.ready &&
      status != ConnectionStatus.failed;
}

final sshConnectorProvider = Provider<SshConnector>(
  (ref) => const DartSshConnector(),
);

final openOpencodeProvider = Provider<OpenOpencode>(
  (ref) => OpencodeConnection.open,
);

final reopenOpencodeProvider = Provider<ReopenOpencode>(
  (ref) => OpencodeConnection.reopen,
);

final agentBackendsProvider = Provider<Map<AgentBackendId, AgentBackend>>(
  (ref) => {
    AgentBackendId.opencode: OpencodeBackend(
      openConnection: ref.watch(openOpencodeProvider),
      reopenConnection: ref.watch(reopenOpencodeProvider),
    ),
    AgentBackendId.claude: const InstallableBackend(AgentBackendId.claude),
    AgentBackendId.antigravity: const InstallableBackend(
      AgentBackendId.antigravity,
    ),
    AgentBackendId.codex: const CodexBackend(),
  },
);

final connectivityEventsProvider = Provider<Stream<List<ConnectivityResult>>>(
  (ref) => Connectivity().onConnectivityChanged,
);

final reconnectDelayProvider = Provider<Duration Function(int)>(
  (ref) => const ReconnectBackoff().delayFor,
);

// Kept alive for the lifetime of the app, including when no screen watches it.
final connectionManagerProvider =
    NotifierProvider<ConnectionManager, Map<String, ServerConnection>>(
      ConnectionManager.new,
    );

class ConnectionManager extends Notifier<Map<String, ServerConnection>> {
  final _attempts = <String, _ConnectionAttempt>{};
  // App-lifetime successes only; never persisted and never bypass SSH trust.
  final _discovery = <String, Map<AgentBackendId, AgentBackendState>>{};
  final _manuallyDisconnected = <String>{};
  final _cleanups = <String, Future<void>>{};
  final _transportRetries = StreamController<String>.broadcast();
  Stream<String> get transportRetries => _transportRetries.stream;
  final _recoveredPaths = StreamController<String>.broadcast();
  Stream<String> get recoveredPaths => _recoveredPaths.stream;
  Set<ConnectivityResult>? _lastConnectivity;
  bool _networkAvailable = true;
  bool _restored = false;
  bool _disposed = false;

  @override
  Map<String, ServerConnection> build() {
    ref.onDispose(() {
      _disposed = true;
      for (final attempt in _attempts.values) {
        unawaited(attempt.close());
      }
      _attempts.clear();
      unawaited(_transportRetries.close());
      unawaited(_recoveredPaths.close());
    });
    return const {};
  }

  OpencodeClient? clientFor(String serverId) {
    final client = _attempts[serverId]?.opencode?.client;
    return client == null ? null : controlClient(client);
  }

  AgentSessionClient? sessionClientFor(
    String serverId,
    AgentBackendId backend,
  ) => _attempts[serverId]?.agentConnections[backend]?.sessionClient;

  SshConnection? sshFor(String serverId) => _attempts[serverId]?.ssh;
  PortForwarder? tunnelFor(String serverId) =>
      _attempts[serverId]?.opencode?.tunnel;

  bool wasManuallyDisconnected(String serverId) =>
      _manuallyDisconnected.contains(serverId);

  Future<void> connect(String serverId) async {
    _manuallyDisconnected.remove(serverId);
    final active = _attempts[serverId];
    if (active != null) {
      if (state[serverId]?.status == ConnectionStatus.failed) {
        _attempts.remove(serverId);
        _cleanups[serverId] = active.close();
      } else {
        if (active.reconnecting && !active.running) retryNow(serverId);
        return;
      }
    }
    await _runConnect(
      serverId,
      _ConnectionAttempt()..cleanup = _cleanups[serverId],
      reconnecting: false,
    );
  }

  Future<void> restartOpencode(String serverId) =>
      _reconnectOpencode(serverId, forceRestart: true);

  Future<void> _reconnectOpencode(
    String serverId, {
    required bool forceRestart,
  }) async {
    if (state[serverId]?.isBusy == true ||
        state[serverId]?.operationBusy == true) {
      return;
    }
    final previous = _attempts.remove(serverId);
    final cleanup = previous?.close() ?? _cleanups[serverId];
    if (cleanup != null) _cleanups[serverId] = cleanup;
    _manuallyDisconnected.remove(serverId);
    await _runConnect(
      serverId,
      _ConnectionAttempt()
        ..cleanup = cleanup
        ..forceRestart = forceRestart,
      reconnecting: false,
    );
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
    if (reconnecting) {
      recordRecovery(serverId, 'server_reconnect', trigger: 'transport_lost');
    }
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
              protocol: prior?.protocol ?? OpencodeProtocol.v1,
              localPort: prior?.localPort,
              restartStatus: prior?.restartStatus ?? OpencodeRestartStatus.none,
            )
          : const ServerConnection(status: ConnectionStatus.connecting),
    );
    ServerSecret? secret;
    try {
      if (attempt.cleanup != null) {
        await attempt.cancellation.bind(attempt.cleanup!);
        attempt.cancellation.check();
      }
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
      attempt.secret = secret;
      attempt.cancellation.check();
      if (secret == null) {
        throw const ConnectionFailure(
          ConnectionErrorCode.authenticationFailed,
          'Thiếu thông tin xác thực. Hãy sửa server và nhập lại.',
        );
      }
      final sshWatch = Stopwatch()..start();
      final ssh = await ref
          .read(sshConnectorProvider)
          .connect(
            profile: profile,
            secret: secret,
            cancellation: attempt.cancellation,
            onVerifyHostKey: (key) async {
              attempt.cancellation.check();
              if (!reconnecting) {
                _set(
                  serverId,
                  attempt,
                  const ServerConnection(
                    status: ConnectionStatus.verifyingHostKey,
                  ),
                );
              }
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
                  step: ConnectionStep.hostKey,
                  detail: 'Host key consent was declined.',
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
      ref.read(connectionDiagnosticsProvider)(
        'step=ssh result=ok elapsedMs=${sshWatch.elapsedMilliseconds}',
      );
      if (attempt.cancellation.isCancelled) {
        await ssh.close();
        attempt.cancellation.check();
      }
      final routes = DualSshConnection(
        initial: ssh,
        connect: (cancellation) async {
          final latest = await repository.get(serverId);
          cancellation.check();
          if (latest == null || latest.hostKeyFingerprint == null) {
            throw const ConnectionCancelled();
          }
          return ref
              .read(sshConnectorProvider)
              .connect(
                profile: latest,
                secret: attempt.secret!,
                cancellation: cancellation,
                onVerifyHostKey: (key) async {
                  cancellation.check();
                  if (const HostKeyPolicy().evaluate(
                        latest.hostKeyFingerprint,
                        key.fingerprint,
                      ) !=
                      HostKeyDecision.trusted) {
                    throw _changedKey(
                      latest.hostKeyFingerprint!,
                      key.fingerprint,
                    );
                  }
                  return true;
                },
              );
        },
        onChange: () {
          if (_isCurrent(serverId, attempt) && state[serverId] != null) {
            _set(serverId, attempt, state[serverId]!);
          }
        },
        onEvent: (event) {
          if (!_isCurrent(serverId, attempt)) return;
          attempt.reconnectEvents.add(event);
          ref.read(reconnectHistoryProvider(serverId).notifier).record(event);
          if (event.reason == 'old_recovered' ||
              event.reason == 'replacement_ready') {
            _recoveredPaths.add(serverId);
          }
          if (event.path == SshPathKind.urgent &&
              event.reason == 'replacement_ready') {
            _transportRetries.add(serverId);
          }
          if (attempt.reconnectEvents.length > 100) {
            attempt.reconnectEvents.removeAt(0);
          }
          ref.read(connectionDiagnosticsProvider)(
            'reconnect path=${event.path.name} reason=${event.reason} at=${event.at.toIso8601String()}',
          );
        },
      );
      attempt.routes = routes;
      attempt.ssh = routes;
      attempt.enabledBackends = profile.enabledBackends;
      attempt.discoveryKey =
          '$serverId/${profile.host}/${profile.port}/${profile.username}';
      final cachedDiscovery = _discovery[attempt.discoveryKey];
      if (cachedDiscovery != null) {
        attempt.backends.addAll(cachedDiscovery);
        attempt.knownBinary = cachedDiscovery[AgentBackendId.opencode]?.binary;
      }
      attempt.cancellation.check();

      if (!profile.hasSelectedBackends || profile.cliChoiceVersion < 1) {
        attempt.cliSetup = CliSetupPhase.detecting;
        _set(
          serverId,
          attempt,
          const ServerConnection(status: ConnectionStatus.locatingOpencode),
        );
        await detectBackends(serverId);
        attempt.cliSetup = CliSetupPhase.choosing;
        attempt.backendAnswer = Completer<Set<AgentBackendId>>();
        _set(
          serverId,
          attempt,
          const ServerConnection(status: ConnectionStatus.locatingOpencode),
        );
        await attempt.cancellation.bind(attempt.backendAnswer!.future);
        attempt.backendAnswer = null;
        await _prepareEnabledBackends(
          serverId,
          attempt,
          installOpencode: true,
          installCodex: true,
        );
        attempt.cliSetup = CliSetupPhase.complete;
      } else {
        await Future.wait([
          _prepareEnabledBackends(serverId, attempt),
          if (attempt.enabledBackends.contains(AgentBackendId.opencode))
            _openAttempt(
              serverId,
              attempt,
              routes,
              knownBinary: attempt.knownBinary,
            ).catchError((Object error) {
              if (error is ConnectionCancelled ||
                  attempt.enabledBackends.length == 1) {
                throw error;
              }
              attempt.backends[AgentBackendId.opencode] = _backendFailure(
                AgentBackendId.opencode,
                error,
                attempt,
              );
            }),
        ]);
        if (attempt.cliSetup == CliSetupPhase.preparing) {
          attempt.cliSetup = CliSetupPhase.complete;
        }
      }
      if (!attempt.enabledBackends.contains(AgentBackendId.opencode) ||
          attempt.backends[AgentBackendId.opencode]?.availability ==
              AgentAvailability.failed) {
        attempt.reconnecting = false;
        attempt.reconnectAttempt = 0;
        attempt.lossHandled = false;
        _set(
          serverId,
          attempt,
          ServerConnection(
            status: ConnectionStatus.ready,
            operationLog: state[serverId]?.operationLog ?? '',
          ),
        );
        unawaited(_rememberConnected(serverId));
        routes.startBulk();
        return;
      }
      if (attempt.opencode != null) {
        // Native bootstrap may have finished before another CLI's installer.
        // Publish the final CLI phase and release its operation-busy flag.
        final current = state[serverId];
        _set(
          serverId,
          attempt,
          ServerConnection(
            status: ConnectionStatus.ready,
            version: current?.version,
            protocol: current?.protocol ?? OpencodeProtocol.v1,
            localPort: attempt.opencode?.localPort,
            operationLog: current?.operationLog ?? '',
            restartStatus: current?.restartStatus ?? OpencodeRestartStatus.none,
            opencodeUpdate: current?.opencodeUpdate,
          ),
        );
        return;
      }
      await _openAttempt(
        serverId,
        attempt,
        routes,
        knownBinary: attempt.knownBinary,
      );
    } on ConnectionCancelled {
      await attempt.close();
    } catch (error) {
      final failure = error is ConnectionFailure
          ? error
          : classifyConnectionError(
              error,
              step:
                  _stepForStatus(state[serverId]?.status) ?? ConnectionStep.ssh,
            );
      if (_isCurrent(serverId, attempt)) {
        final safeFailure = _safeFailure(
          failure,
          secret,
          fallbackStep:
              _stepForStatus(state[serverId]?.status) ?? ConnectionStep.ssh,
        );
        _finishStep(serverId, attempt, 'error', detail: safeFailure.detail);
        if (reconnecting && _retryable(failure.code)) {
          await _queueReconnect(
            serverId,
            attempt,
            safeFailure,
            reconnectAttempt + 1,
          );
        } else {
          _set(
            serverId,
            attempt,
            ServerConnection(
              status: ConnectionStatus.failed,
              failedAt:
                  _statusForStep(safeFailure.step) ?? state[serverId]?.status,
              error: safeFailure,
              restartStatus: attempt.recovery.used
                  ? OpencodeRestartStatus.failed
                  : OpencodeRestartStatus.none,
            ),
          );
        }
      }
      if ((!reconnecting &&
              failure.code != ConnectionErrorCode.opencodeMissing) ||
          (reconnecting && !_retryable(failure.code))) {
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
          final safe = _appendOperationLog(serverId, attempt, chunk);
          if (safe.isNotEmpty) onOutput?.call(safe);
        },
      );
      final tail = _finishOperationLog(serverId, attempt);
      if (tail.isNotEmpty) onOutput?.call(tail);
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

  Future<void> detectBackends(String serverId) async {
    final attempt = _attempts[serverId];
    final ssh = attempt?.ssh;
    if (attempt == null || ssh == null || !_isCurrent(serverId, attempt)) {
      return;
    }
    if (attempt.detectingBackends) return;
    attempt.detectingBackends = true;
    final previousPhase = attempt.cliSetup;
    final silentRefresh = previousPhase == CliSetupPhase.complete;
    if (!silentRefresh) {
      attempt.cliSetup = CliSetupPhase.detecting;
      _set(serverId, attempt, state[serverId] ?? const ServerConnection());
    }
    await Future.wait(
      ref.read(agentBackendsProvider).values.map((backend) async {
        try {
          final detected = await attempt.cancellation.bind(backend.detect(ssh));
          attempt.cancellation.check();
          if (attempt.agentConnections.containsKey(backend.id)) return;
          attempt.backends[backend.id] = detected;
          _cacheDiscovery(attempt, backend.id, detected);
        } on ConnectionCancelled {
          rethrow;
        } catch (error) {
          attempt.backends[backend.id] = _backendFailure(
            backend.id,
            error,
            attempt,
          );
        }
        if (!silentRefresh) {
          _set(serverId, attempt, state[serverId] ?? const ServerConnection());
        }
      }),
    );
    attempt.detectingBackends = false;
    attempt.cliSetup = previousPhase;
    _set(serverId, attempt, state[serverId] ?? const ServerConnection());
  }

  // Used by both first-connection selection and the server's CLI settings.
  Future<void> selectBackends(
    String serverId,
    Set<AgentBackendId> selected,
  ) async {
    final attempt = _attempts[serverId];
    if (attempt == null || !_isCurrent(serverId, attempt) || selected.isEmpty) {
      return;
    }
    final answer = attempt.backendAnswer;
    if (answer == null &&
        (attempt.running || state[serverId]?.operationBusy == true)) {
      return;
    }
    final repository = ref.read(serverRepositoryProvider.notifier);
    final latest = await repository.get(serverId);
    attempt.cancellation.check();
    if (latest == null) throw StateError('Không tìm thấy server.');
    await repository.save(latest.withBackends(selected));
    attempt.cancellation.check();
    attempt.enabledBackends = Set.unmodifiable(selected);
    if (answer != null) {
      if (!answer.isCompleted) answer.complete(selected);
      return;
    }
    attempt.running = true;
    try {
      if (!selected.contains(AgentBackendId.opencode)) {
        final previous = attempt.opencode;
        attempt.opencode = null;
        attempt.agentConnections.remove(AgentBackendId.opencode);
        await previous?.close();
        final prior = attempt.backends[AgentBackendId.opencode];
        if (prior != null) {
          attempt.backends[AgentBackendId.opencode] = AgentBackendState(
            availability: AgentAvailability.installed,
            binary: prior.binary,
            version: prior.version,
          );
        }
      }
      await _prepareEnabledBackends(
        serverId,
        attempt,
        installOpencode: attempt.opencode == null,
        installCodex: true,
      );
      attempt.cliSetup = CliSetupPhase.complete;
      if (selected.contains(AgentBackendId.opencode) &&
          attempt.opencode == null &&
          attempt.backends[AgentBackendId.opencode]?.availability !=
              AgentAvailability.failed) {
        await _openAttempt(serverId, attempt, attempt.ssh!);
      } else {
        final current = state[serverId];
        _set(
          serverId,
          attempt,
          ServerConnection(
            status: ConnectionStatus.ready,
            version: current?.version,
            protocol: current?.protocol ?? OpencodeProtocol.v1,
            localPort: attempt.opencode?.localPort,
            operationLog: current?.operationLog ?? '',
            opencodeUpdate: current?.opencodeUpdate,
          ),
        );
      }
    } on ConnectionCancelled {
      // The disconnected attempt cannot publish late installation results.
    } catch (error) {
      _operationFailed(
        serverId,
        attempt,
        error,
        fallbackCode: ConnectionErrorCode.opencodeInstallFailed,
        fallbackMessage: 'Chưa chuẩn bị được CLI. Hãy thử lại.',
        preserveReady: true,
      );
    } finally {
      attempt.running = false;
    }
  }

  Future<void> _prepareEnabledBackends(
    String id,
    _ConnectionAttempt attempt, {
    bool installOpencode = false,
    bool installCodex = false,
  }) async {
    final backends = ref.read(agentBackendsProvider);
    await Future.wait(
      attempt.enabledBackends.map((backendId) async {
        if (backendId == AgentBackendId.opencode && !installOpencode) return;
        final backend = backends[backendId]!;
        try {
          final cached = attempt.backends[backendId];
          var detected =
              cached == null || cached.availability == AgentAvailability.failed
              ? await attempt.cancellation.bind(backend.detect(attempt.ssh!))
              : cached;
          if (!detected.installed) {
            if (backendId == AgentBackendId.codex && !installCodex) {
              attempt.backends[backendId] = detected;
              return;
            }
            attempt.cliSetup = CliSetupPhase.preparing;
            attempt.backends[backendId] = const AgentBackendState(
              availability: AgentAvailability.installing,
            );
            _beginOperation(id, attempt);
            _appendOperationLog(id, attempt, 'Cài ${backendId.label}…\n');
            detected = await attempt.cancellation.bind(
              backend.install(
                attempt.ssh!,
                onOutput: (chunk) => _appendOperationLog(id, attempt, chunk),
              ),
            );
            _finishOperationLog(id, attempt);
          }
          attempt.cancellation.check();
          attempt.backends[backendId] = detected;
          _cacheDiscovery(attempt, backendId, detected);
          if (backend.supportsControl && backendId != AgentBackendId.opencode) {
            AgentBackendConnection? connection;
            try {
              connection = await attempt.cancellation.bind(
                backend.open(attempt.ssh!, knownBinary: detected.binary),
              );
            } on ConnectionCancelled {
              rethrow;
            } catch (_) {
              if (!identical(cached, detected)) rethrow;
              // A stale successful lookup gets exactly one fresh discovery/open.
              _discovery[attempt.discoveryKey]?.remove(backendId);
              detected = await attempt.cancellation.bind(
                backend.detect(attempt.ssh!),
              );
              attempt.backends[backendId] = detected;
              connection = await attempt.cancellation.bind(
                backend.open(attempt.ssh!, knownBinary: detected.binary),
              );
              _cacheDiscovery(attempt, backendId, detected);
            }
            if (connection != null) {
              attempt.agentConnections[backendId] = connection;
              attempt.backends[backendId] = AgentBackendState(
                availability: AgentAvailability.ready,
                binary: detected.binary,
                version: detected.version,
                login: detected.login,
              );
            }
          }
        } on ConnectionCancelled {
          rethrow;
        } catch (error) {
          _finishOperationLog(id, attempt);
          attempt.backends[backendId] = _backendFailure(
            backendId,
            error,
            attempt,
          );
        }
        _set(
          id,
          attempt,
          state[id] ??
              const ServerConnection(status: ConnectionStatus.locatingOpencode),
        );
      }),
    );
  }

  void _cacheDiscovery(
    _ConnectionAttempt attempt,
    AgentBackendId id,
    AgentBackendState detected,
  ) {
    if (!detected.installed || attempt.cancellation.isCancelled) return;
    (_discovery[attempt.discoveryKey] ??= {})[id] = detected;
  }

  AgentBackendState _backendFailure(
    AgentBackendId id,
    Object error,
    _ConnectionAttempt attempt,
  ) {
    final log = _newOperationLog(attempt);
    final message = error is AgentInstallFailure
        ? error.message
        : error is ConnectionFailure
        ? error.message
        : 'Không chuẩn bị được ${id.label}. Hãy thử lại.';
    final detail = error is AgentInstallFailure
        ? error.detail
        : error is ConnectionFailure
        ? error.detail ?? ''
        : error.toString();
    return AgentBackendState(
      availability: AgentAvailability.failed,
      error: log.redact(message),
      detail: _lastLines(log.redact(detail), 20),
    );
  }

  CliOperationLog _newOperationLog(_ConnectionAttempt attempt) =>
      CliOperationLog([
        ?attempt.secret?.password,
        ?attempt.secret?.privateKey,
        ?attempt.secret?.passphrase,
        ?attempt.secret?.opencodePassword,
      ]);

  String _finishOperationLog(String id, _ConnectionAttempt attempt) {
    attempt.operationLog?.finish();
    return attempt.operationLog == null
        ? ''
        : _appendOperationLog(id, attempt, '');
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
          final safe = _appendOperationLog(serverId, attempt, chunk);
          if (safe.isNotEmpty) onOutput?.call(safe);
        },
        ensureV2Password: () => ref
            .read(serverRepositoryProvider.notifier)
            .ensureOpencodePassword(serverId),
      );
      final tail = _finishOperationLog(serverId, attempt);
      if (tail.isNotEmpty) onOutput?.call(tail);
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
    SshConnection ssh, {
    String? knownBinary,
  }) async {
    void onStage(BootstrapStage stage) {
      attempt.cancellation.check();
      final current = state[serverId];
      _set(
        serverId,
        attempt,
        ServerConnection(
          status: attempt.reconnecting
              ? ConnectionStatus.reconnecting
              : current?.restartStatus == OpencodeRestartStatus.running
              ? ConnectionStatus.openingTunnel
              : switch (stage) {
                  BootstrapStage.locatingOpencode =>
                    ConnectionStatus.locatingOpencode,
                  BootstrapStage.startingServer =>
                    ConnectionStatus.startingServer,
                  BootstrapStage.openingTunnel =>
                    ConnectionStatus.openingTunnel,
                },
          reconnectAttempt: attempt.reconnectAttempt,
          nextRetryAt: current?.nextRetryAt,
          lastError: current?.lastError,
          version: current?.version,
          protocol: current?.protocol ?? OpencodeProtocol.v1,
          localPort: current?.localPort,
          operationBusy: current?.operationBusy ?? false,
          operationLog: current?.operationLog ?? '',
          restartStatus: current?.restartStatus ?? OpencodeRestartStatus.none,
          opencodeUpdate: current?.opencodeUpdate,
        ),
      );
    }

    final options = OpencodeConnectionOptions(
      cancellation: attempt.cancellation,
      recovery: attempt.recovery,
      forceRestart: attempt.forceRestart,
      onRestart: () {
        attempt.cancellation.check();
        _set(
          serverId,
          attempt,
          ServerConnection(
            status: attempt.reconnecting
                ? ConnectionStatus.reconnecting
                : ConnectionStatus.openingTunnel,
            reconnectAttempt: attempt.reconnectAttempt,
            restartStatus: OpencodeRestartStatus.running,
          ),
        );
      },
      ensureV2Password: () async {
        final password = await ref
            .read(serverRepositoryProvider.notifier)
            .ensureOpencodePassword(serverId);
        attempt.secret = attempt.secret?.withOpencodePassword(password);
        return password;
      },
    );
    final backend = ref.read(agentBackendsProvider)[AgentBackendId.opencode]!;
    Future<AgentBackendConnection?> open(String? binary) => backend.open(
      ssh,
      reconnecting: attempt.reconnecting || binary != null,
      knownBinary: binary,
      onStage: onStage,
      options: options,
    );
    OpencodeBackendConnection backendConnection;
    try {
      backendConnection = await open(knownBinary) as OpencodeBackendConnection;
    } on ConnectionCancelled {
      rethrow;
    } catch (_) {
      if (knownBinary == null) rethrow;
      _discovery[attempt.discoveryKey]?.remove(AgentBackendId.opencode);
      attempt.knownBinary = null;
      backendConnection = await open(null) as OpencodeBackendConnection;
    }
    final opened = backendConnection.connection;
    if (attempt.cancellation.isCancelled) {
      await opened.close();
      attempt.cancellation.check();
    }
    attempt.opencode = opened;
    attempt.agentConnections[AgentBackendId.opencode] = backendConnection;
    attempt.backends[AgentBackendId.opencode] = AgentBackendState(
      availability: AgentAvailability.ready,
      binary: opened.binaryPath,
      version: opened.version,
      login: AgentLoginStatus.notRequired,
    );
    attempt.knownBinary = opened.binaryPath ?? attempt.knownBinary;
    _cacheDiscovery(
      attempt,
      AgentBackendId.opencode,
      attempt.backends[AgentBackendId.opencode]!,
    );
    attempt.reconnecting = false;
    attempt.reconnectAttempt = 0;
    attempt.lossHandled = false;
    attempt.running = false;
    _set(
      serverId,
      attempt,
      ServerConnection(
        status: ConnectionStatus.ready,
        version: opened.version,
        protocol: opened.protocol,
        localPort: opened.localPort,
        operationLog: state[serverId]?.operationLog ?? '',
        restartStatus: attempt.recovery.used
            ? OpencodeRestartStatus.succeeded
            : OpencodeRestartStatus.none,
        opencodeUpdate: opened.update,
      ),
    );
    attempt.recovery = OpencodeRecoveryBudget();
    attempt.forceRestart = false;
    _scheduleStaleCheck(serverId, attempt);
    unawaited(_rememberConnected(serverId));
    attempt.routes?.startBulk();
  }

  /// A server kept on an old opencode because it was busy is restarted at the
  /// next check that finds it idle.
  void _scheduleStaleCheck(String serverId, _ConnectionAttempt attempt) {
    attempt.staleTimer?.cancel();
    attempt.staleTimer = null;
    if (state[serverId]?.opencodeUpdate?.upgrade != true) return;
    attempt.staleTimer = Timer(const Duration(minutes: 1), () async {
      if (!_isCurrent(serverId, attempt)) return;
      if (attempt.running || state[serverId]?.operationBusy == true) {
        _scheduleStaleCheck(serverId, attempt);
        return;
      }
      if (state[serverId]?.status != ConnectionStatus.ready) return;
      final opened = attempt.opencode;
      final ssh = attempt.ssh;
      if (opened == null || ssh == null) return;
      try {
        final idle =
            await OpencodeBootstrap(
              ssh,
              cancellation: attempt.cancellation,
            ).serverIsIdle(
              protocol: opened.protocol,
              password: opened.serverPassword,
            );
        if (!_isCurrent(serverId, attempt)) return;
        if (idle &&
            !attempt.running &&
            state[serverId]?.operationBusy != true &&
            state[serverId]?.status == ConnectionStatus.ready) {
          // The reconnect probes versions and activity again before stopping.
          await _reconnectOpencode(serverId, forceRestart: false);
          return;
        }
      } on ConnectionCancelled {
        return;
      } catch (_) {
        // Stay on the running server; the next check reads it again.
      }
      _scheduleStaleCheck(serverId, attempt);
    });
  }

  void _beginOperation(String id, _ConnectionAttempt attempt) {
    attempt.operationLog = _newOperationLog(attempt);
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
        protocol: current.protocol,
        localPort: current.localPort,
        operationBusy: true,
        operationLog: '',
        opencodeUpdate: current.opencodeUpdate,
      ),
    );
  }

  String _appendOperationLog(
    String id,
    _ConnectionAttempt attempt,
    String chunk,
  ) {
    final current = state[id];
    if (current == null || !_isCurrent(id, attempt)) return '';
    final log = attempt.operationLog ??= _newOperationLog(attempt);
    log.add(chunk);
    _set(
      id,
      attempt,
      ServerConnection(
        status: current.status,
        failedAt: current.failedAt,
        error: current.error,
        hostKey: current.hostKey,
        version: current.version,
        protocol: current.protocol,
        localPort: current.localPort,
        operationBusy: true,
        operationLog: log.text,
        opencodeUpdate: current.opencodeUpdate,
      ),
    );
    return log.text.startsWith(current.operationLog)
        ? log.text.substring(current.operationLog.length)
        : log.text;
  }

  void _operationFailed(
    String id,
    _ConnectionAttempt attempt,
    Object error, {
    required ConnectionErrorCode fallbackCode,
    required String fallbackMessage,
    bool preserveReady = false,
  }) {
    _finishOperationLog(id, attempt);
    final current = state[id];
    if (current == null) return;
    final failure = error is ConnectionFailure
        ? error
        : ConnectionFailure(fallbackCode, fallbackMessage);
    final details = _redact(
      failure.detail ?? _lastLines(current.operationLog, 20),
      attempt.secret,
    );
    final displayFailure = ConnectionFailure(
      failure.code,
      failure.message,
      step: failure.step ?? _stepForStatus(current.status),
      detail: details.isEmpty ? null : details,
    );
    _finishStep(id, attempt, 'error', detail: displayFailure.detail);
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
        protocol: current.protocol,
        localPort: current.localPort,
        operationLog: current.operationLog,
        operationError: displayFailure.message,
        opencodeUpdate: current.opencodeUpdate,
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
    _manuallyDisconnected.add(serverId);
    final attempt = _attempts.remove(serverId);
    attempt?.retryTimer?.cancel();
    if (!_disposed) state = {...state, serverId: const ServerConnection()};
    final cleanup = attempt?.close() ?? _cleanups[serverId];
    if (cleanup != null) _cleanups[serverId] = cleanup;
    await cleanup;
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
    final retry = _ConnectionAttempt()
      ..reconnecting = true
      ..reconnectAttempt = attemptNumber
      ..knownBinary = knownBinary
      ..enabledBackends = previous.enabledBackends
      ..recovery = previous.recovery;
    _attempts[id] = retry;
    retry.cleanup = previous.close();
    _cleanups[id] = retry.cleanup!;
    final delay = ref.read(reconnectDelayProvider)(attemptNumber);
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
        protocol: current?.protocol ?? OpencodeProtocol.v1,
        localPort: current?.localPort,
        restartStatus: current?.restartStatus ?? OpencodeRestartStatus.none,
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
    if (attempt == null || attempt.running) return;
    if (!attempt.reconnecting) {
      if (attempt.routes case final routes?) {
        if (routes.urgent.lost) routes.urgent.replace('manual_retry');
        if (routes.bulk.lost) routes.bulk.replace('manual_retry');
      }
      _transportRetries.add(serverId);
      unawaited(checkHealth(serverId));
      return;
    }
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

  void reportSseFailure(String serverId, {String backend = 'opencode'}) {
    unawaited(checkHealth(serverId, backend: backend));
  }

  /// A new local bridge tunnel also failed its independent HTTP check. Race a
  /// replacement for the read path without discarding clients or healthy SSE.
  /// Keepalive pings can succeed even when forwarding channels are unusable.
  void repairHttpPath(String serverId) {
    final attempt = _attempts[serverId];
    if (attempt == null || state[serverId]?.status != ConnectionStatus.ready) {
      return;
    }
    attempt.routes?.pathFor(false).replace('http_path_failed');
  }

  // Providers that own additional tunnels register the health endpoint for that
  // tunnel. The registration cannot outlive its connection attempt.
  void Function() registerHealthProbe(
    String serverId,
    String backend,
    Future<void> Function() probe,
  ) {
    final attempt = _attempts[serverId];
    if (attempt == null) return () {};
    attempt.healthProbes[backend] = probe;
    return () {
      if (identical(attempt.healthProbes[backend], probe)) {
        attempt.healthProbes.remove(backend);
      }
    };
  }

  Future<void> checkHealth(String serverId, {String? backend}) {
    final attempt = _attempts[serverId];
    if (attempt == null ||
        attempt.reconnecting ||
        attempt.running ||
        state[serverId]?.status != ConnectionStatus.ready) {
      return Future.value();
    }
    return attempt.healthCheck ??= _probeHealth(
      serverId,
      attempt,
      backend,
    ).whenComplete(() => attempt.healthCheck = null);
  }

  static const _httpProbeTimeout = Duration(seconds: 8);

  Future<void> _probeHealth(
    String serverId,
    _ConnectionAttempt attempt,
    String? backend,
  ) async {
    final log = ref.read(connectionDiagnosticsProvider);
    final probes = <String, Future<void> Function()>{
      if (attempt.opencode case final connection?)
        'opencode': () async {
          await connection.client.health();
        },
      ...attempt.healthProbes,
    };
    final ordered = {
      if (backend != null && probes.containsKey(backend)) backend,
      ...probes.keys,
    };
    try {
      for (final name in ordered) {
        for (var probe = 0; probe < 2; probe++) {
          if (!_isCurrent(serverId, attempt)) return;
          try {
            await attempt.cancellation.bind(
              measureConnectionStep(
                log,
                'probe.$name',
                () => probes[name]!().timeout(_httpProbeTimeout),
              ),
            );
            return;
          } catch (error) {
            // Any HTTP response (including 5xx/auth/invalid JSON) demonstrates
            // a live tunnel. Backend health is not SSH health.
            if (error is OpencodeHttpException || error is FormatException) {
              return;
            }
            if (probe == 0) {
              await attempt.cancellation.bind(
                Future<void>.delayed(const Duration(milliseconds: 250)),
              );
            }
          }
        }
      }
      // HTTP timeouts can be caused by a busy backend or main isolate. Only an
      // independent SSH ping failing twice can authorize replacing transport.
      for (var probe = 0; probe < 2; probe++) {
        if (!_isCurrent(serverId, attempt)) return;
        try {
          await attempt.cancellation.bind(
            measureConnectionStep(log, 'probe.ssh', () => attempt.ssh!.probe()),
          );
          return;
        } catch (_) {
          if (probe == 1) return;
          // Yield before a fresh ping; do not treat a delayed timer callback as
          // immediate proof of network loss after foreground/decode/render work.
          await attempt.cancellation.bind(
            Future<void>.delayed(const Duration(milliseconds: 250)),
          );
        }
      }
    } on ConnectionCancelled {
      // Superseded/disconnected attempts cannot close their replacement.
    }
  }

  Future<void> checkAllHealth() async {
    await Future.wait([
      for (final id in _attempts.keys.toList())
        () async {
          if (_attempts[id]?.reconnecting == true) {
            retryNow(id);
          } else {
            _transportRetries.add(id);
            await checkHealth(id);
          }
        }(),
    ]);
  }

  /// Active resync for one server: reconnects if disconnected/reconnecting,
  /// or probes the live tunnel and replaces stale SSH routes immediately
  /// (e.g. after iOS wakes from sleep or user taps the Đồng bộ button).
  Future<void> resync(
    String serverId, {
    String reason = 'manual_retry',
    bool force = false,
  }) async {
    if (force) {
      recordRecovery(serverId, 'server_reconnect', trigger: reason);
      await disconnect(serverId);
      await connect(serverId);
      return;
    }
    final current = state[serverId];
    final attempt = _attempts[serverId];
    if (attempt == null ||
        current == null ||
        current.status == ConnectionStatus.idle ||
        current.status == ConnectionStatus.failed) {
      recordRecovery(serverId, 'server_reconnect', trigger: reason);
      await connect(serverId);
      return;
    }
    if (attempt.reconnecting) {
      retryNow(serverId);
      return;
    }
    if (attempt.running || current.status != ConnectionStatus.ready) {
      return;
    }
    _transportRetries.add(serverId);
    final alive = await _isTunnelResponsive(serverId, attempt);
    if (!alive && _isCurrent(serverId, attempt)) {
      if (attempt.routes != null) {
        attempt.routes!.urgent.replace(reason);
        attempt.routes!.bulk.replace(reason);
      } else {
        await connect(serverId);
      }
    }
  }

  Future<bool> _isTunnelResponsive(
    String serverId,
    _ConnectionAttempt attempt,
  ) async {
    final probes = <Future<void> Function()>[
      if (attempt.opencode case final connection?)
        () async {
          await connection.client.health();
        },
      ...attempt.healthProbes.values,
    ];
    if (!_isCurrent(serverId, attempt)) return true;
    final ssh = attempt.ssh;
    if (ssh != null) probes.add(ssh.probe);
    if (probes.isEmpty) return false;
    final result = Completer<bool>();
    var remaining = probes.length;
    for (final probe in probes) {
      unawaited(() async {
        var alive = false;
        try {
          await attempt.cancellation.bind(probe().timeout(_httpProbeTimeout));
          alive = true;
        } on OpencodeHttpException {
          alive = true;
        } on FormatException {
          alive = true;
        } on ConnectionCancelled {
          alive = true;
        } catch (_) {
          // Other probes are already running; one successful response is enough.
        }
        remaining--;
        if (!result.isCompleted && (alive || remaining == 0)) {
          result.complete(alive);
        }
      }());
    }
    return result.future;
  }

  Future<void> resyncAll({
    String reason = 'manual_retry',
    bool force = false,
  }) async {
    final ids = <String>{
      ..._attempts.keys,
      ...state.entries
          .where(
            (e) =>
                e.value.status == ConnectionStatus.failed ||
                e.value.status == ConnectionStatus.ready ||
                e.value.status == ConnectionStatus.reconnecting,
          )
          .map((e) => e.key),
    };
    await Future.wait([
      for (final id in ids) resync(id, reason: reason, force: force),
    ]);
  }

  void recordRecovery(
    String serverId,
    String reason, {
    String? trigger,
    Duration? backgroundDuration,
  }) {
    ref
        .read(reconnectHistoryProvider(serverId).notifier)
        .record(
          SshPathEvent(
            SshPathKind.urgent,
            reason,
            DateTime.now().toUtc(),
            trigger: trigger,
            backgroundMilliseconds: backgroundDuration?.inMilliseconds,
          ),
        );
  }

  void appResumed(Duration backgroundDuration) {
    for (final id in state.keys) {
      recordRecovery(id, 'app_resumed', backgroundDuration: backgroundDuration);
    }
  }

  void networkChanged(List<ConnectivityResult> results) {
    final hadConnectivity = _lastConnectivity != null;
    final current = results.toSet();
    final changed =
        _lastConnectivity == null ||
        !_sameConnectivity(_lastConnectivity!, current);
    final available = current.any(
      (result) => result != ConnectivityResult.none,
    );
    final restored = available && !_networkAvailable;
    _lastConnectivity = current;
    _networkAvailable = available;
    if (!changed && !restored) return;
    for (final entry in _attempts.entries.toList()) {
      if (entry.value.reconnecting) {
        if (available) retryNow(entry.key);
      } else {
        if (available && (hadConnectivity || restored)) {
          final routes = entry.value.routes;
          if (routes == null) continue;
          // Wake event streams waiting out a backoff, even if SSH is kept.
          _transportRetries.add(entry.key);
          unawaited(routes.urgent.verify('network_changed'));
          if (routes.bulk.active != null) {
            unawaited(routes.bulk.verify('network_changed'));
          } else {
            routes.bulk.replace('network_changed');
          }
        }
      }
    }
  }

  bool _sameConnectivity(
    Set<ConnectivityResult> a,
    Set<ConnectivityResult> b,
  ) => a.length == b.length && a.containsAll(b);

  Future<void> _rememberConnected(String serverId) async {
    try {
      final settings = await ref.read(settingsControllerProvider.future);
      if (_disposed || settings.lastConnectedServerIds.contains(serverId)) {
        return;
      }
      await ref
          .read(settingsControllerProvider.notifier)
          .markServerConnected(serverId);
    } catch (_) {
      // Persistence must not interrupt a healthy server connection.
    }
  }

  Future<void> autoConnectSavedServers() async {
    if (_restored) return;
    _restored = true;
    try {
      final settings = await ref.read(settingsControllerProvider.future);
      if (_disposed || !settings.autoConnectOnLaunch) return;
      final profiles = await ref.read(serverRepositoryProvider.future);
      if (_disposed) return;
      for (final profile in profiles) {
        if (settings.lastConnectedServerIds.contains(profile.id) &&
            !_manuallyDisconnected.contains(profile.id)) {
          unawaited(connect(profile.id));
        }
      }
    } catch (_) {
      // The server list/settings expose storage failures and permit manual retry.
    }
  }

  bool _retryable(ConnectionErrorCode code) => switch (code) {
    ConnectionErrorCode.hostKeyChanged ||
    ConnectionErrorCode.hostKeyRejected ||
    ConnectionErrorCode.authenticationFailed ||
    ConnectionErrorCode.invalidPrivateKey ||
    ConnectionErrorCode.serverMissing ||
    ConnectionErrorCode.storageFailed => false,
    ConnectionErrorCode.opencodeUnresponsive ||
    ConnectionErrorCode.opencodePortOccupied ||
    ConnectionErrorCode.opencodeProtocolMismatch ||
    ConnectionErrorCode.opencodeV2PasswordMismatch => false,
    _ => true,
  };

  bool _isCurrent(String id, _ConnectionAttempt attempt) =>
      !_disposed &&
      identical(_attempts[id], attempt) &&
      !attempt.cancellation.isCancelled;

  void _set(
    String id,
    _ConnectionAttempt attempt,
    ServerConnection connection,
  ) {
    if (!_isCurrent(id, attempt)) return;
    _recordStepChange(id, attempt, connection.status);
    state = {...state, id: connection._withCliData(attempt)};
  }

  ConnectionFailure _changedKey(String oldKey, String newKey) =>
      ConnectionFailure(
        ConnectionErrorCode.hostKeyChanged,
        'Host key đã thay đổi. Kết nối bị chặn. Kiểm tra server trước khi quên host key trong màn hình sửa server.',
        step: ConnectionStep.hostKey,
        detail: 'Fingerprint cũ: $oldKey\nFingerprint mới: $newKey',
      );

  ConnectionFailure _safeFailure(
    ConnectionFailure failure,
    ServerSecret? secret, {
    required ConnectionStep fallbackStep,
  }) {
    final step = failure.step ?? fallbackStep;
    final detail = failure.detail == null
        ? null
        : _redact(failure.detail!, secret);
    return ConnectionFailure(
      failure.code,
      failure.message,
      step: step,
      detail: detail,
    );
  }

  String _redact(String value, ServerSecret? secret) {
    final fingerprints = <String>[];
    final knownSecrets = [
      ?secret?.password,
      ?secret?.privateKey,
      ?secret?.passphrase,
      ?secret?.opencodePassword,
    ];
    final protected = value.replaceAllMapped(
      RegExp(r'SHA256:[A-Za-z0-9+/]{43}=?'),
      (match) {
        final fingerprint = match.group(0)!;
        if (knownSecrets.contains(fingerprint)) return fingerprint;
        var slot = fingerprints.indexOf(fingerprint);
        if (slot < 0) {
          slot = fingerprints.length;
          fingerprints.add(fingerprint);
        }
        return '~PUB$slot~';
      },
    );
    final masked = SecretMasker.mask(protected, knownSecrets: knownSecrets);
    var result = masked.text;
    for (final placeholder in masked.secrets.keys) {
      result = result.replaceAll(placeholder, '[đã ẩn]');
    }
    for (var index = 0; index < fingerprints.length; index++) {
      result = result.replaceAll('~PUB$index~', fingerprints[index]);
    }
    return result;
  }

  void _recordStepChange(
    String serverId,
    _ConnectionAttempt attempt,
    ConnectionStatus? status,
  ) {
    final next = _stepForStatus(status);
    if (next == attempt.activeStep) return;
    if (attempt.activeStep != null) {
      _finishStep(serverId, attempt, 'ok');
    }
    if (next != null) {
      attempt.activeStep = next;
      attempt.stepWatch = Stopwatch()..start();
      developer.log(
        'event=start step=${next.name} server=$serverId',
        name: 'rc.connect',
      );
    }
  }

  void _finishStep(
    String serverId,
    _ConnectionAttempt attempt,
    String outcome, {
    String? detail,
  }) {
    final step = attempt.activeStep;
    if (step == null) return;
    final elapsed = attempt.stepWatch?.elapsedMilliseconds ?? 0;
    final safeDetail = detail == null
        ? ''
        : ' detail="${_redact(detail, attempt.secret).replaceAll('\n', r'\n').replaceAll('"', r'\"')}"';
    developer.log(
      'event=$outcome step=${step.name} server=$serverId elapsedMs=$elapsed$safeDetail',
      name: 'rc.connect',
      level: outcome == 'error' ? 1000 : 800,
    );
    attempt.activeStep = null;
    attempt.stepWatch = null;
  }

  static ConnectionStep? _stepForStatus(ConnectionStatus? status) =>
      switch (status) {
        ConnectionStatus.connecting ||
        ConnectionStatus.reconnecting => ConnectionStep.ssh,
        ConnectionStatus.verifyingHostKey => ConnectionStep.hostKey,
        ConnectionStatus.locatingOpencode => ConnectionStep.locateOpencode,
        ConnectionStatus.startingServer => ConnectionStep.startServer,
        ConnectionStatus.openingTunnel => ConnectionStep.tunnel,
        ConnectionStatus.idle ||
        ConnectionStatus.ready ||
        ConnectionStatus.failed ||
        null => null,
      };

  static ConnectionStatus? _statusForStep(ConnectionStep? step) =>
      switch (step) {
        ConnectionStep.ssh => ConnectionStatus.connecting,
        ConnectionStep.hostKey => ConnectionStatus.verifyingHostKey,
        ConnectionStep.locateOpencode => ConnectionStatus.locatingOpencode,
        ConnectionStep.startServer => ConnectionStatus.startingServer,
        ConnectionStep.tunnel ||
        ConnectionStep.health => ConnectionStatus.openingTunnel,
        null => null,
      };
}

class _ConnectionAttempt {
  String discoveryKey = '';
  final cancellation = ConnectionCancellation();
  SshConnection? ssh;
  DualSshConnection? routes;
  final reconnectEvents = <SshPathEvent>[];
  OpencodeConnection? opencode;
  final agentConnections = <AgentBackendId, AgentBackendConnection>{};
  final backends = <AgentBackendId, AgentBackendState>{};
  Set<AgentBackendId> enabledBackends = const {AgentBackendId.opencode};
  CliSetupPhase cliSetup = CliSetupPhase.none;
  Completer<Set<AgentBackendId>>? backendAnswer;
  CliOperationLog? operationLog;
  HostKeyInfo? hostKey;
  Completer<bool>? hostKeyAnswer;
  Timer? retryTimer;
  String? knownBinary;
  int reconnectAttempt = 0;
  bool reconnecting = false;
  bool running = false;
  bool lossHandled = false;
  Future<void>? healthCheck;
  final healthProbes = <String, Future<void> Function()>{};
  Future<void>? cleanup;
  ServerSecret? secret;
  Timer? staleTimer;
  ConnectionStep? activeStep;
  Stopwatch? stepWatch;
  OpencodeRecoveryBudget recovery = OpencodeRecoveryBudget();
  bool forceRestart = false;
  bool detectingBackends = false;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    retryTimer?.cancel();
    retryTimer = null;
    staleTimer?.cancel();
    staleTimer = null;
    cancellation.cancel();
    final answer = hostKeyAnswer;
    if (answer != null && !answer.isCompleted) answer.complete(false);
    hostKeyAnswer = null;
    final opened = opencode;
    final connected = ssh;
    opencode = null;
    ssh = null;
    try {
      await cleanup;
    } catch (_) {
      // Closing a superseded attempt must not prevent this transport cleanup.
    }
    try {
      await opened?.close();
      for (final entry in agentConnections.entries) {
        if (entry.key != AgentBackendId.opencode) await entry.value.close();
      }
      agentConnections.clear();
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
