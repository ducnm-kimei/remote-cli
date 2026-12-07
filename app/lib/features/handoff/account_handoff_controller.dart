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
        state = AccountHandoffSnapshot(
          source: state.source,
          accounts: state.accounts,
          targets: state.targets,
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
    try {
      final client = ref.read(laneClientProvider(key.serverId));
      final daemon = bridge;
      final backend = backendForSession(key.sessionId);
      final lane = ref
          .read(lanesControllerProvider(key.serverId))
          .lanes[key.sessionId];
      if (client == null || lane == null) {
        throw StateError('Chưa kết nối session.');
      }
      final source = backend == AgentBackendId.opencode
          ? null
          : await daemon?.session(bridgeLocalId(key.sessionId));
      if (!ref.mounted) return;
      state = AccountHandoffSnapshot(
        source: source,
        accounts: state.accounts,
        loading: true,
        resumeFailed: _resumeFailed,
      );
      if (daemon != null && source != null) {
        final scheduler = ref.read(handoffResumeProvider(key).notifier);
        final status = await scheduler.reconcile(daemon);
        if (status == 'failed') _resumeFailed = true;
        if (const {'pending', 'sending', 'sent'}.contains(status)) {
          _resumeFailed = false;
        }
      }
      final info = await daemon?.info(checkAuth: true);
      final accounts = daemon == null
          ? <BridgeAccount>[]
          : await daemon.accounts(refresh: true);
      final candidates = <HandoffTarget>[];
      for (final destinationBackend in [
        AgentBackendId.antigravity,
        AgentBackendId.opencode,
      ]) {
        final selected = client is MultiAgentClient
            ? destinationBackend == AgentBackendId.opencode
                  ? client.opencode
                  : client.backends[destinationBackend]
            : destinationBackend == AgentBackendId.opencode &&
                  client is! BridgeSessionClient
            ? client
            : null;
        if (selected == null) continue;
        final metadata = info?.backends
            .where((b) => b.id == destinationBackend.name)
            .firstOrNull;
        if (destinationBackend == AgentBackendId.antigravity &&
            (metadata?.installed != true || metadata?.loggedIn != true)) {
          continue;
        }
        try {
          final options = await selected.chatOptions(directory: lane.directory);
          if (destinationBackend == AgentBackendId.opencode) {
            final catalog = await selected.providerCatalog();
            if (catalog.connectedProviders.isEmpty) continue;
          }
          ChatModel? recent;
          final latest = ref
              .read(lanesControllerProvider(key.serverId))
              .sortedLanes
              .where((l) => l.backend == destinationBackend)
              .firstOrNull;
          if (latest != null) {
            if (destinationBackend == AgentBackendId.antigravity &&
                daemon != null) {
              final model = (await daemon.session(bridgeLocalId(latest.id)))
                  .model;
              if (model != null) {
                recent = ChatModel(
                  providerId: destinationBackend.name,
                  modelId: model,
                );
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
          candidates.add(
            HandoffTarget(
              backend: destinationBackend,
              label: destinationBackend.label,
              model:
                  recent ?? options.defaultModel ?? options.models.firstOrNull,
              models: options.models,
            ),
          );
        } catch (_) {
          // Keep available accounts and the source limit visible on CLI failure.
        }
      }
      final data = await ref.read(handoffRepositoryProvider.future);
      if (!ref.mounted) return;
      state = AccountHandoffSnapshot(
        source: source,
        accounts: accounts,
        resumeFailed: _resumeFailed,
        error: _resumeFailed
            ? 'Không tự tiếp tục được sau reset (tối đa 3 lần hẹn lại). Hãy chọn đích.'
            : null,
        targets: handoffTargets(
          accounts: accounts,
          otherBackends: candidates,
          visited:
              data.incoming(key.serverId, key.sessionId)?.visited.toSet() ?? {},
          sourceIdentity: '${backend.name}:${source?.account ?? ''}',
          now: DateTime.now(),
        ),
      );
      _refreshAtReset();
    } catch (_) {
      if (ref.mounted) {
        state = AccountHandoffSnapshot(
          source: state.source,
          accounts: state.accounts,
          error: 'Không tải được đích bàn giao. Kiểm tra kết nối và thử lại.',
          resumeFailed: _resumeFailed,
        );
      }
    }
  }
}
