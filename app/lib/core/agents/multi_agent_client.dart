import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../bridge/bridge_session_client.dart';
import '../bridge/rc_bridge_client.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_event.dart';
import '../opencode/semver.dart';
import '../opencode/session_watchdog.dart';
import 'agent_backend_id.dart';
import 'backend_capabilities.dart';

// Keeps the durable outbox, lane reducer and notification transitions shared.
// Session-specific chat reads still use the original v1/v2 client unchanged.
class MultiAgentClient extends OpencodeClient {
  MultiAgentClient({
    required OpencodeClient? opencode,
    required this.backends,
    required this.bridge,
    this.confirmExternalSend,
    Duration watchdogInactivityThreshold = const Duration(minutes: 10),
    DateTime Function()? watchdogClock,
  }) : _opencode = opencode,
       super(
         baseUrl: opencode?.baseUrl ?? bridge.baseUrl,
         timeout: bridge.timeout,
       ) {
    _watchdogClock = watchdogClock ?? (() => DateTime.now().toUtc());
    _openCodeWatchdog = SessionWatchdog(
      serverId: bridge.baseUrl.toString(),
      inactivityThreshold: watchdogInactivityThreshold,
    );
  }
  OpencodeClient? _opencode;
  OpencodeClient? get opencode => _opencode;

  // Add archive policy without replacing this client's watchdog and turn slots.
  void decorateOpencode(OpencodeClient Function(OpencodeClient) decorate) {
    final native = _opencode;
    if (native != null) _opencode = decorate(native);
  }

  final Map<AgentBackendId, BridgeSessionClient> backends;
  final RcBridgeClient bridge;
  final Future<bool> Function(String sessionId, bool headless)?
  confirmExternalSend;

  late final SessionWatchdog _openCodeWatchdog;
  late final DateTime Function() _watchdogClock;
  final _openCodeSessions = <String, OpencodeSession>{};
  final _openCodeStatuses = <String, OpencodeSessionStatus>{};
  final _openCodePermissions = <String, PendingRequest>{};
  final _openCodeQuestions = <String, PendingRequest>{};
  final _openCodeMessageSignatures = <String, String>{};
  final _openCodeProgress = <String, int>{};
  final _openCodeEvents = <String, int>{};
  final _recoveredOpenCode = <String>{};

  void observeOpenCodeSnapshot({
    required Iterable<OpencodeSession> sessions,
    required Map<String, OpencodeSessionStatus> statuses,
  }) => _observeOpenCode(
    sessions: sessions,
    statuses: {
      for (final session in sessions)
        if (session.backend == AgentBackendId.opencode)
          session.id:
              statuses[session.id] ?? const OpencodeSessionStatus(type: 'idle'),
    },
  );

  void observeOpenCodeEvent(OpencodeEvent event) {
    final id = event.sessionID;
    if (id == null || backendForSession(id) != AgentBackendId.opencode) return;
    if (event.type == 'session.status') {
      _observeOpenCode(
        statuses: {
          id: OpencodeSessionStatus.fromJson(
            jsonObject(event.properties['status']),
          ),
        },
      );
    } else if (event.type == 'session.idle') {
      _observeOpenCode(
        statuses: {id: const OpencodeSessionStatus(type: 'idle')},
      );
    } else if (event.type == 'session.deleted') {
      _openCodeSessions.remove(id);
      _openCodeStatuses.remove(id);
      _openCodeWatchdog.update(
        serverId: bridge.baseUrl.toString(),
        backend: AgentBackendId.opencode,
        now: _watchdogClock(),
        deletedSessionIds: [id],
      );
    } else if (event.type == 'session.updated' ||
        event.type == 'session.created') {
      _observeOpenCode(
        sessions: [
          OpencodeSession.fromJson(jsonObject(event.properties['info'])),
        ],
      );
    } else if (event.type.startsWith('permission.') ||
        event.type.startsWith('question.')) {
      final requests = event.type.startsWith('permission.')
          ? _openCodePermissions
          : _openCodeQuestions;
      final requestId =
          jsonString(event.properties['id']) ??
          jsonString(event.properties['requestID']);
      if (requestId == null) return;
      if (event.type.endsWith('.asked')) {
        requests[requestId] = PendingRequest.fromJson(event.properties);
      } else {
        requests.remove(requestId);
      }
      _observeOpenCode();
    } else if (event.type.startsWith('message.') ||
        event.type == 'todo.updated') {
      final part = jsonObject(event.properties['part']);
      final info = jsonObject(event.properties['info']);
      final key =
          '$id/${event.type}/${part['id'] ?? info['id'] ?? event.properties['partID'] ?? ''}';
      final signature = jsonEncode(event.properties).hashCode;
      if (_openCodeEvents[key] == signature) return;
      _openCodeEvents[key] = signature;
      if (_openCodeEvents.length > 2048) {
        _openCodeEvents.remove(_openCodeEvents.keys.first);
      }
      _openCodeProgress.update(id, (value) => value + 1, ifAbsent: () => 1);
      _observeOpenCode();
    }
  }

  void observeOpenCodeHistory(String id, MessagePage page) =>
      _observeOpenCodeMessages(id, page);

  Future<bool> _confirmOpencode(String id) async {
    if (backendForSession(id) != AgentBackendId.opencode) return false;
    if (!bridge.processSignals && bridge.scannedAt == null) return false;
    BridgeSession signal;
    try {
      signal = await bridge.session(id);
    } catch (_) {
      return false; // The native server remains usable with an older bridge.
    }
    if ((signal.liveKind == 'headless' || signal.liveOnTerminal == true) &&
        await confirmExternalSend
                ?.call(id, signal.liveKind == 'headless')
                .timeout(const Duration(seconds: 20), onTimeout: () => false) !=
            true) {
      throw OpencodeHttpException(409, 'POST', '/session/{id}/prompt');
    }
    return signal.liveKind == 'headless' || signal.liveOnTerminal == true;
  }

  Future<List<BridgeSession>>? _processSnapshot;

  void _observeOpenCode({
    Iterable<OpencodeSession> sessions = const [],
    Map<String, OpencodeSessionStatus> statuses = const {},
    Iterable<PendingRequest>? permissions,
    Iterable<PendingRequest>? questions,
  }) {
    for (final session in sessions) {
      if (session.backend == AgentBackendId.opencode && session.id.isNotEmpty) {
        _openCodeSessions[session.id] = session;
      }
    }
    _openCodeStatuses.addAll(statuses);
    if (permissions != null) {
      _replaceOpenCodeRequests(_openCodePermissions, permissions);
    }
    if (questions != null) {
      _replaceOpenCodeRequests(_openCodeQuestions, questions);
    }
    _openCodeWatchdog.update(
      serverId: bridge.baseUrl.toString(),
      backend: AgentBackendId.opencode,
      now: _watchdogClock(),
      sessions: _openCodeSessions.values,
      statuses: _openCodeStatuses,
      permissions: _openCodePermissions.values,
      questions: _openCodeQuestions.values,
      progressRevisions: _openCodeProgress,
    );
  }

  void _replaceOpenCodeRequests(
    Map<String, PendingRequest> target,
    Iterable<PendingRequest> requests,
  ) {
    target
      ..clear()
      ..addEntries(
        requests
            .where(
              (request) =>
                  request.id.isNotEmpty &&
                  backendForSession(request.sessionId) ==
                      AgentBackendId.opencode,
            )
            .map((request) => MapEntry(request.id, request)),
      );
  }

  void _observeOpenCodeMessages(String sessionId, MessagePage page) {
    if (sessionId.isEmpty || page.messages.isEmpty) return;
    final signature = page.messages
        .map(
          (message) =>
              '${message.info.id}:${message.info.completedAt?.microsecondsSinceEpoch ?? 0}:'
              '${message.parts.map((part) => jsonEncode(part.data).hashCode).join(',')}',
        )
        .join('|');
    if (_openCodeMessageSignatures[sessionId] == signature) return;
    _openCodeMessageSignatures[sessionId] = signature;
    _openCodeProgress.update(
      sessionId,
      (value) => value + 1,
      ifAbsent: () => 1,
    );
    _observeOpenCode();
  }

  Future<bool> recoverDeadOpenCode(
    String sessionId, {
    required String directory,
  }) async {
    if (backendForSession(sessionId) != AgentBackendId.opencode ||
        opencode == null) {
      return false;
    }
    var report = _openCodeWatchdog.evaluate(
      backend: AgentBackendId.opencode,
      sessionId: sessionId,
      now: _watchdogClock(),
    );
    if (report.sessions.isEmpty &&
        !bridge.processSignals &&
        bridge.scannedAt == null) {
      // A legacy connection with no ownership/watchdog metadata keeps its
      // existing prompt path; it cannot authorize an automatic abort.
      return false;
    }
    // Only a fresh snapshot may authorize abort. Every returned permission or
    // question is still answerable, even when the surrounding turn is quiet.
    final native = opencode!;
    final freshStatuses = await native.sessionStatus(directory: directory);
    final freshPermissions = await native.pendingPermissions(
      directory: directory,
    );
    final freshQuestions = await native.pendingQuestions(directory: directory);
    _replaceOpenCodeRequests(_openCodePermissions, freshPermissions);
    _replaceOpenCodeRequests(_openCodeQuestions, freshQuestions);
    _observeOpenCode(
      sessions: [
        if (!_openCodeSessions.containsKey(sessionId))
          OpencodeSession(id: sessionId, directory: directory),
      ],
      statuses: {
        sessionId:
            freshStatuses[sessionId] ??
            const OpencodeSessionStatus(type: 'idle'),
        ...freshStatuses,
      },
    );
    if (freshStatuses[sessionId]?.isBusy != true) {
      if (freshPermissions.any((row) => row.sessionId == sessionId) ||
          freshQuestions.any((row) => row.sessionId == sessionId)) {
        _blockOpenCodeSend(sessionId);
      }
      return false;
    }
    if (report.isStalled) {
      final sessions = native.protocol == OpencodeProtocol.v1
          ? await native.globalSessions()
          : await native.sessions('');
      if (sessions == null) {
        // Older v1 global discovery cannot prove that children are absent.
        _blockOpenCodeSend(sessionId);
      }
      if (!sessions.any((session) => session.id == sessionId)) {
        _blockOpenCodeSend(sessionId);
      }
      _observeOpenCode(
        sessions: sessions,
        statuses: {
          for (final session in sessions)
            session.id:
                freshStatuses[session.id] ??
                const OpencodeSessionStatus(type: 'idle'),
        },
      );
      final tree = <String>{sessionId};
      var changed = true;
      while (changed) {
        final before = tree.length;
        tree.addAll(
          sessions
              .where((session) => tree.contains(session.parentId))
              .map((session) => session.id),
        );
        changed = before != tree.length;
      }
      for (final childDirectory
          in sessions
              .where((session) => tree.contains(session.id))
              .map((session) => session.directory)
              .where((value) => value.isNotEmpty && value != directory)
              .toSet()) {
        _observeOpenCode(
          statuses: await native.sessionStatus(directory: childDirectory),
        );
        final permissions = await native.pendingPermissions(
          directory: childDirectory,
        );
        final questions = await native.pendingQuestions(
          directory: childDirectory,
        );
        for (final request in permissions) {
          _openCodePermissions[request.id] = request;
        }
        for (final request in questions) {
          _openCodeQuestions[request.id] = request;
        }
      }
      final page = await native.messagePage(
        sessionId,
        directory: directory,
        limit: 20,
      );
      _observeOpenCodeMessages(sessionId, page);
    }
    _observeOpenCode();
    report = _openCodeWatchdog.evaluate(
      backend: AgentBackendId.opencode,
      sessionId: sessionId,
      now: _watchdogClock(),
    );
    final hasUnknowns = report.reasons.any(
      (reason) =>
          reason.kind == WatchdogReasonKind.insufficientData &&
          reason.dataGap != WatchdogDataGap.activityDetails,
    );
    final childRunning = report.stopTargets.any(
      (target) => target.sessionId != sessionId,
    );
    if (!report.isStalled ||
        hasUnknowns ||
        childRunning ||
        report.pendingRequests.isNotEmpty) {
      _blockOpenCodeSend(sessionId);
    }
    if (bridge.processSignals || bridge.scannedAt != null) {
      try {
        final signal = await bridge.session(sessionId);
        if (signal.liveKind != null || signal.liveOnTerminal == true) {
          _blockOpenCodeSend(sessionId);
        }
      } on RcBridgeException {
        if (bridge.processSignals) rethrow;
      }
    } else {
      _blockOpenCodeSend(sessionId);
    }
    final current = _openCodeWatchdog.evaluate(
      backend: AgentBackendId.opencode,
      sessionId: sessionId,
      now: _watchdogClock(),
    );
    if (!current.isStalled ||
        current.lastProgressAt != report.lastProgressAt ||
        current.pendingRequests.isNotEmpty ||
        current.stopTargets.any((target) => target.sessionId != sessionId)) {
      _blockOpenCodeSend(sessionId);
    }
    await opencode!.abort(sessionId, directory: directory);
    _recoveredOpenCode.add(sessionId);
    final after = await native.sessionStatus(directory: directory);
    if (after[sessionId]?.isBusy == true) {
      _blockOpenCodeSend(sessionId);
    }
    _openCodeStatuses[sessionId] = const OpencodeSessionStatus(type: 'idle');
    _observeOpenCode();
    return true;
  }

  Never _blockOpenCodeSend(String sessionId) {
    bridge.reportSendBlocked(sessionId);
    throw OpencodeHttpException(409, 'POST', '/session/{id}/prompt');
  }

  Future<void> applyProcessSnapshot(
    Map<String, OpencodeSession> sessions,
    Map<String, OpencodeSessionStatus> statuses,
  ) async {
    observeOpenCodeSnapshot(sessions: sessions.values, statuses: statuses);
    if (!bridge.processSignals && bridge.scannedAt == null) return;
    try {
      final live = await (_processSnapshot ??= bridge.sessions(
        backend: 'opencode',
      ));
      for (final signal in live) {
        final session = sessions[signal.id];
        if (session == null || session.backend != AgentBackendId.opencode) {
          continue;
        }
        final headless = signal.liveKind == 'headless';
        final nativeStatus = statuses[signal.id];
        final busy = headless || nativeStatus?.isBusy == true;
        // Process discovery does not own native archive metadata.
        final source = BridgeSession.fromJson({
          'id': signal.id,
          'backend': 'opencode',
          'title': signal.title,
          'directory': signal.directory,
          'createdAt': signal.createdAt.toIso8601String(),
          'updatedAt': signal.updatedAt.toIso8601String(),
          'status': !headless && nativeStatus?.type == 'error'
              ? 'error'
              : busy
              ? 'active'
              : 'idle',
          'state': busy ? 'running' : 'idle',
          'origin': signal.origin?.name,
          'autoArchiveEligible': signal.autoArchiveEligible,
          'liveKind': signal.liveKind,
          'liveOnTerminal': signal.liveOnTerminal,
          'parentSessionId': signal.parentSessionId ?? session.parentSessionId,
          'treeParentId': signal.treeParentVerified
              ? signal.treeParentId
              : signal.treeParentId ?? session.treeParentId,
          'treeParentVerified':
              signal.treeParentVerified || session.treeParentVerified,
        });
        sessions[session.id] = AccountSession(
          source: source,
          id: session.id,
          backend: session.backend,
          projectId: session.projectId,
          directory: session.directory,
          title: session.title,
          updatedAt: session.updatedAt,
          createdAt: session.createdAt,
          lastAssistantResponse: session.lastAssistantResponse,
          archivedAt: session.archivedAt,
          parentId: session.parentId,
        );
        // A TUI is allowed to remain open while its turn is complete. Native
        // status plus final-message metadata determine completion in that case.
        if (headless) {
          statuses[session.id] = const OpencodeSessionStatus(type: 'busy');
        }
      }
    } catch (_) {
      // Older bridges keep the native OpenCode server's status behavior.
    }
  }

  void beginRefresh({bool preservePages = false}) {
    _processSnapshot = null;
    for (final client in backends.values) {
      client.beginRefresh(preservePages: preservePages);
    }
  }

  OpencodeClient forSession(String id) => forBackend(backendForSession(id));
  OpencodeClient forBackend(AgentBackendId id) => id == AgentBackendId.opencode
      ? opencode ?? (throw StateError('opencode chưa sẵn sàng.'))
      : backends[id] ?? (throw StateError('${id.label} chưa sẵn sàng.'));

  Stream<OpencodeEvent> get events => bridge.events.expand((event) sync* {
    if (event.backend == 'opencode' && event.type == 'session.status') {
      yield OpencodeEvent(
        type: 'session.status',
        properties: {'sessionID': event.sessionId, 'status': event.data},
        receivedAt: event.at,
      );
    } else if (event.backend == 'opencode' &&
        const {
          'session.recovered',
          'session.send_blocked',
        }.contains(event.type)) {
      yield OpencodeEvent(
        type: event.type,
        properties: {
          'sessionID': event.sessionId,
          'message': event.data['message'],
          'promptId': event.data['promptId'],
        },
        receivedAt: event.at,
      );
    } else {
      yield* backends.values.expand((client) => client.normalizeEvent(event));
    }
  });

  @override
  OpencodeProtocol get protocol => opencode?.protocol ?? OpencodeProtocol.v2;
  @override
  bool get supportsTodos => opencode?.supportsTodos ?? false;
  @override
  bool get supportsProviderLogin => opencode?.supportsProviderLogin ?? false;
  @override
  Future<List<OpencodeProject>> projects() async => {
    for (final project in [
      if (opencode != null) ...await opencode!.projects(),
      for (final session in (await Future.wait([
        for (final client in backends.values) client.sessions(''),
      ])).expand((rows) => rows))
        OpencodeProject(id: session.projectId, worktree: session.directory),
    ])
      project.worktree: project,
  }.values.toList();
  @override
  Future<List<OpencodeSession>> sessions(String directory) async {
    final native = opencode == null
        ? const <OpencodeSession>[]
        : await opencode!.sessions(directory);
    _observeOpenCode(sessions: native);
    return [
      ...native,
      for (final rows in await Future.wait([
        for (final client in backends.values) client.sessions(directory),
      ]))
        ...rows,
    ];
  }

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    final native = opencode == null
        ? const <String, OpencodeSessionStatus>{}
        : await opencode!.sessionStatus(directory: directory);
    _openCodeStatuses.addAll(native);
    _observeOpenCode();
    return {
      ...native,
      for (final rows in await Future.wait([
        for (final client in backends.values)
          client.sessionStatus(directory: directory),
      ]))
        ...rows,
    };
  }

  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async {
    final native = opencode == null
        ? const <PendingRequest>[]
        : await opencode!.pendingPermissions(directory: directory);
    _replaceOpenCodeRequests(_openCodePermissions, native);
    _observeOpenCode();
    return [
      ...native,
      for (final rows in await Future.wait([
        for (final client in backends.values)
          client.pendingPermissions(directory: directory),
      ]))
        ...rows,
    ];
  }

  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async {
    final native = opencode == null
        ? const <PendingRequest>[]
        : await opencode!.pendingQuestions(directory: directory);
    _replaceOpenCodeRequests(_openCodeQuestions, native);
    _observeOpenCode();
    return native;
  }

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    final page = await forSession(sessionId).messagePage(
      sessionId,
      directory: directory,
      limit: limit,
      before: before,
    );
    if (backendForSession(sessionId) == AgentBackendId.opencode &&
        before == null) {
      _observeOpenCodeMessages(sessionId, page);
    }
    return page;
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) =>
      forSession(sessionId)
          .messages(sessionId, directory: directory, limit: limit);
  @override
  Future<ChatMessage> message(
    String sessionId,
    String messageId, {
    required String directory,
  }) =>
      forSession(sessionId).message(sessionId, messageId, directory: directory);
  @override
  // The outbox asks without a session ID. Keep this preflight neutral so a
  // Claude send cannot depend on opencode's provider endpoints being available.
  // Chat controllers and the new-session sheet load options on the chosen CLI.
  Future<ChatOptions> chatOptions({required String directory}) async =>
      const ChatOptions();
  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) => sendTurn(sessionId, messageId, () async {
    final external = await _confirmOpencode(sessionId);
    if (!external) await recoverDeadOpenCode(sessionId, directory: directory);
    if (backendForSession(sessionId) == AgentBackendId.opencode &&
        bridge.processSignals) {
      await bridge.markSessionInteractive(sessionId);
    }
    await forSession(sessionId).promptAsync(
      sessionId,
      directory: directory,
      text: text,
      messageId: messageId,
      model: model,
      agent: agent,
      system: system,
      tools: tools,
      noReply: noReply,
    );
    if (_recoveredOpenCode.remove(sessionId)) {
      bridge.reportRecoveryNotice('opencode', sessionId, promptId: messageId);
    }
  });

  @override
  Future<void> promptWithAttachments(
    String sessionId, {
    required String directory,
    required String text,
    List<ChatImageAttachment> attachments = const [],
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) => sendTurn(sessionId, messageId, () async {
    final external = await _confirmOpencode(sessionId);
    if (!external) await recoverDeadOpenCode(sessionId, directory: directory);
    if (backendForSession(sessionId) == AgentBackendId.opencode &&
        bridge.processSignals) {
      await bridge.markSessionInteractive(sessionId);
    }
    await forSession(sessionId).promptWithAttachments(
      sessionId,
      directory: directory,
      text: text,
      attachments: attachments,
      messageId: messageId,
      model: model,
      agent: agent,
      system: system,
      tools: tools,
      noReply: noReply,
    );
    if (_recoveredOpenCode.remove(sessionId)) {
      bridge.reportRecoveryNotice('opencode', sessionId, promptId: messageId);
    }
  });

  @override
  Future<ContextCompactionOutcome> compactSession(
    String sessionId, {
    required String directory,
    ChatModel? model,
  }) =>
      forSession(sessionId)
          .compactSession(sessionId, directory: directory, model: model);

  @override
  Future<void> abort(String sessionId, {required String directory}) {
    final native = forSession(sessionId);
    final openCode = backendForSession(sessionId) == AgentBackendId.opencode;
    if (openCode) {
      // Even a legacy bridge must reconcile native status after a failed stop.
      _observeOpenCode(
        sessions: [
          if (!_openCodeSessions.containsKey(sessionId))
            OpencodeSession(id: sessionId, directory: directory),
        ],
      );
    }
    return interruptTurn(
      sessionId,
      () => native.abort(sessionId, directory: directory),
      reconcile: openCode
          ? () async {
              await native.reconcileStoppedTurn(
                sessionId,
                directory: directory,
              );
              _observeOpenCode(
                statuses: {
                  sessionId: const OpencodeSessionStatus(type: 'idle'),
                },
              );
            }
          : null,
    );
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) => forSession(
    requestId,
  ).replyPermission(requestId, reply, directory: directory, message: message);
  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) => forBackend(AgentBackendId.opencode).createSession(
    directory,
    title: title,
    askToolPermission: askToolPermission,
  );
  @override
  Future<void> deleteSession(String id, {required String directory}) =>
      forSession(id).deleteSession(id, directory: directory);
  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) => forSession(id).updateSession(
    id,
    directory: directory,
    title: title,
    archivedAt: archivedAt,
    restore: restore,
  );
  @override
  Future<bool> supportsSessionArchive() async =>
      opencode == null ? false : opencode!.supportsSessionArchive();
  @override
  Future<List<OpencodeTodo>> todos(
    String sessionId, {
    required String directory,
  }) async => backendForSession(sessionId) == AgentBackendId.opencode
      ? forSession(sessionId).todos(sessionId, directory: directory)
      : [];
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) => forBackend(AgentBackendId.opencode).request(
    method,
    path,
    query: query,
    body: body,
    requestTimeout: requestTimeout,
    cancelWhen: cancelWhen,
    onResponse: onResponse,
  );
}

OpencodeClient? sessionClient(OpencodeClient? client, String id) {
  final backend = backendForSession(id);
  if (client is MultiAgentClient) {
    return backend == AgentBackendId.opencode
        ? client.opencode
        : client.backends[backend];
  }
  if (client is BridgeSessionClient) {
    return backend == client.backend ? client : null;
  }
  return backend == AgentBackendId.opencode ? client : null;
}

BackendCapabilities capabilitiesFor(OpencodeClient? client, String id) {
  final backend = backendForSession(id);
  if (backend == AgentBackendId.opencode) {
    final selected = client is MultiAgentClient ? client.opencode : client;
    return BackendCapabilities.opencode(
      imageInput: selected?.supportsImageInput ?? true,
      compact: selected?.supportsContextCompaction ?? false,
      compactReason: selected?.contextCompactionUnavailableReason,
    );
  }
  final selected = client is MultiAgentClient
      ? client.backends[backend]
      : client;
  return selected is BridgeSessionClient
      ? selected.capabilities
      : BackendCapabilities.bridge(backend, null);
}
