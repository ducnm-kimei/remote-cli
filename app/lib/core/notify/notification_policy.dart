import '../../features/lanes/lane_state.dart';
import '../opencode/chat_models.dart';
import '../opencode/ephemeral_session_registry.dart';
import '../opencode/opencode_event.dart';
import '../opencode/models.dart';
import 'notification_intent.dart';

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
  // Shared by created/idle for this server + lane; callers update only on delivery.
  final DateTime? lastGentleNotificationAt;
  final String? lastAssistantText;
  final Set<String> ephemeralSessionIds;
  final Set<String> temporaryTitlePrefixes;
  final Set<String> handoffTargetIds;
}

String assistantPreview(String text) =>
    String.fromCharCodes(text.trim().runes.take(140));

String friendlyPermission(PermissionRequest request) {
  final label = switch (request.permission) {
    'bash' => 'Chạy lệnh',
    'edit' || 'write' || 'apply_patch' => 'Sửa file',
    'external_directory' => 'Truy cập thư mục ngoài project',
    'read' => 'Đọc file',
    'webfetch' => 'Truy cập trang web',
    'websearch' => 'Tìm kiếm trên web',
    'doom_loop' => 'Tiếp tục thao tác lặp lại',
    'task' => 'Chạy agent phụ',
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
    final target = NotificationPayload(
      serverId: context.serverId,
      sessionId: sessionId,
    );
    if (context.foreground &&
        context.openLane?.serverId == target.serverId &&
        context.openLane?.sessionId == target.sessionId) {
      return null;
    }
    final lane = after.lanes[sessionId] ?? before.lanes[sessionId];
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
        kind = NotificationKind.idle;
        title = '✅ $laneTitle';
        body = assistantPreview(
          context.lastAssistantText ?? 'Agent đã hoàn tất.',
        );
      case 'permission.asked':
        final request = PermissionRequest.fromJson(event.properties);
        kind = NotificationKind.permission;
        requestId = request.id;
        title = '⚠️ Xin quyền: ${friendlyPermission(request)}';
        body = laneTitle;
        if (request.id.isNotEmpty && directory.isNotEmpty) {
          actions = [
            for (final reply in const {
              'reject': 'Từ chối',
              'once': 'Lần này',
              'always': 'Luôn cho phép',
            }.entries)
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
        final question = request.questions.firstOrNull;
        kind = NotificationKind.question;
        requestId = request.id;
        title =
            '❓ ${question?.header.isNotEmpty == true ? question!.header : 'Agent hỏi'}';
        body = question?.question ?? 'Mở lane để trả lời.';
        actions = questionActions(
          request,
          target: target,
          directory: directory,
        );
      case 'session.error':
        kind = NotificationKind.error;
        title = '❌ $laneTitle';
        body =
            opencodeError(event.properties['error']) ??
            lane?.lastError ??
            'Agent gặp lỗi.';
      default:
        return null;
    }
    if (context.disabledKinds.contains(kind)) return null;
    if ((kind == NotificationKind.created || kind == NotificationKind.idle) &&
        context.lastGentleNotificationAt != null &&
        context.now.difference(context.lastGentleNotificationAt!) <
            const Duration(seconds: 10)) {
      return null;
    }
    return NotificationIntent(
      kind: kind,
      target: target,
      title: title,
      body: body,
      actions: actions,
      requestId: requestId,
      delivery: context.foreground
          ? NotificationDelivery.banner
          : NotificationDelivery.system,
    );
  }
}
