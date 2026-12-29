import '../../features/lanes/lane_state.dart';
import '../agents/agent_backend_id.dart';
import '../../features/progress/progress_state.dart';
import '../opencode/chat_models.dart';
import '../opencode/ephemeral_session_registry.dart';
import '../opencode/opencode_event.dart';
import '../opencode/models.dart';
import 'notification_intent.dart';
import 'notification_identity.dart';

class NotificationContext {
  const NotificationContext({
    required this.serverId,
    required this.foreground,
    required this.now,
    this.openLane,
    this.disabledKinds = const {},
    this.lastGentleNotificationAt,
    this.lastAssistantText,
    this.ephemeralSessionIds = const {},
    this.temporaryTitlePrefixes = temporarySessionTitlePrefixes,
    this.handoffTargetIds = const {},
  });

  final String serverId;
  final bool foreground;
  final DateTime now;
  final NotificationPayload? openLane;
  final Set<NotificationKind> disabledKinds;
  // Retained for notification probes; completions now deduplicate by run.
  final DateTime? lastGentleNotificationAt;
  final String? lastAssistantText;
  final Set<String> ephemeralSessionIds;
  final Set<String> temporaryTitlePrefixes;
  final Set<String> handoffTargetIds;
}

String assistantPreview(String text) {
  final conclusion = text.trim().split(RegExp(r'\n\s*\n')).last.trim();
  return String.fromCharCodes(
    conclusion.replaceAll(RegExp(r'\s+'), ' ').runes.take(140),
  );
}

String friendlyPermission(PermissionRequest request) {
  final label = switch (request.permission) {
    'bash' => 'Chạy lệnh',
    'edit' || 'apply_patch' => 'Sửa file',
    'write' => 'Tạo/ghi file',
    'external_directory' => 'Truy cập thư mục ngoài project',
    'read' => 'Đọc file',
    'webfetch' => 'Tải trang web',
    'websearch' => 'Tìm trên web',
    'doom_loop' => 'Agent lặp lại cùng thao tác',
    'task' => 'Chạy agent con',
    _ => request.permission,
  };
  final detail =
      jsonString(request.metadata['command']) ??
      jsonString(request.metadata['filepath']) ??
      jsonString(request.metadata['path']) ??
      request.patterns.join(', ');
  return detail.isEmpty ? label : '$label: $detail';
}

List<NotificationAction> questionActions(
  QuestionRequest request, {
  required NotificationPayload target,
  required String directory,
}) {
  if (request.id.isEmpty ||
      directory.isEmpty ||
      request.questions.length != 1) {
    return const [];
  }
  final question = request.questions.single;
  if (question.multiple ||
      question.options.length > 3 ||
      question.options.any((option) => option.label.isEmpty)) {
    return const [];
  }
  return [
    for (final option in question.options)
      NotificationAction(
        title: option.label,
        response: PendingNotificationAction(
          target: target,
          kind: NotificationKind.question,
          requestId: request.id,
          directory: directory,
          value: option.label,
        ),
      ),
  ];
}

// Pure: no clock, mutable cooldown, platform or I/O. Use the lane reducer's states.
class NotificationPolicy {
  const NotificationPolicy();

  NotificationIntent? evaluate({
    required OpencodeEvent event,
    required LaneState before,
    required LaneState after,
    required NotificationContext context,
  }) {
    final sessionId = event.sessionID;
    if (sessionId == null ||
        sessionId.isEmpty ||
        context.ephemeralSessionIds.contains(sessionId)) {
      return null;
    }
    final lane = after.lanes[sessionId] ?? before.lanes[sessionId];
    final target = NotificationPayload(
      serverId: context.serverId,
      sessionId: sessionId,
      backend: lane?.backend ?? AgentBackendId.opencode,
    );
    if (context.foreground &&
        context.openLane?.serverId == target.serverId &&
        context.openLane?.sessionId == target.sessionId) {
      return null;
    }
    if (isTemporarySessionTitle(
      lane?.title ?? jsonString(jsonObject(event.properties['info'])['title']),
      prefixes: context.temporaryTitlePrefixes,
    )) {
      return null;
    }
    final directory = lane?.directory ?? event.directory ?? '';
    final laneTitle = lane?.title ?? 'Lane $sessionId';
    NotificationKind kind;
    String title;
    String body;
    String? requestId;
    List<NotificationAction> actions = const [];
    switch (event.type) {
      case 'todo.updated':
        if (lane == null ||
            lane.status != LaneStatus.busy ||
            event.todos == null ||
            after.childSessionIds.contains(sessionId) ||
            before.childSessionIds.contains(sessionId)) {
          return null;
        }
        final progress = ProgressSnapshot(event.todos!);
        final change = ProgressChange.between(
          ProgressSnapshot(before.lanes[sessionId]?.todos ?? const []),
          progress,
        );
        // A finished checklist is not the agent's final response. Wait for idle.
        if (!change.reportable || progress.isComplete) return null;
        kind = NotificationKind.progress;
        title = progress.current == null
            ? '▶ $laneTitle · ${progress.label}'
            : '▶ $laneTitle · Bước ${progress.step}/${progress.total}: ${progress.current!.content}';
        body = change.finishedLabel;
      case 'lane.handoff':
        kind = NotificationKind.handoff;
        title =
            '🔁 ${event.properties['title'] ?? laneTitle}: đã tóm tắt và tiếp tục ở lane mới';
        body = 'Chạm để mở lane mới.';
      case 'session.created':
        if (context.handoffTargetIds.contains(sessionId) ||
            jsonObject(event.properties['info'])['parentID'] != null ||
            after.childSessionIds.contains(sessionId) ||
            lane == null ||
            lane.createdAt == null ||
            context.now.difference(lane.createdAt!).abs() >
                const Duration(minutes: 5) ||
            before.lanes.containsKey(sessionId)) {
          return null;
        }
        kind = NotificationKind.created;
        final project = after.projects
            .where((p) => p.id == lane.projectId)
            .firstOrNull;
        title = '🆕 ${project?.name ?? 'Project'}';
        body = 'Lane mới: $laneTitle';
      case 'session.status' || 'session.idle':
        if (before.lanes[sessionId]?.status != LaneStatus.busy ||
            after.lanes[sessionId]?.status != LaneStatus.idle) {
          return null;
        }
        if (lane?.backend == AgentBackendId.codex &&
            after.lanes[sessionId]?.sessionState !=
                AgentSessionState.finished) {
          return null;
        }
        kind = NotificationKind.idle;
        title = '✅ Đã xong · $laneTitle';
        body = assistantPreview(
          context.lastAssistantText ?? 'Agent đã hoàn tất.',
        );
      case 'permission.asked':
        final request = PermissionRequest.fromJson(event.properties);
        if (request.id.isEmpty) return null;
        kind = NotificationKind.permission;
        requestId = request.id;
        title = '⚠️ Xin quyền · $laneTitle';
        body = friendlyPermission(request);
        if (request.id.isNotEmpty && directory.isNotEmpty) {
          actions = [
            for (final reply in const {
              'once': 'Cho phép lần này',
              'always': 'Luôn cho phép',
              'reject': 'Từ chối',
            }.entries)
              if (request.allowsReply(PermissionReply.values.byName(reply.key)))
                NotificationAction(
                  title: reply.value,
                  response: PendingNotificationAction(
                    target: target,
                    kind: kind,
                    requestId: request.id,
                    directory: directory,
                    value: reply.key,
                  ),
                ),
          ];
        }
      case 'question.asked':
        final request = QuestionRequest.fromJson(event.properties);
        if (request.id.isEmpty) return null;
        final question = request.questions.firstOrNull;
        kind = NotificationKind.question;
        requestId = request.id;
        title = '❓ Agent hỏi · $laneTitle';
        body = question?.question ?? 'Mở lane để trả lời.';
        actions = questionActions(
          request,
          target: target,
          directory: directory,
        );
      case 'session.error':
        kind = NotificationKind.error;
        requestId = jsonString(event.properties['requestID']);
        title = '❌ $laneTitle';
        body =
            opencodeError(event.properties['error']) ??
            lane?.lastError ??
            'Agent gặp lỗi.';
      case 'session.stale':
        kind = NotificationKind.stale;
        final threshold = event.properties['thresholdMinutes'];
        title =
            '⏹ $laneTitle: đã tự dừng vì không phản hồi ${threshold is int ? threshold : 60} phút';
        body = '';
      default:
        return null;
    }
    if (context.disabledKinds.contains(kind)) return null;
    if (context.foreground &&
        kind != NotificationKind.question &&
        kind != NotificationKind.permission &&
        kind != NotificationKind.error &&
        kind != NotificationKind.stale) {
      return null;
    }
    return NotificationIntent(
      kind: kind,
      target: target,
      title: title,
      body: body,
      actions: actions,
      requestId: requestId,
      runId:
          kind == NotificationKind.idle ||
              kind == NotificationKind.error ||
              kind == NotificationKind.progress ||
              kind == NotificationKind.stale
          ? notificationRunId(event: event, before: before, after: after)
          : null,
      delivery: context.foreground
          ? NotificationDelivery.banner
          : NotificationDelivery.system,
    );
  }
}
