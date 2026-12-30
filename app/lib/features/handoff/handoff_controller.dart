import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/backend_recovery.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/rc_bridge_client.dart';
import '../chat/chat_controller.dart';
import '../chat/session_automation.dart' show sessionAutomationProvider;
import 'account_handoff_models.dart';
import 'handoff_notifications.dart';

import '../../core/opencode/ephemeral_session_provider.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/onboarding_models.dart';
import '../lanes/lanes_controller.dart';
import '../lanes/session_cleanup.dart';
import '../lanes/session_tree_guard.dart';
import '../servers/provider_repository.dart';
import 'handoff_policy.dart';
import 'handoff_repository.dart';
import 'handoff_service.dart';

part 'handoff_account_actions.dart';

class LaneHandoffState {
  const LaneHandoffState({
    this.decision = const HandoffDecision(),
    this.transferring = false,
    this.link,
    this.error,
  });
  final HandoffDecision decision;
  final bool transferring;
  final LaneLink? link;
  final String? error;
}

final handoffServiceProvider = Provider(
  (ref) => HandoffService(
    canArchiveNativeSource: (client, link) =>
        guardNativeHandoffArchive(ref, client, link),
  ),
);
final handoffControllerProvider =
    NotifierProvider.family<
      HandoffController,
      Map<String, LaneHandoffState>,
      String
    >(HandoffController.new);

class HandoffController extends Notifier<Map<String, LaneHandoffState>> {
  HandoffController(this.serverId);
  final String serverId;
  Ref get handoffRef => ref;
  final _errors = <String, String>{};
  final _ignoreHistoryErrors = <String>{};
  final _checking = <String, Future<HandoffDecision>>{};
  final _transfers = <String, Future<LaneLink?>>{};
  Timer? _recoveryTimer;
  DateTime? _recoveryDue;
  final _cleanupRetry = RetryBackoff();
  StreamSubscription<BridgeEvent>? _bridgeEvents;
  @override
  Map<String, LaneHandoffState> build() {
    final clients = ref.container.listen(laneClientProvider(serverId), (
      _,
      next,
    ) {
      _watchBridge(next);
    });
    ref.onDispose(() {
      clients.close();
      _recoveryTimer?.cancel();
      unawaited(_bridgeEvents?.cancel());
    });
    scheduleMicrotask(() {
      if (ref.mounted) _watchBridge(ref.read(laneClientProvider(serverId)));
    });
    return {};
  }

  OpencodeClient? get _client {
    final client = ref.read(laneClientProvider(serverId));
    return client is MultiAgentClient ? client.opencode : client;
  }

  /// A cleanup the server keeps refusing (the old session still has open
  /// children, for example) backs off; a failed handoff retries promptly.
  void _retryPendingLater({bool cleanup = false}) {
    if (!ref.mounted) return;
    final delay = cleanup ? _cleanupRetry.current : _cleanupRetry.first;
    final due = DateTime.now().add(delay);
    if (_recoveryTimer?.isActive == true && !due.isBefore(_recoveryDue!)) {
      return;
    }
    _recoveryTimer?.cancel();
    _recoveryDue = due;
    _recoveryTimer = Timer(delay, () {
      if (!ref.mounted) return;
      if (cleanup) _cleanupRetry.advance();
      unawaited(recoverPending());
    });
  }

  void _put(String id, LaneHandoffState value) {
    if (ref.mounted) state = {...state, id: value};
  }

  void onEvent(OpencodeEvent event) {
    final id = event.sessionID;
    if (id == null || _transfers.containsKey(id)) return;
    final outgoing = ref
        .read(handoffRepositoryProvider)
        .asData
        ?.value
        .outgoing(serverId, id, includePending: true);
    if (outgoing?.needsSourceArchive == true &&
        const {
          'session.idle',
          'session.status',
          'permission.replied',
          'question.replied',
          'question.rejected',
        }.contains(event.type)) {
      _cleanupRetry.reset();
      unawaited(recoverPending());
      return;
    }
    final error = event.type == 'session.error'
        ? opencodeError(event.properties['error'])
        : event.type == 'message.updated'
        ? MessageInfo.fromJson(jsonObject(event.properties['info'])).error
        : null;
    if (HandoffPolicy.isLimitError(error)) {
      _errors[id] = error!;
      _ignoreHistoryErrors.remove(id);
    }
    if (error != null ||
        event.type == 'session.idle' ||
        (event.type == 'session.status' &&
            jsonObject(event.properties['status'])['type'] == 'idle')) {
      unawaited(
        inspect(id)
            .then((decision) async {
              if (backendForSession(id) == AgentBackendId.opencode &&
                  decision.reactive &&
                  decision.canTransfer) {
                await transfer(id);
              }
            })
            .catchError((Object _) {
              // Re-evaluate from an authoritative snapshot at the next send/reconnect.
            }),
      );
    }
  }

  /// A successful manual compaction resolves the previous limit error, so a
  /// stale reactive decision must not hand the session off behind the user.
  Future<HandoffDecision> compacted(String id, {ChatModel? selectedModel}) {
    _errors.remove(id);
    _ignoreHistoryErrors.add(id);
    return inspect(id, selectedModel: selectedModel);
  }

  Future<HandoffDecision> inspect(String id, {ChatModel? selectedModel}) {
    if (!capabilitiesFor(ref.read(laneClientProvider(serverId)), id).handoff) {
      return Future.value(const HandoffDecision());
    }
    if (_checking[id] case final operation?) return operation;
    final operation = _inspect(id, selectedModel: selectedModel);
    _checking[id] = operation;
    return operation.whenComplete(() => _checking.remove(id));
  }

  Future<HandoffDecision> _inspect(
    String id, {
    ChatModel? selectedModel,
  }) async {
    final client = sessionClient(ref.read(laneClientProvider(serverId)), id);
    final lanes = ref.read(lanesControllerProvider(serverId));
    final lane = lanes.lanes[id];
    if (client == null ||
        lane == null ||
        lanes.childSessionIds.contains(id) ||
        ref
            .read(ephemeralSessionRegistryProvider(serverId))
            .isEphemeral(id, title: lane.title)) {
      return const HandoffDecision();
    }
    final data = await ref.read(handoffRepositoryProvider.future);
    if (data.outgoing(serverId, id, includePending: true) != null) {
      return const HandoffDecision();
    }
    final history = await client.messages(
      id,
      directory: lane.directory,
      limit: null,
    );
    final usage = lastUsage(history);
    final model =
        selectedModel ??
        history.reversed
            .where((m) => m.info.model != null)
            .firstOrNull
            ?.info
            .model;
    final error =
        _errors[id] ??
        (_ignoreHistoryErrors.contains(id)
            ? null
            : history.reversed
                  .where((m) => m.info.role == 'assistant')
                  .firstOrNull
                  ?.info
                  .error);
    final learned = HandoffPolicy.learnMaxTurns(error);
    if (learned != null &&
        model != null &&
        data.limits[model.providerId] != learned) {
      await ref
          .read(handoffRepositoryProvider.notifier)
          .limit(model.providerId, learned);
    }
    int? declared;
    if (client is! BridgeSessionClient) {
      final profiles = await ref.read(providerRepositoryProvider.future);
      declared = profiles
          .where((p) => p.providerKey == model?.providerId)
          .firstOrNull
          ?.maxTurns;
    }
    ProviderModelInfo? metadata;
    try {
      if (client is! BridgeSessionClient) {
        final catalog = await client.providerCatalog();
        metadata = catalog.providers
            .where((p) => p.id == model?.providerId)
            .firstOrNull
            ?.models[model?.modelId];
      }
    } catch (_) {
      // Unknown context limits still use the absolute budget and error limits.
    }
    final bool busy;
    if (client is BridgeSessionClient) {
      // Inspect only this session. sessionStatus enumerates every backend
      // session and can also reuse an older list than the live chat snapshot.
      final snapshot = await client.refreshSession(id);
      busy =
          snapshot.status == BridgeSessionStatus.busy ||
          snapshot.status == BridgeSessionStatus.active ||
          snapshot.state == AgentSessionState.running ||
          snapshot.state == AgentSessionState.waiting ||
          snapshot.waitingFor != null ||
          snapshot.liveOnTerminal == true ||
          snapshot.liveKind != null;
    } else {
      busy =
          (await client.sessionStatus(directory: lane.directory))[id]?.isBusy ==
          true;
    }
    final decision = const HandoffPolicy().evaluate(
      contextTokens: usage?.contextTokens ?? 0,
      turns: modelTurns(history),
      model: metadata,
      providerId: model?.providerId,
      maxTurns: data.limits[model?.providerId] ?? learned ?? declared,
      error: error,
      busy: busy,
      settings: data.settings,
    );
    final previous = state[id];
    _put(
      id,
      LaneHandoffState(
        decision: decision,
        link: previous?.link,
        transferring: previous?.transferring ?? false,
      ),
    );
    if (decision.needed && decision.reason != previous?.decision.reason) {
      developer.log('${lane.id}: ${decision.reason}', name: 'handoff');
    }
    return decision;
  }

  Future<bool> beforeSend(
    String id,
    String text, {
    ChatModel? model,
    String? agent,
  }) async {
    if (_transfers.containsKey(id)) throw StateError('Đang tóm tắt context.');
    HandoffDecision decision;
    try {
      decision = await inspect(id, selectedModel: model);
    } catch (_) {
      // A metadata/settings outage must not prevent ordinary chat.
      return false;
    }
    // Another request may have started transferring while inspection was awaited.
    // Joining its future would acknowledge text that was never handed over.
    if (_transfers.containsKey(id)) throw StateError('Đang tóm tắt context.');
    if (ref
            .read(handoffRepositoryProvider)
            .asData
            ?.value
            .outgoing(serverId, id, includePending: true) !=
        null) {
      throw StateError('Lane đã được chuyển. Hãy mở lane kế tiếp.');
    }
    if (!decision.canTransfer) return false;
    // Bridge handoffs use the existing account/CLI chooser. It preserves the
    // user's destination and ownership checks instead of silently picking one.
    if (backendForSession(id) != AgentBackendId.opencode) return false;
    final link = await transfer(id, pending: text, model: model, agent: agent);
    if (link == null) throw StateError('Chưa chuyển được lane. Hãy thử lại.');
    return true;
  }

  Future<LaneLink?> transfer(
    String id, {
    String? pending,
    ChatModel? model,
    String? agent,
    bool manual = false,
  }) {
    if (backendForSession(id) != AgentBackendId.opencode) {
      return Future.value(null);
    }
    if (!capabilitiesFor(ref.read(laneClientProvider(serverId)), id).handoff) {
      return Future.value(null);
    }
    if (_transfers[id] case final operation?) return operation;
    final operation = _transfer(
      id,
      pending: pending,
      model: model,
      agent: agent,
      manual: manual,
    );
    _transfers[id] = operation;
    return operation.whenComplete(() => _transfers.remove(id));
  }

  Future<void> recoverPending() async {
    final client = ref.read(laneClientProvider(serverId));
    if (client == null) return;
    try {
      final data = await ref.read(handoffRepositoryProvider.future);
      for (final retained in data.links.where((l) => l.serverId == serverId)) {
        final link =
            ref
                .read(handoffRepositoryProvider)
                .asData
                ?.value
                .outgoing(serverId, retained.oldId, includePending: true) ??
            retained;
        ref
            .read(ephemeralSessionRegistryProvider(serverId))
            .markHandoffTarget(link.newId);
        if (link.accepted && !link.needsSourceArchive) continue;
        if (_transfers.containsKey(link.oldId)) continue;
        final operation = _recover(client, link);
        _transfers[link.oldId] = operation;
        try {
          await operation;
        } finally {
          _transfers.remove(link.oldId);
        }
      }
    } catch (_) {
      // Retained links are reconciled again on the next snapshot/reconnect.
    }
  }

  Future<LaneLink?> _recover(OpencodeClient client, LaneLink link) async {
    final previous = state[link.oldId];
    final delivering = !link.accepted;
    _put(
      link.oldId,
      LaneHandoffState(
        decision: previous?.decision ?? const HandoffDecision(),
        transferring: delivering,
        link: previous?.link,
        error: link.archiveMessage,
      ),
    );
    try {
      final recovered = await ref
          .read(handoffServiceProvider)
          .resume(
            client: client,
            link: link,
            saveLink: ref.read(handoffRepositoryProvider.notifier).link,
            onSourceArchived: ref
                .read(lanesControllerProvider(serverId).notifier)
                .handoffSourceArchived,
            bridge: _bridge,
            prepareTarget: link.accountHandoff ? _prepareAccountTarget : null,
            registry: ref.read(ephemeralSessionRegistryProvider(serverId)),
          );
      _put(
        link.oldId,
        LaneHandoffState(
          decision: previous?.decision ?? const HandoffDecision(),
          link: delivering ? recovered : previous?.link,
          error: recovered.archiveMessage,
        ),
      );
      if (delivering && recovered.accepted) {
        if (recovered.accountHandoff) {
          await notifyAccountHandoff(ref, recovered);
        } else {
          ref
              .read(lanesControllerProvider(serverId).notifier)
              .handoffCompleted(recovered);
        }
      }
      if (recovered.retrySourceArchive) _retryPendingLater(cleanup: true);
      return recovered;
    } catch (_) {
      _put(
        link.oldId,
        const LaneHandoffState(
          error: 'Bàn giao đang chờ kết nối lại để gửi tiếp.',
        ),
      );
      _retryPendingLater();
      return null;
    }
  }

  Future<LaneLink?> _transfer(
    String id, {
    String? pending,
    ChatModel? model,
    String? agent,
    required bool manual,
  }) async {
    final client = _client;
    final lanes = ref.read(lanesControllerProvider(serverId));
    final lane = lanes.lanes[id];
    if (client == null ||
        lane == null ||
        lanes.childSessionIds.contains(id) ||
        ref
            .read(ephemeralSessionRegistryProvider(serverId))
            .isEphemeral(id, title: lane.title)) {
      return null;
    }
    final data = await ref.read(handoffRepositoryProvider.future);
    if (data.outgoing(serverId, id, includePending: true) case final link?) {
      return _recover(client, link);
    }
    // Never abort an active agent, including when the user taps the manual action.
    if ((await client.sessionStatus(directory: lane.directory))[id]?.isBusy ==
        true) {
      return null;
    }
    final decision = state[id]?.decision ?? const HandoffDecision();
    _put(id, LaneHandoffState(decision: decision, transferring: true));
    try {
      final history = await client.messages(
        id,
        directory: lane.directory,
        limit: null,
      );
      final last = history.reversed
          .where((m) => m.info.role == 'assistant')
          .firstOrNull
          ?.info;
      final options = await client.chatOptions(directory: lane.directory);
      model ??= last?.model ?? options.defaultModel;
      agent ??= last?.agent ?? options.defaultAgent;
      if (model == null) throw StateError('Lane chưa có model để tóm tắt.');
      if (decision.reactive && pending == null) {
        pending = history.reversed
            .where((m) => m.info.role == 'user')
            .firstOrNull
            ?.text;
      }
      final link = await ref
          .read(handoffServiceProvider)
          .transfer(
            client: client,
            serverId: serverId,
            registry: ref.read(ephemeralSessionRegistryProvider(serverId)),
            lane: OpencodeSession(
              id: id,
              title: lane.title,
              directory: lane.directory,
              projectId: lane.projectId,
            ),
            model: model,
            agent: agent,
            pending: pending,
            history: history,
            predecessor: data.incoming(serverId, id),
            reason: manual ? 'Chuyển lane thủ công.' : decision.reason,
            saveLink: ref.read(handoffRepositoryProvider.notifier).link,
            writeMarker: true,
            onSourceArchived: ref
                .read(lanesControllerProvider(serverId).notifier)
                .handoffSourceArchived,
          );
      await ref.read(lanesControllerProvider(serverId).notifier).refresh();
      _put(
        id,
        LaneHandoffState(
          decision: decision,
          link: link,
          error: link.archiveMessage,
        ),
      );
      ref
          .read(lanesControllerProvider(serverId).notifier)
          .handoffCompleted(link);
      if (link.retrySourceArchive) _retryPendingLater(cleanup: true);
      return link;
    } catch (_) {
      _put(
        id,
        LaneHandoffState(
          decision: decision,
          error: 'Không hoàn tất chuyển lane. Kiểm tra kết nối; liên kết lane đã tạo được giữ lại.',
        ),
      );
      _retryPendingLater();
      rethrow;
    }
  }
}
