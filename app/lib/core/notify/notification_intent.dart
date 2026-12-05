import 'dart:convert';

import '../agents/agent_backend_id.dart';
import '../agents/backend_capabilities.dart';

enum NotificationKind {
  created,
  idle,
  permission,
  question,
  error,
  handoff,
  progress,
  stale,
}

enum NotificationDelivery { system, banner }

class NotificationPayload {
  const NotificationPayload({
    required this.serverId,
    required this.sessionId,
    this.backend = AgentBackendId.opencode,
  });

  final String serverId;
  final String sessionId;
  final AgentBackendId backend;

  String get laneId =>
      backend == AgentBackendId.opencode ||
          sessionId.startsWith('${backend.name}:')
      ? sessionId
      : backendSessionId(backend, sessionId);

  String get route =>
      '/servers/${Uri.encodeComponent(serverId)}/lanes/${Uri.encodeComponent(laneId)}';
  String get threadIdentifier => jsonEncode([
    serverId,
    sessionId,
    if (backend != AgentBackendId.opencode) backend.name,
  ]);

  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'sessionId': sessionId,
    if (backend != AgentBackendId.opencode) 'backend': backend.name,
  };

  String encode() => jsonEncode(toJson());

  static NotificationPayload? decode(String? value) {
    try {
      final json = jsonDecode(value ?? '');
      if (json is! Map ||
          json['serverId'] is! String ||
          json['sessionId'] is! String ||
          (json['serverId'] as String).isEmpty ||
          (json['sessionId'] as String).isEmpty) {
        return null;
      }
      return NotificationPayload(
        serverId: json['serverId'] as String,
        sessionId: json['sessionId'] as String,
        backend:
            AgentBackendId.parse(json['backend']) ?? AgentBackendId.opencode,
      );
    } on FormatException {
      return null;
    }
  }
}

// A deterministic positive Android/iOS notification ID, also across isolates.
int notificationId(String value) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(value)) {
    hash = ((hash ^ byte) * 0x01000193) & 0x7fffffff;
  }
  return hash;
}

int progressNotificationId(NotificationPayload target) => notificationId(
  jsonEncode([
    target.serverId,
    target.sessionId,
    NotificationKind.progress.name,
    if (target.backend != AgentBackendId.opencode) target.backend.name,
  ]),
);

class PendingNotificationAction {
  const PendingNotificationAction({
    required this.target,
    required this.kind,
    required this.requestId,
    required this.directory,
    required this.value,
  });

  final NotificationPayload target;
  final NotificationKind kind;
  final String requestId;
  final String directory;
  // Permission reply (reject/once/always), or the exact question option label.
  final String value;

  String get requestKey => jsonEncode([
    target.serverId,
    target.sessionId,
    kind.name,
    requestId,
    if (target.backend != AgentBackendId.opencode) target.backend.name,
  ]);
  int get id => notificationId(requestKey);

  String encode() => jsonEncode({
    ...target.toJson(),
    'kind': kind.name,
    'requestId': requestId,
    'directory': directory,
    'value': value,
  });

  static PendingNotificationAction? decode(String? encoded) {
    try {
      final json = jsonDecode(encoded ?? '');
      if (json is! Map) return null;
      final target = NotificationPayload.decode(encoded);
      final kind = NotificationKind.values
          .where((kind) => kind.name == json['kind'])
          .firstOrNull;
      if (target == null ||
          (kind != NotificationKind.permission &&
              kind != NotificationKind.question) ||
          json['requestId'] is! String ||
          (json['requestId'] as String).isEmpty ||
          json['directory'] is! String ||
          (json['directory'] as String).isEmpty ||
          json['value'] is! String ||
          (json['value'] as String).isEmpty ||
          (kind == NotificationKind.permission &&
              !const ['reject', 'once', 'always'].contains(json['value']))) {
        return null;
      }
      return PendingNotificationAction(
        target: target,
        kind: kind!,
        requestId: json['requestId'] as String,
        directory: json['directory'] as String,
        value: json['value'] as String,
      );
    } on FormatException {
      return null;
    }
  }
}

class NotificationAction {
  const NotificationAction({required this.title, required this.response});
  final String title;
  final PendingNotificationAction response;
}

class NotificationIntent {
  const NotificationIntent({
    required this.kind,
    required this.target,
    required this.title,
    required this.body,
    this.actions = const [],
    this.delivery = NotificationDelivery.system,
    this.requestId,
    this.runId,
  });

  final NotificationKind kind;
  final NotificationPayload target;
  String get serverId => target.serverId;
  String get sessionId => target.sessionId;
  final String title;
  final String body;
  final List<NotificationAction> actions;
  final NotificationDelivery delivery;
  final String? requestId;
  final String? runId;
  bool get silent => kind == NotificationKind.progress;
  // Compatibility with notification probes that record gentle delivery times.
  bool get throttled =>
      kind == NotificationKind.created || kind == NotificationKind.idle;
  bool get allowsBanner =>
      kind == NotificationKind.question ||
      kind == NotificationKind.permission ||
      kind == NotificationKind.error ||
      kind == NotificationKind.stale;
  int get id => kind == NotificationKind.progress
      ? progressNotificationId(target)
      : notificationId(
          jsonEncode([
            serverId,
            sessionId,
            kind.name,
            requestId ?? runId,
            if (target.backend != AgentBackendId.opencode) target.backend.name,
          ]),
        );

  NotificationIntent withBody(String body) => NotificationIntent(
    kind: kind,
    target: target,
    title: title,
    body: body,
    actions: actions,
    delivery: delivery,
    requestId: requestId,
    runId: runId,
  );

  @override
  String toString() =>
      'NotificationIntent(${kind.name}, $serverId, $sessionId, $title, $body)';
}
