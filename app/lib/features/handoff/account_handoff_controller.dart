import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/rc_bridge_client.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/storage/secure_store.dart';
import '../chat/chat_state.dart';
import '../lanes/lanes_controller.dart';
import 'account_handoff_models.dart';
import 'handoff_repository.dart';

const resetContinuationPrompt =
    'Limit đã reset, tiếp tục từ chỗ dở; làm Pha 0 trước: chỉ đọc yêu cầu, '
    'ràng buộc và trạng thái repo, viết XÁC NHẬN HIỂU rồi tự làm tiếp. '
    'Nếu hết việc thì chỉ xác nhận và dừng.';

class HandoffResume {
  const HandoffResume({required this.at, this.id, this.state = 'scheduling'});
  final DateTime at;
  final String? id;
  final String state;
  Map<String, dynamic> toJson() => {
    'at': at.toUtc().toIso8601String(),
    'id': id,
    'state': state,
  };
}

final handoffResumeProvider =
    NotifierProvider.family<HandoffResumeController, HandoffResume?, ChatKey>(
      HandoffResumeController.new,
    );

class HandoffResumeController extends Notifier<HandoffResume?> {
  HandoffResumeController(this.key);
  final ChatKey key;
  Future<void>? _loading, _operation;
  Future<void> get restored => _loading ?? Future.value();
  String get _storageKey =>
      'handoff.resume.v1.${base64Url.encode(utf8.encode(jsonEncode([key.serverId, key.sessionId])))}';
  @override
  HandoffResume? build() {
    _loading = _restore();
    return null;
  }

  Future<void> _restore() async {
    final raw = await ref.read(secureStoreProvider).read(_storageKey);
    if (raw == null || !ref.mounted) return;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      state = HandoffResume(
        at: DateTime.parse(json['at'] as String),
        id: json['id'] as String?,
        state: json['state'] as String,
      );
    } on FormatException {
      await _save(null);
    } on TypeError {
      await _save(null);
    }
  }

  Future<String?> reconcile(RcBridgeClient bridge) async {
    await _loading;
    final job = await bridge.resumeStatus(bridgeLocalId(key.sessionId));
    if (job == null) {
      // A timed-out POST may still be in flight. Keep that uncertain receipt
      // until the user cancels; never replace it with a second daemon prompt ID.
      if (state?.state != 'scheduling') await _save(null);
      return null;
    }
    final status = job['state'] as String;
    await _save(
      const {'pending', 'sending'}.contains(status)
          ? HandoffResume(
              at: DateTime.parse(job['at'] as String),
              id: job['id'] as String,
              state: status,
            )
          : null,
    );
    return status;
  }

  Future<void> _save(HandoffResume? value) async {
    final store = ref.read(secureStoreProvider);
    if (value == null) {
      await store.delete(_storageKey);
    } else {
      await store.write(_storageKey, jsonEncode(value.toJson()));
    }
    if (ref.mounted) state = value;
  }

  Future<void> schedule(RcBridgeClient bridge, DateTime at) {
    if (_operation case final operation?) return operation;
    Future<void> run() async {
      await _loading;
      await reconcile(bridge);
      if (state != null) return;
      await _save(HandoffResume(at: at));
      try {
        final response = await bridge.resumeAt(
          bridgeLocalId(key.sessionId),
          at: at,
          prompt: resetContinuationPrompt,
        );
        await _save(
          HandoffResume(
            at: DateTime.parse(response['at'] as String),
            id: response['id'] as String,
            state: 'scheduled',
          ),
        );
      } catch (error) {
        if (error is RcBridgeException && (error.status ?? 500) < 500) {
          await _save(null);
        }
        // An uncertain response must not replace the daemon job with a new ID.
        rethrow;
      }
    }

    final operation = run();
    _operation = operation;
    return operation.whenComplete(() => _operation = null);
  }

  Future<void> cancel(RcBridgeClient bridge) async {
    await _operation;
    await _loading;
    await bridge.cancelResume(bridgeLocalId(key.sessionId));
    await _save(null);
  }

  Future<void> finished() async {
    await _loading;
    await _save(null);
  }
}

final accountHandoffProvider = NotifierProvider.autoDispose
    .family<AccountHandoffController, AccountHandoffSnapshot, ChatKey>(
      AccountHandoffController.new,
    );

class AccountHandoffController extends Notifier<AccountHandoffSnapshot> {
  AccountHandoffController(this.key);
  final ChatKey key;
  StreamSubscription<BridgeEvent>? _events;
  Future<void>? _refreshing;
  final _groupRefreshes = <AgentBackendId, Future<void>>{};
  final _backends = <AgentBackendId, HandoffTarget>{};
  Set<String> _visited = {};
  Timer? _clock;
  bool _resumeFailed = false;
  RcBridgeClient? get bridge {
    final client = ref.read(laneClientProvider(key.serverId));
    return client is MultiAgentClient
        ? client.bridge
        : client is BridgeSessionClient
        ? client.bridge
        : null;
  }

  @override
  AccountHandoffSnapshot build() {
    final subscription = ref.container.listen(
      laneClientProvider(key.serverId),
      (_, _) {
        _attach();
        unawaited(refresh());
      },
    );
    ref.onDispose(() {
      subscription.close();
      unawaited(_events?.cancel());
      _clock?.cancel();
    });
    scheduleMicrotask(() {
      if (!ref.mounted) return;
      _attach();
      unawaited(refresh());
    });
    return const AccountHandoffSnapshot(loading: true);
  }

  void _attach() {
    unawaited(_events?.cancel());
    _events = bridge?.events.listen((event) {
      final own =
          event.sessionId == bridgeLocalId(key.sessionId) &&
          event.backend == backendForSession(key.sessionId).name;
      if (own && event.type == 'session.resume_failed') {
        _resumeFailed = true;
        unawaited(ref.read(handoffResumeProvider(key).notifier).finished());
        state = state.copyWith(
          error: 'Không tự tiếp tục được sau reset (tối đa 3 lần hẹn lại). Hãy chọn đích.',
          resumeFailed: true,
        );
      } else if (own &&
          event.type == 'message.created' &&
          event.data['role'] == 'user') {
        final resume = ref.read(handoffResumeProvider(key));
        if (resume?.id == event.data['id'] ||
            (resume?.id == null &&
                jsonEncode(event.data['parts'])
                    .contains(resetContinuationPrompt))) {
          unawaited(ref.read(handoffResumeProvider(key).notifier).finished());
          _resumeFailed = false;
        }
      }
      if (event.type == 'account.limit' ||
          event.type == 'reconnected' ||
          own &&
              const {
                'session.error',
                'session.updated',
                'session.status',
                'session.resume_failed',
              }.contains(event.type)) {
        unawaited(refresh());
      }
    }, onError: (Object _) {});
  }

  void _refreshAtReset() {
    _clock?.cancel();
    final reset = state.resetsAt;
    if (!state.limited || reset == null || !reset.isAfter(DateTime.now())) {
      return;
    }
    // This timer only reloads metadata. The daemon alone sends resume prompts.
    _clock = Timer(
      reset.difference(DateTime.now()) + const Duration(seconds: 1),
      () {
        if (ref.mounted) unawaited(refresh());
      },
    );
  }

  Future<void> refresh() {
    if (_refreshing case final operation?) return operation;
    final operation = _load();
    _refreshing = operation;
    return operation.whenComplete(() => _refreshing = null);
  }

  Future<void> _load() async {
    final client = ref.read(laneClientProvider(key.serverId));
    final lane = ref
        .read(lanesControllerProvider(key.serverId))
        .lanes[key.sessionId];
    if (client == null || lane == null) {
      state = state.copyWith(loading: false, error: 'Chưa kết nối session.');
      return;
    }
    state = state.copyWith(clearError: true);
    // Each destination publishes independently. A slow auth probe or an offline
    // CLI must not hide destinations that have already loaded successfully.
    await Future.wait([
      _loadSource(),
      _loadChain(),
      for (final backend in [
        AgentBackendId.claude,
        AgentBackendId.antigravity,
        AgentBackendId.opencode,
      ])
        refreshGroup(backend),
    ]);
    if (!ref.mounted) return;
    state = state.copyWith(loading: false);
    _refreshAtReset();
  }

  void _publishTargets() {
    if (!ref.mounted) return;
    final backend = backendForSession(key.sessionId);
    final lane = ref
        .read(lanesControllerProvider(key.serverId))
        .lanes[key.sessionId];
    state = state.copyWith(
      targets: handoffTargets(
        accounts: state.accounts,
        otherBackends: _backends.values.toList(),
        visited: _visited,
        sourceIdentity:
            '${backend.name}:${state.source?.account ?? lane?.accountId ?? ''}',
        now: DateTime.now(),
      ),
    );
  }

  Future<void> _loadChain() async {
    try {
      final data = await ref.read(handoffRepositoryProvider.future);
      if (!ref.mounted) return;
      _visited =
          data.incoming(key.serverId, key.sessionId)?.visited.toSet() ?? {};
      _publishTargets();
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          error: 'Không tải được chuỗi bàn giao. Hãy thử lại.',
        );
      }
    }
  }

  Future<void> _loadSource() async {
    try {
      final daemon = bridge;
      final backend = backendForSession(key.sessionId);
      final source = backend == AgentBackendId.opencode
          ? null
          : await daemon?.session(bridgeLocalId(key.sessionId));
      if (!ref.mounted) return;
      state = state.copyWith(source: source);
      _publishTargets();
      if (daemon != null && source != null) {
        final scheduler = ref.read(handoffResumeProvider(key).notifier);
        final status = await scheduler.reconcile(daemon);
        if (!ref.mounted) return;
        if (status == 'failed') _resumeFailed = true;
        if (const {'pending', 'sending', 'sent'}.contains(status)) {
          _resumeFailed = false;
        }
      }
      state = state.copyWith(
        resumeFailed: _resumeFailed,
        error: _resumeFailed
            ? 'Không tự tiếp tục được sau reset (tối đa 3 lần hẹn lại). Hãy chọn đích.'
            : null,
      );
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          error: 'Không tải được trạng thái phiên nguồn. Hãy thử lại.',
        );
      }
    }
  }

  Future<void> refreshGroup(AgentBackendId backend) {
    if (_groupRefreshes[backend] case final operation?) return operation;
    final operation = _loadGroup(backend);
    _groupRefreshes[backend] = operation;
    return operation.whenComplete(() => _groupRefreshes.remove(backend));
  }

  Future<void> _loadGroup(AgentBackendId backend) async {
    state = state.copyWith(
      loading: true,
      loadingGroups: {...state.loadingGroups, backend},
      groupErrors: {...state.groupErrors}..remove(backend),
    );
    try {
      final client = ref.read(laneClientProvider(key.serverId));
      final daemon = bridge;
      final lane = ref
          .read(lanesControllerProvider(key.serverId))
          .lanes[key.sessionId];
      if (client == null || lane == null) {
        throw StateError('Chưa kết nối session.');
      }
      if (backend == AgentBackendId.claude) {
        final accounts =
            await daemon?.accounts(includeHidden: true, refresh: true) ??
            <BridgeAccount>[];
        if (!ref.mounted) return;
        state = state.copyWith(accounts: accounts);
        if (daemon != null &&
            accounts.any((a) => !a.hidden && a.authChecking)) {
          _publishTargets(); // Show verified accounts while others are probed.
          final checked = await daemon.accountsWhenChecked(
            includeHidden: true,
            waitFor: (a) => !a.hidden,
          );
          if (!ref.mounted) return;
          state = state.copyWith(accounts: checked);
        }
      } else {
        final selected = client is MultiAgentClient
            ? backend == AgentBackendId.opencode
                  ? client.opencode
                  : client.backends[backend]
            : backend == AgentBackendId.opencode &&
                  client is! BridgeSessionClient
            ? client
            : client is BridgeSessionClient && client.backend == backend
            ? client
            : null;
        if (selected == null) {
          _backends.remove(backend);
          return;
        }
        if (backend == AgentBackendId.antigravity) {
          final info = await daemon?.info(checkAuth: true);
          if (!ref.mounted) return;
          final metadata = info?.backends
              .where((b) => b.id == backend.name)
              .firstOrNull;
          if (metadata?.installed != true || metadata?.loggedIn != true) {
            _backends.remove(backend);
            return;
          }
        }
        final options = await selected.chatOptions(directory: lane.directory);
        if (!ref.mounted) return;
        if (backend == AgentBackendId.opencode) {
          final catalog = await selected.providerCatalog();
          if (!ref.mounted) return;
          if (catalog.connectedProviders.isEmpty) {
            _backends.remove(backend);
            return;
          }
        }
        ChatModel? recent;
        final latest = ref
            .read(lanesControllerProvider(key.serverId))
            .sortedLanes
            .where((l) => l.backend == backend)
            .firstOrNull;
        try {
          if (latest != null) {
            if (backend == AgentBackendId.antigravity && daemon != null) {
              final model = (await daemon.session(bridgeLocalId(latest.id)))
                  .model;
              if (model != null) {
                recent = ChatModel(providerId: backend.name, modelId: model);
              }
            } else {
              final messages = await selected.messages(
                latest.id,
                directory: latest.directory,
              );
              recent = messages.reversed
                  .map((m) => m.info.model)
                  .whereType<ChatModel>()
                  .firstOrNull;
            }
          }
        } catch (_) {
          if (ref.mounted) {
            state = state.copyWith(
              groupErrors: {
                ...state.groupErrors,
                backend:
                    'Không tải được model gần nhất của ${backend.label}. Hãy thử lại.',
              },
            );
          }
        }
        if (!ref.mounted) return;
        _backends[backend] = HandoffTarget(
          backend: backend,
          label: backend.label,
          model: recent ?? options.defaultModel ?? options.models.firstOrNull,
          models: options.models,
        );
      }
    } catch (_) {
      if (ref.mounted) {
        state = state.copyWith(
          groupErrors: {
            ...state.groupErrors,
            backend:
                'Không tải được ${backend == AgentBackendId.claude ? 'tài khoản Claude' : backend.label}. Hãy thử lại.',
          },
        );
      }
    } finally {
      if (ref.mounted) {
        final loading = {...state.loadingGroups}..remove(backend);
        state = state.copyWith(
          loadingGroups: loading,
          loading: loading.isNotEmpty,
        );
        _publishTargets();
      }
    }
  }
}
