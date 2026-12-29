import 'dart:async';

import '../../core/opencode/orphan_question.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/opencode_diagnostics.dart';
import '../../core/storage/session_policy_store.dart';
import '../handoff/handoff_repository.dart';
import '../lanes/lane_state.dart';
import '../lanes/lanes_controller.dart';
import 'chat_controller.dart';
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

class ExplainedPermissionRequest extends PermissionRequest {
  ExplainedPermissionRequest(PermissionRequest request, this.reason)
    : super(
        id: request.id,
        sessionId: request.sessionId,
        permission: request.permission,
        patterns: request.patterns,
        always: request.always,
        metadata: request.metadata,
      );
  final String? reason;
}

class ExplainedQuestionRequest extends QuestionRequest {
  ExplainedQuestionRequest(QuestionRequest request, this.reason)
    : super(
        id: request.id,
        sessionId: request.sessionId,
        questions: request.questions,
      );
  final String? reason;
}

class SessionAutomationState {
  const SessionAutomationState({
    this.loaded = false,
    this.saving = false,
    this.policy = const SessionPermissionPolicy(),
    this.pending = const {},
    this.attempts = const {},
    this.resolved = const {},
    this.reasons = const {},
    this.foreground = true,
    this.connected = true,
    this.synchronizing = false,
    this.bridgeManaged = false,
    this.bridgeAutomation,
    this.followsAccess = false,
    this.followsMerge = false,
    this.error,
  });
  final bool loaded;
  final bool saving;
  final SessionPermissionPolicy policy;
  final Map<String, PendingAutoPermission> pending;
  final Map<String, AutoPermissionAttempt> attempts;
  final Set<String> resolved;
  final Map<String, String> reasons;
  final bool foreground, connected, synchronizing;
  final bool bridgeManaged;
  final BridgeAutomationState? bridgeAutomation;
  final bool followsAccess, followsMerge;
  final String? error;

  bool get enabled => policy.autoAccess || policy.autoMerge;

  String get activity {
    if (bridgeManaged) return 'Bridge đang tự duyệt';
    if (!foreground) return 'Tạm dừng: app ở nền';
    if (!connected) return 'Tạm dừng: mất kết nối';
    if (synchronizing) return 'Tạm dừng: đang đồng bộ lại sau mất kết nối';
    final count = visibleRequests.length;
    if (count > 0) return 'Bật nhưng chưa duyệt $count yêu cầu (xem lý do)';
    return 'Chưa có tự duyệt trên bridge; hãy duyệt tay';
  }

  ChatRequest explain(ChatRequest request) {
    if (request is OrphanQuestionRequest) return request;
    if (request is QuestionRequest) {
      final reason = enabled ? manualQuestionReason : null;
      if (request is ExplainedQuestionRequest && request.reason == reason) {
        return request;
      }
      return ExplainedQuestionRequest(request, reason);
    }
    final permission = request as PermissionRequest;
    final reason =
        permission.metadata['automationReason'] as String? ??
        reasons[request.id] ??
        'bridge chưa cung cấp lý do; bạn có thể duyệt bằng tay';
    if (permission is ExplainedPermissionRequest &&
        permission.reason == reason) {
      return permission;
    }
    return ExplainedPermissionRequest(permission, reason);
  }

  bool hides(String id) =>
      !loaded ||
      resolved.contains(id) ||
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
    Map<String, String>? reasons,
    bool? foreground,
    bool? connected,
    bool? synchronizing,
    bool? bridgeManaged,
    BridgeAutomationState? bridgeAutomation,
    bool? followsAccess,
    bool? followsMerge,
    String? error,
    bool clearError = false,
  }) => SessionAutomationState(
    loaded: loaded ?? this.loaded,
    saving: saving ?? this.saving,
    policy: policy ?? this.policy,
    pending: Map.unmodifiable(pending ?? this.pending),
    attempts: Map.unmodifiable(attempts ?? this.attempts),
    resolved: Set.unmodifiable(resolved ?? this.resolved),
    reasons: Map.unmodifiable(reasons ?? this.reasons),
    foreground: foreground ?? this.foreground,
    connected: connected ?? this.connected,
    synchronizing: synchronizing ?? this.synchronizing,
    bridgeManaged: bridgeManaged ?? this.bridgeManaged,
    bridgeAutomation: bridgeAutomation ?? this.bridgeAutomation,
    followsAccess: followsAccess ?? this.followsAccess,
    followsMerge: followsMerge ?? this.followsMerge,
    error: clearError ? null : error ?? this.error,
  );
}

// Only live reserved -> approved transitions count. The durable journal is used
// for idempotency, never to reconstruct progress after opening chat or reconnect.
final autoApprovalProgressProvider = NotifierProvider.autoDispose
    .family<AutoApprovalProgressController, int, ChatKey>(
      AutoApprovalProgressController.new,
    );

class AutoApprovalProgressController extends Notifier<int> {
  AutoApprovalProgressController(this.key);
  final ChatKey key;
  final _reserved = <String>{};
  bool _running = false;

  @override
  int build() {
    _reserved.clear();
    _running = ref.read(chatControllerProvider(key)).thinking;
    ref.listen(chatControllerProvider(key).select((chat) => chat.thinking), (
      _,
      running,
    ) {
      _running = running;
      if (!running) {
        _reserved.clear();
        state = 0;
      }
    });
    ref.listen(
      sessionAutomationProvider(key)
          .select((automation) => automation.attempts),
      (before, next) {
        _reserved.removeWhere((id) => !next.containsKey(id));
        for (final entry in next.entries) {
          final status = entry.value.status;
          if (before?[entry.key]?.status == status) continue;
          if (status == AutoPermissionStatus.reserved && _running) {
            _reserved.add(entry.key);
          } else {
            final reserved = _reserved.remove(entry.key);
            if ((reserved || before?[entry.key] == null) &&
                _running &&
                status == AutoPermissionStatus.approved) {
              state++;
            }
          }
        }
      },
    );
    return 0;
  }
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
  final _manual = <String>{};
  final _diagnosed = <(String, String)>{};
  final _remoteReasons = <String, String>{};
  final _reasonLoads = <String, Future<void>>{};
  bool _disconnected = false;
  bool _awaitingSnapshot = false;
  bool _storageLoaded = false;
  bool _inheritedAccess = false;
  bool _inheritedMerge = false;
  bool _unconfirmedAccess = false;
  bool _unconfirmedMerge = false;
  bool _bridgeSyncFailed = false;
  bool _syncingBridge = false;
  Future<void>? _bridgeSyncOperation;
  BridgeSessionClient? _openCodeBridge;
  ProviderSubscription<SessionPermissionPolicy>? _ancestor;
  bool _badgeRefreshQueued = false;
  Object? _interrupt;
  Set<String>? _stopRequests;
  final _cancelledRequests = <String>{};
  bool _stopConfirmed = false;

  bool wasCancelled(String id) => _cancelledRequests.contains(id);

  @override
  SessionAutomationState build() {
    final client = ref.container.listen(laneClientProvider(key.serverId), (
      _,
      next,
    ) {
      setConnected(next != null);
      if (next != null) unawaited(_syncBridgeAutomation());
      scheduleMicrotask(() {
        if (ref.mounted) _process();
      });
    });
    final foreground = ref.container.listen(automationForegroundProvider, (
      _,
      next,
    ) {
      scheduleMicrotask(() {
        if (ref.mounted) _process();
      });
    });
    ref.onDispose(() {
      client.close();
      foreground.close();
      _ancestor?.close();
    });
    _restoring = _restore();
    unawaited(_restoring.then((_) => _syncBridgeAutomation()));
    return const SessionAutomationState();
  }

  Future<void> get restored => _restoring;

  Future<void> refreshFromBridge() =>
      state.saving ? Future<void>.value() : _syncBridgeAutomation();
  SessionPermissionPolicy get currentPolicy =>
      ref.mounted ? state.policy : const SessionPermissionPolicy();

  // A switch only says "theo phiên cha" after an actual parent was found.
  bool get _followsAccess => _inheritedAccess && _ancestor != null;
  bool get _followsMerge => _inheritedMerge && _ancestor != null;

  Future<void> _restore() async {
    try {
      final saved = await ref
          .read(sessionPolicyStoreProvider)
          .read(sessionPolicyKey(key));
      if (!ref.mounted) return;
      _inheritedAccess = saved.inheritedAccess;
      _inheritedMerge = saved.inheritedMerge;
      _unconfirmedAccess = saved.unconfirmedAccess;
      _unconfirmedMerge = saved.unconfirmedMerge;
      final inherited = _inheritedAccess || _inheritedMerge
          ? await _inheritPolicy()
          : null;
      if (!ref.mounted) return;
      _storageLoaded = true;
      state = state.copyWith(
        loaded: true,
        policy: SessionPermissionPolicy(
          autoAccess: _inheritedAccess
              ? inherited?.autoAccess ?? false
              : saved.policy.autoAccess,
          autoMerge: _inheritedMerge
              ? inherited?.autoMerge ?? false
              : saved.policy.autoMerge,
        ),
        attempts: {
          for (final entry in saved.attempts.entries)
            entry.key: entry.value.status == AutoPermissionStatus.reserved
                ? entry.value.withStatus(AutoPermissionStatus.failed)
                : entry.value,
        },
        followsAccess: _followsAccess,
        followsMerge: _followsMerge,
      );
      _process();
      if (state.pending.keys.any(
        (id) => state.attempts[id]?.status == AutoPermissionStatus.approved,
      )) {
        _refreshBadges();
      }
    } catch (_) {
      // Initialization completed without a device cache. Server reads/writes
      // must remain available; unknown local intents never grant permission.
      _storageLoaded = true;
      if (ref.mounted) {
        state = state.copyWith(
          loaded: true,
          error: 'Không đọc được chế độ tự duyệt. Hãy duyệt quyền bằng tay.',
        );
        _process();
      }
    }
  }

  /// Follows the parent session, or the session this one continues, until the
  /// user picks a mode here. Returns null when there is none to follow.
  Future<SessionPermissionPolicy?> _inheritPolicy() async {
    try {
      Map<String, String> parents = const {};
      Map<String, Lane> lanes = const {};
      if (ref.read(laneClientProvider(key.serverId)) != null) {
        final snapshot = ref.read(lanesControllerProvider(key.serverId));
        parents = snapshot.sessionParents;
        lanes = snapshot.lanes;
      }
      final links = await ref.read(handoffRepositoryProvider.future);
      if (!ref.mounted) return null;
      String? parentOf(String id) =>
          parents[id] ??
          lanes[id]?.parentSessionId ??
          links.incoming(key.serverId, id)?.oldId;
      final parent = parentOf(key.sessionId);
      // A cycle would leave two sessions waiting for each other.
      final seen = {key.sessionId};
      for (String? id = parent; id != null; id = parentOf(id)) {
        if (!seen.add(id)) return null;
      }
      if (parent == null) return null;
      final provider = sessionAutomationProvider((
        serverId: key.serverId,
        sessionId: parent,
      ));
      final source = ref.read(provider.notifier);
      await source.restored;
      if (!ref.mounted) return null;
      _ancestor?.close();
      _ancestor = ref.container.listen(
        provider.select((value) => value.policy),
        (_, next) {
          if (!ref.mounted || (!_inheritedAccess && !_inheritedMerge)) return;
          state = state.copyWith(
            policy: SessionPermissionPolicy(
              autoAccess: _inheritedAccess
                  ? next.autoAccess
                  : state.policy.autoAccess,
              autoMerge: _inheritedMerge
                  ? next.autoMerge
                  : state.policy.autoMerge,
            ),
          );
          _process();
        },
      );
      return source.currentPolicy;
    } catch (_) {
      // Unknown lineage never grants automatic access.
      return null;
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
    final wasInheritedAccess = _inheritedAccess;
    final wasInheritedMerge = _inheritedMerge;
    final wasUnconfirmedAccess = _unconfirmedAccess;
    final wasUnconfirmedMerge = _unconfirmedMerge;
    if (autoAccess != null) {
      _inheritedAccess = false;
      _unconfirmedAccess = true;
    }
    if (autoMerge != null) {
      _inheritedMerge = false;
      _unconfirmedMerge = true;
    }
    state = state.copyWith(
      saving: true,
      policy: SessionPermissionPolicy(
        autoAccess: autoAccess ?? before.autoAccess,
        autoMerge: autoMerge ?? before.autoMerge,
      ),
      followsAccess: _followsAccess,
      followsMerge: _followsMerge,
      clearError: true,
    );
    try {
      await _pushBridgeChange(
        accessChanged: autoAccess != null,
        mergeChanged: autoMerge != null,
      );
      if (!ref.mounted) return;
      await _persist();
      if (!ref.mounted) return;
      state = state.copyWith(saving: false);
      _process();
    } catch (_) {
      if (!ref.mounted) return;
      if (_bridgeSupported && !_unconfirmedAccess && !_unconfirmedMerge) {
        // A device cache failure cannot roll back a durable server decision.
        if (ref.mounted) {
          state = state.copyWith(saving: false);
          _process();
        }
        return;
      }
      _inheritedAccess = wasInheritedAccess;
      _inheritedMerge = wasInheritedMerge;
      _unconfirmedAccess = wasUnconfirmedAccess;
      _unconfirmedMerge = wasUnconfirmedMerge;
      if (ref.mounted) {
        state = state.copyWith(
          saving: false,
          policy: before,
          followsAccess: _followsAccess,
          followsMerge: _followsMerge,
          error: 'Không lưu được chế độ tự duyệt. Hãy thử lại.',
        );
        _process();
      }
    }
  }

  Future<void> _persist() {
    final store = ref.read(sessionPolicyStoreProvider);
    final record = SessionPolicyRecord(
      policy: state.policy,
      attempts: state.attempts,
      inheritedAccess: _inheritedAccess,
      inheritedMerge: _inheritedMerge,
      unconfirmedAccess: _unconfirmedAccess,
      unconfirmedMerge: _unconfirmedMerge,
    );
    final write = _writes.then(
      (_) => store.write(sessionPolicyKey(key), record),
    );
    _writes = write.catchError((Object _) {});
    return write;
  }

  BridgeSessionClient? get _automationClient => _client is BridgeSessionClient
      ? _client as BridgeSessionClient
      : _openCodeBridge;

  bool get _bridgeSupported =>
      _openCodeBridge != null ||
      _client is BridgeSessionClient &&
          (_client as BridgeSessionClient).capabilities.permissionAutomation;

  String? get _bridgeUpgradeNotice {
    final source = ref.read(laneClientProvider(key.serverId));
    return source is MultiAgentClient
        ? source.bridge.upgradeNotice?.call()
        : _automationClient?.bridge.upgradeNotice?.call();
  }

  String get _unsupportedBridgeReason =>
      'backend chưa hỗ trợ tự duyệt trên bridge; cần cập nhật bridge. '
      '${_bridgeUpgradeNotice ?? 'Cờ chưa được đồng bộ xuống bridge.'} '
      'Auto access tạm thời chưa hoạt động; bạn có thể duyệt tay';

  void _applyBridge(BridgeAutomationState value) {
    _ancestor?.close();
    _ancestor = null;
    state = state.copyWith(
      bridgeManaged: true,
      clearError: true,
      bridgeAutomation: value,
      policy: SessionPermissionPolicy(
        autoAccess: _unconfirmedAccess
            ? state.policy.autoAccess
            : value.autoAccess,
        autoMerge: _unconfirmedMerge ? state.policy.autoMerge : value.autoMerge,
      ),
      followsAccess: _unconfirmedAccess ? false : value.followsAccess,
      followsMerge: _unconfirmedMerge ? false : value.followsMerge,
    );
  }

  void _bridgeFailed(String message) {
    _bridgeSyncFailed = true;
    state = state.copyWith(
      bridgeManaged: false,
      followsAccess: _followsAccess,
      followsMerge: _followsMerge,
      error: message,
    );
  }

  void _maybeSyncBridge() {
    if (_syncingBridge ||
        !_storageLoaded ||
        !ref.mounted ||
        !_bridgeSupported ||
        _bridgeSyncFailed ||
        (!_unconfirmedAccess && !_unconfirmedMerge)) {
      return;
    }
    unawaited(_syncBridgeAutomation());
  }

  Future<void> _syncBridgeAutomation() {
    return _bridgeSyncOperation ??= _runBridgeAutomationSync().whenComplete(() {
      _bridgeSyncOperation = null;
    });
  }

  Future<void> _runBridgeAutomationSync() async {
    _syncingBridge = true;
    try {
      await _syncBridgeAutomationUnlocked();
    } finally {
      _syncingBridge = false;
    }
  }

  Future<void> _syncBridgeAutomationUnlocked() async {
    await restored;
    if (!ref.mounted || !_storageLoaded) return;
    if (backendForSession(key.sessionId) == AgentBackendId.opencode) {
      final source = ref.read(laneClientProvider(key.serverId));
      if (source is MultiAgentClient) {
        try {
          final info = await source.bridge.request('GET', '/info?auth=false');
          if (!ref.mounted) return;
          if (info is Map && info['opencodePermissionAutomation'] == true) {
            _openCodeBridge = BridgeSessionClient(
              source.bridge,
              AgentBackendId.opencode,
              BridgeBackendInfo.fromJson({
                'id': 'opencode',
                'installed': true,
                'capabilities': {'permissionAutomation': true},
              }),
            );
          }
        } catch (_) {
          // Retain known server ownership through a transient disconnection.
        }
      }
    }
    if (!ref.mounted) return;
    if (!_bridgeSupported) {
      // Missing automation is only a global error when a policy is enabled or
      // a device choice still needs acknowledgement. Manual cards keep their
      // unsupported reason even when both switches are off by default.
      final needsAutomation =
          state.enabled ||
          state.saving ||
          _unconfirmedAccess ||
          _unconfirmedMerge;
      state = state.copyWith(
        bridgeManaged: false,
        error: needsAutomation ? _unsupportedBridgeReason : null,
      );
      _process();
      return;
    }
    final client = _automationClient;
    if (client == null) return;
    try {
      var record = await client.automationState(key.sessionId);
      if (!ref.mounted) return;
      // Push device choices that the bridge has not seen. An unconfirmed
      // choice always wins; inherited switches stay unset so a later parent
      // change can still reach this session.
      final sendAccess = _unconfirmedAccess ? state.policy.autoAccess : null;
      final sendMerge = _unconfirmedMerge ? state.policy.autoMerge : null;
      var confirmed = false;
      if (sendAccess != null || sendMerge != null) {
        record = await client.setAutomation(
          key.sessionId,
          autoAccess: sendAccess,
          autoMerge: sendMerge,
        );
        if (!ref.mounted) return;
        if (sendAccess != null && _unconfirmedAccess) {
          _unconfirmedAccess = false;
          confirmed = true;
        }
        if (sendMerge != null && _unconfirmedMerge) {
          _unconfirmedMerge = false;
          confirmed = true;
        }
        if (confirmed) {
          try {
            await _persist();
          } catch (_) {
            // The in-memory value was acknowledged; a stale flag only causes
            // one harmless resend after restart.
          }
        }
      }
      if (!ref.mounted) return;
      _bridgeSyncFailed = false;
      _applyBridge(record);
      _process();
    } catch (_) {
      if (!ref.mounted) return;
      _bridgeFailed(
        'Không đồng bộ được cờ tự duyệt với bridge: bridge chưa nhận cờ mới và có thể vẫn đang theo cờ cũ; hãy duyệt tay trong lúc chờ đồng bộ lại.',
      );
      _process();
    }
  }

  Future<void> _pushBridgeChange({
    required bool accessChanged,
    required bool mergeChanged,
  }) async {
    if (!_bridgeSupported) await _syncBridgeAutomation();
    if (!ref.mounted) return;
    final client = _automationClient;
    if (client == null || !_bridgeSupported) return;
    final accessValue = accessChanged || _unconfirmedAccess
        ? state.policy.autoAccess
        : null;
    final mergeValue = mergeChanged || _unconfirmedMerge
        ? state.policy.autoMerge
        : null;
    try {
      final record = await client.setAutomation(
        key.sessionId,
        autoAccess: accessValue,
        autoMerge: mergeValue,
      );
      if (!ref.mounted) return;
      var confirmed = false;
      if (accessValue != null && _unconfirmedAccess) {
        _unconfirmedAccess = false;
        confirmed = true;
      }
      if (mergeValue != null && _unconfirmedMerge) {
        _unconfirmedMerge = false;
        confirmed = true;
      }
      if (confirmed) {
        try {
          await _persist();
        } catch (_) {
          // A stale flag only causes one harmless resend after restart.
        }
      }
      if (!ref.mounted) return;
      _bridgeSyncFailed = false;
      _applyBridge(record);
    } catch (_) {
      if (!ref.mounted) return;
      _bridgeFailed(
        'Không gửi được cờ xuống bridge: bridge chưa nhận cờ mới và có thể vẫn đang theo cờ cũ; hãy duyệt tay trong lúc chờ đồng bộ lại.',
      );
    }
  }

  Future<void> _loadBridgeReason(
    PermissionRequest request,
    String directory,
  ) async {
    await restored;
    if (!ref.mounted) return;
    if (!_bridgeSupported) await _syncBridgeAutomation();
    if (!ref.mounted) return;
    final bridge = _automationClient?.bridge;
    if (!ref.mounted || bridge == null) return;
    try {
      final values = {...request.metadata};
      if (!values.containsKey('command') &&
          const {
            'bash',
            'shell',
            'execute',
            'run_command',
          }.contains(request.permission.toLowerCase()) &&
          request.patterns.length == 1) {
        values['command'] = request.patterns.single;
      }
      String? reason;
      if (backendForSession(key.sessionId) == AgentBackendId.opencode) {
        final result = await bridge.processOpenCodePermission(
          sessionId: sessionPolicyKey(key).sessionId,
          requestId: request.id,
          directory: directory,
          tool: request.permission,
          input: values,
        );
        if (!ref.mounted) return;
        if (result['handled'] == true) {
          resolve(request.id, automaticLabel: request.permission);
          return;
        }
        reason = result['reason'] as String?;
      } else {
        reason = await bridge.permissionAutomationReason(
          backend: backendForSession(key.sessionId).name,
          sessionId: sessionPolicyKey(key).sessionId,
          tool: request.permission,
          input: values,
        );
      }
      if (!ref.mounted || !state.pending.containsKey(request.id)) return;
      if (reason != null) {
        _remoteReasons[request.id] = reason;
        _process();
      }
    } catch (_) {
      // Old bridges keep native manual replies; no policy runs on the device.
    }
  }

  void observe(
    PermissionRequest request,
    String directory, {
    bool fromSnapshot = false,
  }) {
    if (request.id.isEmpty ||
        request.sessionId != key.sessionId ||
        backendForSession(request.id) != backendForSession(key.sessionId)) {
      _diagnose(request.id, 'session_mismatch');
      state = state.copyWith(
        reasons: {
          ...state.reasons,
          request.id: 'yêu cầu không khớp session/backend của bộ tự duyệt',
        },
      );
      return;
    }
    if (wasCancelled(request.id)) return;
    _stopRequests?.add(request.id);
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
    if (request.metadata['automationReason'] is! String &&
        !_reasonLoads.containsKey(request.id)) {
      if (backendForSession(key.sessionId) == AgentBackendId.opencode) {
        // Quarantine a native arrival until the server says manual or handled.
        // The notification gateway awaits the same operation via settled().
        state = state.copyWith(
          attempts: {
            ...state.attempts,
            request.id: AutoPermissionAttempt(
              status: AutoPermissionStatus.reserved,
              label: request.permission,
              at: DateTime.now().toUtc(),
            ),
          },
        );
      }
      _reasonLoads[request.id] = _loadBridgeReason(request, directory)
          .whenComplete(() {
            _reasonLoads.remove(request.id);
            if (ref.mounted &&
                state.attempts[request.id]?.status ==
                    AutoPermissionStatus.reserved) {
              final attempts = {...state.attempts};
              if (state.resolved.contains(request.id)) {
                attempts[request.id] = attempts[request.id]!.withStatus(
                  AutoPermissionStatus.failed,
                );
              } else {
                attempts.remove(request.id);
              }
              state = state.copyWith(attempts: attempts);
              _process();
            }
          });
    }
    _process();
  }

  void snapshot(
    List<PermissionRequest> requests,
    String directory, {
    bool synchronized = true,
    bool authoritative = false,
  }) {
    final matching = requests
        .where((request) => request.sessionId == key.sessionId)
        .toList();
    final ids = matching.map((request) => request.id).toSet();
    if (authoritative && _interrupt == null && _stopConfirmed) {
      _cancelledRequests.addAll((_stopRequests ?? <String>{}).difference(ids));
      _stopRequests = null;
      _stopConfirmed = false;
    }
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

  void resolve(String id, {String? automaticLabel}) {
    if (automaticLabel != null &&
        state.attempts[id]?.status != AutoPermissionStatus.approved) {
      state = state.copyWith(
        attempts: {
          ...state.attempts,
          id: AutoPermissionAttempt(
            status: AutoPermissionStatus.approved,
            label: automaticLabel,
            at: DateTime.now().toUtc(),
          ),
        },
      );
      ref.read(sessionAutomationHubProvider).recordApproval((
        key: key,
        requestId: id,
        directory: '',
      ));
    }
    _manual.remove(id);
    _remoteReasons.remove(id);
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
    _process();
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
    _process();
    return true;
  }

  void manualFailed(String id) {
    _manual.remove(id);
    _process();
  }

  void setConnected(bool value) {
    final reconnecting = _disconnected && value;
    _disconnected = !value;
    if (reconnecting) unawaited(_syncBridgeAutomation());
    if (!value) _awaitingSnapshot = true;
    _process();
    if (!value &&
        _client is BridgeSessionClient &&
        (ref
                    .read(lanesControllerProvider(key.serverId))
                    .lanes[key.sessionId]
                    ?.directory ??
                '')
            .isEmpty) {
      // Chat cannot load its directory-scoped snapshot yet. Let the shared hub
      // refresh bridge permissions, which do not need a working directory.
      ref.read(sessionAutomationHubProvider).synchronizeBridge(key);
    }
  }

  Future<void> pauseForStop(Future<void> Function() stop) {
    final reservation = Object();
    _interrupt = reservation;
    _stopRequests = state.pending.keys.toSet();
    _stopConfirmed = false;
    _awaitingSnapshot = true;
    _process();
    return Future<void>.sync(stop)
        .then((_) {
          if (identical(_interrupt, reservation)) _stopConfirmed = true;
        })
        .whenComplete(() {
          if (!ref.mounted || !identical(_interrupt, reservation)) return;
          _interrupt = null;
          if (!_stopConfirmed) _stopRequests = null;
          // A lane snapshot received during stop may still contain cancelled IDs.
          // Only the subsequent synchronization can enable automatic replies.
          _awaitingSnapshot = true;
          _process();
        });
  }

  void completeSynchronization() {
    if (_disconnected || _interrupt != null || _stopConfirmed) return;
    _awaitingSnapshot = false;
    _process();
  }

  OpencodeClient? get _client =>
      sessionClient(ref.read(laneClientProvider(key.serverId)), key.sessionId);

  void _diagnose(String id, String reason) {
    if (!_diagnosed.add((id, reason))) return;
    ref.read(opencodeDiagnosticsProvider)(
      OpencodeDiagnostic(
        event: 'permission.automation.$reason',
        serverId: key.serverId,
        sessionId: key.sessionId,
        directory: '',
        messageId: id,
      ),
    );
  }

  void diagnoseUnrouted(ChatRequest request) {
    if (request is PermissionRequest &&
        state.loaded &&
        !state.pending.containsKey(request.id) &&
        !state.hides(request.id)) {
      _diagnose(request.id, 'controller_missing');
    }
  }

  String _blockReason(PendingAutoPermission pending) {
    final reason = pending.request.metadata['automationReason'];
    if (reason is String && reason.isNotEmpty) return reason;
    if (_remoteReasons[pending.request.id] case final String reason) {
      return reason;
    }
    if (_bridgeSyncFailed) {
      return 'chưa đồng bộ được cờ với bridge; bạn có thể duyệt tay';
    }
    if (!_bridgeSupported) {
      return _unsupportedBridgeReason;
    }
    return 'bridge chưa cung cấp lý do; bạn có thể duyệt tay';
  }

  void _process() {
    state = state.copyWith(
      foreground: ref.read(automationForegroundProvider),
      connected: !_disconnected && _client != null,
      synchronizing: _awaitingSnapshot,
      reasons: {
        for (final pending in state.pending.values)
          pending.request.id: _blockReason(pending),
      },
    );
    _maybeSyncBridge();
  }

  Future<void> settled(String id) async {
    await restored;
    await _writes;
    await _reasonLoads[id];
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
  final _bridgeEvents = <String, StreamSubscription<BridgeEvent>>{};
  final _bridgeSources = <String, ProviderSubscription<OpencodeClient?>>{};
  final _keys = <ChatKey>{};
  final _awaitingSnapshots = <String>{};
  final _disconnectedServers = <String>{};
  final _snapshotLoads = <String>{};
  // true: SSE is down; false: SSE reopened, awaiting its fresh permissions.
  final _backendGaps = <(String, AgentBackendId), bool>{};
  final _approvals = StreamController<AutoPermissionResolution>.broadcast(
    sync: true,
  );
  bool _disposed = false;

  Stream<AutoPermissionResolution> get approvals => _approvals.stream;
  void recordApproval(AutoPermissionResolution resolution) {
    if (!_disposed) _approvals.add(resolution);
  }

  void synchronizeBridge(ChatKey key) {
    _keys.add(key);
    scheduleMicrotask(() {
      if (_disposed ||
          _awaitingSnapshots.contains(key.serverId) ||
          _disconnectedServers.contains(key.serverId)) {
        return;
      }
      unawaited(
        ref.read(lanesControllerProvider(key.serverId).notifier).refresh(),
      );
    });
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
    _bridgeSources[serverId] = ref.container.listen(
      laneClientProvider(serverId),
      (_, source) {
        unawaited(_bridgeEvents.remove(serverId)?.cancel());
        if (source is! MultiAgentClient) return;
        _bridgeEvents[serverId] = source.bridge.events.listen((event) {
          if (_disposed) return;
          if (event.type == 'automation.updated') {
            for (final key in _keys.where((key) => key.serverId == serverId)) {
              unawaited(
                ref
                    .read(sessionAutomationProvider(key).notifier)
                    .refreshFromBridge(),
              );
            }
          }
          if (event.backend != 'opencode' ||
              event.type != 'permission.automated' ||
              event.sessionId.isEmpty) {
            return;
          }
          final key = (serverId: serverId, sessionId: event.sessionId);
          _keys.add(key);
          ref
              .read(sessionAutomationProvider(key).notifier)
              .resolve(
                event.data['id'] as String,
                automaticLabel: event.data['label'] as String? ?? 'công cụ',
              );
        }, onError: (Object _) {});
      },
      fireImmediately: true,
    );
    _events[serverId] = ref
        .read(lanesControllerProvider(serverId).notifier)
        .events
        .listen((event) {
          if (_disposed) return;
          if (event.type.startsWith('backend.')) {
            final source = event.properties['backend'];
            final backends = source == 'rc-bridge'
                ? {
                    AgentBackendId.claude,
                    AgentBackendId.antigravity,
                    AgentBackendId.codex,
                  }
                : {?AgentBackendId.parse(source)};
            for (final backend in backends) {
              final scope = (serverId, backend);
              if (event.type == 'backend.synchronized') {
                if (_backendGaps[scope] != true) _backendGaps.remove(scope);
              } else if (event.type == 'backend.disconnected' ||
                  event.type == 'backend.connected') {
                final disconnected = event.type == 'backend.disconnected';
                if (disconnected || _backendGaps.containsKey(scope)) {
                  _backendGaps[scope] = disconnected;
                }
                for (final key in _keys.where(
                  (key) =>
                      key.serverId == serverId &&
                      backendForSession(key.sessionId) == backend,
                )) {
                  ref
                      .read(sessionAutomationProvider(key).notifier)
                      .setConnected(!disconnected);
                }
              }
            }
            if (event.type == 'backend.synchronized') {
              _snapshot(
                serverId,
                ref.read(lanesControllerProvider(serverId)),
                synchronized: true,
              );
            }
            return;
          }
          if (const {
            'reconnecting',
            'reconnected',
            'server.connected',
          }.contains(event.type)) {
            if (event.type == 'reconnecting') {
              _disconnectedServers.add(serverId);
              _awaitingSnapshots.add(serverId);
              _snapshotLoads.remove(serverId);
            } else if (_disconnectedServers.remove(serverId)) {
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
            if (_awaitingSnapshots.contains(serverId) ||
                _backendGaps.containsKey((
                  serverId,
                  backendForSession(sessionId),
                ))) {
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
                  automaticLabel: event.properties['automatic'] == true
                      ? event.properties['label'] as String? ?? 'công cụ'
                      : null,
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
    if (_disconnectedServers.contains(serverId) ||
        !snapshot.hasSnapshot ||
        snapshot.isLoading ||
        snapshot.reconnecting) {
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
      if (_backendGaps.containsKey((serverId, backendForSession(sessionId)))) {
        continue;
      }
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
    for (final subscription in _bridgeSources.values) {
      subscription.close();
    }
    for (final subscription in _bridgeEvents.values) {
      unawaited(subscription.cancel());
    }
    for (final subscription in _events.values) {
      unawaited(subscription.cancel());
    }
  }
}
