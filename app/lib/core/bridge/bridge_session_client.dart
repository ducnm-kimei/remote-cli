import 'dart:convert';

import '../agents/agent_backend.dart';
import '../agents/backend_capabilities.dart';
import '../opencode/message_id.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_event.dart';
import '../terminal/terminal_queue_gateway.dart';
import 'rc_bridge_client.dart';

const maxClaudeImageBytes = 5000000;
const terminalBusyMessage = 'Terminal đang xử lý — chờ xong mới gửi được.';

// Preserve HTTP retry classification while exposing only safe attachment errors.
class BridgePromptException extends OpencodeHttpException {
  BridgePromptException(int statusCode, this.userMessage, {this.code})
    : super(statusCode, 'POST', '/sessions/{id}/prompt');

  final String userMessage;
  final String? code;
}

class BridgeArchiveException extends StateError {
  BridgeArchiveException(this.session, String message) : super(message);
  final OpencodeSession session;
}

// Adapter to the app's normalized session/message contract. Wire IDs stay local
// to the daemon; all app identities include the backend, including permission IDs.
class BridgeSessionClient extends OpencodeClient
    implements AgentSessionClient, TerminalQueueGateway {
  BridgeSessionClient(this.bridge, this.backend, BridgeBackendInfo info)
    : _initialAccounts = info.accounts,
      _serverArchive = info.capabilities?['archive'] == true,
      _serverCompletion = info.capabilities?['complete'] == true,
      diskCleanup =
          backend != AgentBackendId.codex &&
          info.capabilities?['diskCleanup'] == true,
      _capabilities = BackendCapabilities.bridge(backend, info.capabilities),
      super(baseUrl: bridge.baseUrl, timeout: bridge.timeout);

  final RcBridgeClient bridge;
  final AgentBackendId backend;
  final BackendCapabilities _capabilities;
  int? _codexUnsupportedAt;
  BackendCapabilities get capabilities =>
      _codexUnsupportedAt == bridge.codexVerification
      ? const BackendCapabilities()
      : _capabilities;
  final List<BridgeAccount> _initialAccounts;
  List<BridgeAccount> get accounts =>
      bridge.accountSnapshot ?? _initialAccounts;
  final bool _serverArchive;
  final bool _serverCompletion;
  bool get serverArchive =>
      _serverArchive &&
      (backend != AgentBackendId.codex || capabilities.archive);
  bool get serverCompletion =>
      _serverCompletion &&
      (backend != AgentBackendId.codex || capabilities.sessions);
  final bool diskCleanup;
  Future<bool> Function(String sessionId)? confirmActiveSend;
  String? confirmationLiveKind;
  // The outbox classifies HTTP failures; keep the safe explanation by its ID
  // so chat can display terminal_busy without losing the durable queued text.
  final _promptErrors = <String, String>{};
  String? promptError(String messageId) => _promptErrors[messageId];
  Future<List<BridgeSession>>? _snapshot;
  Future<List<BridgePermission>>? _permissionsSnapshot;
  bool get hasMore => false;

  void beginRefresh({bool preservePages = false}) {
    bridge.expirePageCache();
    _snapshot = null;
    _permissionsSnapshot = null;
  }

  Future<List<BridgeSession>> _list() {
    return _snapshot ??= () async {
      final page = await bridge.sessionPage(backend: backend.name, limit: 50);
      final archived = serverArchive
          ? await bridge.sessionPage(
              backend: backend.name,
              limit: 50,
              archived: true,
            )
          : null;
      final counts = <String?, int>{};
      final recent =
          {
            for (final row in [...page.sessions, ...?archived?.sessions])
              row.id: row,
          }.values.toList()..sort((a, b) {
            final order = b.updatedAt.compareTo(a.updatedAt);
            return order != 0 ? order : b.id.compareTo(a.id);
          });
      final rows = [
        for (final row in recent)
          if (counts.update(
                    row.account,
                    (count) => count + 1,
                    ifAbsent: () => 1,
                  ) <=
                  50 ||
              row.status == BridgeSessionStatus.busy ||
              const {
                AgentSessionState.running,
                AgentSessionState.waiting,
              }.contains(row.state))
            row,
      ];
      return rows;
    }();
  }

  Future<List<BridgePermission>> _permissions() =>
      _permissionsSnapshot ??= bridge.permissions();

  Future<BridgeSession> refreshSession(String id) async {
    final session = await bridge.session(local(id));
    normalizeSession(session);
    return session;
  }

  Future<void> recoverSession(String id) => bridge.recoverSession(local(id));

  Future<Map<String, dynamic>> attachControl(String id) {
    if (!capabilities.bgAttach) {
      throw StateError('Server chưa hỗ trợ gắn điều khiển phiên nền.');
    }
    return bridge.attachSession(local(id));
  }

  Future<Map<String, dynamic>> detachControl(String id) =>
      bridge.detachSession(local(id));

  Future<OpencodeSession> archiveAfterHandoff(
    String id, {
    Map<String, dynamic>? takeover,
  }) async {
    final session = normalizeSession(
      await bridge.archiveSession(
        local(id),
        true,
        reason: 'handoff',
        takeover: takeover,
      ),
    );
    _snapshot = null;
    return session;
  }

  Future<OpencodeSession> completeSession(
    String id,
    DateTime expectedUpdatedAt,
  ) async {
    final session = normalizeSession(
      await bridge.completeSession(local(id), expectedUpdatedAt),
    );
    _snapshot = null;
    return session;
  }

  Future<List<OpencodeSession>> loadMore() async => const [];

  BridgeEvent? authFailure(String sessionId) =>
      bridge.authFailure(backend.name, local(sessionId));
  final _sessions = <String, BridgeSession>{};
  final _statuses = <String, String>{};
  final _infos = <String, Map<String, dynamic>>{};
  final _parts = <String, Map<String, dynamic>>{};
  final _seen = <String>{};
  final _questionIds = <String>{};
  String scoped(String id) => backendSessionId(backend, id);
  String local(String id) =>
      id.startsWith('${backend.name}:') ? bridgeLocalId(id) : id;

  @override
  bool get supportsTodos => false;
  @override
  bool get supportsProviderLogin => false;
  @override
  bool get supportsDefaultModelUpdate => false;
  @override
  bool get supportsImageInput => capabilities.imageInput;

  @override
  bool get supportsContextCompaction => capabilities.compact;
  @override
  String? get contextCompactionUnavailableReason => capabilities.compactReason;

  @override
  Future<ContextCompactionOutcome> compactSession(
    String sessionId, {
    required String directory,
    ChatModel? model,
  }) => runContextCompaction(
    sessionId,
    directory: directory,
    compact: () async {
      final result = await bridge.request(
        'POST',
        '/sessions/${Uri.encodeComponent(local(sessionId))}/compact',
        body: {},
      );
      return result is Map && result['queued'] == true;
    },
  );

  OpencodeSession normalizeSession(BridgeSession session) {
    _sessions[session.id] = session;
    _statuses[session.id] = session.status.name;
    return AccountSession(
      source: session,
      id: scoped(session.id),
      backend: backend,
      directory: session.directory,
      projectId: 'bridge:${session.directory}',
      title: session.title,
      model: session.model,
      updatedAt: session.updatedAt,
      createdAt: session.createdAtTrusted
          ? responseTime(session.createdAt.toIso8601String())
          : null,
      lastAssistantResponse: AssistantResponse.fromJson({
        'lastAssistantResponseAt': session.lastAssistantResponseAt
            ?.toIso8601String(),
        'lastAssistantResponseId': session.lastAssistantResponseId,
        'assistantResponseIds': session.assistantResponseIds,
      }),
      archivedAt: session.archived == true
          ? session.archivedAt ?? session.createdAt
          : null,
      backgroundWork: session.backgroundWork,
    );
  }

  @override
  Future<bool> supportsSessionArchive() async => serverArchive;

  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    if (title != null) {
      if (!capabilities.rename) {
        throw StateError('CLI chưa hỗ trợ đổi tên phiên.');
      }
      final session = normalizeSession(
        BridgeSession.fromJson(
          bridgeObject(
            await bridge.request(
              'PATCH',
              '/sessions/${Uri.encodeComponent(local(id))}',
              body: {'title': title},
            ),
          ),
        ),
      );
      _snapshot = null;
      return session;
    }
    if (!serverArchive) {
      throw StateError('Bridge chưa hỗ trợ thao tác này.');
    }
    final archived = await bridge.archiveSession(local(id), !restore);
    final session = normalizeSession(archived);
    // Partial success still changes the server tree. Invalidate both caches
    // before reporting errors so the next list reflects the actual archive.
    bridge.expirePageCache();
    _snapshot = null;
    if (archived.hasErrors) {
      throw BridgeArchiveException(session, archived.archiveFailureMessage);
    }
    return session;
  }

  @override
  Future<void> deleteSession(String id, {required String directory}) async {
    if (!capabilities.delete) throw StateError('CLI chưa hỗ trợ xoá phiên.');
    await bridge.request(
      'DELETE',
      '/sessions/${Uri.encodeComponent(local(id))}',
      body: {'confirmed': true},
    );
    _sessions.remove(local(id));
    _snapshot = null;
  }

  @override
  Future<List<OpencodeSession>> sessions(String directory) async => [
    if (capabilities.sessions)
      for (final session in await _list())
        if (directory.isEmpty || directory == session.directory)
          normalizeSession(session),
  ];

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    if (!capabilities.prompt) throw StateError('CLI chưa hỗ trợ tạo chat.');
    return createForAccount(directory, title: title);
  }

  Future<OpencodeSession> createForAccount(
    String directory, {
    String? title,
    String? account,
  }) async {
    var selected = account;
    if (backend == AgentBackendId.claude) {
      final eligible = accounts.where((a) => !a.hidden && a.loggedIn == true);
      selected ??= eligible.firstOrNull?.id;
      if (bridge.accountSnapshot != null &&
          !eligible.any((a) => a.id == selected)) {
        throw StateError(
          'Hãy chọn tài khoản Claude đang hiển thị và đã đăng nhập.',
        );
      }
    }
    return normalizeSession(
      await bridge.createSession(
        backend: backend.name,
        directory: directory,
        title: title,
        account: selected,
      ),
    );
  }

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    final sessions = await _list();
    return {
      for (final session in sessions)
        if (directory == null ||
            directory.isEmpty ||
            directory == session.directory)
          scoped(session.id): OpencodeSessionStatus(type: session.status.name),
    };
  }

  Map<String, dynamic> _part(
    BridgePart part,
    String sessionId,
    String messageId,
  ) => {
    'id': part.id,
    'messageID': messageId,
    'sessionID': sessionId,
    'type': part.type.name,
    if (part.text != null) 'text': part.text,
    if (part.type == BridgePartType.tool) ...{
      'tool': part.tool,
      'callID': part.id,
      'state': {
        'status': part.status == 'started'
            ? 'running'
            : part.status ?? 'running',
        'input': part.input,
        'output': part.output is String ? part.output : jsonEncode(part.output),
      },
    },
  };

  Map<String, dynamic> _info(BridgeMessage message, String sessionId) => {
    'id': message.id,
    'sessionID': sessionId,
    'role': message.role,
    'type': 'bridge',
    'time': {
      'created': message.createdAt.millisecondsSinceEpoch,
      if (message.completedAt != null)
        'completed': message.completedAt!.millisecondsSinceEpoch,
    },
    'turnComplete': message.turnComplete,
    'interrupted': message.interrupted,
    'finish': ?message.finish,
    if (message.model != null && message.model!.isNotEmpty) ...{
      'modelID': message.model,
      'providerID': backend.name,
    },
    if (message.tokens.isNotEmpty) 'tokens': message.tokens,
    if (message.interrupted) 'error': {'message': 'Lượt chạy đã dừng.'},
  };

  ChatMessage normalizeMessage(
    BridgeMessage message,
    String sessionId, {
    bool history = false,
  }) {
    final info = _info(message, sessionId);
    _infos['$sessionId/${message.id}'] = info;
    final parts = [
      for (final part in message.parts) _part(part, sessionId, message.id),
      if (message.workerTask case final task?)
        {
          'id': 'worker',
          'messageID': message.id,
          'sessionID': sessionId,
          'type': 'workerTask',
          'workerTask': task,
        },
    ];
    for (final part in parts) {
      final key = '$sessionId/${message.id}/${part['id']}';
      final old = _parts[key];
      if (old == null ||
          history &&
              '${part['text'] ?? ''}'.length >= '${old['text'] ?? ''}'.length) {
        _parts[key] = part;
      }
    }
    return ChatMessage.fromJson({'info': info, 'parts': parts});
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async => (await messagePage(
    sessionId,
    directory: directory,
    limit: limit,
  )).messages;

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    if (!capabilities.history) {
      return MessagePage(messages: const [], limit: null);
    }
    final size = (limit ?? 100).clamp(1, 500);
    final rows = await bridge.messages(
      local(sessionId),
      limit: size,
      before: before,
    );
    return MessagePage(
      messages: [
        for (final row in rows)
          if (!row.pending) normalizeMessage(row, sessionId, history: true),
      ],
      nextCursor: rows.length == size ? rows.first.id : null,
      limit: null,
    );
  }

  @override
  Future<ChatMessage> message(
    String sessionId,
    String messageId, {
    required String directory,
  }) async {
    String? before;
    do {
      final rows = await bridge.messages(
        local(sessionId),
        limit: 500,
        before: before,
      );
      for (final row in rows) {
        if (row.id == messageId) {
          return normalizeMessage(row, sessionId, history: true);
        }
      }
      if (rows.length < 500 || rows.first.id == before) break;
      before = rows.first.id;
    } while (true);
    throw const FormatException('Không tìm thấy tin nhắn trong bridge.');
  }

  @override
  Future<ChatOptions> chatOptions({required String directory}) async {
    if ((backend == AgentBackendId.codex ||
            backend == AgentBackendId.antigravity) &&
        capabilities.models) {
      try {
        final response = await bridge.request(
          'GET',
          '/models',
          query: {'backend': backend.name},
        );
        if (response is! List) {
          throw FormatException(
            'Danh sách model ${backend.label} không hợp lệ.',
          );
        }
        final rows = response.map(bridgeObject).toList();
        ChatModel model(Map<String, dynamic> row) => ChatModel(
          providerId: backend.name,
          modelId: row['model'] as String,
          name: row['displayName'] as String,
          imageInput:
              row['inputModalities'] is List &&
              (row['inputModalities'] as List).contains('image'),
        );
        return ChatOptions(
          models: rows.map(model).toList(),
          defaultModel: rows
              .where((row) => row['isDefault'] == true)
              .map(model)
              .firstOrNull,
        );
      } on RcBridgeException catch (error) {
        if (error.code == 'codex_protocol_unsupported') {
          _codexUnsupportedAt = bridge.codexVerification;
        }
        rethrow;
      }
    }
    return ChatOptions(
      models: [
        if (capabilities.models)
          for (final id in ['sonnet', 'haiku', 'opus'])
            ChatModel(providerId: backend.name, modelId: id, name: id),
      ],
    );
  }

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
  }) => _prompt(sessionId, text: text, messageId: messageId, model: model);

  Future<void> _prompt(
    String sessionId, {
    required String text,
    String? messageId,
    ChatModel? model,
    List<BridgeAttachment> attachments = const [],
  }) => sendTurn(
    sessionId,
    messageId,
    () => _sendPrompt(
      sessionId,
      text: text,
      messageId: messageId,
      model: model,
      attachments: attachments,
    ),
  );

  Future<void> _sendPrompt(
    String sessionId, {
    required String text,
    String? messageId,
    ChatModel? model,
    List<BridgeAttachment> attachments = const [],
  }) async {
    if (!capabilities.prompt) throw StateError('CLI chưa hỗ trợ gửi tin.');
    var confirmed = false;
    final deadline = DateTime.now().add(timeout - const Duration(seconds: 1));
    Future<bool> confirm() async =>
        await confirmActiveSend
                ?.call(sessionId)
                .timeout(const Duration(seconds: 20), onTimeout: () => false) ==
            true &&
        DateTime.now().isBefore(deadline);
    final promptId = messageId ?? newMessageId();
    _promptErrors.remove(promptId);
    try {
      var session = _sessions[local(sessionId)];
      if (backend == AgentBackendId.codex ||
          (backend == AgentBackendId.claude ||
                  backend == AgentBackendId.antigravity) &&
              session?.liveOnTerminal == true) {
        session = await refreshSession(sessionId);
      }
      void checkTerminalBusy(BridgeSession? session) {
        if (session?.terminalBusy == true) {
          throw const RcBridgeException(
            'terminal_busy',
            terminalBusyMessage,
            status: 409,
          );
        }
      }

      checkTerminalBusy(session);
      confirmationLiveKind = session?.liveKind;
      if (session?.liveKind == 'headless' ||
          (session?.liveOnTerminal ??
              (_statuses[local(sessionId)] == 'active'))) {
        confirmed = await confirm();
        if (!confirmed) {
          throw const RcBridgeException(
            'session_active',
            'Đã huỷ gửi vào session đang chạy ở terminal.',
            status: 409,
          );
        }
      }
      Future<void> send() async {
        final receipt = await bridge.prompt(
          local(sessionId),
          id: promptId,
          text: text,
          attachments: attachments,
          model: capabilities.models && model?.providerId == backend.name
              ? model?.modelId
              : null,
          confirmActive: confirmed,
          queueIfBusy: attachments.isEmpty,
        );
        if (!receipt.accepted) {
          throw const RcBridgeException(
            'prompt_not_accepted',
            'CLI chưa nhận bàn giao.',
            status: 409,
          );
        }
        if (receipt.recovered) {
          bridge.reportRecoveryNotice(
            backend.name,
            local(sessionId),
            promptId: promptId,
          );
        }
      }

      try {
        await send();
      } on RcBridgeException catch (error) {
        if (error.code != 'session_active' || confirmed) rethrow;
        // A workflow can start after the list snapshot. Fetch just this session
        // so the existing confirmation callback receives the correct warning.
        BridgeSession? current;
        try {
          current = await refreshSession(sessionId);
          confirmationLiveKind = current.liveKind;
        } catch (_) {
          confirmationLiveKind = error.message.contains('workflow')
              ? 'headless'
              : null;
        }
        checkTerminalBusy(current);
        confirmed = await confirm();
        if (!confirmed) rethrow;
        await send();
      }
    } on RcBridgeException catch (error) {
      if (backend == AgentBackendId.codex &&
          error.code == 'codex_protocol_unsupported') {
        _codexUnsupportedAt = bridge.codexVerification;
        throw BridgePromptException(
          error.status ?? 502,
          'Giao thức Codex chưa được hỗ trợ',
        );
      }
      if (backend == AgentBackendId.codex &&
          error.code == 'codex_workspace_policy') {
        throw BridgePromptException(error.status ?? 403, error.message);
      }
      if (const {
        'terminal_busy',
        'session_stopping',
        'interrupt_failed',
      }.contains(error.code)) {
        final message = error.code == 'terminal_busy'
            ? terminalBusyMessage
            : 'Chưa xác nhận được lượt đã dừng. Tin nhắn được giữ lại để thử lại.';
        _promptErrors[promptId] = message;
        if (_promptErrors.length > 128) {
          _promptErrors.remove(_promptErrors.keys.first);
        }
        throw BridgePromptException(
          error.status ?? 409,
          message,
          code: error.code,
        );
      }
      if (error.code == 'session_busy') {
        throw BridgePromptException(
          error.status ?? 409,
          error.message,
          code: 'session_busy',
        );
      }
      if (error.code == 'auth_required' || error.code == 'agy_auth_required') {
        bridge.reportAuthRequired(backend.name, local(sessionId));
      }
      if (error.status == 409 && error.code == 'claude_resume_incomplete') {
        bridge.reportRecoveryRequired(backend.name, local(sessionId));
      }
      if (error.code == 'invalid_attachment' ||
          error.code == 'image_input_unsupported') {
        throw BridgePromptException(
          error.status ?? 400,
          error.message == 'Claude Code chỉ nhận ảnh tối đa 5 MB mỗi ảnh.'
              ? error.message
              : error.code == 'image_input_unsupported'
              ? backend == AgentBackendId.codex
                    ? 'Model Codex đã chọn không hỗ trợ nhận ảnh.'
                    : 'Backend này chưa hỗ trợ nhận ảnh. Hãy kết nối lại để cập nhật.'
              : 'Ảnh đính kèm không hợp lệ. Hãy chọn lại ảnh rồi gửi.',
        );
      }
      if (error.status == 409 && error.code == 'claude_resume_incomplete') {
        // A 409 which needs recovery is not "busy": keep it a hard failure.
        throw BridgePromptException(409, error.message, code: error.code);
      }
      // Preserve the existing outbox's retryable HTTP classification.
      throw OpencodeHttpException(
        error.status ?? 500,
        'POST',
        '/sessions/{id}/prompt',
      );
    }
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
    if (attachments.isEmpty) {
      return promptAsync(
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
    if (attachments.isNotEmpty && !capabilities.imageInput) {
      throw BridgePromptException(400, 'Backend này chưa hỗ trợ nhận ảnh.');
    }
    if (backend == AgentBackendId.codex && model?.imageInput == false) {
      throw BridgePromptException(
        400,
        'Model Codex đã chọn không hỗ trợ nhận ảnh.',
      );
    }
    if (backend == AgentBackendId.claude &&
        attachments.any((image) => image.sizeBytes > maxClaudeImageBytes)) {
      throw BridgePromptException(
        400,
        'Claude Code chỉ nhận ảnh tối đa 5 MB mỗi ảnh.',
      );
    }
    final uploaded = <BridgeAttachment>[];
    for (final image in attachments) {
      final path = image.remotePath;
      if (path == null || !path.startsWith('/')) {
        throw BridgePromptException(
          400,
          'Ảnh chưa được tải lên server qua SSH.',
        );
      }
      uploaded.add(
        BridgeAttachment(
          path: path,
          mime: image.mimeType,
          name: image.filename,
        ),
      );
    }
    return _prompt(
      sessionId,
      text: text,
      attachments: uploaded,
      messageId: messageId,
      model: model,
    );
  }

  @override
  Future<void> abort(String sessionId, {required String directory}) =>
      interruptTurn(sessionId, () async {
        if (!capabilities.interrupt) throw StateError('CLI chưa hỗ trợ dừng.');
        await bridge.interrupt(local(sessionId));
        _snapshot = null;
        _permissionsSnapshot = null;
      });

  @override
  Future<TerminalQueueSnapshot> fetchTerminalQueue(String sessionId) =>
      bridge.terminalQueue(local(sessionId));

  @override
  Future<void> enqueueTerminalQueue(
    String sessionId, {
    required String id,
    required String text,
    required TerminalQueueMode mode,
    String? model,
  }) => bridge.enqueueTerminalQueue(
    local(sessionId),
    id: id,
    text: text,
    mode: mode,
    model: model,
  );

  @override
  Future<void> cancelTerminalQueueItem(String sessionId, String itemId) =>
      bridge.cancelTerminalQueueItem(local(sessionId), itemId);

  Map<String, dynamic> permissionData(BridgePermission request) => {
    'id': scoped(request.id),
    'sessionID': scoped(request.sessionId),
    'permission': request.tool,
    'patterns': [
      for (final key in [
        'command',
        'file_path',
        'filePath',
        'path',
        'url',
        'pattern',
      ])
        if (request.input[key] is String) request.input[key] as String,
    ],
    'metadata': {
      ...request.input,
      if (request.automationReason != null)
        'automationReason': request.automationReason,
    },
  };

  Future<BridgeAutomationState> automationState(String sessionId) =>
      bridge.sessionAutomation(scoped(local(sessionId)));

  Future<BridgeAutomationState> setAutomation(
    String sessionId, {
    required bool? autoAccess,
    required bool? autoMerge,
  }) => bridge.setSessionAutomation(
    scoped(local(sessionId)),
    autoAccess: autoAccess,
    autoMerge: autoMerge,
  );

  Map<String, dynamic> questionData(BridgePermission permission) {
    final id = scoped(permission.id);
    _questionIds.add(id);
    return {
      'id': id,
      'sessionID': scoped(permission.sessionId),
      'questions': permission.questions,
    };
  }

  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => [
    if (capabilities.permissions)
      for (final permission in await bridge.permissions())
        if (permission.backend == backend.name && !permission.isQuestion)
          PermissionRequest.fromJson(permissionData(permission)),
  ];
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      [
        if (capabilities.permissions)
          for (final permission in await _permissions())
            if (permission.backend == backend.name && !permission.isQuestion)
              PendingRequest.fromJson(permissionData(permission)),
      ];
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async => [
    if (capabilities.permissions)
      for (final permission in await _permissions())
        if (permission.backend == backend.name && permission.isQuestion)
          PendingRequest.fromJson(questionData(permission)),
  ];
  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => [
    if (capabilities.permissions)
      for (final permission in await bridge.permissions())
        if (permission.backend == backend.name && permission.isQuestion)
          QuestionRequest.fromJson(questionData(permission)),
  ];
  @override
  Future<void> replyQuestion(
    String requestId,
    List<List<String>> answers, {
    required String directory,
  }) async {
    if (!capabilities.permissions) throw StateError('CLI chưa hỗ trợ câu hỏi.');
    await bridge.replyPermission(
      local(requestId),
      BridgePermissionDecision.once,
      answers: answers,
    );
    _questionIds.remove(requestId);
  }

  @override
  Future<void> rejectQuestion(
    String requestId, {
    required String directory,
  }) async {
    if (!capabilities.permissions) throw StateError('CLI chưa hỗ trợ câu hỏi.');
    await bridge.replyPermission(
      local(requestId),
      BridgePermissionDecision.reject,
    );
    _questionIds.remove(requestId);
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    if (!capabilities.permissions) throw StateError('CLI chưa hỗ trợ quyền.');
    await bridge.replyPermission(
      local(requestId),
      BridgePermissionDecision.values.byName(reply.name),
      message: message,
    );
  }

  Iterable<OpencodeEvent> normalizeEvent(BridgeEvent event) sync* {
    if (event.backend.isEmpty &&
        const {'reconnecting', 'reconnected'}.contains(event.type)) {
      yield OpencodeEvent(type: event.type, properties: const {});
      return;
    }
    if (event.backend != backend.name || !_seen.add(event.id)) return;
    if (_seen.length > 2048) _seen.remove(_seen.first);
    final id = scoped(event.sessionId);
    final data = event.data;
    OpencodeEvent normalized(String type, Map<String, dynamic> properties) =>
        OpencodeEvent(
          type: type,
          properties: {'sessionID': id, ...properties},
          directory: _sessions[event.sessionId]?.directory,
          receivedAt: event.at,
        );
    switch (event.type) {
      case 'session.deleted':
        _sessions.remove(event.sessionId);
        yield normalized('session.deleted', {
          'info': {'id': id},
        });
      case 'session.created':
      case 'session.updated':
        if (data['worker'] == true) {
          // A coding worker is a progress card in its opener's chat, not a row.
          _sessions.remove(event.sessionId);
          yield normalized('session.deleted', {
            'info': {'id': id},
          });
          return;
        }
        final session = normalizeSession(BridgeSession.fromJson(data));
        yield normalized(event.type, {'info': session.toJson()});
      case 'session.status':
        _statuses[event.sessionId] = data['status'] as String;
        yield normalized('session.status', {
          'status': {'type': data['status'], 'state': ?data['state']},
        });
      case 'session.error':
        if (backend == AgentBackendId.codex &&
            data['code'] == 'codex_protocol_unsupported') {
          _codexUnsupportedAt = bridge.codexVerification;
        }
        if (data['code'] == 'usage_limit') {
          // Quota has its own destination card and durable handoff notice. Keep
          // the shared status authoritative without a second generic error alert.
          yield normalized('session.status', {
            'status': {'type': 'error'},
          });
          yield normalized('session.usage_limit', {'error': data});
          return;
        }
        yield normalized('session.error', {
          'error': data,
          'authEventId': event.id,
        });
      case 'session.resume_failed':
        yield normalized(event.type, data);
      case 'message.refresh':
      case 'session.compacted':
        yield normalized('message.refresh', {});
      case 'session.recovered':
        final message = data['message'];
        if (message is String && message.isNotEmpty) {
          yield normalized('session.recovered', {
            'message': message,
            'promptId': data['promptId'],
          });
        }
      case 'worker.updated':
        // The same card id is replaced in place; no new message per change.
        final message = normalizeMessage(BridgeMessage.fromJson(data), id);
        yield normalized('message.updated', {
          'info': _infos['$id/${message.info.id}'],
        });
        for (final part in message.parts) {
          yield normalized('message.part.updated', {'part': part.data});
        }
      case 'message.created':
        if (data['pending'] == true) return;
        final message = normalizeMessage(BridgeMessage.fromJson(data), id);
        yield normalized('message.updated', {
          'info': _infos['$id/${message.info.id}'],
        });
        for (final part in message.parts) {
          yield normalized('message.part.updated', {'part': part.data});
        }
      case 'part.delta':
        final key = '$id/${data['messageId']}/${data['partId']}';
        final old = _parts[key];
        final part = <String, dynamic>{
          'id': data['partId'],
          'messageID': data['messageId'],
          'sessionID': id,
          'type': data['type'],
          'text': '${old?['text'] ?? ''}${data['delta'] ?? ''}',
        };
        _parts[key] = part;
        yield normalized('message.part.updated', {'part': part});
      case 'part.updated':
        final part = _part(
          BridgePart.fromJson(bridgeObject(data['part'])),
          id,
          data['messageId'] as String,
        );
        _parts['$id/${data['messageId']}/${part['id']}'] = part;
        yield normalized('message.part.updated', {'part': part});
      case 'message.updated':
        if (data['tokens'] is! Map<String, dynamic>) return;
        final key = '$id/${data['messageId']}';
        final info = <String, dynamic>{
          ...?_infos[key],
          'id': data['messageId'],
          'sessionID': id,
          'role': 'assistant',
          'type': 'bridge',
          'tokens': bridgeObject(data['tokens']),
        };
        _infos[key] = info;
        yield normalized('message.updated', {'info': info});
      case 'message.completed':
        final key = '$id/${data['messageId']}';
        final previous =
            _infos[key] ??
            {'id': data['messageId'], 'sessionID': id, 'role': 'assistant'};
        final info = <String, dynamic>{
          ...previous,
          'type': 'bridge',
          'time': {
            ...jsonObject(previous['time']),
            if (responseTime(data['completedAt']) case final DateTime at)
              'completed': at.millisecondsSinceEpoch,
          },
          'turnComplete':
              data['turnComplete'] == true && data['interrupted'] != true,
          'interrupted': data['interrupted'] == true,
          'finish': ?data['finish'],
          if (data['tokens'] is Map<String, dynamic>)
            'tokens': bridgeObject(data['tokens']),
          if (data['interrupted'] == true)
            'error': {'message': 'Lượt chạy đã dừng.'},
        };
        _infos[key] = info;
        yield normalized('message.updated', {'info': info});
      case 'permission.requested':
        if (capabilities.permissions) {
          final permissions = bridgePermissions([data]);
          if (permissions.isNotEmpty) {
            final permission = permissions.single;
            if (permission.isQuestion) {
              yield normalized('question.asked', questionData(permission));
            } else {
              yield normalized('permission.asked', permissionData(permission));
            }
          }
        }
      case 'permission.automated':
      case 'permission.resolved':
        final reqId = scoped(data['id'] as String);
        if (_questionIds.remove(reqId)) {
          yield normalized(
            data['decision'] == 'reject'
                ? 'question.rejected'
                : 'question.replied',
            {'requestID': reqId},
          );
        } else {
          yield normalized('permission.replied', {
            'requestID': reqId,
            'reply': data['decision'],
            if (event.type == 'permission.automated') ...{
              'automatic': true,
              'label': data['label'],
            },
          });
        }
    }
  }
}

class AccountSession extends OpencodeSession {
  const AccountSession({
    required this.source,
    required super.id,
    required super.backend,
    required super.directory,
    required super.projectId,
    required super.title,
    super.model,
    super.parentId,
    super.parentSessionId,
    super.treeParentId,
    super.treeParentVerified,
    super.updatedAt,
    super.createdAt,
    super.lastAssistantResponse,
    super.archivedAt,
    super.backgroundWork,
  });
  final BridgeSession source;

  String? get _qualifiedParent {
    final parent = source.parentSessionId ?? parentSessionId;
    if (parent == null) return null;
    if (parent.startsWith('opencode:')) return bridgeLocalId(parent);
    if (parent.startsWith('ses_') ||
        AgentBackendId.values.any(
          (candidate) => parent.startsWith('${candidate.name}:'),
        )) {
      return parent;
    }
    return backendSessionId(backend, parent);
  }

  @override
  Map<String, dynamic> toJson() => {
    ...super.toJson(),
    'model': source.model,
    'account': source.account,
    'accountLabel': source.accountLabel,
    'terminalActive': source.status == BridgeSessionStatus.active,
    'bridgeStatus': source.status.name,
    'origin': ?source.origin?.name,
    'autoArchiveEligible': source.autoArchiveEligible,
    'state': ?source.state?.name,
    'remoteArchived': ?source.archived,
    'archivedBy': source.archivedBy,
    'restoredAt': source.restoredAt?.toIso8601String(),
    'time': {
      ...jsonObject(super.toJson()['time']),
      if (source.archived != null)
        'archived': source.archived!
            ? (source.archivedAt ?? source.createdAt).millisecondsSinceEpoch
            : 0,
    },
    'liveOnTerminal': ?source.liveOnTerminal,
    'liveKind': source.liveKind,
    'parentSessionId': _qualifiedParent,
    if (source.treeParentId != null || source.treeParentVerified)
      'treeParentId': source.treeParentId,
    if (source.treeParentVerified) 'treeParentVerified': true,
    'backgroundWork': source.backgroundWork.toJson(),
    'waitingFor': source.waitingFor,
    if (source.error.isNotEmpty) 'error': source.error,
    'needsRecovery': source.needsRecovery,
  };
}
