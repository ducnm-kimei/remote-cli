import '../../core/opencode/models.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/models.dart' show BackgroundWork;
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/chat_models.dart';
import '../progress/progress_state.dart';
import 'lane_state.dart';
import 'assistant_response.dart';

DateTime _latest(DateTime a, DateTime? b) => b != null && b.isAfter(a) ? b : a;

bool _temporarySessionTitle(String? title) {
  final value = title?.trim() ?? '';
  return value.isEmpty ||
      value == 'Claude Code' ||
      value == 'Antigravity' ||
      value.startsWith('Claude Code · ');
}

bool _activityEvent(String type) =>
    type.startsWith('message.') ||
    type.startsWith('permission.') ||
    type.startsWith('question.') ||
    type.startsWith('tool.') ||
    const {
      'session.status',
      'session.idle',
      'session.error',
      'todo.updated',
    }.contains(type);

DateTime? _activityTime(OpencodeEvent event) {
  if (!_activityEvent(event.type)) return null;
  if (event.type != 'message.updated') return event.receivedAt;
  final time = jsonObject(jsonObject(event.properties['info'])['time']);
  return [
    jsonTime(time['created']),
    jsonTime(time['completed']),
    event.receivedAt,
  ].whereType<DateTime>().fold<DateTime?>(
    null,
    (latest, candidate) =>
        latest == null ? candidate : _latest(latest, candidate),
  );
}

String? _rootSessionId(String id, Map<String, String> parents) {
  final visited = <String>{};
  while (visited.add(id)) {
    final parent = parents[id];
    if (parent == null) return id;
    id = parent;
  }
  // Invalid ancestry must neither loop forever nor refresh an unrelated lane.
  return null;
}

OpencodeProject projectForSession(
  List<OpencodeProject> projects,
  OpencodeSession session,
) {
  final byId = projects
      .where((project) => project.id == session.projectId)
      .firstOrNull;
  if (byId != null) return byId;
  final byPath = <({OpencodeProject project, int length})>[];
  for (final project in projects) {
    final matching =
        [
          project.worktree,
          if (session.backend == AgentBackendId.opencode) project.rootDirectory,
          ...project.sandboxes,
        ].where(
          (path) =>
              path.isNotEmpty &&
              (path == session.directory ||
                  (path != '/' && session.directory.startsWith('$path/'))),
        );
    if (matching.isEmpty) continue;
    final length = session.backend == AgentBackendId.opencode
        ? matching.map((path) => path.length).reduce((a, b) => a > b ? a : b)
        : project.worktree.length;
    byPath.add((project: project, length: length));
  }
  byPath.sort((a, b) => b.length.compareTo(a.length));
  return byPath.firstOrNull?.project ??
      OpencodeProject(
        id: session.projectId.isNotEmpty
            ? session.projectId
            : session.directory,
        worktree: session.directory,
      );
}

bool _withinNativeWorkspace(String directory, String? parentDirectory) {
  if (directory.isEmpty) return true;
  if (parentDirectory == null || parentDirectory.isEmpty) return false;
  final root = parentDirectory.replaceFirst(RegExp(r'/+$'), '');
  return directory == root || directory.startsWith('$root/');
}

bool _nativeWorker(OpencodeSession session, String? parentDirectory) =>
    session.backend == AgentBackendId.opencode &&
    session.parentId != null &&
    session.parentSessionId == null &&
    session.treeParentId == null &&
    !session.treeParentVerified &&
    (session is! AccountSession ||
        (session.source.parentSessionId == null &&
            session.source.treeParentId == null &&
            !session.source.treeParentVerified)) &&
    _withinNativeWorkspace(session.directory, parentDirectory);

LaneState laneSnapshot({
  required List<OpencodeProject> projects,
  required List<OpencodeSession> sessions,
  required Map<String, OpencodeSessionStatus> statuses,
  required List<PendingRequest> permissions,
  required List<PendingRequest> questions,
  required LaneState previous,
  Map<String, DateTime> activityAt = const {},
  DateTime? now,
}) {
  final observedAt = now ?? DateTime.now().toUtc();
  final permissionMap = {
    for (final request in permissions) request.id: request.sessionId,
  };
  final questionMap = {
    for (final request in questions) request.id: request.sessionId,
  };
  final allProjects = {for (final project in projects) project.id: project};
  final sessionParents = {
    for (final session in sessions)
      if (session.parentId != null) session.id: session.parentId!,
  };
  final rootActivityAt = {...activityAt};
  for (final session in sessions) {
    if (session.parentId == null || statuses[session.id]?.isBusy != true) {
      continue;
    }
    final rootId = _rootSessionId(session.id, sessionParents);
    final childActivityAt = activityAt[session.id];
    if (rootId != null && childActivityAt != null) {
      rootActivityAt[rootId] = _latest(childActivityAt, rootActivityAt[rootId]);
    }
  }
  final directories = {
    for (final session in sessions) session.id: session.directory,
  };
  final workers = {
    for (final session in sessions)
      if (_nativeWorker(session, directories[session.parentId])) session.id,
  };
  final lanes = <String, Lane>{};
  for (final session in sessions) {
    if (workers.contains(session.id) || session.id.isEmpty) continue;
    final project = projectForSession(allProjects.values.toList(), session);
    allProjects[project.id] = project;
    final old = previous.lanes[session.id];
    final busy = statuses[session.id]?.isBusy ?? false;
    final lastError = busy ? null : old?.lastError;
    lanes[session.id] = Lane(
      id: session.id,
      backend: session.backend,
      accountId: session is AccountSession ? session.source.account : null,
      accountLabel: session is AccountSession
          ? session.source.accountLabel
          : null,
      terminalActive: statuses[session.id]?.type == 'active',
      origin: session is AccountSession ? session.source.origin : null,
      autoArchiveEligible:
          session is AccountSession && session.source.autoArchiveEligible,
      sessionState: session is AccountSession ? session.source.state : null,
      remoteArchived: session is AccountSession
          ? session.source.archived
          : null,
      archivedBy: session is AccountSession ? session.source.archivedBy : null,
      restoredAt: session is AccountSession ? session.source.restoredAt : null,
      liveOnTerminal: session is AccountSession
          ? session.source.liveOnTerminal
          : null,
      liveKind: session is AccountSession ? session.source.liveKind : null,
      parentSessionId: session is AccountSession
          ? jsonString(session.toJson()['parentSessionId']) ?? session.parentId
          : session.parentSessionId ?? session.parentId ?? old?.parentSessionId,
      treeParentId: session is AccountSession
          ? session.source.treeParentId ??
                (session.source.treeParentIncomplete ? old?.treeParentId : null)
          : session.treeParentId ??
                (session.treeParentVerified ? null : old?.treeParentId),
      treeParentVerified: session is AccountSession
          ? !session.source.treeParentIncomplete ||
                (old?.treeParentVerified ?? false)
          : session.treeParentVerified || (old?.treeParentVerified ?? false),
      waitingFor: session is AccountSession ? session.source.waitingFor : null,
      backgroundWork: session.backgroundWork,
      title: session.title,
      model: session.model,
      directory: session.directory.isEmpty
          ? project.worktree
          : session.directory,
      projectId: project.id,
      projectRoot: session.projectRoot,
      updatedAt: _latest(
        session.updatedAt ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        old?.updatedAt,
      ),
      createdAt: old?.createdAt ?? session.createdAt,
      lastAssistantResponse:
          old?.lastAssistantResponse?.advance(session.lastAssistantResponse) ??
          session.lastAssistantResponse,
      responseEvidence: old?.responseEvidence ?? const {},
      status: statuses[session.id]?.type == 'error'
          ? LaneStatus.error
          : busy
          ? LaneStatus.busy
          : lastError != null
          ? LaneStatus.error
          : LaneStatus.idle,
      pendingPermission: permissionMap.values
          .where((id) => id == session.id)
          .length,
      pendingQuestion: questionMap.values
          .where((id) => id == session.id)
          .length,
      lastError: lastError,
      archivedAt: session.archivedAt,
      activity: old?.activity,
      todos: old?.todos ?? const [],
      lastActivityAt: rootActivityAt[session.id] == null
          ? old?.lastActivityAt
          : _latest(rootActivityAt[session.id]!, old?.lastActivityAt),
      staleNotices: old?.staleNotices ?? const [],
      busySince: busy
          ? (old?.status == LaneStatus.busy ? old?.busySince : null) ??
                observedAt
          : null,
    );
  }
  return LaneState(
    projects: allProjects.values.toList(),
    lanes: lanes,
    permissions: permissionMap,
    questions: questionMap,
    permissionDetails: {
      for (final request in permissions) request.id: request.toJson(),
    },
    questionDetails: {
      for (final request in questions) request.id: request.toJson(),
    },
    childSessionIds: workers,
    sessionParents: sessionParents,
    displayParents: previous.displayParents,
    reconnecting: previous.reconnecting,
  );
}

// No clock or I/O here: timestamps arrive with the event at the SSE boundary.
LaneState apply(LaneState state, OpencodeEvent event) {
  final properties = event.properties;
  final id = event.sessionID;
  if (event.type == 'project.updated') {
    final project = OpencodeProject.fromJson(properties);
    if (project.id.isEmpty || project.worktree.isEmpty) return state;
    return state.copyWith(
      projects: [
        for (final old in state.projects)
          if (old.id != project.id) old,
        project,
      ],
    );
  }
  if (id == null || id.isEmpty) return state;
  if (state.sessionParents.containsKey(id)) {
    final rootId = _rootSessionId(id, state.sessionParents);
    final root = state.lanes[rootId];
    final activityAt = _activityTime(event);
    if (root != null &&
        activityAt != null &&
        (root.lastActivityAt == null ||
            activityAt.isAfter(root.lastActivityAt!))) {
      state = state.copyWith(
        lanes: {
          ...state.lanes,
          rootId!: root.copyWith(
            lastActivityAt: activityAt,
            updatedAt: _latest(root.updatedAt, activityAt),
          ),
        },
      );
    }
  }
  final old = state.lanes[id];
  if (event.type == 'session.deleted') {
    return state.copyWith(
      lanes: {...state.lanes}..remove(id),
      childSessionIds: {...state.childSessionIds}..remove(id),
      sessionParents: {...state.sessionParents}..remove(id),
      permissions: {...state.permissions}
        ..removeWhere((_, sessionId) => sessionId == id),
      questions: {...state.questions}
        ..removeWhere((_, sessionId) => sessionId == id),
      permissionDetails: {...state.permissionDetails}
        ..removeWhere((requestId, _) => state.permissions[requestId] == id),
      questionDetails: {...state.questionDetails}
        ..removeWhere((requestId, _) => state.questions[requestId] == id),
    );
  }
  if (event.type == 'session.created' || event.type == 'session.updated') {
    final info = jsonObject(properties['info']);
    if (info.isEmpty) return state;
    final session = OpencodeSession.fromJson({
      ...info,
      'id': id,
      'directory':
          jsonString(info['directory']) ??
          old?.directory ??
          event.directory ??
          '',
      'projectID': jsonString(info['projectID']) ?? old?.projectId ?? '',
    });
    final nativeParentId =
        session.parentId ??
        (info.containsKey('parentID') ? null : state.sessionParents[id]);
    final remainsWorker =
        state.childSessionIds.contains(id) &&
        !info.containsKey('parentID') &&
        session.parentSessionId == null &&
        session.treeParentId == null &&
        !session.treeParentVerified;
    if (_nativeWorker(session, state.lanes[session.parentId]?.directory) ||
        remainsWorker) {
      return state.copyWith(
        lanes: {...state.lanes}..remove(id),
        childSessionIds: {...state.childSessionIds, id},
        sessionParents: {
          ...state.sessionParents,
          if (session.parentId != null) id: session.parentId!,
        },
      );
    }
    final project = projectForSession(state.projects, session);
    final lane = Lane(
      id: id,
      backend: old?.backend ?? session.backend,
      accountId: jsonString(info['account']) ?? old?.accountId,
      accountLabel: jsonString(info['accountLabel']) ?? old?.accountLabel,
      terminalActive:
          info['terminalActive'] as bool? ?? old?.terminalActive ?? false,
      origin: SessionOrigin.parse(info['origin']) ?? old?.origin,
      autoArchiveEligible:
          info['autoArchiveEligible'] as bool? ??
          old?.autoArchiveEligible ??
          false,
      sessionState: AgentSessionState.parse(info['state']) ?? old?.sessionState,
      remoteArchived: info['remoteArchived'] as bool? ?? old?.remoteArchived,
      archivedBy: info.containsKey('archivedBy')
          ? jsonString(info['archivedBy'])
          : old?.archivedBy,
      restoredAt:
          DateTime.tryParse(info['restoredAt'] as String? ?? '') ??
          old?.restoredAt,
      liveOnTerminal: info['liveOnTerminal'] as bool? ?? old?.liveOnTerminal,
      liveKind: info.containsKey('liveKind')
          ? jsonString(info['liveKind'])
          : old?.liveKind,
      parentSessionId:
          session.parentSessionId ??
          (info.containsKey('parentSessionId')
              ? nativeParentId
              : old?.parentSessionId ?? nativeParentId),
      treeParentId: () {
        final incoming = info['treeParentId'];
        final parent = jsonString(incoming);
        if (parent != null) return parent;
        // An incremental null is ambiguous: older bridges send it when the
        // opener has not been read/synced yet. Only a marked event may clear
        // the known parent; a full list snapshot still applies null normally.
        if (incoming == null && info['treeParentVerified'] == true) return null;
        return old?.treeParentId;
      }(),
      treeParentVerified:
          session.treeParentVerified || (old?.treeParentVerified ?? false),
      waitingFor: info.containsKey('waitingFor')
          ? jsonString(info['waitingFor'])
          : old?.waitingFor,
      backgroundWork: info.containsKey('backgroundWork')
          ? BackgroundWork.fromJson(info['backgroundWork'])
          : old?.backgroundWork ?? BackgroundWork.none,
      model: info.containsKey('model') ? jsonString(info['model']) : old?.model,
      title: () {
        final incoming = jsonString(info['title']);
        final previous = old?.title ?? session.title;
        if (incoming == null ||
            (_temporarySessionTitle(incoming) &&
                !_temporarySessionTitle(previous))) {
          return previous;
        }
        return incoming;
      }(),
      directory: session.directory.isEmpty
          ? project.worktree
          : session.directory,
      projectId: project.id,
      projectRoot: session.projectRoot ?? old?.projectRoot,
      status: switch (info['bridgeStatus']) {
        'busy' => LaneStatus.busy,
        'error' => LaneStatus.error,
        'idle' || 'active' => LaneStatus.idle,
        _ => old?.status ?? LaneStatus.idle,
      },
      lastError: old?.lastError,
      busySince: old?.busySince,
      archivedAt: jsonObject(info['time']).containsKey('archived')
          ? session.archivedAt
          : old?.archivedAt,
      activity: old?.activity,
      todos: old?.todos ?? const [],
      lastActivityAt: old?.lastActivityAt,
      staleNotices: old?.staleNotices ?? const [],
      updatedAt: _latest(
        old?.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        session.updatedAt ?? event.receivedAt,
      ),
      createdAt: old?.createdAt ?? session.createdAt,
      lastAssistantResponse:
          old?.lastAssistantResponse?.advance(session.lastAssistantResponse) ??
          session.lastAssistantResponse,
      responseEvidence: old?.responseEvidence ?? const {},
      pendingPermission: state.permissions.values
          .where((sessionId) => sessionId == id)
          .length,
      pendingQuestion: state.questions.values
          .where((sessionId) => sessionId == id)
          .length,
    );
    return state.copyWith(
      projects: state.projects.any((item) => item.id == project.id)
          ? state.projects
          : [...state.projects, project],
      lanes: {...state.lanes, id: lane},
      childSessionIds: {...state.childSessionIds}..remove(id),
      sessionParents: {
        ...({...state.sessionParents}..remove(id)),
        id: ?nativeParentId,
      },
    );
  }
  if (event.type == 'session.stale') {
    if (old == null) return state;
    final runId = jsonString(properties['runID']);
    if (runId != null &&
        old.staleNotices.any((notice) => notice.runId == runId)) {
      return state;
    }
    final threshold = properties['thresholdMinutes'];
    final notice = StaleLaneNotice(
      text:
          '⏹ Đã tự dừng vì không phản hồi ${threshold is int ? threshold : 60} phút.',
      at: event.receivedAt ?? DateTime.now().toUtc(),
      runId: runId,
    );
    if (old.staleNotices.any(
      (previous) => previous.at == notice.at && previous.text == notice.text,
    )) {
      return state;
    }
    return state.copyWith(
      lanes: {
        ...state.lanes,
        id: old.copyWith(staleNotices: [...old.staleNotices, notice]),
      },
    );
  }
  if (const [
    'permission.asked',
    'permission.replied',
    'question.asked',
    'question.replied',
    'question.rejected',
  ].contains(event.type)) {
    final isPermission = event.type.startsWith('permission.');
    final requests = {...(isPermission ? state.permissions : state.questions)};
    final details = {
      ...(isPermission ? state.permissionDetails : state.questionDetails),
    };
    final asked = event.type.endsWith('.asked');
    final requestId = jsonString(properties[asked ? 'id' : 'requestID']);
    if (requestId == null) return state;
    if (asked) {
      requests[requestId] = id;
      details[requestId] = Map.unmodifiable(properties);
    } else {
      requests.remove(requestId);
      details.remove(requestId);
    }
    return state.copyWith(
      permissions: isPermission ? requests : null,
      questions: isPermission ? null : requests,
      permissionDetails: isPermission ? details : null,
      questionDetails: isPermission ? null : details,
      lanes: old == null
          ? null
          : {
              ...state.lanes,
              id: old.copyWith(
                sessionState: old.sessionState == null
                    ? null
                    : asked ||
                          requests.values.contains(id) ||
                          (isPermission
                                  ? old.pendingQuestion
                                  : old.pendingPermission) >
                              0
                    ? AgentSessionState.waiting
                    : old.isRunning
                    ? AgentSessionState.running
                    : AgentSessionState.idle,
                pendingPermission: isPermission
                    ? requests.values
                          .where((sessionId) => sessionId == id)
                          .length
                    : null,
                pendingQuestion: isPermission
                    ? null
                    : requests.values
                          .where((sessionId) => sessionId == id)
                          .length,
                updatedAt: _latest(old.updatedAt, event.receivedAt),
                lastActivityAt: event.receivedAt == null
                    ? old.lastActivityAt
                    : _latest(
                        old.lastActivityAt ??
                            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
                        event.receivedAt,
                      ),
              ),
            },
    );
  }
  if (old == null) return state;
  if (event.type == 'session.response') {
    return state.copyWith(
      lanes: {
        ...state.lanes,
        id: old.copyWith(
          lastAssistantResponse: AssistantResponse.fromJson(properties),
        ),
      },
    );
  }
  Lane? lane;
  switch (event.type) {
    case 'todo.updated':
      final todos = event.todos;
      if (todos != null) {
        final progress = ProgressSnapshot(todos);
        lane = old.copyWith(
          todos: todos,
          busySince: old.status == LaneStatus.busy
              ? old.busySince ?? old.updatedAt
              : null,
          activity: progress.activity,
          clearActivity: progress.activity == null,
        );
      }
    case 'message.part.updated':
      final part = jsonObject(properties['part']);
      final toolState = jsonObject(part['state']);
      if (old.todos.isEmpty && part['type'] == 'tool') {
        lane = old.copyWith(
          activity: toolState['status'] == 'running'
              ? toolActivity(ChatPart(part))
              : null,
          clearActivity: toolState['status'] != 'running',
        );
      }
    case 'session.status':
      final status = OpencodeSessionStatus.fromJson(
        jsonObject(properties['status']),
      );
      if (status.isBusy) {
        lane = old.copyWith(
          terminalActive: false,
          todos:
              old.status != LaneStatus.busy &&
                  ProgressSnapshot(old.todos).isComplete
              ? []
              : null,
          status: LaneStatus.busy,
          clearError: true,
          busySince: old.status == LaneStatus.busy
              ? old.busySince
              : event.receivedAt ?? old.updatedAt,
          clearActivity: old.status != LaneStatus.busy,
        );
      } else if (status.type == 'idle') {
        lane = old.copyWith(
          terminalActive: false,
          status: old.lastError == null ? LaneStatus.idle : LaneStatus.error,
          clearActivity: true,
        );
      } else if (status.type == 'active') {
        lane = old.copyWith(terminalActive: true);
      } else if (status.type == 'error') {
        lane = old.copyWith(status: LaneStatus.error, terminalActive: false);
      }
      final sessionState = AgentSessionState.parse(
        jsonObject(properties['status'])['state'],
      );
      if (sessionState != null) {
        lane = (lane ?? old).copyWith(sessionState: sessionState);
      }
      if (lane != null && old.backend != AgentBackendId.opencode) {
        lane = lane.copyWith(liveOnTerminal: false, clearWaitingFor: true);
      }
    case 'session.idle':
      lane = old.copyWith(
        status: old.lastError == null ? LaneStatus.idle : LaneStatus.error,
        clearActivity: true,
      );
    case 'session.error':
      lane = old.copyWith(
        status: LaneStatus.error,
        lastError: opencodeError(properties['error']) ?? 'Đã xảy ra lỗi.',
      );
    case 'message.updated':
      final time = jsonObject(jsonObject(properties['info'])['time']);
      lane = old.copyWith(
        updatedAt: _latest(
          old.updatedAt,
          jsonTime(time['completed']) ??
              jsonTime(time['created']) ??
              event.receivedAt,
        ),
      );
  }
  if (lane == null && _activityEvent(event.type) && event.receivedAt != null) {
    lane = old.copyWith(
      updatedAt: _latest(old.updatedAt, event.receivedAt),
      lastActivityAt: _latest(
        old.lastActivityAt ?? old.updatedAt,
        event.receivedAt,
      ),
    );
  }
  if (lane == null &&
      (event.type == 'message.updated' ||
          event.type == 'message.part.updated')) {
    lane = old;
  }
  if (lane == null) return state;
  if (event.type == 'message.updated' || event.type == 'message.part.updated') {
    final messageId = event.type == 'message.updated'
        ? jsonString(jsonObject(properties['info'])['id'])
        : jsonString(jsonObject(properties['part'])['messageID']);
    if (messageId != null) {
      final evidence =
          (lane.responseEvidence[messageId] ?? const ResponseEvidence()).update(
            event,
          );
      final pending = {...lane.responseEvidence, messageId: evidence};
      while (pending.length > 8) {
        pending.remove(pending.keys.first);
      }
      lane = lane.copyWith(
        responseEvidence: Map.unmodifiable(pending),
        lastAssistantResponse: evidence.response,
      );
    }
  }
  // Message updates affect activity time only, never the lane's title or status.
  if (event.type != 'message.updated') {
    lane = lane.copyWith(updatedAt: _latest(lane.updatedAt, event.receivedAt));
  }
  if (_activityEvent(event.type)) {
    final eventActivityAt = _activityTime(event);
    if (eventActivityAt != null) {
      lane = lane.copyWith(
        lastActivityAt: _latest(
          lane.lastActivityAt ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          eventActivityAt,
        ),
      );
    }
  }
  return state.copyWith(lanes: {...state.lanes, id: lane});
}
