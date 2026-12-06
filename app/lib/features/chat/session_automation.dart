import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/storage/session_policy_store.dart';
import '../lanes/lane_state.dart';
import '../lanes/lanes_controller.dart';
import 'chat_state.dart';
import 'permission_automation_policy.dart';

export '../../core/storage/session_policy_store.dart';

SessionPolicyKey sessionPolicyKey(ChatKey key) {
  final backend = backendForSession(key.sessionId);
  final prefix = '${backend.name}:';
  return (
    serverId: key.serverId,
    backend: backend,
    sessionId: key.sessionId.startsWith(prefix)
        ? key.sessionId.substring(prefix.length)
        : key.sessionId,
  );
}

final automationForegroundProvider =
    NotifierProvider<AutomationForeground, bool>(AutomationForeground.new);

class AutomationForeground extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool value) => state = value;
}

typedef PendingAutoPermission = ({PermissionRequest request, String directory});

class SessionAutomationState {
  const SessionAutomationState({
    this.loaded = false,
    this.saving = false,
    this.policy = const SessionPermissionPolicy(),
    this.pending = const {},
    this.attempts = const {},
    this.resolved = const {},
    this.error,
  });
  final bool loaded;
  final bool saving;
  final SessionPermissionPolicy policy;
  final Map<String, PendingAutoPermission> pending;
  final Map<String, AutoPermissionAttempt> attempts;
  final Set<String> resolved;
  final String? error;

  bool hides(String id) =>
      !loaded ||
      resolved.contains(id) ||
      (saving &&
          pending.containsKey(id) &&
          shouldAutoApprove(policy, pending[id]!.request)) ||
      const {
        AutoPermissionStatus.reserved,
        AutoPermissionStatus.approved,
      }.contains(attempts[id]?.status);

  List<PermissionRequest> get visibleRequests => [
    for (final entry in pending.entries)
      if (!hides(entry.key)) entry.value.request,
  ];

  SessionAutomationState copyWith({
    bool? loaded,
    bool? saving,
    SessionPermissionPolicy? policy,
    Map<String, PendingAutoPermission>? pending,
    Map<String, AutoPermissionAttempt>? attempts,
    Set<String>? resolved,
    String? error,
    bool clearError = false,
  }) => SessionAutomationState(
    loaded: loaded ?? this.loaded,
    saving: saving ?? this.saving,
    policy: policy ?? this.policy,
    pending: Map.unmodifiable(pending ?? this.pending),
    attempts: Map.unmodifiable(attempts ?? this.attempts),
    resolved: Set.unmodifiable(resolved ?? this.resolved),
    error: clearError ? null : error ?? this.error,
  );
}

// Retained across route disposal and transport replacement. The durable attempt
// journal reserves each scoped ID before POST, including across process restarts.
final sessionAutomationProvider =
    NotifierProvider.family<
      SessionAutomationController,
      SessionAutomationState,
      ChatKey
    >(SessionAutomationController.new);

class SessionAutomationController extends Notifier<SessionAutomationState> {
  SessionAutomationController(this.key);
  final ChatKey key;
  late Future<void> _restoring;
  Future<void> _writes = Future.value();
  final _operations = <String, Future<void>>{};
  final _manual = <String>{};
  bool _disconnected = false;
  bool _awaitingSnapshot = false;
  bool _storageLoaded = false;
  bool _badgeRefreshQueued = false;

  @override
  SessionAutomationState build() {
    final client = ref.container.listen(laneClientProvider(key.serverId), (
      _,
      next,
    ) {
      setConnected(next != null);
      scheduleMicrotask(() {
        if (ref.mounted) _process();
      });
    });
    final foreground = ref.container.listen(automationForegroundProvider, (
      _,
      next,
    ) {
      if (next) {
        scheduleMicrotask(() {
          if (ref.mounted) _process();
        });
      }
    });
    ref.onDispose(() {
      client.close();
      foreground.close();
    });
    _restoring = _restore();
    return const SessionAutomationState();
  }

  Future<void> get restored => _restoring;
  SessionPermissionPolicy get currentPolicy =>
      ref.mounted ? state.policy : const SessionPermissionPolicy();

  Future<void> _restore() async {
    try {
      final saved = await ref
          .read(sessionPolicyStoreProvider)
          .read(sessionPolicyKey(key));
      if (!ref.mounted) return;
      _storageLoaded = true;
      state = state.copyWith(
        loaded: true,
        policy: saved.policy,
        attempts: saved.attempts,
      );
      _process();
      if (state.pending.keys.any(
        (id) => state.attempts[id]?.status == AutoPermissionStatus.approved,
      )) {
        _refreshBadges();
      }
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          loaded: true,
          error: 'Không đọc được chế độ tự duyệt. Hãy duyệt quyền bằng tay.',
        );
      }
    }
  }

  Future<void> setAutoAccess(bool value) => _setPolicy(autoAccess: value);
  Future<void> setAutoMerge(bool value) => _setPolicy(autoMerge: value);

  Future<void> _setPolicy({bool? autoAccess, bool? autoMerge}) async {
    await restored;
    if (!_storageLoaded && ref.mounted) await _restore();
    if (!_storageLoaded) return;
    if (!ref.mounted || state.saving) return;
    final before = state.policy;
    state = state.copyWith(
      saving: true,
      policy: SessionPermissionPolicy(
        autoAccess: autoAccess ?? before.autoAccess,
        autoMerge: autoMerge ?? before.autoMerge,
      ),
      clearError: true,
    );
    try {
      await _persist();
      if (!ref.mounted) return;
      state = state.copyWith(saving: false);
      _process();
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          saving: false,
          policy: before,
          error: 'Không lưu được chế độ tự duyệt. Hãy thử lại.',
        );
      }
    }
  }

  Future<void> _persist() {
    final store = ref.read(sessionPolicyStoreProvider);
    final record = SessionPolicyRecord(
      policy: state.policy,
      attempts: state.attempts,
    );
    final write = _writes.then(
      (_) => store.write(sessionPolicyKey(key), record),
    );
    _writes = write.catchError((Object _) {});
    return write;
  }

  void observe(
    PermissionRequest request,
    String directory, {
    bool fromSnapshot = false,
  }) {
    if (request.id.isEmpty ||
        request.sessionId != key.sessionId ||
        backendForSession(request.id) != backendForSession(key.sessionId)) {
      return;
    }
    if (state.resolved.contains(request.id)) {
      if (state.attempts.containsKey(request.id)) {
        if (!fromSnapshot &&
            state.attempts[request.id]?.status ==
                AutoPermissionStatus.approved) {
          _refreshBadges();
        }
        return;
      }
      if (fromSnapshot) return;
      // Some CLI adapters reuse an ID for a later manual interaction. Only
      // automatic attempts have a durable once-per-ID reservation.
      state = state.copyWith(resolved: {...state.resolved}..remove(request.id));
    }
    state = state.copyWith(
      pending: {
        ...state.pending,
        request.id: (request: request, directory: directory),
      },
    );
    if (!fromSnapshot &&
        state.attempts[request.id]?.status == AutoPermissionStatus.approved) {
      _refreshBadges();
    }
    _process();
  }

  void snapshot(
    List<PermissionRequest> requests,
    String directory, {
    bool synchronized = true,
  }) {
    final matching = requests
        .where((request) => request.sessionId == key.sessionId)
        .toList();
    final ids = matching.map((request) => request.id).toSet();
    state = state.copyWith(
      pending: {
        for (final entry in state.pending.entries)
          if (ids.contains(entry.key)) entry.key: entry.value,
      },
    );
    for (final request in matching) {
      observe(request, directory, fromSnapshot: true);
    }
    if (synchronized) completeSynchronization();
  }

  void resolve(String id) {
    _manual.remove(id);
    final pending = {...state.pending}..remove(id);
    state = state.copyWith(
      pending: pending,
      resolved: {...state.resolved, id},
      clearError:
          state.attempts[id]?.status == AutoPermissionStatus.failed &&
          !pending.keys.any(
            (id) => state.attempts[id]?.status == AutoPermissionStatus.failed,
          ),
    );
  }

  void _refreshBadges() {
    if (_badgeRefreshQueued) return;
    _badgeRefreshQueued = true;
    // Run after the lane reducer has consumed the event that exposed the badge.
    scheduleMicrotask(() async {
      try {
        if (ref.mounted) {
          await ref
              .read(lanesControllerProvider(key.serverId).notifier)
              .refresh();
        }
      } finally {
        _badgeRefreshQueued = false;
      }
    });
  }

  bool beginManual(String id) {
    if (state.hides(id) || _manual.contains(id)) return false;
    _manual.add(id);
    return true;
  }

  void manualFailed(String id) => _manual.remove(id);

  void setConnected(bool value) {
    _disconnected = !value;
    if (!value) _awaitingSnapshot = true;
    if (value) _process();
  }

  void completeSynchronization() {
    if (_disconnected) return;
    _awaitingSnapshot = false;
    _process();
  }

  OpencodeClient? get _client =>
      sessionClient(ref.read(laneClientProvider(key.serverId)), key.sessionId);

  bool get _canProcess => state.loaded && !state.saving && _readyForNetwork;

  bool get _readyForNetwork =>
      !_disconnected &&
      !_awaitingSnapshot &&
      ref.read(automationForegroundProvider) &&
      _client != null &&
      capabilitiesFor(
        ref.read(laneClientProvider(key.serverId)),
        key.sessionId,
      ).permissions;

  void _process() {
    if (!_canProcess) return;
    for (final pending in state.pending.values.toList()) {
      final request = pending.request;
      if (pending.directory.isEmpty ||
          _manual.contains(request.id) ||
          state.attempts.containsKey(request.id) ||
          state.resolved.contains(request.id) ||
          !shouldAutoApprove(state.policy, request)) {
        continue;
      }
      final completion = Completer<void>();
      _operations[request.id] = completion.future;
      state = state.copyWith(
        attempts: {
          ...state.attempts,
          request.id: AutoPermissionAttempt(
            status: AutoPermissionStatus.reserved,
            label: autoPermissionLabel(request),
            at: DateTime.now().toUtc(),
          ),
        },
      );
      unawaited(
        _approve(pending).whenComplete(() {
          completion.complete();
          _operations.remove(request.id);
          scheduleMicrotask(() {
            if (ref.mounted) _process();
          });
        }),
      );
    }
  }

  Future<void> settled(String id) async {
    await restored;
    await _writes;
    await _operations[id];
  }

  Future<void> _approve(PendingAutoPermission pending) async {
    final id = pending.request.id;
    var posted = false;
    try {
      await _persist();
      if (!ref.mounted) return;
      if (!_readyForNetwork ||
          !state.pending.containsKey(id) ||
          !shouldAutoApprove(state.policy, pending.request)) {
        state = state.copyWith(attempts: {...state.attempts}..remove(id));
        await _persist();
        return;
      }
      final client = _client!;
      posted = true;
      await client
          .replyPermission(
            id,
            PermissionReply.once,
            directory: pending.directory,
          )
          .timeout(client.timeout);
      if (!ref.mounted) return;
      state = state.copyWith(
        attempts: {
          ...state.attempts,
          id: state.attempts[id]!.withStatus(AutoPermissionStatus.approved),
        },
      );
      ref.read(sessionAutomationHubProvider).recordApproval((
        key: key,
        requestId: id,
        directory: pending.directory,
      ));
      await _persist();
      // Refresh badge counts even if the CLI delays its permission.replied SSE.
      if (ref.mounted) _refreshBadges();
    } catch (error) {
      if (!ref.mounted) return;
      final expired =
          (error is OpencodeHttpException && error.statusCode == 404) ||
          (error is RcBridgeException && error.status == 404);
      if (expired) {
        state = state.copyWith(
          attempts: {
            ...state.attempts,
            id: state.attempts[id]!.withStatus(AutoPermissionStatus.failed),
          },
        );
        resolve(id);
        try {
          await _persist();
        } catch (_) {
          /* The persisted reservation still prevents another automatic POST. */
        }
        if (ref.mounted) _refreshBadges();
        return;
      }
      // Keep a successful POST hidden if only the final journal write failed.
      final approved =
          state.attempts[id]?.status == AutoPermissionStatus.approved;
      if (!approved && state.attempts.containsKey(id)) {
        state = state.copyWith(
          attempts: {
            ...state.attempts,
            id: state.attempts[id]!.withStatus(AutoPermissionStatus.failed),
          },
          error: posted
              ? 'Không tự duyệt được yêu cầu. Hãy duyệt quyền bằng tay.'
              : 'Không lưu được lần tự duyệt. Hãy duyệt quyền bằng tay.',
        );
        try {
          await _persist();
        } catch (_) {
          /* Keep the manual card available. */
        }
      }
    }
  }
}

final sessionAutomationHubProvider = Provider((ref) {
  final hub = SessionAutomationHub(ref);
  ref.onDispose(hub.dispose);
  return hub;
});

typedef AutoPermissionResolution = ({
  ChatKey key,
  String requestId,
  String directory,
});

// Shares the existing lane SSE and snapshot, including lanes never opened in
// chat. Notification filtering starts this before the notification gateway.
class SessionAutomationHub {
  SessionAutomationHub(this.ref);
  final Ref ref;
  ProviderSubscription<Map<String, ServerConnection>>? _connections;
  final _lanes = <String, ProviderSubscription<LaneState>>{};
  final _events = <String, StreamSubscription<OpencodeEvent>>{};
  final _keys = <ChatKey>{};
  final _awaitingSnapshots = <String>{};
  final _snapshotLoads = <String>{};
  final _approvals = StreamController<AutoPermissionResolution>.broadcast(
    sync: true,
  );
  bool _disposed = false;

  Stream<AutoPermissionResolution> get approvals => _approvals.stream;
  void recordApproval(AutoPermissionResolution resolution) {
    if (!_disposed) _approvals.add(resolution);
  }

  void start() {
    _connections ??= ref.container.listen(connectionManagerProvider, (_, next) {
      for (final entry in next.entries) {
        if (entry.value.status == ConnectionStatus.ready ||
            entry.value.status == ConnectionStatus.reconnecting) {
          attachServer(entry.key);
        }
      }
    }, fireImmediately: true);
  }

  void attachServer(String serverId) {
    if (_lanes.containsKey(serverId) || _disposed) return;
    _lanes[serverId] = ref.container.listen(lanesControllerProvider(serverId), (
      before,
      next,
    ) {
      if (_awaitingSnapshots.contains(serverId) && next.isLoading) {
        _snapshotLoads.add(serverId);
      }
      final synchronized =
          !_awaitingSnapshots.contains(serverId) ||
          (_snapshotLoads.contains(serverId) &&
              before?.isLoading == true &&
              !next.isLoading &&
              next.error == null);
      scheduleMicrotask(() {
        if (!_disposed) {
          _snapshot(
            serverId,
            ref.read(lanesControllerProvider(serverId)),
            synchronized: synchronized,
          );
        }
      });
    });
    _events[serverId] = ref
        .read(lanesControllerProvider(serverId).notifier)
        .events
        .listen((event) {
          if (_disposed) return;
          if (const {
            'reconnecting',
            'reconnected',
            'server.connected',
          }.contains(event.type)) {
            if (event.type == 'reconnecting') {
              _awaitingSnapshots.add(serverId);
              _snapshotLoads.remove(serverId);
            }
            for (final key in _keys.where((key) => key.serverId == serverId)) {
              ref
                  .read(sessionAutomationProvider(key).notifier)
                  .setConnected(event.type != 'reconnecting');
            }
          }
          final sessionId = event.sessionID;
          if (sessionId == null) return;
          final key = (serverId: serverId, sessionId: sessionId);
          if (event.type == 'permission.asked') {
            _keys.add(key);
            final automation = ref.read(
              sessionAutomationProvider(key).notifier,
            );
            if (_awaitingSnapshots.contains(serverId)) {
              automation.setConnected(false);
            }
            automation.observe(
              PermissionRequest.fromJson(event.properties),
              event.directory ??
                  ref
                      .read(lanesControllerProvider(serverId))
                      .lanes[sessionId]
                      ?.directory ??
                  '',
            );
          } else if (event.type == 'permission.replied') {
            _keys.add(key);
            ref
                .read(sessionAutomationProvider(key).notifier)
                .resolve(
                  jsonString(event.properties['requestID']) ??
                      jsonString(event.properties['id']) ??
                      '',
                );
          }
        });
    scheduleMicrotask(() {
      if (!_disposed) {
        _snapshot(
          serverId,
          ref.read(lanesControllerProvider(serverId)),
          synchronized: !_awaitingSnapshots.contains(serverId),
        );
      }
    });
  }

  void _snapshot(
    String serverId,
    LaneState snapshot, {
    required bool synchronized,
  }) {
    if (!snapshot.hasSnapshot || snapshot.isLoading || snapshot.reconnecting) {
      return;
    }
    if (_awaitingSnapshots.contains(serverId) &&
        (!synchronized || !_snapshotLoads.contains(serverId))) {
      return;
    }
    _awaitingSnapshots.remove(serverId);
    _snapshotLoads.remove(serverId);
    final sessions = {
      ...snapshot.permissions.values,
      for (final key in _keys.where((key) => key.serverId == serverId))
        key.sessionId,
    };
    for (final sessionId in sessions) {
      final key = (serverId: serverId, sessionId: sessionId);
      _keys.add(key);
      final automation = ref.read(sessionAutomationProvider(key).notifier);
      automation.snapshot(
        [
          for (final entry in snapshot.permissionDetails.entries)
            if (snapshot.permissions[entry.key] == sessionId)
              PermissionRequest.fromJson(entry.value),
        ],
        snapshot.lanes[sessionId]?.directory ?? '',
        synchronized: false,
      );
      automation.setConnected(true);
      automation.completeSynchronization();
    }
  }

  void dispose() {
    _disposed = true;
    unawaited(_approvals.close());
    _connections?.close();
    for (final subscription in _lanes.values) {
      subscription.close();
    }
    for (final subscription in _events.values) {
      unawaited(subscription.cancel());
    }
  }
}
