import 'dart:async';
import 'dart:io';

import '../bridge/bridge_session_client.dart';
import '../bridge/rc_bridge_client.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_event.dart';
import '../opencode/semver.dart';
import 'agent_backend_id.dart';
import 'backend_capabilities.dart';

// Keeps the durable outbox, lane reducer and notification transitions shared.
// Session-specific chat reads still use the original v1/v2 client unchanged.
class MultiAgentClient extends OpencodeClient {
  MultiAgentClient({
    required this.opencode,
    required this.backends,
    required this.bridge,
    this.confirmExternalSend,
  }) : super(
         baseUrl: opencode?.baseUrl ?? bridge.baseUrl,
         timeout: bridge.timeout,
       );
  final OpencodeClient? opencode;
  final Map<AgentBackendId, BridgeSessionClient> backends;
  final RcBridgeClient bridge;
  final Future<bool> Function(String sessionId, bool headless)?
  confirmExternalSend;

  Future<void> _confirmOpencode(String id) async {
    if (backendForSession(id) != AgentBackendId.opencode) return;
    if (!bridge.processSignals && bridge.scannedAt == null) return;
    BridgeSession signal;
    try {
      signal = await bridge.session(id);
    } catch (_) {
      return; // The native server remains usable with an older bridge.
    }
    if ((signal.liveKind == 'headless' || signal.liveOnTerminal == true) &&
        await confirmExternalSend
                ?.call(id, signal.liveKind == 'headless')
                .timeout(const Duration(seconds: 20), onTimeout: () => false) !=
            true) {
      throw OpencodeHttpException(409, 'POST', '/session/{id}/prompt');
    }
  }

  Future<List<BridgeSession>>? _processSnapshot;

  Future<void> applyProcessSnapshot(
    Map<String, OpencodeSession> sessions,
    Map<String, OpencodeSessionStatus> statuses,
  ) async {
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
          'liveKind': signal.liveKind,
          'liveOnTerminal': signal.liveOnTerminal,
          'parentSessionId': signal.parentSessionId,
        });
        sessions[session.id] = AccountSession(
          source: source,
          id: session.id,
          backend: session.backend,
          projectId: session.projectId,
          directory: session.directory,
          title: session.title,
          updatedAt: session.updatedAt,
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
  Future<List<OpencodeSession>> sessions(String directory) async => [
    if (opencode != null) ...await opencode!.sessions(directory),
    for (final rows in await Future.wait([
      for (final client in backends.values) client.sessions(directory),
    ]))
      ...rows,
  ];
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {
    if (opencode != null)
      ...await opencode!.sessionStatus(directory: directory),
    for (final rows in await Future.wait([
      for (final client in backends.values)
        client.sessionStatus(directory: directory),
    ]))
      ...rows,
  };
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      [
        if (opencode != null)
          ...await opencode!.pendingPermissions(directory: directory),
        for (final rows in await Future.wait([
          for (final client in backends.values)
            client.pendingPermissions(directory: directory),
        ]))
          ...rows,
      ];
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async =>
      opencode == null ? [] : opencode!.pendingQuestions(directory: directory);
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) => forSession(
    sessionId,
  ).messagePage(sessionId, directory: directory, limit: limit, before: before);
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
  }) async {
    await _confirmOpencode(sessionId);
    return forSession(sessionId).promptAsync(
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
  }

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
  }) async {
    await _confirmOpencode(sessionId);
    return forSession(sessionId).promptWithAttachments(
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
  }

  @override
  Future<void> abort(String sessionId, {required String directory}) =>
      forSession(sessionId).abort(sessionId, directory: directory);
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
    );
  }
  final selected = client is MultiAgentClient
      ? client.backends[backend]
      : client;
  return selected is BridgeSessionClient
      ? selected.capabilities
      : BackendCapabilities.bridge(backend, null);
}
