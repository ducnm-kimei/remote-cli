import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart' show SSHSocketError;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend.dart';
import '../../core/bridge/bootstrap.dart';
import '../../core/bridge/connection_owner.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_diagnostics.dart';
import '../../core/opencode/semver.dart';
import '../../core/ssh/ssh_connector.dart';
import '../../core/storage/secure_store.dart';
import 'claude_accounts.dart';
import '../chat/terminal_session_confirmation.dart';

class _BridgeFlag extends Notifier<bool> {
  _BridgeFlag(this.serverId);
  final String serverId;

  @override
  bool build() => false;

  void set(bool value) => state = value;
}

// Set by a runtime 401 whose re-registration still failed: the user must
// restart the bridge explicitly (never automatically).
final bridgeAuthRejectedProvider =
    NotifierProvider.family<_BridgeFlag, bool, String>(_BridgeFlag.new);

// Set after three consecutive /info timeouts; cleared as soon as /info answers.
final bridgeUnresponsiveProvider =
    NotifierProvider.family<_BridgeFlag, bool, String>(_BridgeFlag.new);

final openBridgeProvider =
    Provider<Future<RcBridgeConnection> Function(SshConnection, String)>((ref) {
      final store = ref.watch(secureStoreProvider);
      return (ssh, serverId) {
        ref.read(bridgeAuthRejectedProvider(serverId).notifier).set(false);
        return RcBridgeBootstrap(
          ssh,
          secureStore: store,
          serverId: serverId,
          onAuthRejected: () {
            ref.read(bridgeAuthRejectedProvider(serverId).notifier).set(true);
          },
        ).connect();
      };
    }, retry: (count, error) => null);

class BridgeBackends {
  BridgeBackends(
    this.connection,
    this.clients, {
    this.pendingBackends = const {},
    this.discoveryTimedOut = false,
    this.controlReasons = const {},
  });
  final RcBridgeConnection connection;
  final Map<AgentBackendId, BridgeSessionClient> clients;
  final Set<AgentBackendId> pendingBackends;
  final bool discoveryTimedOut;
  final Map<AgentBackendId, String> controlReasons;
}

class BridgeInfoPolling {
  const BridgeInfoPolling({
    this.timeout = const Duration(seconds: 35),
    this.interval = const Duration(seconds: 2),
    this.now,
  });

  final Duration timeout;
  final Duration interval;
  final Duration Function()? now;
}

final bridgeInfoPollingProvider = Provider<BridgeInfoPolling>(
  (ref) => const BridgeInfoPolling(),
);

class _BridgeDiscovery {
  _BridgeDiscovery(this.connection) : info = connection.info;
  final RcBridgeConnection connection;
  BridgeInfo info;
  final clock = Stopwatch()..start();
  final clients = <AgentBackendId, BridgeSessionClient>{};
  final adapterInfo = <AgentBackendId, BridgeBackendInfo>{};
  Future<BridgeInfo>? inFlight;
  String? round;
  Duration deadline = Duration.zero;
  Duration? codexRecoveryDeadline;
  bool published = false;

  Duration now(BridgeInfoPolling polling) =>
      polling.now?.call() ?? clock.elapsed;
  Duration remaining(BridgeInfoPolling polling) => deadline - now(polling);
  Duration refreshBudget(
    BridgeInfoPolling polling, {
    required bool discoverCodex,
  }) {
    final existing = remaining(polling);
    if (!discoverCodex) return existing;
    final codex = info.backends.where((row) => row.id == 'codex').firstOrNull;
    if (codex?.recoveryStatus == 'installing') {
      codexRecoveryDeadline ??= now(polling) + const Duration(minutes: 5);
    } else if (codex != null && !codex.discoveryPending) {
      codexRecoveryDeadline = null;
    }
    final recovery = codexRecoveryDeadline;
    if (recovery == null) return existing;
    final remainingRecovery = recovery - now(polling);
    return existing > remainingRecovery ? existing : remainingRecovery;
  }

  void begin(
    Set<AgentBackendId> needed,
    Set<AgentBackendId> expected,
    BridgeInfoPolling polling,
  ) {
    final key =
        '${needed.map((id) => id.name).join(',')}/${expected.map((id) => id.name).join(',')}';
    if (round == key) return;
    round = key;
    deadline = now(polling) + polling.timeout;
  }

  Future<void> refresh(Duration budget) async {
    if (budget <= Duration.zero) return;
    final request = inFlight ??= connection.client.info().whenComplete(
      () => inFlight = null,
    );
    info = await request.timeout(budget);
  }
}

// Metadata, budget and ready adapters live as long as the shared transport.
// Rebuilding only the adapters never resets this round's deadline or snapshot.
final _bridgeDiscoveryProvider = Provider.family<_BridgeDiscovery?, String>((
  ref,
  serverId,
) {
  final connection = ref.watch(bridgeTransportProvider(serverId)).asData?.value;
  if (connection == null) return null;
  final discovery = _BridgeDiscovery(connection);
  ref.onDispose(discovery.clock.stop);
  return discovery;
});

final retryBridgeDiscoveryProvider = Provider.family<void Function(), String>((
  ref,
  serverId,
) {
  return () {
    ref.read(_bridgeDiscoveryProvider(serverId))?.round = null;
    ref.invalidate(bridgeBackendsProvider(serverId));
  };
});

/// Manual "reconnect" from a CLI chat: reopens a missing bridge, otherwise
/// rediscovers the CLIs on the live one.
final reviveBridgeProvider = Provider.family<void Function(), String>((
  ref,
  serverId,
) {
  return () {
    final transport = ref.read(bridgeTransportProvider(serverId));
    if (transport.isLoading) return;
    if (transport.hasError || transport.value == null) {
      ref.invalidate(bridgeTransportProvider(serverId));
    } else {
      ref.read(retryBridgeDiscoveryProvider(serverId))();
    }
  };
});

bool isTemporaryBridgeFailure(Object error) => switch (error) {
  BridgeOpenException(:final status, :final code) =>
    status == null
        ? const {'tunnel', 'health_timeout', 'disconnected'}.contains(code)
        : _isTemporaryBridgeHttpFailure(status, code),
  RcBridgeException(:final status, :final code) =>
    _isTemporaryBridgeHttpFailure(status, code),
  SocketException() ||
  SSHSocketError() ||
  HttpException() ||
  TimeoutException() => true,
  _ => false,
};

bool _isTemporaryBridgeHttpFailure(int? status, String? code) =>
    const {408, 502, 503, 504}.contains(status) &&
    !const {
      'unauthorized',
      'register_failed',
      'bridge_auth_rejected',
      'protocol_mismatch',
      'python_missing',
      'port_occupied',
      'upload_failed',
      'start_failed',
      'unsupported',
    }.contains(code);

const bridgeRecoveryDelay = Duration(milliseconds: 500);
const _bridgeOpenBackoff = [Duration(seconds: 5), Duration(seconds: 15)];

final _bridgeSshProvider = Provider.family<SshConnection?, String>((
  ref,
  serverId,
) {
  final manager = ref.read(connectionManagerProvider.notifier);
  return ref.watch(
    connectionManagerProvider.select((states) {
      return states[serverId]?.status == ConnectionStatus.ready
          ? manager.sshFor(serverId)
          : null;
    }),
  );
});

class _BridgeOpenBudget {
  int timedRetries = 0;
  int transportRetries = 0;
}

const _bridgeTransportBackoff = [
  bridgeRecoveryDelay,
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 30),
];

final _bridgeOpenBudgetProvider = Provider.family<_BridgeOpenBudget, String>((
  ref,
  serverId,
) {
  ref.watch(_bridgeSshProvider(serverId));
  return _BridgeOpenBudget();
});

// Unlike the retry budget, cleanup must survive an SSH identity change.
final _bridgeConnectionOwnerProvider =
    Provider.family<BridgeConnectionOwner, String>(
      (ref, serverId) => BridgeConnectionOwner(),
    );

final bridgeTransportProvider = FutureProvider.family<RcBridgeConnection?, String>((
  ref,
  serverId,
) async {
  final ssh = ref.watch(_bridgeSshProvider(serverId));
  if (ssh == null) return null;
  final budget = ref.watch(_bridgeOpenBudgetProvider(serverId));
  final owner = ref.read(_bridgeConnectionOwnerProvider(serverId));
  RcBridgeConnection? opened;
  Timer? retry;
  var recovered = false;
  var failedTemporarily = false;
  var hasRecoveryRetry = false;
  var checkingTransport = false;
  var aliveSkips = 0;
  final establishedFor = Stopwatch();

  Timer? recheck;
  late void Function() checkEstablishedTransport;
  checkEstablishedTransport = () {
    if (!ref.mounted || retry?.isActive == true || checkingTransport) return;
    final connection = opened;
    if (connection == null) return;
    if (establishedFor.elapsed >= const Duration(seconds: 30)) {
      budget.transportRetries = 0;
    }
    final delay =
        _bridgeTransportBackoff[budget.transportRetries.clamp(
          0,
          _bridgeTransportBackoff.length - 1,
        )];
    retry = Timer(delay, () async {
      checkingTransport = true;
      try {
        var timedOut = false;
        for (var probe = 0; probe < 2; probe++) {
          if (!ref.mounted) return;
          try {
            await connection.client.checkTransport();
            if (!ref.mounted) return;
            budget.transportRetries = 0;
            aliveSkips = 0;
            return;
          } catch (error) {
            if (!ref.mounted) return;
            // Auth/config/HTTP responses prove the path works. A slow
            // backend or a broken event stream must not restart its daemon.
            if (error is! SocketException &&
                error is! HttpException &&
                error is! TimeoutException) {
              budget.transportRetries = 0;
              return;
            }
            timedOut = error is TimeoutException;
            if (probe == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 250));
            }
          }
        }
        if (!ref.mounted) return;
        // Keep a connection whose event stream still delivers: the server is
        // just slow. The limit still repairs a path that only fails requests.
        if (timedOut && connection.client.eventStreamAlive && aliveSkips < 3) {
          aliveSkips++;
          ref.read(connectionDiagnosticsProvider)(
            'step=bridge.transport_recover result=kept_alive',
          );
          recheck?.cancel();
          recheck = Timer(const Duration(seconds: 15), () {
            if (ref.mounted) checkEstablishedTransport();
          });
          return;
        }
        budget.transportRetries++;
        if (budget.transportRetries >= 2) {
          ref.read(connectionManagerProvider.notifier).repairHttpPath(serverId);
        }
        ref.read(connectionDiagnosticsProvider)(
          'step=bridge.transport_recover result=retry attempt=${budget.transportRetries}',
        );
        ref.invalidateSelf();
      } finally {
        checkingTransport = false;
      }
    });
  };

  void retryAfterRecovery() {
    if (hasRecoveryRetry) return;
    hasRecoveryRetry = true;
    retry?.cancel();
    retry = Timer(bridgeRecoveryDelay, ref.invalidateSelf);
  }

  final recovery = ref
      .read(connectionManagerProvider.notifier)
      .recoveredPaths
      .listen((id) {
        if (id != serverId || opened != null) return;
        recovered = true;
        if (failedTemporarily) retryAfterRecovery();
      });
  // Manual reconnect and app resume: don't wait out the backoff.
  final retries = ref
      .read(connectionManagerProvider.notifier)
      .transportRetries
      .listen((id) {
        if (id == serverId && opened == null && failedTemporarily) {
          retryAfterRecovery();
        }
      });
  ref.onDispose(() {
    retry?.cancel();
    recheck?.cancel();
    opened?.client.onConnectionFailure = null;
    unawaited(recovery.cancel());
    unawaited(retries.cancel());
    if (opened case final connection?) unawaited(owner.close(connection));
  });
  try {
    final connection = await owner.open(
      () => ref.read(openBridgeProvider)(ssh, serverId),
      isCurrent: () => ref.mounted,
    );
    if (connection == null) return null;
    if (!ref.mounted) {
      await owner.close(connection);
      return null;
    }
    opened = connection;
    establishedFor.start();
    connection.client.onConnectionFailure = checkEstablishedTransport;
    budget.timedRetries = 0;
    return connection;
  } catch (error) {
    if (ref.mounted && isTemporaryBridgeFailure(error)) {
      if (budget.transportRetries > 0 &&
          error is BridgeOpenException &&
          error.stage == BridgeOpenStage.tunnel) {
        ref.read(connectionManagerProvider.notifier).repairHttpPath(serverId);
      }
      failedTemporarily = true;
      if (recovered) {
        retryAfterRecovery();
      } else if (budget.timedRetries < _bridgeOpenBackoff.length) {
        retry = Timer(_bridgeOpenBackoff[budget.timedRetries], () {
          budget.timedRetries++;
          ref.invalidateSelf();
        });
      } else {
        // Nothing else reopens the bridge while SSH stays ready, so giving up
        // would leave every CLI chat disconnected until a manual refresh.
        retry = Timer(_bridgeTransportBackoff.last, ref.invalidateSelf);
      }
    }
    rethrow;
  }
}, retry: (count, error) => null);

/// Server-wide permission bypass as reported by the bridge's `/info`; null when
/// disconnected or unsupported. Never stored on the device.
final bypassPermissionsProvider = FutureProvider.autoDispose
    .family<bool?, String>((ref, serverId) async {
      final connection = await ref.watch(
        bridgeTransportProvider(serverId).future,
      );
      if (connection == null) return null;
      return (await connection.client.info()).bypassPermissions;
    }, retry: (count, error) => null);

final bridgeOpencodeUpdateProvider = StreamProvider.autoDispose
    .family<OpencodeUpdateStatus?, String>((ref, serverId) {
      final connection = ref
          .watch(bridgeTransportProvider(serverId))
          .asData
          ?.value;
      if (connection == null) return Stream.value(null);
      final initial = connection.info.opencode;
      if (initial == null) return Stream.value(null);

      final updates = StreamController<OpencodeUpdateStatus?>();
      updates.add(initial.update);
      var refreshing = false;
      final timer = Timer.periodic(const Duration(minutes: 5), (_) async {
        if (refreshing) return;
        refreshing = true;
        try {
          final info = await connection.client.info();
          if (ref.mounted) updates.add(info.opencode?.update);
        } catch (_) {
          // Keep the last report until the bridge responds again.
        } finally {
          refreshing = false;
        }
      });
      ref.onDispose(() {
        timer.cancel();
        unawaited(updates.close());
      });
      return updates.stream;
    });

final bridgeBackendsProvider = FutureProvider.family<BridgeBackends?, String>((
  ref,
  serverId,
) async {
  final config = ref.watch(
    connectionManagerProvider.select((states) {
      final state = states[serverId];
      bool available(AgentBackendId id) =>
          state?.enabledBackends.contains(id) == true &&
          !const {
            AgentAvailability.missing,
            AgentAvailability.installing,
            AgentAvailability.failed,
          }.contains(state?.backends[id]?.availability);
      return (
        state?.status == ConnectionStatus.ready,
        available(AgentBackendId.claude),
        available(AgentBackendId.antigravity),
        state?.enabledBackends.contains(AgentBackendId.opencode) == true,
        available(AgentBackendId.codex),
      );
    }),
  );
  if (!config.$1 || (!config.$2 && !config.$3 && !config.$4 && !config.$5)) {
    return null;
  }
  final backends = ref.read(connectionManagerProvider)[serverId]?.backends;
  final needed = {
    if (config.$2) AgentBackendId.claude,
    if (config.$3) AgentBackendId.antigravity,
    if (config.$5) AgentBackendId.codex,
  };
  final expected = {
    for (final id in needed)
      if (backends?[id]?.installed == true) id,
  };
  final connection = await ref.watch(bridgeTransportProvider(serverId).future);
  if (connection == null || !ref.mounted) return null;
  final discovery = ref.watch(_bridgeDiscoveryProvider(serverId));
  if (discovery == null) return null;
  final polling = ref.read(bridgeInfoPollingProvider);
  discovery.begin(needed, expected, polling);
  Duration refreshBudget() => discovery.refreshBudget(
    polling,
    discoverCodex: needed.contains(AgentBackendId.codex),
  );
  bool missingExpected() => expected.any(
    (id) => !discovery.info.backends.any(
      (backend) => backend.id == id.name && backend.installed,
    ),
  );
  Set<AgentBackendId> pending() => {
    for (final id in needed)
      if (discovery.info.backends.any(
            (backend) => backend.id == id.name && backend.discoveryPending,
          ) ||
          expected.contains(id) &&
              !discovery.info.backends.any(
                (backend) => backend.id == id.name && backend.installed,
              ))
        id,
  };
  // Publish the known ready CLI before waiting for another backend's pending
  // discovery. Subsequent refreshes share both the deadline and request.
  if (pending().isNotEmpty &&
      (discovery.published || missingExpected()) &&
      refreshBudget() > Duration.zero) {
    try {
      final budget = refreshBudget();
      await discovery.refresh(
        budget < connection.client.timeout ? budget : connection.client.timeout,
      );
    } catch (_) {
      // An HTTP error also consumes this round's original budget.
    }
    if (!ref.mounted) return null;
  }
  // The daemon caches discovery for 30 seconds. Newly installed CLIs can be
  // absent from its first response; refresh without restarting the daemon.
  while (ref.mounted &&
      discovery.remaining(polling) > Duration.zero &&
      missingExpected()) {
    final remaining = discovery.remaining(polling);
    await Future<void>.delayed(
      polling.interval < remaining ? polling.interval : remaining,
    );
    if (!ref.mounted) return null;
    final requestTimeout = discovery.remaining(polling);
    if (requestTimeout <= Duration.zero) break;
    try {
      await discovery.refresh(requestTimeout);
    } catch (_) {
      // Keep the latest successful discovery and retry until the deadline.
    }
  }
  if (!ref.mounted) return null;
  final unresolved = pending();
  final remaining = refreshBudget();
  if (unresolved.isNotEmpty && remaining > Duration.zero) {
    // Publish ready adapters immediately. Refresh pending capability discovery
    // without replacing the transport or blocking Claude on another CLI.
    final timer = Timer(
      polling.interval < remaining ? polling.interval : remaining,
      () {
        if (ref.mounted) ref.invalidateSelf();
      },
    );
    ref.onDispose(timer.cancel);
  }
  final clients = <AgentBackendId, BridgeSessionClient>{};
  for (final id in needed) {
    final backendInfo = discovery.info.backends
        .where((item) => item.id == id.name && item.installed)
        .firstOrNull;
    var client = discovery.clients[id];
    if (backendInfo != null &&
        !((id == AgentBackendId.antigravity || id == AgentBackendId.codex) &&
            backendInfo.discoveryPending)) {
      if (client == null ||
          !mapEquals(
            discovery.adapterInfo[id]?.capabilities,
            backendInfo.capabilities,
          )) {
        client = BridgeSessionClient(connection.client, id, backendInfo);
        discovery.clients[id] = client;
        discovery.adapterInfo[id] = backendInfo;
      }
    }
    if (client == null) continue;
    final activeClient = client;
    activeClient.confirmActiveSend = (sessionId) async {
      if (!ref.mounted) return false;
      if (activeClient.confirmationLiveKind != 'headless') {
        return ref.read(
          id == AgentBackendId.claude
              ? terminalTakeoverConfirmationProvider
              : activeSessionConfirmationProvider,
        )(sessionId);
      }
      return ref.read(workflowSessionConfirmationProvider)(sessionId);
    };
    if (client.capabilities.sessions) clients[id] = client;
  }
  discovery.published = true;
  final controlReasons = <AgentBackendId, String>{};
  for (final backend in discovery.info.backends) {
    final id = AgentBackendId.parse(backend.id);
    final reason = backend.controlReason;
    if (id != null && reason != null) controlReasons[id] = reason;
  }
  return BridgeBackends(
    connection,
    clients,
    pendingBackends: unresolved,
    discoveryTimedOut: unresolved.isNotEmpty && remaining <= Duration.zero,
    controlReasons: controlReasons,
  );
}, retry: (count, error) => null);

final bridgeAuthStatusProvider =
    FutureProvider.family<Map<AgentBackendId, bool>, String>((
      ref,
      serverId,
    ) async {
      final connection = ref
          .watch(bridgeTransportProvider(serverId))
          .asData
          ?.value;
      if (connection == null || !ref.mounted) return const {};
      try {
        final info = await connection.client.info(checkAuth: true);
        return {
          for (final backend in info.backends)
            if (backend.loggedIn != null &&
                AgentBackendId.parse(backend.id) != null)
              AgentBackendId.parse(backend.id)!: backend.loggedIn!,
        };
      } catch (_) {
        return const {};
      }
    }, retry: (count, error) => null);

final controllableBackendsProvider =
    Provider.family<Set<AgentBackendId>, String>((ref, serverId) {
      final connection = ref.watch(connectionManagerProvider)[serverId];
      final bridge = ref.watch(bridgeBackendsProvider(serverId)).asData?.value;
      return {
        ...?connection?.readyBackends,
        if (connection?.status == ConnectionStatus.ready && bridge != null)
          for (final entry in bridge.clients.entries)
            if (entry.value.capabilities.prompt) entry.key,
      };
    });
