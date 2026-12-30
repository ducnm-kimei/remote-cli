import 'dart:async';

import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/reconnect_history.dart';
import '../../core/connection/ssh_path.dart';
import '../../core/connection/backend_recovery.dart';
import '../../core/connection/connection_diagnostics.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart';
import '../../core/outbox/outbox_controller.dart';
import '../../ui/shell/session_selection.dart';
import '../../core/opencode/ephemeral_session_provider.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/opencode_diagnostics.dart';
import '../../core/opencode/request_failure.dart';
import '../../core/opencode/semver.dart';
import '../../core/opencode/session_snapshot.dart';
import '../../core/opencode/sse_client.dart';
import '../../core/storage/assistant_response_store.dart';
import '../../core/storage/secure_store.dart';
import '../settings/app_settings.dart';
import '../settings/settings_controller.dart';
import '../handoff/handoff_controller.dart';
import '../handoff/handoff_service.dart';
import '../progress/progress_prompt.dart';
import 'lane_reducer.dart';
import 'lane_state.dart';
import 'lane_transition.dart';
import 'reconnect_snapshot_diff.dart';
import 'stale_lane_monitor.dart';
import 'bridge_health_monitor.dart';
import 'bridge_connection_provider.dart';
import 'claude_accounts.dart';
import 'session_preferences.dart';
import 'session_completion.dart';
import 'assistant_response.dart';
import 'opencode_idle_archive.dart';
import 'session_tree.dart';
import 'session_tree_guard.dart';
import 'project_directories.dart';

final laneClientProvider = Provider.family<OpencodeClient?, String>((
  ref,
  serverId,
) {
  final manager = ref.read(connectionManagerProvider.notifier);
  final original = ref.watch(
    connectionManagerProvider.select(
      (connections) => connections[serverId]?.status == ConnectionStatus.ready
          ? manager.clientFor(serverId)
          : null,
    ),
  );
  final client = original == null
      ? null
      : ref.watch(
          guardedSessionClientProvider((serverId: serverId, source: original)),
        );
  client?.setDefaultSystemPrompt(
    () async => ref.mounted ? ref.read(progressPromptProvider.future) : null,
  );
  final bridge = ref.watch(bridgeBackendsProvider(serverId)).value;
  if (bridge == null) return client;
  return MultiAgentClient(
    opencode: client,
    backends: bridge.clients,
    bridge: bridge.connection.client,
    confirmExternalSend: (id, headless) => ref.read(
      headless
          ? workflowSessionConfirmationProvider
          : activeSessionConfirmationProvider,
    )(id),
  );
});

final sseClientFactoryProvider = Provider<SseClient Function(Uri)>(
  (ref) =>
      (uri) => SseClient(
        baseUrl: uri,
        reconnectAutomatically: false,
        connectTimeout: const Duration(seconds: 30),
        idleTimeout: const Duration(days: 365),
      ),
);

final sessionCompletionSchedulerProvider =
    Provider<void Function(void Function())>((ref) => scheduleMicrotask);

final autoSessionArchiveEnabledProvider = Provider<bool>((ref) => true);

// One retained controller/SSE stream per server, also while visiting another route.
final lanesControllerProvider =
    NotifierProvider.family<LanesController, LaneState, String>(
      LanesController.new,
    );

// Reuse this view for user-facing lane lists and future usage summaries.
final visibleLanesProvider = Provider.family<LaneState, String>((
  ref,
  serverId,
) {
  final state = ref.watch(lanesControllerProvider(serverId));
  final registry = ref.watch(ephemeralSessionRegistryProvider(serverId));
  final outbox = ref.watch(outboxControllerProvider(serverId));
  Lane withOutbox(Lane lane) {
    final label = outbox.label(lane.id);
    return label == null
        ? lane
        : lane.copyWith(
            // These rows prioritize permission/stale activity over `activity`.
            title:
                lane.needsAttention ||
                    staleLaneLabel(lane, ref.read(staleLaneClockProvider)()) !=
                        null
                ? '${lane.title} · $label'
                : null,
            activity:
                '$label${lane.activity == null ? '' : ' · ${lane.activity}'}',
          );
  }

  return state.copyWith(
    lanes: {
      for (final lane in withSessionAncestors(state, state.listedLanes))
        if (!registry.isEphemeral(lane.id, title: lane.title))
          lane.id: withOutbox(lane),
    },
  );
});

class LanesController extends Notifier<LaneState> {
  LanesController(this.serverId);

  final String serverId;
  OpencodeClient? _client;
  SseClient? _sse;
  StreamSubscription<OpencodeEvent>? _subscription;
  StreamSubscription<OpencodeEvent>? _bridgeSubscription;
  StreamSubscription<BridgeEvent>? _opencodeBridgeSubscription;
  BackendRecovery? _sseRecovery;
  void Function()? _unregisterBridgeProbe;
  BridgeHealthMonitor? _bridgeHealth;
  final _backendErrors = <String, String>{};
  final _snapshotErrors = <AgentBackendId, String>{};
  final _temporaryBridgeListErrors = <AgentBackendId>{};
  Timer? _bridgeListRecovery;
  bool _bridgeListRecoveryFromPath = false;
  int _bridgeListTimedRetries = 0;
  bool _bridgeOpenFailed = false;
  final _backendEpochs = <String, int>{};
  String? get _backendError {
    final errors = {..._backendErrors.values, ..._snapshotErrors.values};
    return errors.isEmpty ? null : errors.join(' ');
  }

  Future<void>? _refreshing;
  List<OpencodeEvent>? _buffer;
  bool _refreshAgain = false;
  bool _hadSnapshot = false;
  int _generation = 0;
  int _nativeGeneration = 0;
  int _sseEpoch = 0;
  StaleLaneMonitor? _staleMonitor;
  OpencodeIdleArchiver? _idleArchiver;
  final _events = StreamController<OpencodeEvent>.broadcast(sync: true);
  final _transitions = StreamController<LaneTransition>.broadcast(sync: true);
  final _restoringPinned = <String>{};
  final _completionChecks = <String, String>{};
  final _completionBlocked = <String, (AgentSessionState?, DateTime?)>{};
  final _archiveSupport = <OpencodeClient, Future<bool>>{};
  bool _completionScheduled = false;
  bool _completing = false;
  final _resumingCompleted = <String>{};
  final _handoffArchives = <String, OpencodeSession>{};
  Timer? _treePresence;
  Timer? _treeRefresh;
  final _responseReads = <String, Future<void>>{};
  final _responseReadVersions = <String, String>{};
  List<OpencodeSession> _historyCandidates = const [];
  final _failedHistory = <String>{};
  OpencodeClient? _backfilling;

  void _cacheResponse(Lane lane) {
    unawaited(
      ref
          .read(assistantResponseStoreProvider)
          .record(
            serverId,
            lane.key,
            createdAt: lane.createdAt,
            response: lane.lastAssistantResponse,
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> _readFinalResponse(Lane lane) {
    final version = lane.responseEvidence.entries
        .map((entry) => '${entry.key}/${entry.value.info['finish']}')
        .join('|');
    if (_responseReadVersions[lane.key] == version) return Future.value();
    if (_responseReads[lane.key] case final running?) return running;
    _responseReadVersions[lane.key] = version;
    final client = _client;
    final generation = _generation;
    if (client == null) return Future.value();
    final operation = () async {
      try {
        final page = await client.messagePage(
          lane.id,
          directory: lane.directory,
          limit: 20,
        );
        if (!_current(generation)) return;
        final response = latestResponseFromHistory(
          page.messages,
          requireOutcome: client.protocol == OpencodeProtocol.v2,
        );
        if (response != null) {
          _onEvent(
            OpencodeEvent(
              type: 'session.response',
              properties: {'sessionID': lane.id, ...response.toJson()},
            ),
          );
        }
      } catch (_) {
        // A later new message or snapshot can retry; duplicate idle cannot spin.
      }
    }().whenComplete(() => _responseReads.remove(lane.key));
    _responseReads[lane.key] = operation;
    return operation;
  }

  void _syncTreePresence() {
    final client = _client;
    if (client != null && ref.mounted) {
      unawaited(
        ref
            .read(sessionTreeGuardProvider(serverId))
            .syncProtections(client)
            .catchError((Object _) {}),
      );
    }
  }

  // Chat subscribers share the existing transport; no additional HTTP SSE stream.
  Stream<OpencodeEvent> get events => _events.stream;
  Stream<LaneTransition> get transitions => _transitions.stream;

  @override
  LaneState build() {
    void restorePinned() => scheduleMicrotask(() {
      if (ref.mounted) {
        unawaited(_restorePinnedArchives());
        for (final lane in state.lanes.values) {
          if (_shouldAutoRestore(lane)) {
            unawaited(_resumeCompletedSession(lane));
          }
        }
      }
    });
    ref.listen(sessionPreferencesProvider, (_, _) {
      restorePinned();
      _scheduleCompletion();
      scheduleMicrotask(_syncTreePresence);
    });
    ref.listen(
      selectedSessionProvider,
      (_, _) => scheduleMicrotask(_syncTreePresence),
    );
    listenSelf((_, _) {
      restorePinned();
      _scheduleCompletion();
    });
    // Keep connection cleanup active even when Riverpod pauses an offscreen route.
    final connectionSubscription = ref.container.listen(
      laneClientProvider(serverId),
      (_, client) {
        // A connection change can be flushed while a badge/list provider is
        // rebuilding. Defer lane writes until that dependency read finishes.
        scheduleMicrotask(() {
          if (ref.mounted) _setClient(ref.read(laneClientProvider(serverId)));
        });
      },
    );
    final retries = ref
        .read(connectionManagerProvider.notifier)
        .transportRetries
        .listen((id) {
          if (!ref.mounted || id != serverId) return;
          _sseRecovery?.retryNow();
          final client = _client;
          if (client is MultiAgentClient) client.bridge.retryEventsNow();
        });
    final recoveredPaths = ref
        .read(connectionManagerProvider.notifier)
        .recoveredPaths
        .listen((id) {
          if (id != serverId ||
              (_refreshing == null && _temporaryBridgeListErrors.isEmpty)) {
            return;
          }
          _scheduleBridgeListRecovery(fromPath: true);
        });
    Stopwatch? bridgeWatch;
    ref.listen(bridgeTransportProvider(serverId), (_, next) {
      if (next.hasError) _bridgeOpenFailed = true;
      if (next.isLoading) {
        bridgeWatch ??= Stopwatch()..start();
      } else if ((next.hasError || next.asData?.value != null) &&
          bridgeWatch != null) {
        bridgeWatch!.stop();
        ref.read(connectionDiagnosticsProvider)(
          'step=bridge.check result=${next.hasError ? 'error' : 'ok'} elapsedMs=${bridgeWatch!.elapsedMilliseconds}',
        );
        bridgeWatch = null;
      }
    }, fireImmediately: true);
    ref.onDispose(() {
      connectionSubscription.close();
      unawaited(retries.cancel());
      unawaited(recoveredPaths.cancel());
      _bridgeListRecovery?.cancel();
      _sseRecovery?.close();
      _unregisterBridgeProbe?.call();
      _bridgeHealth?.stop();
      _generation++;
      _staleMonitor?.stop();
      _idleArchiver?.stop();
      _treePresence?.cancel();
      _treeRefresh?.cancel();
      unawaited(_subscription?.cancel());
      unawaited(_bridgeSubscription?.cancel());
      unawaited(_opencodeBridgeSubscription?.cancel());
      unawaited(_sse?.close());
      unawaited(_events.close());
      unawaited(_transitions.close());
    });
    // Defer writes until the provider has finished building.
    scheduleMicrotask(() {
      if (ref.mounted) {
        ref.read(outboxControllerProvider(serverId));
        if (ref.read(autoSessionArchiveEnabledProvider)) {
          _idleArchiver = createOpencodeIdleArchiver(
            ref,
            serverId,
            lanes: () => state,
            enabled: () => !_completing && _refreshing == null,
            onUpdated: _onEvent,
          );
        }
        _setClient(ref.read(laneClientProvider(serverId)));
      }
    });
    return LaneState();
  }

  /// [quiet] is checked before archiving only: the archive PATCH itself bumps
  /// updatedAt, so a re-check afterwards must not treat that as new activity.
  bool _completionEligible(Lane lane, {bool quiet = true}) {
    final preferences = ref.read(sessionPreferencesProvider).asData?.value;
    if (_client == null ||
        quiet &&
            ref.read(staleLaneClockProvider)().difference(lane.updatedAt) <
                OpencodeIdleArchiver.quietPeriod ||
        !state.hasSnapshot ||
        state.isLoading ||
        state.reconnecting ||
        state.error != null ||
        preferences == null ||
        state.childSessionIds.contains(lane.id) ||
        ref
            .read(outboxControllerProvider(serverId))
            .items
            .any((item) => item.sessionId == lane.id) ||
        ref
            .read(ephemeralSessionRegistryProvider(serverId))
            .isEphemeral(lane.id, title: lane.title) ||
        ref.read(handoffControllerProvider(serverId))[lane.id]?.transferring ==
            true) {
      return false;
    }
    if (_completionBlocked[lane.id] ==
        (lane.sessionState, lane.lastActivityAt)) {
      return false;
    }
    return canAutoCompleteSession(
      lane,
      preferences.flags((serverId: serverId, sessionId: lane.key)),
    );
  }

  String _completionVersion(Lane lane) =>
      '${lane.updatedAt.microsecondsSinceEpoch}/${lane.lastActivityAt?.microsecondsSinceEpoch}/${lane.sessionState}';

  void _scheduleCompletion() {
    if (_completionScheduled || _completing || !ref.mounted) return;
    if (!state.lanes.values.any(_completionEligible)) return;
    _completionScheduled = true;
    // Run after the current event batch. CLI checks, not a quiet timer, decide
    // success. No route-bound timer or extra SSE connection is needed.
    ref.read(sessionCompletionSchedulerProvider)(() {
      _completionScheduled = false;
      if (ref.mounted) unawaited(_completeSessions());
    });
  }

  Future<void> _completeSessions() async {
    if (_completing || _client == null) return;
    _completing = true;
    final generation = _generation;
    var more = false;
    try {
      final candidates = state.sortedLanes.where(
        (lane) =>
            _completionEligible(lane) &&
            _completionChecks[lane.id] != _completionVersion(lane),
      );
      for (final lane in candidates.take(4).toList()) {
        if (!_current(generation)) return;
        final version = _completionVersion(lane);
        final previousCheck = _completionChecks[lane.id];
        try {
          await _completeSession(lane, generation, version);
        } on RcBridgeException catch (error) {
          if (_current(generation) &&
              const {
                'session_busy',
                'session_children_open',
                'terminal_busy',
              }.contains(error.code)) {
            _completionBlocked[lane.id] = (
              lane.sessionState,
              lane.lastActivityAt,
            );
          }
        } catch (_) {
          // A fresh event/snapshot retries. Never spin on an unavailable CLI.
        } finally {
          if (_current(generation) &&
              _completionChecks[lane.id] == previousCheck) {
            _completionChecks[lane.id] = version;
          }
        }
      }
      if (!_current(generation)) return;
      more = state.lanes.values.any(
        (lane) =>
            _completionEligible(lane) &&
            _completionChecks[lane.id] != _completionVersion(lane),
      );
    } finally {
      _completing = false;
      if (_current(generation) && more) _scheduleCompletion();
    }
  }

  Future<void> _completeSession(
    Lane lane,
    int generation,
    String version,
  ) async {
    final selected = sessionClient(_client, lane.id);
    if (selected == null) return;
    if (!await ref
        .read(sessionTreeGuardProvider(serverId))
        .allows(_client!, lane, local: state)) {
      return;
    }
    bool current() =>
        _current(generation) &&
        state.lanes[lane.id] != null &&
        _completionVersion(state.lanes[lane.id]!) == version &&
        _completionEligible(state.lanes[lane.id]!);
    if (selected is BridgeSessionClient) {
      if (!selected.serverCompletion) return;
      final fresh = await selected.refreshSession(lane.id);
      if (!current()) return;
      if (fresh.archived == true) {
        updateBridgeSession(selected.normalizeSession(fresh));
        return;
      }
      if (fresh.state != AgentSessionState.finished ||
          fresh.status != BridgeSessionStatus.idle ||
          !fresh.autoArchiveEligible) {
        updateBridgeSession(selected.normalizeSession(fresh));
        return;
      }
      final archived = await selected.completeSession(lane.id, fresh.updatedAt);
      if (_current(generation)) updateBridgeSession(archived);
      return;
    }
    final shared = _client;
    if (shared is MultiAgentClient && shared.bridge.processSignals) {
      final signal = await shared.bridge.session(lane.id);
      if (!current() ||
          !signal.autoArchiveEligible ||
          signal.liveKind == 'headless') {
        return;
      }
    }
    if (!await (_archiveSupport[selected] ??= selected
        .supportsSessionArchive())) {
      return;
    }
    final messages = await selected.messagePage(
      lane.id,
      directory: lane.directory,
      limit: 32,
    );
    final finalMessage = successfulSessionTurn(messages.messages);
    if (finalMessage == null || !current()) return;
    final flags = ref.read(sessionPreferencesProvider).asData!.value.flags((
      serverId: serverId,
      sessionId: lane.key,
    ));
    if (flags.completionHoldAt != null &&
        !finalMessage.info.completedAt!.isAfter(flags.completionHoldAt!)) {
      return;
    }
    final permissions = await selected.pendingPermissions(
      directory: lane.directory,
    );
    final questions = await selected.pendingQuestions(
      directory: lane.directory,
    );
    final todos = selected.supportsTodos
        ? await selected.todos(lane.id, directory: lane.directory)
        : <OpencodeTodo>[];
    final statuses = await selected.sessionStatus(directory: lane.directory);
    if (!current() ||
        permissions.any(
          (row) =>
              belongsToSession(lane.id, row.sessionId, state.sessionParents),
        ) ||
        questions.any(
          (row) =>
              belongsToSession(lane.id, row.sessionId, state.sessionParents),
        ) ||
        todos.any(
          (todo) => const {
            TodoStatus.pending,
            TodoStatus.inProgress,
          }.contains(todo.status),
        ) ||
        statuses[lane.id]?.isBusy == true ||
        statuses.entries.any(
          (entry) =>
              entry.value.isBusy &&
              belongsToSession(lane.id, entry.key, state.sessionParents),
        )) {
      return;
    }
    final archived = await selected.updateSession(
      lane.id,
      directory: lane.directory,
      archivedAt: ref.read(staleLaneClockProvider)(),
    );
    // Native v1 has no compare-and-set archive API. Compensate immediately if
    // another prompt raced the PATCH, including prompts from another client.
    var safe = false;
    try {
      final after = await selected.messagePage(
        lane.id,
        directory: lane.directory,
        limit: 32,
      );
      final afterStatuses = await selected.sessionStatus(
        directory: lane.directory,
      );
      final afterSignal =
          shared is MultiAgentClient && shared.bridge.processSignals
          ? await shared.bridge.session(lane.id)
          : null;
      final latest = _current(generation) ? state.lanes[lane.id] : null;
      // The archive's own SSE frame can change updatedAt/archivedAt. Check
      // actual turn identity and work status rather than rejecting that frame.
      safe =
          latest != null &&
          _completionEligible(
            latest.copyWith(restore: true, remoteArchived: false),
            quiet: false,
          ) &&
          afterStatuses[lane.id]?.isBusy != true &&
          (afterSignal == null ||
              afterSignal.autoArchiveEligible &&
                  afterSignal.liveKind != 'headless') &&
          successfulSessionTurn(after.messages)?.info.id ==
              finalMessage.info.id;
    } catch (_) {
      safe = false;
    }
    if (!safe) {
      final restored = await selected.updateSession(
        lane.id,
        directory: lane.directory,
        restore: true,
      );
      if (_current(generation)) {
        _completionUpdate(restored, restore: true);
        _completionChecks[lane.id] = _completionVersion(state.lanes[lane.id]!);
      }
      return;
    }
    await ref
        .read(sessionPreferencesProvider.notifier)
        .setFlags(
          (serverId: serverId, sessionId: lane.key),
          autoArchived: true,
          clearAutoRestore: true,
          autoArchiveMark: archived.updatedAt,
        );
    if (!_current(generation)) return;
    _onEvent(
      OpencodeEvent(
        type: 'session.updated',
        directory: lane.directory,
        properties: {
          'info': {...archived.toJson(), 'archivedBy': 'auto'},
        },
      ),
    );
  }

  void _completionUpdate(OpencodeSession session, {bool restore = false}) {
    _onEvent(
      OpencodeEvent(
        type: 'session.updated',
        directory: session.directory,
        properties: {
          'info': {
            ...session.toJson(),
            if (restore) ...{
              'archivedBy': null,
              'time': {...jsonObject(session.toJson()['time']), 'archived': 0},
            },
          },
        },
      ),
    );
  }

  Future<void> _restorePinnedArchives() async {
    final preferences = ref.read(sessionPreferencesProvider).asData?.value;
    if (_client == null || preferences == null) return;
    for (final lane in state.lanes.values.toList()) {
      if (!ref.mounted) return;
      if (lane.backend == AgentBackendId.opencode ||
          lane.remoteArchived != true ||
          lane.archivedBy != 'auto' ||
          !preferences.flags((
            serverId: serverId,
            sessionId: lane.key,
          )).pinned ||
          !_restoringPinned.add(lane.key)) {
        continue;
      }
      try {
        await archiveLane(lane, restore: true);
      } catch (_) {
        // Retry on the next snapshot; keep the server flag authoritative.
      } finally {
        _restoringPinned.remove(lane.key);
      }
    }
  }

  void _setClient(OpencodeClient? client) {
    if (identical(_client, client)) return;
    OpencodeClient? native(OpencodeClient? client) =>
        client is MultiAgentClient ? client.opencode : client;
    final keepNative =
        native(client) != null && identical(native(_client), native(client));
    final keepSnapshot =
        keepNative ||
        (_client is MultiAgentClient &&
            client is MultiAgentClient &&
            native(_client) == null &&
            native(client) == null);
    final bridgeRecovery = client is MultiAgentClient && _bridgeOpenFailed;
    if (client is MultiAgentClient) _bridgeOpenFailed = false;
    final generation = ++_generation;
    _bridgeListRecovery?.cancel();
    _bridgeListRecovery = null;
    _bridgeListRecoveryFromPath = false;
    _bridgeListTimedRetries = 0;
    _staleMonitor?.stop();
    _idleArchiver?.stop();
    _treePresence?.cancel();
    _treePresence = null;
    _treeRefresh?.cancel();
    _treeRefresh = null;
    if (!keepNative) {
      _nativeGeneration++;
      _sseRecovery?.close();
      _sseRecovery = null;
      unawaited(_subscription?.cancel());
      unawaited(_sse?.close());
      _subscription = null;
      _sse = null;
      _backendErrors.remove('opencode');
      _backendEpochs.remove('opencode');
    }
    _unregisterBridgeProbe?.call();
    _unregisterBridgeProbe = null;
    _bridgeHealth?.stop();
    _bridgeHealth = null;
    ref.read(bridgeUnresponsiveProvider(serverId).notifier).set(false);
    _backendErrors.remove('rc-bridge');
    _backendEpochs.remove('rc-bridge');
    if (client == null) {
      _snapshotErrors.clear();
      _temporaryBridgeListErrors.clear();
    }
    unawaited(_bridgeSubscription?.cancel());
    _bridgeSubscription = null;
    unawaited(_opencodeBridgeSubscription?.cancel());
    _opencodeBridgeSubscription = null;
    _client = client;
    _refreshing = null;
    _buffer = null;
    _refreshAgain = false;
    _completionChecks.clear();
    _completionBlocked.clear();
    _archiveSupport.clear();
    state = state.copyWith(
      isLoading: false,
      // Keep cached rows for display, but never reap them as a fresh snapshot.
      hasSnapshot: keepSnapshot && state.hasSnapshot,
      reconnecting: false,
      error: _backendError,
      clearError: _backendError == null,
    );
    if (client == null) return;
    if (client is MultiAgentClient || client is BridgeSessionClient) {
      _treePresence = ref.read(staleLaneTimerFactoryProvider)(
        const Duration(minutes: 1),
        _syncTreePresence,
      );
      if (!bridgeRecovery) _syncTreePresence();
    }
    unawaited(
      _start(
        client,
        generation,
        keepNative: keepNative,
        bridgeRecovery: bridgeRecovery,
      ),
    );
  }

  bool _current(int generation) => ref.mounted && generation == _generation;

  Future<void> _start(
    OpencodeClient client,
    int generation, {
    required bool keepNative,
    required bool bridgeRecovery,
  }) async {
    final manager = ref.read(connectionManagerProvider.notifier);
    if (client is MultiAgentClient) {
      void disconnected() {
        if (!_current(generation)) return;
        _backendConnection('rc-bridge', false);
        manager.reportSseFailure(serverId, backend: 'rc-bridge');
      }

      _unregisterBridgeProbe = manager.registerHealthProbe(
        serverId,
        'rc-bridge',
        client.bridge.probeHealth,
      );
      client.bridge.onTransportFailure = disconnected;
      client.bridge.beforeReconnect = () =>
          manager.checkHealth(serverId, backend: 'rc-bridge');
      client.bridge.onReconnect = () {
        if (!_current(generation)) return;
        _backendConnection('rc-bridge', true);
        unawaited(_recoverEventGap('rc-bridge', generation));
      };
      client.bridge.onConnected = () {
        if (_current(generation)) _backendConnection('rc-bridge', true);
      };
      _bridgeSubscription = client.events.listen((event) {
        if (!_current(generation)) return;
        if (const {
          'reconnecting',
          'reconnected',
          'server.connected',
        }.contains(event.type)) {
          return;
        }
        _events.add(event);
        _onEvent(event);
      }, onError: (Object _) => disconnected());
      _opencodeBridgeSubscription = client.bridge.events.listen((event) {
        if (!_current(generation)) return;
        if (event.backend != 'opencode') return;
        if (!const {
          'session.created',
          'session.updated',
          'session.deleted',
        }.contains(event.type)) {
          return;
        }
        final data = event.type == 'session.deleted'
            ? <String, dynamic>{'id': event.sessionId}
            : event.data;
        final converted = OpencodeEvent(
          type: event.type,
          properties: {'sessionID': event.sessionId, 'info': data},
          directory: data['directory'] is String
              ? data['directory'] as String
              : null,
          receivedAt: event.at,
        );
        _events.add(converted);
        _onEvent(converted);
      }, onError: (Object _) => disconnected());
    }
    final bridge = client is MultiAgentClient
        ? client.bridge
        : client is BridgeSessionClient
        ? client.bridge
        : null;
    if (bridge != null) {
      _bridgeHealth?.stop();
      _bridgeHealth = BridgeHealthMonitor(
        probe: bridge.probeHealth,
        interval: const Duration(minutes: 1),
        shouldProbe: () {
          final lifecycle = WidgetsBinding.instance.lifecycleState;
          return lifecycle == null || lifecycle == AppLifecycleState.resumed;
        },
        // Same factory as the stale-lane monitor: tests swap it for a dormant timer.
        timerFactory: ref.read(staleLaneTimerFactoryProvider),
        onUnresponsive: (unresponsive) {
          if (!_current(generation)) return;
          ref
              .read(bridgeUnresponsiveProvider(serverId).notifier)
              .set(unresponsive);
        },
      )..start();
    }
    final snapshot = bridgeRecovery || (keepNative && state.hasSnapshot)
        ? _refresh(
            bridgeRecovery: bridgeRecovery,
            preserveNativeHistory: keepNative && state.hasSnapshot,
          )
        : refresh();
    if (!_current(generation)) return;
    final opencode = client is MultiAgentClient ? client.opencode : client;
    if (opencode == null || keepNative) {
      await snapshot;
      if (!_current(generation)) return;
      _staleMonitor ??= _createStaleMonitor();
      if (!_backendErrors.containsKey('opencode')) _staleMonitor!.start();
      return;
    }
    final nativeGeneration = _nativeGeneration;
    _sseRecovery = BackendRecovery(
      retry: () async {
        await manager.checkHealth(serverId, backend: 'opencode');
        if (_currentNative(nativeGeneration)) {
          await _openSse(opencode, nativeGeneration);
        }
      },
      onFailure: () {
        if (!_currentNative(nativeGeneration)) return;
        _staleMonitor?.stop();
        _backendConnection('opencode', false);
        manager.reportSseFailure(serverId, backend: 'opencode');
      },
      log: (message) =>
          ref.read(connectionDiagnosticsProvider)('backend=opencode $message'),
    );
    await _openSse(opencode, nativeGeneration);
    _staleMonitor ??= _createStaleMonitor();
    await snapshot;
    if (_current(generation) && _refreshing == null) _staleMonitor!.start();
  }

  void _backendConnection(String backend, bool connected) {
    _backendEpochs.update(backend, (epoch) => epoch + 1, ifAbsent: () => 1);
    // Only transitions are recorded, so one outage takes one line of history.
    if (connected == _backendErrors.containsKey(backend)) {
      _recordStream(backend, connected);
    }
    final message = backend == 'opencode'
        ? 'OpenCode: luồng sự kiện bị gián đoạn. Đang thử lại…'
        : 'rc-bridge: luồng sự kiện của CLI bị gián đoạn. Đang thử lại…';
    if (connected) {
      _backendErrors.remove(backend);
    } else {
      _backendErrors[backend] = message;
      if (backend == 'opencode') _idleArchiver?.stop();
    }
    state = state.copyWith(
      error: _backendError,
      clearError: _backendError == null,
    );
    _events.add(
      OpencodeEvent(
        type: connected ? 'backend.connected' : 'backend.disconnected',
        properties: {'backend': backend, 'message': message},
      ),
    );
  }

  void _recordStream(String backend, bool connected) {
    final name = backend == 'opencode' ? 'opencode' : 'bridge';
    ref
        .read(reconnectHistoryProvider(serverId).notifier)
        .record(
          SshPathEvent(
            SshPathKind.urgent,
            '${name}_${connected ? 'back' : 'lost'}',
            DateTime.now().toUtc(),
            trigger: connected || backend != 'opencode'
                ? null
                : _sseRecovery?.stalled == true
                ? 'stream_stalled'
                : 'stream_closed',
          ),
        );
  }

  /// EventBus has no replay. The new stream is already subscribed before this
  /// runs; repair pending requests and known active sessions without listing
  /// projects/sessions again or replacing the visible clients.
  Future<void> _recoverEventGap(String backend, int generation) async {
    final client = _client;
    if (client == null) return;
    final epoch = _backendEpochs[backend];
    final sources = client is MultiAgentClient
        ? <OpencodeClient>[
            if (backend == 'opencode' && client.opencode != null)
              client.opencode!,
            if (backend == 'rc-bridge') ...client.backends.values,
          ]
        : <OpencodeClient>[client];
    final buffer = <OpencodeEvent>[];
    final subscription = events.listen(buffer.add);
    void publish(OpencodeEvent event) {
      if (!_current(generation)) return;
      _events.add(event);
      _onEvent(event);
    }

    try {
      await Future.wait(
        sources.map((source) async {
          final id = source is BridgeSessionClient
              ? source.backend
              : AgentBackendId.opencode;
          if (source is BridgeSessionClient) {
            source.beginRefresh(preservePages: true);
          }
          final known = state.lanes.values
              .where((lane) => lane.backend == id)
              .toList();
          final directories = source is BridgeSessionClient
              ? {''}
              : known.map((lane) => lane.directory).toSet();
          if (directories.isEmpty) directories.add('');
          for (final directory in directories) {
            final permissions = await source.pendingPermissions(
              directory: directory,
            );
            final questions = await source.pendingQuestions(
              directory: directory,
            );
            if (!_current(generation)) return;
            void sync(
              String type,
              List<PendingRequest> requests,
              Map<String, String> old,
            ) {
              final pending = {
                for (final request in requests)
                  request.id: <String, dynamic>{
                    'id': request.id,
                    'sessionID': request.sessionId,
                    ...request.data,
                  },
              };
              for (final event in buffer.toList()) {
                if (!event.type.startsWith('$type.')) continue;
                if (event.sessionID != null &&
                    backendForSession(event.sessionID!) != id) {
                  continue;
                }
                final requestId =
                    jsonString(event.properties['requestID']) ??
                    jsonString(event.properties['id']);
                if (event.type == '$type.asked' && requestId != null) {
                  pending[requestId] = event.properties;
                } else {
                  pending.remove(requestId);
                }
              }
              for (final entry in old.entries.toList()) {
                if (backendForSession(entry.value) == id &&
                    (source is BridgeSessionClient ||
                        state.lanes[entry.value]?.directory == directory) &&
                    !pending.containsKey(entry.key)) {
                  publish(
                    OpencodeEvent(
                      type: '$type.replied',
                      properties: {
                        'sessionID': entry.value,
                        'requestID': entry.key,
                      },
                    ),
                  );
                }
              }
              for (final request in pending.values) {
                if (!old.containsKey(request['id'])) {
                  publish(
                    OpencodeEvent(
                      type: '$type.asked',
                      directory: directory,
                      properties: request,
                    ),
                  );
                }
              }
            }

            sync('permission', permissions, state.permissions);
            sync('question', questions, state.questions);
          }
          if (source is BridgeSessionClient) {
            final selected = ref.read(selectedSessionProvider);
            for (final lane in known.where(
              (lane) =>
                  lane.isRunning ||
                  lane.isWaiting ||
                  selected?.sessionId == lane.id,
            )) {
              final session = await source.refreshSession(lane.id);
              if (!_current(generation)) return;
              if (buffer.any(
                (event) =>
                    event.sessionID == lane.id &&
                    event.type.startsWith('session.'),
              )) {
                continue;
              }
              publish(
                OpencodeEvent(
                  type: 'session.updated',
                  properties: {
                    'info': source.normalizeSession(session).toJson(),
                  },
                ),
              );
              publish(
                OpencodeEvent(
                  type: 'session.status',
                  properties: {
                    'sessionID': lane.id,
                    'status': {
                      'type': session.status.name,
                      'state': session.state?.name,
                    },
                  },
                ),
              );
            }
          } else {
            for (final directory in directories) {
              final statuses = await source.sessionStatus(directory: directory);
              for (final lane in known.where(
                (lane) => lane.directory == directory,
              )) {
                if (buffer.any(
                  (event) =>
                      event.sessionID == lane.id &&
                      event.type.startsWith('session.'),
                )) {
                  continue;
                }
                publish(
                  OpencodeEvent(
                    type: 'session.status',
                    directory: directory,
                    properties: {
                      'sessionID': lane.id,
                      'status': {'type': statuses[lane.id]?.type ?? 'idle'},
                    },
                  ),
                );
              }
            }
          }
          if (_current(generation) && _backendEpochs[backend] == epoch) {
            _events.add(
              OpencodeEvent(
                type: 'backend.synchronized',
                properties: {'backend': id.name},
              ),
            );
          }
        }),
      );
    } catch (_) {
      // Retain data; active chat also polls these small endpoints independently.
    } finally {
      await subscription.cancel();
    }
  }

  bool _currentNative(int generation) =>
      ref.mounted && generation == _nativeGeneration;

  Future<void> _openSse(OpencodeClient opencode, int generation) async {
    final previous = _sse;
    final subscription = _subscription;
    _sse = null;
    _subscription = null;
    final epoch = ++_sseEpoch;
    await measureConnectionStep(
      ref.read(connectionDiagnosticsProvider),
      'sse.close',
      () async {
        // Abort the stream before awaiting subscription cancellation; a paused
        // listener may otherwise wait for the producer to finish indefinitely.
        try {
          await Future.wait([
            if (previous != null) previous.close(),
            if (subscription != null) subscription.cancel(),
          ]).timeout(const Duration(seconds: 3));
        } on TimeoutException {
          // The old stream is already detached; never let it block the new one.
        }
      },
    );
    // A later attempt owns the stream when this one was abandoned as too slow.
    if (!_currentNative(generation) || epoch != _sseEpoch) return;
    var recovering = previous != null;
    final sse = ref.read(sseClientFactoryProvider)(opencode.baseUrl)
      ..headers.addAll(opencode.requestHeaders);
    sse.endpoint = opencode.eventPath;
    sse.onTransportFailure = () {
      if (!_currentNative(generation) || !identical(_sse, sse)) return;
      _sseRecovery?.failed();
    };
    _sse = sse;
    _subscription = sse.events.listen(
      (event) {
        if (!_currentNative(generation) || !identical(_sse, sse)) return;
        if (event.type != 'reconnecting') _sseRecovery?.heard();
        switch (event.type) {
          case 'reconnecting':
            recovering = true;
            _staleMonitor?.stop();
            _sseRecovery?.failed();
          case 'reconnected':
          case 'server.connected':
            _sseRecovery?.connected();
            _backendConnection('opencode', true);
            // The first server.connected is also the snapshot/SSE boundary.
            // Recovery updates only this backend's subscribers and stays silent.
            final hadGap = recovering;
            recovering = false;
            // Also close the gap between the snapshot and SSE subscription.
            if (hadGap) {
              unawaited(_recoverEventGap('opencode', _generation));
            } else if (_refreshing != null) {
              _refreshAgain = true;
            } else {
              unawaited(refresh(silent: true));
            }
          default:
            if (recovering) {
              recovering = false;
              _sseRecovery?.connected();
              _backendConnection('opencode', true);
              unawaited(_recoverEventGap('opencode', _generation));
            }
            _events.add(event);
            _onEvent(event);
        }
      },
      onError: (Object _) => sse.onTransportFailure?.call(),
      onDone: () => sse.onTransportFailure?.call(),
    );
  }

  StaleLaneMonitor _createStaleMonitor() {
    final ephemeral = ref.read(ephemeralSessionRegistryProvider(serverId));
    AppSettings? settings() =>
        ref.read(settingsControllerProvider).asData?.value;
    return StaleLaneMonitor(
      lanes: () => state.lanes.values.toList(),
      enabled: () => _canAutoStopStaleLanes,
      thresholdMinutes: () => settings()?.staleLaneThresholdMinutes ?? 60,
      isExcluded: (lane) =>
          lane.liveKind == 'headless' ||
          !capabilitiesFor(_client, lane.id).interrupt ||
          state.childSessionIds.contains(lane.id) ||
          lane.archivedAt != null ||
          ephemeral.isEphemeral(lane.id, title: lane.title),
      onStale: _autoStopStaleLane,
      now: ref.read(staleLaneClockProvider),
      timerFactory: ref.read(staleLaneTimerFactoryProvider),
    );
  }

  Future<void> _autoStopStaleLane(Lane lane, int thresholdMinutes) async {
    final client = _client;
    final generation = _generation;
    if (client == null || !_canAutoStopStaleLanes) return;
    try {
      await client.abort(lane.id, directory: lane.directory);
    } catch (_) {
      return;
    }
    if (!_current(generation) || !identical(_client, client)) return;
    final runId = (lane.busySince ?? lane.lastActivityAt ?? lane.updatedAt)
        .microsecondsSinceEpoch
        .toString();
    final event = OpencodeEvent(
      type: 'session.stale',
      directory: lane.directory,
      properties: {
        'sessionID': lane.id,
        'thresholdMinutes': thresholdMinutes,
        'runID': runId,
      },
      receivedAt: ref.read(staleLaneClockProvider)(),
    );
    _onEvent(event);
    _events.add(event);
  }

  bool get _canAutoStopStaleLanes =>
      _client != null &&
      state.hasSnapshot &&
      !state.isLoading &&
      !state.reconnecting &&
      state.error == null &&
      (ref.read(settingsControllerProvider).asData?.value.autoStopStaleLanes ??
          false);

  void _onEvent(OpencodeEvent event) {
    event = _protectHandoffArchive(event);
    _buffer?.add(event);
    final before = state;
    final next = apply(state, event);
    final changedId = event.sessionID;
    final previous = before.lanes[changedId];
    final updatedLane = next.lanes[changedId];
    if (_completionBlocked.isNotEmpty &&
        previous != null &&
        (previous.status != updatedLane?.status ||
            previous.archivedAt != updatedLane?.archivedAt ||
            previous.sessionState != updatedLane?.sessionState)) {
      final ready = _completionBlocked.keys
          .where(
            (id) =>
                id == previous.id ||
                belongsToSession(id, previous.id, before.sessionParents),
          )
          .toList();
      for (final id in ready) {
        _completionBlocked.remove(id);
        _completionChecks.remove(id);
      }
    }
    state = next;
    final updated = state.lanes[event.sessionID];
    final client = _client;
    if ((event.type == 'session.created' || event.type == 'session.updated') &&
        updated != null &&
        before.lanes[updated.id]?.directory != updated.directory &&
        client is MultiAgentClient &&
        client.bridge.displaySessionTree) {
      _treeRefresh?.cancel();
      _treeRefresh = Timer(const Duration(milliseconds: 250), () {
        if (ref.mounted && identical(_client, client)) {
          unawaited(refresh(silent: true));
        }
      });
    }
    if (updated != null &&
        (before.lanes[updated.id]?.lastAssistantResponse !=
                updated.lastAssistantResponse ||
            before.lanes[updated.id]?.createdAt != updated.createdAt)) {
      _cacheResponse(updated);
    }
    if (updated?.backend == AgentBackendId.opencode &&
        (event.type == 'session.idle' ||
            event.type == 'session.status' &&
                jsonObject(event.properties['status'])['type'] == 'idle' &&
                jsonObject(event.properties['status'])['state'] != 'stopped')) {
      unawaited(_readFinalResponse(updated!));
    }
    if (updated != null &&
        (event.type == 'session.created' || event.type == 'session.updated') &&
        before.lanes[updated.id]?.directory != updated.directory &&
        before.normalizeDirectory(updated.directory) == updated.directory &&
        !before.worktreeRoots.containsKey(updated.directory)) {
      unawaited(_resolveLiveProjectDirectory(updated.directory));
    }
    if (updated?.backend == AgentBackendId.opencode &&
        updated?.liveKind != 'headless' &&
        (event.type == 'session.idle' ||
            event.type == 'session.status' &&
                jsonObject(event.properties['status'])['type'] == 'idle')) {
      state = state.copyWith(
        lanes: {
          ...state.lanes,
          updated!.id: updated.copyWith(sessionState: AgentSessionState.idle),
        },
      );
    }
    final completed = before.lanes[event.sessionID];
    if (completed != null &&
        completed.backend == AgentBackendId.opencode &&
        completed.archivedAt != null &&
        (completed.archivedBy == 'auto' ||
            ref.read(sessionPreferencesProvider).asData?.value.flags((
                  serverId: serverId,
                  sessionId: completed.key,
                )).autoArchived ==
                true) &&
        ((event.type == 'message.updated' &&
                jsonObject(event.properties['info'])['role'] == 'user') ||
            (event.type == 'session.status' &&
                jsonObject(event.properties['status'])['type'] == 'busy'))) {
      unawaited(_resumeCompletedSession(completed));
    }
    if (event.type == 'message.updated' &&
        event.sessionID != null &&
        backendForSession(event.sessionID!) != AgentBackendId.opencode) {
      final info = jsonObject(event.properties['info']);
      if (info['role'] == 'user') {
        final at =
            jsonTime(jsonObject(info['time'])['created']) ??
            event.receivedAt ??
            ref.read(staleLaneClockProvider)();
        unawaited(
          ref
              .read(sessionPreferencesProvider.notifier)
              .recordInteraction((
                serverId: serverId,
                sessionId: event.sessionID!,
              ), at)
              .catchError((Object _) {}),
        );
      }
    }
    final snapshot = _refreshing;
    final sessionId = event.sessionID;
    if (snapshot != null &&
        sessionId != null &&
        updated == null &&
        backendForSession(sessionId) != AgentBackendId.opencode &&
        (event.type == 'permission.asked' || event.type == 'question.asked')) {
      // Bridge SSE may deliver a request before the first list supplies its
      // lane and directory. Keep reducing events, but wait to publish the
      // transition so permission actions are routed through the right CLI.
      final generation = _generation;
      final requestId = jsonString(event.properties['id']);
      unawaited(
        snapshot.then((_) {
          if (!_current(generation) || !state.lanes.containsKey(sessionId)) {
            return;
          }
          final requests = event.type == 'permission.asked'
              ? state.permissions
              : state.questions;
          if (requests[requestId] == sessionId) {
            _transitions.add(
              LaneTransition(event: event, before: before, after: state),
            );
          }
        }),
      );
    } else {
      _transitions.add(
        LaneTransition(event: event, before: before, after: state),
      );
    }
    ref.read(handoffControllerProvider(serverId).notifier).onEvent(event);
  }

  Future<void> _resolveLiveProjectDirectory(String directory) async {
    final client = _client;
    final generation = _generation;
    if (client == null || directory.isEmpty) return;
    final roots = await resolveProjectDirectories(
      client,
      [directory],
      store: ref.read(secureStoreProvider),
      serverId: serverId,
      knownProjects: state.projects,
    );
    if (!_current(generation) || roots.isEmpty) return;
    if (state.isLoading) _refreshAgain = true;
    state = state.copyWith(
      projects: mergeProjectDirectories([...state.projects, ...roots]),
    );
  }

  static const maxAutoRestoreAttempts = 3;
  static const autoRestoreBackoff = Duration(seconds: 30);
  static const _archiveOwnUpdate = Duration(seconds: 5);

  /// An OpenCode session the app archived on its own (never a manual archive,
  /// which clears the flag) that is active again: busy, a server update newer
  /// than the one recorded at archive time, or a working unarchived descendant.
  bool _shouldAutoRestore(Lane lane) {
    if (lane.backend != AgentBackendId.opencode || lane.archivedAt == null) {
      return false;
    }
    final flags = ref.read(sessionPreferencesProvider).asData?.value.flags((
      serverId: serverId,
      sessionId: lane.key,
    ));
    if (flags == null ||
        !flags.autoArchived ||
        flags.archived ||
        flags.autoRestoreAttempts >= maxAutoRestoreAttempts) {
      return false;
    }
    final at = ref.read(staleLaneClockProvider)();
    if (flags.autoRestoreAt != null &&
        at.difference(flags.autoRestoreAt!) < autoRestoreBackoff) {
      return false;
    }
    final mark = flags.autoArchiveMark;
    return lane.isRunning ||
        lane.status == LaneStatus.busy ||
        (mark != null && lane.updatedAt.isAfter(mark.add(_archiveOwnUpdate))) ||
        state.lanes.values.any(
          (child) =>
              child.archivedAt == null &&
              (child.isRunning || child.isWaiting) &&
              belongsToSession(lane.id, child.id, state.sessionParents),
        );
  }

  Future<void> _resumeCompletedSession(Lane lane) async {
    if (!_resumingCompleted.add(lane.id)) return;
    final generation = _generation;
    final selected = sessionClient(_client, lane.id);
    final preferences = ref.read(sessionPreferencesProvider.notifier);
    final key = (serverId: serverId, sessionId: lane.key);
    var failed = false;
    try {
      if (selected == null ||
          (ref
                      .read(sessionPreferencesProvider)
                      .asData
                      ?.value
                      .flags(key)
                      .autoRestoreAttempts ??
                  0) >=
              maxAutoRestoreAttempts) {
        return;
      }
      failed = true;
      final restored = await selected.updateSession(
        lane.id,
        directory: lane.directory,
        restore: true,
      );
      if (!_current(generation)) {
        failed = false;
        return;
      }
      // The server may still report the session archived; that is a failure.
      if (restored.archivedAt != null) return;
      failed = false;
      await preferences.setFlags(
        key,
        autoArchived: false,
        clearAutoRestore: true,
      );
      if (_current(generation)) _completionUpdate(restored, restore: true);
    } catch (_) {
      // A new snapshot/reconnect can observe and restore the resumed session.
    } finally {
      if (failed && ref.mounted) {
        final old = ref
            .read(sessionPreferencesProvider)
            .asData
            ?.value
            .flags(key);
        unawaited(
          preferences
              .setFlags(
                key,
                autoRestoreAttempts: (old?.autoRestoreAttempts ?? 0) + 1,
                autoRestoreAt: ref.read(staleLaneClockProvider)(),
              )
              .catchError((Object _) {}),
        );
      }
      _resumingCompleted.remove(lane.id);
    }
  }

  OpencodeEvent _protectHandoffArchive(OpencodeEvent event) {
    final archived = _handoffArchives[event.sessionID];
    if (archived == null ||
        !const {'session.created', 'session.updated'}.contains(event.type)) {
      return event;
    }
    final info = jsonObject(event.properties['info']);
    final time = jsonObject(info['time']);
    final updated = jsonTime(time['updated']);
    final boundary = archived.updatedAt ?? archived.archivedAt!;
    if (updated != null && updated.isAfter(boundary)) {
      // A later server update can be an explicit restore from another client.
      if (time.containsKey('archived') &&
          OpencodeSession.fromJson(info).archivedAt == null) {
        _handoffArchives.remove(archived.id);
      }
      return event;
    }
    return OpencodeEvent(
      type: event.type,
      directory: event.directory,
      receivedAt: event.receivedAt,
      properties: {
        ...event.properties,
        'info': {
          ...info,
          'time': {
            ...time,
            'archived': archived.archivedAt!.millisecondsSinceEpoch,
          },
        },
      },
    );
  }

  void handoffSourceArchived(OpencodeSession session) {
    if (!ref.mounted || session.archivedAt == null) return;
    _handoffArchives[session.id] = session;
    // Buffer the authoritative response too: a snapshot started before PATCH
    // must replay it after loading, just like a session.updated SSE event.
    _onEvent(
      OpencodeEvent(
        type: 'session.updated',
        directory: session.directory,
        properties: {'info': session.toJson()},
        receivedAt: DateTime.now().toUtc(),
      ),
    );
  }

  void handoffCompleted(LaneLink link) {
    _transitions.add(
      LaneTransition(
        event: OpencodeEvent(
          type: 'lane.handoff',
          directory: link.directory,
          properties: {
            'sessionID': link.newId,
            'oldID': link.oldId,
            'title': link.oldTitle,
          },
          receivedAt: DateTime.now().toUtc(),
        ),
        before: state,
        after: state,
      ),
    );
  }

  Future<void> scanAndRefresh() async {
    final client = _client;
    try {
      if (client is MultiAgentClient) {
        await client.bridge.scanSessions();
      } else if (client is BridgeSessionClient) {
        await client.bridge.scanSessions();
      }
      await refresh();
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          isLoading: false,
          error: 'Không quét được danh sách. Kéo xuống để thử lại.',
        );
      }
    }
  }

  void _scheduleBridgeListRecovery({bool fromPath = false}) {
    const backoff = [Duration(seconds: 5), Duration(seconds: 15)];
    if (_bridgeListRecoveryFromPath ||
        (!fromPath &&
            (_bridgeListRecovery != null ||
                _bridgeListTimedRetries >= backoff.length))) {
      return;
    }
    _bridgeListRecovery?.cancel();
    _bridgeListRecoveryFromPath = fromPath;
    final generation = _generation;
    _bridgeListRecovery = Timer(
      fromPath ? bridgeRecoveryDelay : backoff[_bridgeListTimedRetries],
      () async {
        await _refreshing;
        if (!_current(generation)) return;
        _bridgeListRecovery = null;
        _bridgeListRecoveryFromPath = false;
        if (_temporaryBridgeListErrors.isEmpty) return;
        if (!fromPath) _bridgeListTimedRetries++;
        unawaited(_refresh(silent: true, bridgeRecovery: true));
      },
    );
  }

  Future<void> refresh({bool silent = false}) => _refresh(silent: silent);

  Future<void> _refresh({
    bool silent = false,
    bool bridgeRecovery = false,
    bool preserveNativeHistory = false,
  }) {
    final client = _client;
    if (client == null) return Future.value();
    if (_refreshing case final current?) return current;
    if (silent && state.isLoading) return Future.value();
    _completionChecks.clear();
    final generation = _generation;
    final buffer = <OpencodeEvent>[];
    final synchronizedBackends = <AgentBackendId>{};
    final backendEpochs = Map.of(_backendEpochs);
    _buffer = buffer;
    state = state.copyWith(isLoading: !silent);
    final operation =
        measureConnectionStep(
              ref.read(connectionDiagnosticsProvider),
              'sessions',
              () => _loadSnapshot(
                client,
                generation: generation,
                bridgeRecovery: bridgeRecovery,
                preserveNativeHistory:
                    preserveNativeHistory ||
                    (bridgeRecovery && state.hasSnapshot),
                preservePages: silent,
                onBackendSynced: synchronizedBackends.add,
              ),
            )
            .then((snapshot) {
              if (!_current(generation)) return;
              for (final event in buffer) {
                snapshot = apply(snapshot, event);
              }
              final beforeSnapshot = state;
              final requiresNativeSnapshot =
                  client is MultiAgentClient && client.opencode != null;
              state = snapshot.copyWith(
                hasSnapshot:
                    beforeSnapshot.hasSnapshot ||
                    (requiresNativeSnapshot
                        ? synchronizedBackends.contains(AgentBackendId.opencode)
                        : synchronizedBackends.isNotEmpty),
                reconnecting: state.reconnecting,
                error: _backendError,
                clearError: _backendError == null,
              );
              if (_hadSnapshot) {
                for (final event in reconnectSnapshotDiff(
                  beforeSnapshot,
                  state,
                )) {
                  _transitions.add(
                    LaneTransition(
                      event: event,
                      before: beforeSnapshot,
                      after: state,
                    ),
                  );
                  if (!bridgeRecovery) {
                    ref
                        .read(handoffControllerProvider(serverId).notifier)
                        .onEvent(event);
                  }
                }
              }
              _hadSnapshot |= state.hasSnapshot;
              for (final lane in state.lanes.values) {
                _cacheResponse(lane);
              }
              unawaited(_backfillResponses(client, _nativeGeneration));
              for (final backend in synchronizedBackends) {
                final source = backend == AgentBackendId.opencode
                    ? 'opencode'
                    : 'rc-bridge';
                if ((backendEpochs[source] ?? 0) !=
                    (_backendEpochs[source] ?? 0)) {
                  continue;
                }
                if (backend == AgentBackendId.opencode &&
                    !_backendErrors.containsKey('opencode')) {
                  _staleMonitor?.start();
                }
                _events.add(
                  OpencodeEvent(
                    type: 'backend.synchronized',
                    properties: {'backend': backend.name},
                  ),
                );
              }
              if (!bridgeRecovery) {
                unawaited(
                  ref
                      .read(handoffControllerProvider(serverId).notifier)
                      .recoverPending(),
                );
              }
            })
            .catchError((Object error) {
              if (_current(generation)) {
                state = state.copyWith(
                  isLoading: false,
                  error: error is RcBridgeException
                      ? 'rc-bridge: ${error.message}'
                      : error is TimeoutException && client is MultiAgentClient
                      ? 'rc-bridge hoặc opencode tải danh sách quá thời gian chờ. Kéo xuống để thử lại.'
                      : 'Không tải được danh sách lane. Kéo xuống để thử lại.',
                );
              }
            })
            .whenComplete(() {
              if (!_current(generation)) return;
              _buffer = null;
              _refreshing = null;
              if (_temporaryBridgeListErrors.isEmpty) {
                _bridgeListTimedRetries = 0;
              } else {
                _scheduleBridgeListRecovery();
              }
              if (state.hasSnapshot && state.error == null) {
                _idleArchiver?.start();
              }
              if (_refreshAgain) {
                _refreshAgain = false;
                unawaited(
                  bridgeRecovery
                      ? _refresh(silent: true, bridgeRecovery: true)
                      : refresh(silent: true),
                );
              }
            });
    _refreshing = operation;
    return operation;
  }

  String _historyVersion(OpencodeSession session) =>
      session.updatedAt?.microsecondsSinceEpoch.toString() ?? 'unknown';

  // At most eight 20-message windows per snapshot. A revision is marked as
  // inspected only after a successful read; failures queue behind fresh ones.
  Future<void> _backfillResponses(
    OpencodeClient client,
    int nativeGeneration,
  ) async {
    if (identical(_backfilling, client)) return;
    _backfilling = client;
    final pending = [..._historyCandidates]
      ..sort(
        (a, b) =>
            (_failedHistory.contains(a.id) ? 1 : 0) -
            (_failedHistory.contains(b.id) ? 1 : 0),
      );
    try {
      for (final session in pending.take(8)) {
        if (!_currentNative(nativeGeneration)) return;
        try {
          final page = await client.messagePage(
            session.id,
            directory: session.directory,
            limit: 20,
          );
          if (!_currentNative(nativeGeneration)) return;
          final response = latestResponseFromHistory(
            page.messages,
            requireOutcome: client.protocol == OpencodeProtocol.v2,
          );
          _failedHistory.remove(session.id);
          final lane = state.lanes[session.id];
          if (lane != null && response != null) {
            state = state.copyWith(
              lanes: {
                ...state.lanes,
                lane.id: lane.copyWith(
                  lastAssistantResponse:
                      lane.lastAssistantResponse?.advance(response) ?? response,
                ),
              },
            );
          }
          await ref
              .read(assistantResponseStoreProvider)
              .record(
                serverId,
                session.id,
                createdAt: session.createdAt,
                response: response,
                inspectedVersion: _historyVersion(session),
              );
        } catch (_) {
          // Keep the stable fallback and retry on a later snapshot.
          _failedHistory.add(session.id);
        }
      }
    } finally {
      if (identical(_backfilling, client)) _backfilling = null;
    }
  }

  Future<LaneState> _loadSnapshot(
    OpencodeClient client, {
    required int generation,
    required bool bridgeRecovery,
    required bool preserveNativeHistory,
    bool preservePages = false,
    void Function(AgentBackendId)? onBackendSynced,
  }) async {
    if (client is MultiAgentClient) {
      client.beginRefresh(preservePages: preservePages);
    }
    if (client is BridgeSessionClient) {
      client.beginRefresh(preservePages: preservePages);
    }
    final projects = <OpencodeProject>[];
    final sessionMap = <String, OpencodeSession>{};
    final statuses = <String, OpencodeSessionStatus>{};
    final permissions = <PendingRequest>[];
    final questions = <PendingRequest>[];
    final retainedBackends = <AgentBackendId>{};
    void retainBackend(AgentBackendId id) {
      retainedBackends.add(id);
      for (final lane in state.lanes.values.where(
        (lane) => lane.backend == id,
      )) {
        sessionMap[lane.id] = OpencodeSession(
          id: lane.id,
          title: lane.title,
          directory: lane.directory,
          projectId: lane.projectId,
          projectRoot: lane.projectRoot,
          backend: lane.backend,
          parentSessionId: lane.parentSessionId,
          treeParentId: lane.treeParentId,
          treeParentVerified: lane.treeParentVerified,
          updatedAt: lane.updatedAt,
          archivedAt: lane.archivedAt,
        );
        statuses[lane.id] = OpencodeSessionStatus(
          type: lane.isRunning ? 'busy' : 'idle',
        );
      }
      projects.addAll(state.projects);
      permissions.addAll(
        state.permissions.entries
            .where((row) => backendForSession(row.value) == id)
            .map(
              (row) => PendingRequest(
                id: row.key,
                sessionId: row.value,
                data: state.permissionDetails[row.key] ?? const {},
              ),
            ),
      );
      questions.addAll(
        state.questions.entries
            .where((row) => backendForSession(row.value) == id)
            .map(
              (row) => PendingRequest(
                id: row.key,
                sessionId: row.value,
                data: state.questionDetails[row.key] ?? const {},
              ),
            ),
      );
    }

    final sources = client is MultiAgentClient
        ? [
            if (client.opencode != null) client.opencode!,
            ...client.backends.values,
          ]
        : [client];
    final bridge = ref.read(bridgeBackendsProvider(serverId));
    if (client is! MultiAgentClient &&
        client is! BridgeSessionClient &&
        (bridge.isLoading || bridge.hasError)) {
      final enabled = ref
          .read(connectionManagerProvider)[serverId]
          ?.enabledBackends;
      for (final backend
          in state.lanes.values.map((lane) => lane.backend).toSet()) {
        if (backend != AgentBackendId.opencode &&
            enabled?.contains(backend) == true) {
          retainBackend(backend);
        }
      }
    }
    await Future.wait(
      sources.map((source) async {
        final id = source is BridgeSessionClient
            ? source.backend
            : AgentBackendId.opencode;
        final backend = source is BridgeSessionClient
            ? 'rc-bridge'
            : 'opencode';
        try {
          final sourceProjects = source is BridgeSessionClient
              ? <OpencodeProject>[]
              : await source.projects();
          if (source is! BridgeSessionClient &&
              source.protocol == OpencodeProtocol.v1) {
            final snapshot = await loadOpencodeSnapshot(source, sourceProjects);
            if (!_current(generation)) return;
            projects.addAll(sourceProjects);
            sessionMap.addAll({
              for (final row in snapshot.sessions) row.id: row,
            });
            statuses.addAll(snapshot.statuses);
            permissions.addAll(snapshot.permissions);
            questions.addAll(snapshot.questions);
            _snapshotErrors.remove(AgentBackendId.opencode);
            onBackendSynced?.call(AgentBackendId.opencode);
            return;
          }
          final lists = await Future.wait([source.sessions('')]);
          final sourceSessions = {
            for (final row in lists.expand((rows) => rows)) row.id: row,
          };
          final sourceStatuses = <String, OpencodeSessionStatus>{};
          final sourcePermissions = <PendingRequest>[];
          final sourceQuestions = <PendingRequest>[];
          await Future.wait([
            source.sessionStatus(directory: '').then(sourceStatuses.addAll),
            source
                .pendingPermissions(directory: '')
                .then(sourcePermissions.addAll),
            source.pendingQuestions(directory: '').then(sourceQuestions.addAll),
          ]);
          if (!_current(generation)) return;
          statuses.addAll(sourceStatuses);
          permissions.addAll(sourcePermissions);
          questions.addAll(sourceQuestions);
          sessionMap.addAll(sourceSessions);
          projects.addAll(sourceProjects);
          if (source is BridgeSessionClient) {
            projects.addAll(
              {
                for (final row in sourceSessions.values)
                  row.projectId: OpencodeProject(
                    id: row.projectId,
                    worktree: row.directory,
                  ),
              }.values,
            );
          }
          _snapshotErrors.remove(id);
          _temporaryBridgeListErrors.remove(id);
          onBackendSynced?.call(id);
        } catch (error) {
          if (!_current(generation)) return;
          if (source is BridgeSessionClient) {
            if (isTemporaryBridgeFailure(error)) {
              _temporaryBridgeListErrors.add(id);
            } else {
              _temporaryBridgeListErrors.remove(id);
            }
          }
          // A backend outage must not block a healthy backend's snapshot/SSE.
          if (sources.length == 1 && source is! BridgeSessionClient) rethrow;
          _snapshotErrors[id] = error is RcBridgeException
              ? 'rc-bridge: ${error.message}'
              : '$backend (${id.label}): không tải được danh sách. Hãy thử lại.';
          retainBackend(id);
        }
      }),
    );
    if (client is MultiAgentClient && client.opencode != null) {
      await client.applyProcessSnapshot(sessionMap, statuses);
    }
    final protectedIds = {
      for (final entry in statuses.entries)
        if (entry.value.isBusy) entry.key,
      for (final request in [...permissions, ...questions]) request.sessionId,
    };
    final counts = <(AgentBackendId, String?), int>{};
    final recent = sessionMap.values.toList()
      ..sort((a, b) {
        final order = (b.updatedAt ?? b.createdAt ?? DateTime(1970)).compareTo(
          a.updatedAt ?? a.createdAt ?? DateTime(1970),
        );
        return order != 0 ? order : b.id.compareTo(a.id);
      });
    var displayParents = state.displayParents;
    var sessionTreeStale = state.sessionTreeStale;
    if (!bridgeRecovery &&
        client is MultiAgentClient &&
        client.bridge.displaySessionTree) {
      final rows = <String, Map<String, dynamic>>{};
      final versions = <String>[];
      for (final session in recent.take(1024)) {
        final key = relationId(session.backend.name, session.id);
        final explicit =
            session.parentSessionId != null ||
            session.parentId != null ||
            session is AccountSession && session.source.parentSessionId != null;
        rows[key] = {
          ...relationRef(key),
          'directory': session.directory,
          'title': session.title,
          'explicitParent': explicit,
        };
        versions.add(
          '$key|${session.updatedAt?.millisecondsSinceEpoch}|$explicit',
        );
      }
      versions.sort();
      try {
        final edges = await client.bridge.syncSessionTree(
          rows,
          versions.join('\n'),
        );
        displayParents = {
          for (final row in edges)
            _displayReference(row['child']): _displayReference(row['parent']),
        };
        sessionTreeStale = false;
      } catch (_) {
        // The client has logged it; keep the last edges and say they are old.
        sessionTreeStale = true;
      }
    }
    final byRelation = {
      for (final session in recent)
        relationId(session.backend.name, session.id): session,
    };
    final parentRelations = <String>{...displayParents.values};
    for (final session in recent) {
      final wire = session is AccountSession ? session.toJson() : null;
      final parent =
          jsonString(wire?['treeParentId']) ??
          session.treeParentId ??
          jsonString(wire?['parentSessionId']) ??
          session.parentSessionId ??
          session.parentId;
      if (parent != null) {
        parentRelations.add(parentRelationId(session.backend, parent));
      }
    }
    final parentIds = {
      for (final key in parentRelations)
        if (byRelation[key] case final session?) session.id,
    };
    final sessions = [
      for (final session in recent)
        // Subagent rows are hidden and must not use up the account's window.
        if (session.parentId != null ||
            counts.update(
                  (
                    session.backend,
                    // Rows retained after a failed refresh carry no source.
                    session is AccountSession
                        ? session.source.account
                        : state.lanes[session.id]?.accountId,
                  ),
                  (count) => count + 1,
                  ifAbsent: () => 1,
                ) <=
                50 ||
            protectedIds.contains(session.id) ||
            parentIds.contains(session.id) ||
            (session is AccountSession &&
                const {
                  AgentSessionState.running,
                  AgentSessionState.waiting,
                }.contains(session.source.state)))
          session,
    ];
    final responseStore = ref.read(assistantResponseStoreProvider);
    final responseCache = await responseStore.load(serverId);
    // History is read after the snapshot is shown; see _backfillResponses.
    _historyCandidates = [
      for (final session in sessions)
        if (!preserveNativeHistory &&
            session.backend == AgentBackendId.opencode &&
            session.parentId == null &&
            session.lastAssistantResponse == null &&
            statuses[session.id]?.isBusy != true &&
            responseCache[session.id]?.inspectedVersion !=
                _historyVersion(session))
          session,
    ];
    projects.addAll(
      state.projects.where((project) => project.id.startsWith('project-root:')),
    );
    projects.addAll(
      await resolveProjectDirectories(
        client,
        [
          ...projects.map((project) => project.worktree),
          ...sessions.map((session) => session.directory),
        ],
        store: ref.read(secureStoreProvider),
        serverId: serverId,
        knownProjects: projects,
      ),
    );
    final activityAt = <String, DateTime>{
      if (preserveNativeHistory)
        for (final session in sessions)
          if (session.backend == AgentBackendId.opencode)
            if (state.lanes[session.id]?.lastActivityAt case final DateTime at)
              session.id: at,
    };
    await Future.wait(
      sessions
          .where(
            (session) =>
                (!preserveNativeHistory ||
                    session.backend != AgentBackendId.opencode ||
                    !state.lanes.containsKey(session.id)) &&
                session is! AccountSession &&
                statuses[session.id]?.isBusy == true,
          )
          .map((session) async {
            try {
              final directory = session.directory.isEmpty
                  ? projectForSession(projects, session).worktree
                  : session.directory;
              final page = await client.messagePage(
                session.id,
                directory: directory,
                limit: 1,
              );
              DateTime? latest;
              void include(DateTime? value) {
                if (value != null &&
                    (latest == null || value.isAfter(latest!))) {
                  latest = value;
                }
              }

              for (final message in page.messages) {
                include(message.info.createdAt);
                include(message.info.completedAt);
                for (final part in message.parts) {
                  final time = jsonObject(part.data['time']);
                  include(jsonTime(time['created']));
                  include(jsonTime(time['updated']));
                  include(jsonTime(time['start']));
                  include(jsonTime(time['end']));
                  include(jsonTime(time['completed']));
                  final toolTime = jsonObject(part.toolState['time']);
                  include(jsonTime(toolTime['start']));
                  include(jsonTime(toolTime['end']));
                }
              }
              if (latest != null) activityAt[session.id] = latest!;
            } catch (_) {
              // Preserve known activity; a session title timestamp is not activity.
            }
            // Allow a full observation window when history has no timestamp. A
            // session's updated time can reflect only a rename.
            if (session.parentId == null) {
              activityAt.putIfAbsent(
                session.id,
                () =>
                    state.lanes[session.id]?.lastActivityAt ??
                    ref.read(staleLaneClockProvider)(),
              );
            }
          }),
    );
    var snapshot = laneSnapshot(
      projects: mergeProjectDirectories(projects),
      sessions: sessions,
      statuses: statuses,
      permissions: permissions,
      questions: questions,
      previous: ref.mounted ? state : LaneState(),
      activityAt: activityAt,
      now: ref.read(staleLaneClockProvider)(),
    );
    snapshot = snapshot.copyWith(
      displayParents: displayParents,
      sessionTreeStale: sessionTreeStale,
      lanes: {
        for (final lane in snapshot.lanes.values)
          lane.id: lane.copyWith(
            createdAt: responseCache[lane.key]?.createdAt,
            lastAssistantResponse: responseCache[lane.key]?.response,
          ),
      },
    );
    // A new session may not appear in native storage until its first prompt
    // flushes. Keep the row while the durable outbox still owns that prompt.
    final sending = ref
        .read(outboxControllerProvider(serverId))
        .items
        .map((item) => item.sessionId)
        .toSet();
    snapshot = snapshot.copyWith(
      lanes: {
        for (final entry in state.lanes.entries)
          if (sending.contains(entry.key)) entry.key: entry.value,
        ...snapshot.lanes,
        for (final entry in state.lanes.entries)
          if (retainedBackends.contains(entry.value.backend))
            entry.key: entry.value,
      },
    );
    // Restore progress for running lanes and those whose final todo may have
    // changed while disconnected, without requesting every archived session.
    await Future.wait(
      snapshot.lanes.values
          .where(
            (lane) =>
                client.supportsTodos &&
                (lane.status == LaneStatus.busy || lane.todos.isNotEmpty),
          )
          .map((lane) async {
            try {
              final todos = await client.todos(
                lane.id,
                directory: lane.directory,
              );
              snapshot = apply(
                snapshot,
                OpencodeEvent(
                  type: 'todo.updated',
                  properties: {
                    'sessionID': lane.id,
                    'todos': todos.map((todo) => todo.toJson()).toList(),
                  },
                ),
              );
            } catch (_) {
              // A missing todo endpoint must not prevent the lane list from loading.
            }
          }),
    );
    final preferences = ref.read(sessionPreferencesProvider).asData?.value;
    return snapshot.copyWith(
      lanes: {
        for (final lane in snapshot.lanes.values)
          lane.id:
              lane.backend == AgentBackendId.opencode &&
                  lane.archivedAt != null &&
                  preferences?.flags((
                        serverId: serverId,
                        sessionId: lane.key,
                      )).autoArchived ==
                      true
              ? lane.copyWith(archivedBy: 'auto')
              : lane,
      },
    );
  }

  Future<OpencodeSession> createLane(
    String directory, {
    String? title,
    AgentBackendId backend = AgentBackendId.opencode,
    String? account,
  }) async {
    final client = _client;
    final generation = _generation;
    if (client == null) throw StateError('Server chưa sẵn sàng.');
    final roots = await resolveProjectDirectories(
      client,
      [directory],
      store: ref.read(secureStoreProvider),
      serverId: serverId,
      knownProjects: state.projects,
    );
    if (!_current(generation)) throw StateError('Kết nối đã thay đổi.');
    if (roots.isNotEmpty) {
      state = state.copyWith(
        projects: mergeProjectDirectories([...state.projects, ...roots]),
      );
    }
    directory = state.normalizeDirectory(directory);
    OpencodeSession session;
    try {
      final selected = client is MultiAgentClient
          ? client.forBackend(backend)
          : client;
      if (backend != AgentBackendId.opencode && client is! MultiAgentClient) {
        throw StateError('CLI chưa sẵn sàng.');
      }
      session = selected is BridgeSessionClient
          ? await selected.createForAccount(
              directory,
              title: title,
              account: account,
            )
          : await selected.createSession(directory, title: title);
      if (session is AccountSession && session.source.account != null) {
        unawaited(
          ref
              .read(recentClaudeAccountProvider.notifier)
              .remember(serverId, session.source.account!)
              .catchError((Object _) {}),
        );
      }
    } catch (error) {
      ref.read(opencodeDiagnosticsProvider)(
        OpencodeDiagnostic(
          event: 'session.create_failed',
          serverId: serverId,
          sessionId: '',
          directory: directory,
          endpoint: 'POST /session',
          failure: OpencodeRequestFailure.from(
            error,
            endpoint: 'POST /session',
          ),
        ),
      );
      rethrow;
    }
    if (_current(generation)) {
      ref.read(opencodeDiagnosticsProvider)(
        OpencodeDiagnostic(
          event: 'session.created',
          serverId: serverId,
          sessionId: session.id,
          directory: directory,
          endpoint: 'POST /session',
        ),
      );
      _onEvent(
        OpencodeEvent(
          type: 'session.created',
          directory: directory,
          properties: {'sessionID': session.id, 'info': session.toJson()},
          receivedAt: DateTime.now().toUtc(),
        ),
      );
    }
    return session;
  }

  Future<void> loadMoreClaude() async {
    final shared = _client;
    final generation = _generation;
    final selected = shared is MultiAgentClient
        ? shared.backends[AgentBackendId.claude]
        : shared is BridgeSessionClient
        ? shared
        : null;
    if (selected == null || !selected.hasMore || state.isLoading) return;
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      final page = await selected.loadMore();
      final roots = await resolveProjectDirectories(
        selected,
        page.map((row) => row.directory),
      );
      if (!_current(generation)) return;
      state = state.copyWith(
        projects: mergeProjectDirectories([...state.projects, ...roots]),
      );
      for (final row in page) {
        _onEvent(
          OpencodeEvent(
            type: 'session.updated',
            properties: {'info': row.toJson()},
            directory: row.directory,
          ),
        );
      }
      state = state.copyWith(isLoading: false);
    } catch (error) {
      if (_current(generation)) {
        state = state.copyWith(
          isLoading: false,
          error: error is RcBridgeException
              ? 'rc-bridge: ${error.message}'
              : 'Không tải thêm được session Claude. Hãy thử lại.',
        );
      }
    }
  }

  void updateBridgeSession(OpencodeSession session, {bool? archived}) {
    _onEvent(
      OpencodeEvent(
        type: 'session.updated',
        properties: {
          'info': {
            ...session.toJson(),
            if (archived != null)
              'time': {
                ...jsonObject(session.toJson()['time']),
                'archived': archived
                    ? session.archivedAt?.millisecondsSinceEpoch ?? 0
                    : 0,
              },
          },
        },
        directory: session.directory,
      ),
    );
  }

  Future<void> queueFirstMessage(
    OpencodeSession session,
    String text, {
    ChatModel? model,
    String? agent,
  }) async {
    await ref
        .read(outboxControllerProvider(serverId).notifier)
        .enqueue(
          sessionId: session.id,
          directory: session.directory,
          text: text,
          model: model,
          agent: agent,
        );
  }

  Future<void> renameLane(Lane lane, String title) =>
      _updateLane(lane, title: title);

  Future<void> archiveLane(Lane lane, {bool restore = false}) async {
    await ref
        .read(sessionPreferencesProvider.notifier)
        .setFlags(
          (serverId: serverId, sessionId: lane.key),
          autoArchived: false,
          completionHoldAt: restore ? ref.read(staleLaneClockProvider)() : null,
        );
    if (!ref.mounted) return;
    await runZoned(
      () => _updateLane(
        lane,
        archivedAt: restore ? null : DateTime.now().toUtc(),
        restore: restore,
      ),
      zoneValues: {manualSessionArchive: true},
    );
  }

  Future<void> _updateLane(
    Lane lane, {
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    final client = _client;
    final generation = _generation;
    if (client == null) throw StateError('Máy chưa sẵn sàng.');
    late final OpencodeSession session;
    try {
      session = await client.updateSession(
        lane.id,
        directory: lane.directory,
        title: title,
        archivedAt: archivedAt,
        restore: restore,
      );
    } on BridgeArchiveException catch (error) {
      if (_current(generation)) updateBridgeSession(error.session);
      rethrow;
    }
    if (!_current(generation)) return;
    if (restore) _handoffArchives.remove(lane.id);
    _onEvent(
      OpencodeEvent(
        type: 'session.updated',
        directory: lane.directory,
        properties: {
          'info': {
            ...session.toJson(),
            'id': lane.id,
            'directory': lane.directory,
            'projectID': lane.projectId,
            if (lane.backend == AgentBackendId.opencode &&
                (archivedAt != null || restore))
              'archivedBy': restore ? null : 'manual',
            if (title != null) 'title': title.trim(),
            'time': {
              'updated':
                  (session.updatedAt ?? lane.updatedAt).millisecondsSinceEpoch,
              if (archivedAt != null || restore)
                'archived': archivedAt?.millisecondsSinceEpoch ?? 0,
              if (archivedAt == null && !restore && session.archivedAt != null)
                'archived': session.archivedAt!.millisecondsSinceEpoch,
            },
          },
        },
        receivedAt: DateTime.now().toUtc(),
      ),
    );
  }

  Future<void> deleteLane(Lane lane) async {
    final client = _client;
    final generation = _generation;
    if (client == null) throw StateError('Máy chưa sẵn sàng.');
    await client.deleteSession(lane.id, directory: lane.directory);
    if (_current(generation)) {
      _onEvent(
        OpencodeEvent(
          type: 'session.deleted',
          directory: lane.directory,
          properties: {
            'info': {'id': lane.id},
          },
        ),
      );
    }
  }

  Future<void> abortLane(Lane lane) async {
    if (lane.liveKind == 'headless') return;
    final client = _client;
    final generation = _generation;
    if (client == null) throw StateError('Máy chưa sẵn sàng.');
    await client.abort(lane.id, directory: lane.directory);
    if (!_current(generation)) return;
  }
}

String _displayReference(Object? value) {
  final ref = jsonObject(value);
  final backend = AgentBackendId.parse(ref['backend']);
  final id = jsonString(ref['id']);
  if (backend == null || id == null || id.isEmpty) {
    throw const FormatException('Quan hệ phiên không hợp lệ.');
  }
  return relationId(backend.name, id);
}
