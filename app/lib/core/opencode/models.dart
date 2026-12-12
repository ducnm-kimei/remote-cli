import '../agents/agent_backend_id.dart';
import '../agents/project_label.dart';
import '../bridge/models.dart' show BackgroundWork;

Map<String, dynamic> jsonObject(Object? value) => value is Map
    ? {
        for (final entry in value.entries)
          if (entry.key is String) entry.key as String: entry.value,
      }
    : const {};

String? jsonString(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

DateTime? jsonTime(Object? value) {
  if (value is! num || !value.isFinite || value.abs() > 8640000000000000) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true);
}

DateTime? responseTime(Object? value) {
  final at = value is String ? DateTime.tryParse(value) : jsonTime(value);
  return at != null && at.millisecondsSinceEpoch > 0 ? at.toUtc() : null;
}

/// An original, verified final response. Receipt/activity clocks never enter it.
class AssistantResponse {
  const AssistantResponse({
    required this.id,
    required this.at,
    this.previousIds = const [],
  });
  final String id;
  final DateTime at;
  final List<String> previousIds;

  static AssistantResponse? fromJson(Map<String, dynamic> json) {
    final id = jsonString(json['lastAssistantResponseId']);
    final at = responseTime(json['lastAssistantResponseAt']);
    return id == null || at == null
        ? null
        : AssistantResponse(
            id: id,
            at: at,
            previousIds: json['assistantResponseIds'] is List
                ? List.unmodifiable(
                    (json['assistantResponseIds'] as List)
                        .whereType<String>()
                        .take(64),
                  )
                : const [],
          );
  }

  Map<String, dynamic> toJson() => {
    'lastAssistantResponseId': id,
    'lastAssistantResponseAt': at.toIso8601String(),
    if (previousIds.isNotEmpty) 'assistantResponseIds': previousIds,
  };

  AssistantResponse advance(AssistantResponse? incoming) =>
      incoming != null &&
          incoming.id != id &&
          !previousIds.contains(incoming.id) &&
          incoming.at.isAfter(at)
      ? AssistantResponse(
          id: incoming.id,
          at: incoming.at,
          previousIds: List.unmodifiable(
            {id, ...previousIds, ...incoming.previousIds}.take(64),
          ),
        )
      : this;
}

class OpencodeProject {
  OpencodeProject({
    required this.id,
    required this.worktree,
    List<String> sandboxes = const [],
    this.projectRoot,
  }) : sandboxes = List.unmodifiable(sandboxes);

  final String id;
  final String worktree;
  final List<String> sandboxes;
  final String? projectRoot;

  // Workflow worktrees can outlive the first worktree registered by OpenCode.
  // Recover the repository path without checking the remote filesystem.
  String get rootDirectory =>
      normalizeProjectDirectory(worktree, projectRoot: projectRoot);

  String get name {
    final parts = rootDirectory
        .split(RegExp(r'[/\\]'))
        .where((part) => part.isNotEmpty);
    return parts.lastOrNull ??
        (worktree.isEmpty ? 'Project chưa rõ' : worktree);
  }

  factory OpencodeProject.fromJson(Map<String, dynamic> json) {
    final directory =
        jsonString(json['worktree']) ?? jsonString(json['directory']) ?? '';
    return OpencodeProject(
      id: jsonString(json['id']) ?? directory,
      worktree: directory,
      projectRoot: jsonString(json['projectRoot']),
      sandboxes: json['sandboxes'] is List
          ? (json['sandboxes'] as List)
                .whereType<String>()
                .where((path) => path.isNotEmpty)
                .toList()
          : const [],
    );
  }
}

class OpencodeSession {
  const OpencodeSession({
    required this.id,
    this.projectId = '',
    this.directory = '',
    this.parentId,
    this.parentSessionId,
    this.treeParentId,
    this.treeParentVerified = false,
    this.title = 'Lane chưa có tiêu đề',
    this.updatedAt,
    this.createdAt,
    this.lastAssistantResponse,
    this.archivedAt,
    this.backend = AgentBackendId.opencode,
    this.projectRoot,
    this.model,
    this.backgroundWork = BackgroundWork.none,
  });

  final String id;
  final String projectId;
  final BackgroundWork backgroundWork;
  final String directory;
  final String? parentId;
  final String? parentSessionId;
  final String? treeParentId;
  final bool treeParentVerified;
  final String title;
  final DateTime? updatedAt;
  final DateTime? createdAt;
  final AssistantResponse? lastAssistantResponse;
  final DateTime? archivedAt;
  final AgentBackendId backend;
  final String? projectRoot;
  final String? model;

  factory OpencodeSession.fromJson(Map<String, dynamic> json) {
    final time = jsonObject(json['time']);
    final location = jsonObject(json['location']);
    final opener = jsonObject(jsonObject(json['metadata'])['rcParent']);
    final openerBackend = AgentBackendId.parse(opener['backend']);
    final openerId = jsonString(opener['id']);
    return OpencodeSession(
      id: jsonString(json['id']) ?? '',
      projectId: jsonString(json['projectID']) ?? '',
      projectRoot: jsonString(json['projectRoot']),
      directory:
          jsonString(json['directory']) ??
          jsonString(location['directory']) ??
          '',
      parentId: jsonString(json['parentID']),
      parentSessionId:
          jsonString(json['parentSessionId']) ??
          (openerBackend == null || openerId == null
              ? null
              : openerId.startsWith('${openerBackend.name}:')
              ? openerId
              : '${openerBackend.name}:$openerId'),
      treeParentId: jsonString(json['treeParentId']),
      treeParentVerified: json['treeParentVerified'] == true,
      backend: AgentBackendId.parse(json['backend']) ?? AgentBackendId.opencode,
      title: jsonString(json['title']) ?? 'Lane chưa có tiêu đề',
      updatedAt: jsonTime(time['updated']) ?? jsonTime(time['created']),
      createdAt: responseTime(time['created']),
      lastAssistantResponse: AssistantResponse.fromJson(json),
      archivedAt: time['archived'] is num && (time['archived'] as num) > 0
          ? jsonTime(time['archived'])
          : null,
      backgroundWork: BackgroundWork.fromJson(json['backgroundWork']),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'projectID': projectId,
    'directory': directory,
    if (projectRoot != null) 'projectRoot': projectRoot,
    if (model != null) 'model': model,
    if (backgroundWork.active) 'backgroundWork': backgroundWork.toJson(),
    'title': title,
    if (backend != AgentBackendId.opencode) 'backend': backend.name,
    if (parentId != null) 'parentID': parentId,
    if (parentSessionId != null) 'parentSessionId': parentSessionId,
    if (treeParentId != null || treeParentVerified)
      'treeParentId': treeParentId,
    if (treeParentVerified) 'treeParentVerified': true,
    ...?lastAssistantResponse?.toJson(),
    if (updatedAt != null || createdAt != null || archivedAt != null)
      'time': {
        if (createdAt != null) 'created': createdAt!.millisecondsSinceEpoch,
        if (updatedAt != null) 'updated': updatedAt!.millisecondsSinceEpoch,
        if (archivedAt != null) 'archived': archivedAt!.millisecondsSinceEpoch,
      },
  };
}

class OpencodeSessionStatus {
  const OpencodeSessionStatus({
    this.type = 'idle',
    this.message,
    this.actionReason,
  });

  final String type;
  final String? message;
  final String? actionReason;

  bool get isBusy => type == 'busy' || type == 'retry';
  bool get isFreeTierLimited =>
      type == 'retry' &&
      (actionReason == 'free_tier_limit' ||
          (message?.toLowerCase().contains('free usage exceeded') ?? false));

  factory OpencodeSessionStatus.fromJson(Map<String, dynamic> json) =>
      OpencodeSessionStatus(
        type: jsonString(json['type']) ?? 'idle',
        message: jsonString(json['message']),
        actionReason: jsonString(jsonObject(json['action'])['reason']),
      );
}

// The lane list only needs the shared identity fields of permission/question requests.
class PendingRequest {
  const PendingRequest({
    required this.id,
    required this.sessionId,
    this.data = const {},
  });

  final String id;
  final String sessionId;
  final Map<String, dynamic> data;

  Map<String, dynamic> toJson() => {...data, 'id': id, 'sessionID': sessionId};

  factory PendingRequest.fromJson(Map<String, dynamic> json) => PendingRequest(
    id: jsonString(json['id']) ?? jsonString(json['requestID']) ?? '',
    sessionId: jsonString(json['sessionID']) ?? '',
    data: Map.unmodifiable(json),
  );
}
