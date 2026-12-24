import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/project_label.dart';
import '../../core/agents/session_classification.dart';
export '../../core/agents/session_classification.dart';
import '../../core/bridge/models.dart' show BackgroundWork;
import '../../core/opencode/models.dart';
import '../../core/opencode/todo.dart';
import 'assistant_response.dart';

enum LaneStatus { idle, busy, error }

class Lane {
  const Lane({
    required this.id,
    required this.title,
    required this.directory,
    required this.projectId,
    required this.updatedAt,
    this.createdAt,
    this.lastAssistantResponse,
    this.responseEvidence = const {},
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
    this.autoArchiveEligible = false,
    this.sessionState,
    this.remoteArchived,
    this.archivedBy,
    this.restoredAt,
    this.liveOnTerminal,
    this.liveKind,
    this.parentSessionId,
    this.treeParentId,
    this.treeParentVerified = false,
    this.waitingFor,
    this.projectRoot,
    this.model,
    this.backgroundWork = BackgroundWork.none,
  });

  final String id;
  final AgentBackendId backend;
  final String? accountId;
  final String? accountLabel;
  final bool terminalActive;
  final SessionOrigin? origin;
  final bool autoArchiveEligible;
  final AgentSessionState? sessionState;
  final bool? remoteArchived;
  final String? archivedBy;
  final DateTime? restoredAt;
  final bool? liveOnTerminal;
  final String? liveKind;
  final String? parentSessionId;
  final String? treeParentId;
  final bool treeParentVerified;
  final String? waitingFor;
  String get key =>
      backend == AgentBackendId.opencode || id.startsWith('${backend.name}:')
      ? id
      : '${backend.name}:$id';
  final String title;
  final String directory;
  final String projectId;
  final String? projectRoot;
  final String? model;
  final BackgroundWork backgroundWork;
  final LaneStatus status;
  final int pendingPermission;
  final int pendingQuestion;
  final DateTime updatedAt;
  final DateTime? createdAt;
  final AssistantResponse? lastAssistantResponse;
  DateTime? get lastAssistantResponseAt => lastAssistantResponse?.at;
  final Map<String, ResponseEvidence> responseEvidence;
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
    String? projectRoot,
    LaneStatus? status,
    int? pendingPermission,
    int? pendingQuestion,
    DateTime? updatedAt,
    DateTime? createdAt,
    AssistantResponse? lastAssistantResponse,
    Map<String, ResponseEvidence>? responseEvidence,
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
    bool? autoArchiveEligible,
    AgentSessionState? sessionState,
    bool? remoteArchived,
    String? archivedBy,
    DateTime? restoredAt,
    bool? liveOnTerminal,
    String? liveKind,
    String? parentSessionId,
    String? treeParentId,
    bool clearTreeParentId = false,
    bool? treeParentVerified,
    String? waitingFor,
    bool clearWaitingFor = false,
    String? model,
    bool clearModel = false,
    BackgroundWork? backgroundWork,
  }) => Lane(
    id: id,
    backend: backend ?? this.backend,
    accountId: accountId ?? this.accountId,
    accountLabel: accountLabel ?? this.accountLabel,
    terminalActive: terminalActive ?? this.terminalActive,
    origin: origin ?? this.origin,
    autoArchiveEligible: autoArchiveEligible ?? this.autoArchiveEligible,
    sessionState: sessionState ?? this.sessionState,
    remoteArchived: remoteArchived ?? this.remoteArchived,
    archivedBy: archivedBy ?? this.archivedBy,
    restoredAt: restoredAt ?? this.restoredAt,
    liveOnTerminal: liveOnTerminal ?? this.liveOnTerminal,
    liveKind: liveKind ?? this.liveKind,
    parentSessionId: parentSessionId ?? this.parentSessionId,
    treeParentId: clearTreeParentId ? null : treeParentId ?? this.treeParentId,
    treeParentVerified: treeParentVerified ?? this.treeParentVerified,
    waitingFor: clearWaitingFor ? null : waitingFor ?? this.waitingFor,
    model: clearModel ? null : model ?? this.model,
    backgroundWork: backgroundWork ?? this.backgroundWork,
    title: title ?? this.title,
    directory: directory ?? this.directory,
    projectId: projectId ?? this.projectId,
    projectRoot: projectRoot ?? this.projectRoot,
    status: status ?? this.status,
    pendingPermission: pendingPermission ?? this.pendingPermission,
    pendingQuestion: pendingQuestion ?? this.pendingQuestion,
    updatedAt: updatedAt ?? this.updatedAt,
    createdAt: this.createdAt ?? createdAt,
    lastAssistantResponse:
        this.lastAssistantResponse?.advance(lastAssistantResponse) ??
        lastAssistantResponse,
    responseEvidence: responseEvidence ?? this.responseEvidence,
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
  final recent = laneResponseTime(b).compareTo(laneResponseTime(a));
  return recent != 0 ? recent : a.key.compareTo(b.key);
}

DateTime laneResponseTime(Lane lane) =>
    lane.lastAssistantResponseAt ??
    lane.createdAt ??
    DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

class LaneGroup {
  const LaneGroup(this.project, this.lanes);

  final OpencodeProject project;
  final List<Lane> lanes;

  int get runningCount => lanes.where((lane) => lane.countsAsRunning).length;
  int get waitingCount => lanes.where((lane) => lane.isWaiting).length;
}

int compareProjectGroups(Iterable<Lane> a, Iterable<Lane> b) {
  DateTime latest(Iterable<Lane> lanes) => lanes
      .map(laneResponseTime)
      .fold(
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        (a, b) => a.isAfter(b) ? a : b,
      );
  return latest(b).compareTo(latest(a));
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
    Map<String, String> displayParents = const {},
    this.isLoading = false,
    this.hasSnapshot = false,
    this.reconnecting = false,
    this.sessionTreeStale = false,
    this.error,
  }) : projects = List.unmodifiable(projects),
       lanes = Map.unmodifiable(lanes),
       permissions = Map.unmodifiable(permissions),
       questions = Map.unmodifiable(questions),
       permissionDetails = Map.unmodifiable(permissionDetails),
       questionDetails = Map.unmodifiable(questionDetails),
       childSessionIds = Set.unmodifiable(childSessionIds),
       sessionParents = Map.unmodifiable(sessionParents),
       displayParents = Map.unmodifiable(displayParents);

  final List<OpencodeProject> projects;
  final Map<String, Lane> lanes;
  final Map<String, String> permissions;
  final Map<String, String> questions;
  final Map<String, Map<String, dynamic>> permissionDetails;
  final Map<String, Map<String, dynamic>> questionDetails;
  final Set<String> childSessionIds;
  final Map<String, String> sessionParents;
  final Map<String, String> displayParents;
  final bool isLoading;
  final bool hasSnapshot;
  final bool reconnecting;

  /// The last session-tree sync failed; shown edges are the last confirmed ones.
  final bool sessionTreeStale;
  final String? error;

  late final Map<String, String> worktreeRoots = Map.unmodifiable({
    for (final project in projects)
      project.rootDirectory: project.rootDirectory,
    for (final project in projects)
      if (project.worktree != project.rootDirectory)
        project.worktree: project.rootDirectory,
    for (final project in projects)
      for (final sandbox in project.sandboxes) sandbox: project.rootDirectory,
    for (final lane in lanes.values)
      if (lane.projectRoot != null)
        lane.directory: normalizeProjectDirectory(lane.projectRoot!),
  });

  String normalizeDirectory(String directory, {String? projectRoot}) =>
      normalizeProjectDirectory(
        directory,
        projectRoot: projectRoot,
        worktreeRoots: worktreeRoots,
      );

  String projectDirectory(Lane lane) =>
      normalizeDirectory(lane.directory, projectRoot: lane.projectRoot);

  String projectLabel(Lane lane) => sessionProjectLabel(projectDirectory(lane));

  List<OpencodeProject> get creationProjects {
    final roots = {
      for (final project in projects) normalizeDirectory(project.worktree),
      for (final lane in lanes.values) projectDirectory(lane),
    }..remove('');
    return [
      for (final root in roots) OpencodeProject(id: root, worktree: root),
    ];
  }

  /// Apply before archive/search filters, including for SSE and older servers.
  List<Lane> get listedLanes {
    final counts = <(AgentBackendId, String?), int>{};
    final recent = lanes.values.toList()
      ..sort((a, b) {
        final order = b.updatedAt.compareTo(a.updatedAt);
        return order != 0 ? order : b.key.compareTo(a.key);
      });
    return [
      for (final lane in recent)
        if (childSessionIds.contains(lane.key) ||
            (counts.update(
                  (lane.backend, lane.accountId),
                  (count) => count + 1,
                  ifAbsent: () => 1,
                ) <=
                50) ||
            lane.isRunning ||
            lane.isWaiting)
          lane,
    ];
  }

  List<Lane> get sortedLanes =>
      List.unmodifiable(lanes.values.toList()..sort(compareLanes));

  List<LaneGroup> get groups {
    final byRoot = <String, List<Lane>>{};
    for (final lane in sortedLanes) {
      if (childSessionIds.contains(lane.key)) continue;
      (byRoot[projectDirectory(lane)] ??= []).add(lane);
    }
    final result = [
      for (final entry in byRoot.entries)
        LaneGroup(
          OpencodeProject(id: entry.key, worktree: entry.key),
          List.unmodifiable(entry.value),
        ),
    ];
    result.sort((a, b) {
      final order = compareProjectGroups(a.lanes, b.lanes);
      return order != 0
          ? order
          : a.project.worktree.compareTo(b.project.worktree);
    });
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
    Map<String, String>? displayParents,
    bool? isLoading,
    bool? hasSnapshot,
    bool? reconnecting,
    bool? sessionTreeStale,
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
    displayParents: displayParents ?? this.displayParents,
    isLoading: isLoading ?? this.isLoading,
    hasSnapshot: hasSnapshot ?? this.hasSnapshot,
    reconnecting: reconnecting ?? this.reconnecting,
    sessionTreeStale: sessionTreeStale ?? this.sessionTreeStale,
    error: clearError ? null : error ?? this.error,
  );
}
