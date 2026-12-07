import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/project_label.dart';
import '../../core/agents/session_classification.dart';
export '../../core/agents/session_classification.dart';
import '../../core/opencode/models.dart';
import '../../core/opencode/todo.dart';

enum LaneStatus { idle, busy, error }

class Lane {
  const Lane({
    required this.id,
    required this.title,
    required this.directory,
    required this.projectId,
    required this.updatedAt,
    this.status = LaneStatus.idle,
    this.pendingPermission = 0,
    this.pendingQuestion = 0,
    this.lastError,
    this.busySince,
    this.archivedAt,
    this.activity,
    this.todos = const [],
    this.lastActivityAt,
    this.staleNotices = const [],
    this.backend = AgentBackendId.opencode,
    this.accountId,
    this.accountLabel,
    this.terminalActive = false,
    this.origin,
    this.sessionState,
    this.remoteArchived,
    this.archivedBy,
    this.restoredAt,
    this.liveOnTerminal,
    this.liveKind,
    this.parentSessionId,
    this.waitingFor,
  });

  final String id;
  final AgentBackendId backend;
  final String? accountId;
  final String? accountLabel;
  final bool terminalActive;
  final SessionOrigin? origin;
  final AgentSessionState? sessionState;
  final bool? remoteArchived;
  final String? archivedBy;
  final DateTime? restoredAt;
  final bool? liveOnTerminal;
  final String? liveKind;
  final String? parentSessionId;
  final String? waitingFor;
  String get key =>
      backend == AgentBackendId.opencode || id.startsWith('${backend.name}:')
      ? id
      : '${backend.name}:$id';
  final String title;
  final String directory;
  final String projectId;
  final LaneStatus status;
  final int pendingPermission;
  final int pendingQuestion;
  final DateTime updatedAt;
  final String? lastError;
  final DateTime? busySince;
  final DateTime? archivedAt;
  final String? activity;
  final List<OpencodeTodo> todos;
  final DateTime? lastActivityAt;
  final List<StaleLaneNotice> staleNotices;

  bool get needsAttention => pendingPermission > 0 || pendingQuestion > 0;
  bool get isWaiting =>
      needsAttention || sessionState == AgentSessionState.waiting;
  bool get isRunning => liveOnTerminal != null && sessionState != null
      ? sessionState == AgentSessionState.running
      : status == LaneStatus.busy ||
            terminalActive ||
            sessionState == AgentSessionState.running;
  bool get countsAsRunning =>
      backend == AgentBackendId.opencode ||
          origin == null ||
          sessionState == null
      ? status == LaneStatus.busy
      : isRunning && !isWaiting;

  Lane copyWith({
    String? title,
    String? directory,
    String? projectId,
    LaneStatus? status,
    int? pendingPermission,
    int? pendingQuestion,
    DateTime? updatedAt,
    String? lastError,
    DateTime? busySince,
    bool clearError = false,
    DateTime? archivedAt,
    bool restore = false,
    String? activity,
    bool clearActivity = false,
    List<OpencodeTodo>? todos,
    DateTime? lastActivityAt,
    List<StaleLaneNotice>? staleNotices,
    AgentBackendId? backend,
    String? accountId,
    String? accountLabel,
    bool? terminalActive,
    SessionOrigin? origin,
    AgentSessionState? sessionState,
    bool? remoteArchived,
    String? archivedBy,
    DateTime? restoredAt,
    bool? liveOnTerminal,
    String? liveKind,
    String? parentSessionId,
    String? waitingFor,
    bool clearWaitingFor = false,
  }) => Lane(
    id: id,
    backend: backend ?? this.backend,
    accountId: accountId ?? this.accountId,
    accountLabel: accountLabel ?? this.accountLabel,
    terminalActive: terminalActive ?? this.terminalActive,
    origin: origin ?? this.origin,
    sessionState: sessionState ?? this.sessionState,
    remoteArchived: remoteArchived ?? this.remoteArchived,
    archivedBy: archivedBy ?? this.archivedBy,
    restoredAt: restoredAt ?? this.restoredAt,
    liveOnTerminal: liveOnTerminal ?? this.liveOnTerminal,
    liveKind: liveKind ?? this.liveKind,
    parentSessionId: parentSessionId ?? this.parentSessionId,
    waitingFor: clearWaitingFor ? null : waitingFor ?? this.waitingFor,
    title: title ?? this.title,
    directory: directory ?? this.directory,
    projectId: projectId ?? this.projectId,
    status: status ?? this.status,
    pendingPermission: pendingPermission ?? this.pendingPermission,
    pendingQuestion: pendingQuestion ?? this.pendingQuestion,
    updatedAt: updatedAt ?? this.updatedAt,
    lastError: clearError ? null : lastError ?? this.lastError,
    busySince: busySince ?? this.busySince,
    archivedAt: restore ? null : archivedAt ?? this.archivedAt,
    activity: clearActivity ? null : activity ?? this.activity,
    todos: todos ?? this.todos,
    lastActivityAt: lastActivityAt ?? this.lastActivityAt,
    staleNotices: staleNotices ?? this.staleNotices,
  );
}

class StaleLaneNotice {
  const StaleLaneNotice({required this.text, required this.at, this.runId});

  final String text;
  final DateTime at;
  final String? runId;
}

int compareLanes(Lane a, Lane b) {
  int priority(Lane lane) => lane.needsAttention
      ? 0
      : lane.status == LaneStatus.busy
      ? 1
      : 2;
  final order = priority(a).compareTo(priority(b));
  if (order != 0) return order;
  final recent = b.updatedAt.compareTo(a.updatedAt);
  return recent != 0 ? recent : a.id.compareTo(b.id);
}

class LaneGroup {
  const LaneGroup(this.project, this.lanes);

  final OpencodeProject project;
  final List<Lane> lanes;
}

class LaneState {
  LaneState({
    List<OpencodeProject> projects = const [],
    Map<String, Lane> lanes = const {},
    Map<String, String> permissions = const {},
    Map<String, String> questions = const {},
    Map<String, Map<String, dynamic>> permissionDetails = const {},
    Map<String, Map<String, dynamic>> questionDetails = const {},
    Set<String> childSessionIds = const {},
    Map<String, String> sessionParents = const {},
    this.isLoading = false,
    this.hasSnapshot = false,
    this.reconnecting = false,
    this.error,
  }) : projects = List.unmodifiable(projects),
       lanes = Map.unmodifiable(lanes),
       permissions = Map.unmodifiable(permissions),
       questions = Map.unmodifiable(questions),
       permissionDetails = Map.unmodifiable(permissionDetails),
       questionDetails = Map.unmodifiable(questionDetails),
       childSessionIds = Set.unmodifiable(childSessionIds),
       sessionParents = Map.unmodifiable(sessionParents);

  final List<OpencodeProject> projects;
  final Map<String, Lane> lanes;
  final Map<String, String> permissions;
  final Map<String, String> questions;
  final Map<String, Map<String, dynamic>> permissionDetails;
  final Map<String, Map<String, dynamic>> questionDetails;
  final Set<String> childSessionIds;
  final Map<String, String> sessionParents;
  final bool isLoading;
  final bool hasSnapshot;
  final bool reconnecting;
  final String? error;

  OpencodeProject? _projectForLane(Lane lane) =>
      projects.where((project) => project.id == lane.projectId).firstOrNull;

  String projectLabel(Lane lane) => sessionProjectLabel(
    lane.backend == AgentBackendId.opencode
        ? _projectForLane(lane)?.rootDirectory ?? lane.directory
        : lane.directory,
  );

  String? worktreeLabel(Lane lane) {
    if (lane.backend != AgentBackendId.opencode) return null;
    final project = _projectForLane(lane);
    final paths =
        [
              if (project != null) ...[project.worktree, ...project.sandboxes],
            ]
            .where(
              (path) =>
                  path != project?.rootDirectory &&
                  (lane.directory == path ||
                      lane.directory.startsWith('$path/')),
            )
            .toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    if (paths.isNotEmpty) {
      return paths.first
          .split(RegExp(r'[/\\]'))
          .where((p) => p.isNotEmpty)
          .last;
    }
    // A newly-created worktree can arrive over SSE before project.updated.
    return RegExp(r'[/\\]\.worktrees[/\\]([^/\\]+)')
        .firstMatch(lane.directory)
        ?.group(1);
  }

  List<Lane> get sortedLanes =>
      List.unmodifiable(lanes.values.toList()..sort(compareLanes));

  List<LaneGroup> get groups {
    final sorted = sortedLanes;
    final result = projects
        .map(
          (project) => LaneGroup(
            project,
            List.unmodifiable(
              sorted.where((lane) => lane.projectId == project.id),
            ),
          ),
        )
        .where((group) => group.lanes.isNotEmpty)
        .toList();
    result.sort((a, b) => compareLanes(a.lanes.first, b.lanes.first));
    return List.unmodifiable(result);
  }

  LaneState copyWith({
    List<OpencodeProject>? projects,
    Map<String, Lane>? lanes,
    Map<String, String>? permissions,
    Map<String, String>? questions,
    Map<String, Map<String, dynamic>>? permissionDetails,
    Map<String, Map<String, dynamic>>? questionDetails,
    Set<String>? childSessionIds,
    Map<String, String>? sessionParents,
    bool? isLoading,
    bool? hasSnapshot,
    bool? reconnecting,
    String? error,
    bool clearError = false,
  }) => LaneState(
    projects: projects ?? this.projects,
    lanes: lanes ?? this.lanes,
    permissions: permissions ?? this.permissions,
    questions: questions ?? this.questions,
    permissionDetails: permissionDetails ?? this.permissionDetails,
    questionDetails: questionDetails ?? this.questionDetails,
    childSessionIds: childSessionIds ?? this.childSessionIds,
    sessionParents: sessionParents ?? this.sessionParents,
    isLoading: isLoading ?? this.isLoading,
    hasSnapshot: hasSnapshot ?? this.hasSnapshot,
    reconnecting: reconnecting ?? this.reconnecting,
    error: clearError ? null : error ?? this.error,
  );
}
