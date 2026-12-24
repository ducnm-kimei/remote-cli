import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/outbox/outbox_controller.dart';
import '../../ui/shell/session_selection.dart';
import 'backend_lanes.dart';
import 'lane_state.dart';
import 'lanes_controller.dart';
import 'session_preferences.dart';
import 'session_tree_guard.dart';

bool cleanupEligible(
  Lane lane,
  SessionFlags flags,
  DateTime now,
  Duration age, {
  bool hasOutbox = false,
  bool opened = false,
}) =>
    !isSessionArchived(lane, flags) &&
    !flags.pinned &&
    !hasOutbox &&
    !opened &&
    lane.liveOnTerminal != true &&
    !lane.isRunning &&
    !lane.isWaiting &&
    lane.updatedAt.millisecondsSinceEpoch > 0 &&
    now.difference(
          lane.lastActivityAt != null &&
                  lane.lastActivityAt!.isAfter(lane.updatedAt)
              ? lane.lastActivityAt!
              : lane.updatedAt,
        ) >
        age &&
    (lane.backend == AgentBackendId.opencode
        ? lane.status == LaneStatus.idle || lane.status == LaneStatus.error
        : lane.sessionState == AgentSessionState.finished ||
              lane.sessionState == AgentSessionState.stopped);

OpencodeClient? sessionClientFor(OpencodeClient? client, Lane lane) =>
    client is MultiAgentClient ? client.forSession(lane.id) : client;

final sessionCleanupProvider = Provider<SessionCleanupService>(
  SessionCleanupService.new,
);

class SessionCleanupService {
  SessionCleanupService(this.ref);
  final Ref ref;

  String? protection(SessionKey key, [Lane? lane]) {
    final preferences = ref.read(sessionPreferencesProvider).asData?.value;
    if (preferences == null) return 'Đang tải tuỳ chọn phiên.';
    if (preferences.flags(key).pinned) return 'Phiên được ghim.';
    if (ref.read(selectedSessionProvider) == key) {
      return 'Phiên đang mở trong app.';
    }
    final outbox = ref.read(outboxControllerProvider(key.serverId));
    if (!outbox.loaded || outbox.storageError != null) {
      return 'Chưa kiểm tra được hàng đợi.';
    }
    if (outbox.items.any((item) => item.sessionId == key.sessionId)) {
      return 'Phiên còn tin chưa gửi.';
    }
    if (lane != null &&
        (lane.liveOnTerminal == true || lane.isRunning || lane.isWaiting)) {
      return 'Phiên đang chạy hoặc chờ.';
    }
    return null;
  }

  Future<String?> setArchived(
    SessionKey key,
    Lane lane,
    bool archived, {
    bool bulk = false,
  }) async {
    final current =
        ref.read(allBackendLanesProvider(key.serverId)).lanes[lane.key] ?? lane;
    if (archived) {
      final reason = bulk
          ? protection(key, current)
          : current.liveOnTerminal == true ||
                current.isRunning ||
                current.isWaiting
          ? 'Phiên đang chạy hoặc chờ.'
          : null;
      if (reason != null) throw StateError(reason);
    }
    final client = sessionClientFor(
      ref.read(laneClientProvider(key.serverId)),
      current,
    );
    if (client == null) throw StateError('Server chưa kết nối.');
    if (bulk &&
        archived &&
        !await ref
            .read(sessionTreeGuardProvider(key.serverId))
            .allows(
              ref.read(laneClientProvider(key.serverId))!,
              current,
              local: ref.read(lanesControllerProvider(key.serverId)),
            )) {
      throw StateError('Phiên còn phiên con hoặc chưa im đủ 5 phút.');
    }
    final shared = ref.read(laneClientProvider(key.serverId));
    final treeBridge = shared is MultiAgentClient
        ? shared.bridge
        : client is BridgeSessionClient
        ? client.bridge
        : null;
    if (archived && !bulk && treeBridge?.forceCloseTree == true) {
      final closed = await treeBridge!.archiveSession(
        client is BridgeSessionClient ? client.local(current.id) : current.id,
        true,
      );
      if (client is BridgeSessionClient) {
        ref
            .read(lanesControllerProvider(key.serverId).notifier)
            .updateBridgeSession(client.normalizeSession(closed));
      } else {
        // The bridge owns native OpenCode archive too; avoid a second PATCH.
        _updateOpenCodeArchive(key, current, closed);
      }
      await ref
          .read(sessionPreferencesProvider.notifier)
          .setFlags(key, archived: false);
      if (closed.hasErrors) throw StateError(closed.archiveFailureMessage);
      return closed.archiveWarningMessage;
    }
    final supported = current.backend == AgentBackendId.opencode
        ? await client.supportsSessionArchive()
        : client is BridgeSessionClient && client.serverArchive;
    if (supported) {
      if (bulk && current.backend == AgentBackendId.opencode) {
        final statuses = await client.sessionStatus(
          directory: current.directory,
        );
        final permissions = await client.pendingPermissions(
          directory: current.directory,
        );
        final questions = await client.pendingQuestions(
          directory: current.directory,
        );
        if (const {
              'busy',
              'retry',
              'active',
            }.contains(statuses[current.id]?.type) ||
            [
              ...permissions,
              ...questions,
            ].any((request) => request.sessionId == current.id)) {
          throw StateError('Phiên đang chạy hoặc chờ trên server; đã bỏ qua.');
        }
      }
      // Recheck after capability detection: a prompt may have started meanwhile.
      final fresh =
          ref.read(allBackendLanesProvider(key.serverId)).lanes[lane.key] ??
          current;
      if (archived &&
          (fresh.liveOnTerminal == true ||
              fresh.isRunning ||
              fresh.isWaiting ||
              (bulk && protection(key, fresh) != null))) {
        throw StateError('Phiên vừa hoạt động; đã bỏ qua.');
      }
      if (bulk && archived) {
        if (!await ref
            .read(sessionTreeGuardProvider(key.serverId))
            .allows(
              ref.read(laneClientProvider(key.serverId))!,
              fresh,
              local: ref.read(lanesControllerProvider(key.serverId)),
            )) {
          throw StateError('Phiên con vừa hoạt động; đã bỏ qua.');
        }
        if (client is BridgeSessionClient) {
          final response = await client.bridge.request(
            'PATCH',
            '/sessions/${Uri.encodeComponent(client.local(fresh.id))}',
            body: {'archived': true, 'reason': 'bulk'},
          );
          final session = BridgeSession.fromJson(jsonObject(response));
          ref
              .read(lanesControllerProvider(key.serverId).notifier)
              .updateBridgeSession(client.normalizeSession(session));
          await ref
              .read(sessionPreferencesProvider.notifier)
              .setFlags(key, archived: false);
          if (session.hasErrors) {
            throw StateError(session.archiveFailureMessage);
          }
          return null;
        }
      }
      try {
        await ref
            .read(lanesControllerProvider(key.serverId).notifier)
            .archiveLane(fresh, restore: !archived);
      } on BridgeArchiveException {
        await ref
            .read(sessionPreferencesProvider.notifier)
            .setFlags(key, archived: false);
        rethrow;
      }
      await ref
          .read(sessionPreferencesProvider.notifier)
          .setFlags(key, archived: false);
    } else {
      if (current.backend == AgentBackendId.codex) {
        throw StateError(
          'Codex chưa báo hỗ trợ lưu trữ phiên trên server. Hãy kết nối lại để cập nhật.',
        );
      }
      if (bulk && current.backend == AgentBackendId.opencode) {
        throw StateError(
          'opencode cũ chưa hỗ trợ lưu trữ phía server; đã bỏ qua.',
        );
      }
      await ref
          .read(sessionPreferencesProvider.notifier)
          .setFlags(key, archived: archived);
    }
    return null;
  }

  Future<String?> forceArchive(SessionKey key, Lane lane) async {
    final current =
        ref.read(allBackendLanesProvider(key.serverId)).lanes[lane.key] ?? lane;
    final shared = ref.read(laneClientProvider(key.serverId));
    final client = sessionClientFor(shared, current);
    if (client == null) throw StateError('Server chưa kết nối.');
    if (!capabilitiesFor(client, current.id).forceArchive) {
      throw StateError('Server cũ chưa hỗ trợ đóng phiên.');
    }
    if (current.backend == AgentBackendId.opencode) {
      final bridge = shared is MultiAgentClient ? shared.bridge : null;
      final closed = bridge?.forceCloseTree == true
          ? await bridge!.archiveSession(current.id, true, force: true)
          : null;
      if (closed != null) {
        _updateOpenCodeArchive(key, current, closed);
      } else {
        try {
          await client.abort(current.id, directory: current.directory);
        } catch (_) {
          // The turn may already be gone; archive still has to proceed.
        }
        await ref
            .read(lanesControllerProvider(key.serverId).notifier)
            .archiveLane(current, restore: false);
      }
      await ref
          .read(sessionPreferencesProvider.notifier)
          .setFlags(key, archived: false);
      if (closed != null && closed.hasErrors) {
        throw StateError(closed.archiveFailureMessage);
      }
      return closed?.archiveWarningMessage;
    }
    if (client is! BridgeSessionClient) {
      throw StateError('Server cũ chưa hỗ trợ đóng phiên.');
    }
    final closed = await client.bridge.archiveSession(
      client.local(current.id),
      true,
      force: true,
    );
    ref
        .read(lanesControllerProvider(key.serverId).notifier)
        .updateBridgeSession(client.normalizeSession(closed));
    await ref
        .read(sessionPreferencesProvider.notifier)
        .setFlags(key, archived: false);
    if (closed.hasErrors) throw StateError(closed.archiveFailureMessage);
    return closed.archiveWarningMessage;
  }

  void _updateOpenCodeArchive(SessionKey key, Lane lane, BridgeSession closed) {
    ref
        .read(lanesControllerProvider(key.serverId).notifier)
        .updateBridgeSession(
          OpencodeSession(
            id: lane.id,
            directory: lane.directory,
            projectId: lane.projectId,
            title: lane.title,
            updatedAt: closed.updatedAt,
            archivedAt: closed.archived == true
                ? closed.archivedAt ?? DateTime.now().toUtc()
                : null,
          ),
          archived: closed.archived,
        );
  }
}
