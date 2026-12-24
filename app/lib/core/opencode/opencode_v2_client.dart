import 'dart:convert';
import 'dart:io';

import 'opencode_client.dart';
import 'onboarding_models.dart';
import 'opencode_v2_adapter.dart';
import 'message_id.dart';
import 'semver.dart';

class OpencodeV2Client extends OpencodeClient {
  OpencodeV2Client({
    required super.baseUrl,
    required String password,
    super.timeout,
  }) : _authorization =
           'Basic ${base64Encode(utf8.encode('opencode:$password'))}';

  final String _authorization;
  final _permissionOwners = <String, String>{};
  final _forms = <String, QuestionRequest>{};

  @override
  bool get supportsTodos => false;
  @override
  bool get supportsProviderLogin => false;
  @override
  bool get supportsDefaultModelUpdate => false;
  @override
  bool get supportsImageInput => true;

  @override
  OpencodeProtocol get protocol => OpencodeProtocol.v2;

  @override
  Map<String, String> get requestHeaders => {
    HttpHeaders.authorizationHeader: _authorization,
  };

  @override
  String get eventPath => '/api/event';

  @override
  Future<OpencodeHealth> health() async {
    final info = jsonObject(await request('GET', '/info'));
    final version = jsonString(info['version']);
    if (version == null) {
      throw const FormatException(
        'Phản hồi info của opencode v2 không hợp lệ.',
      );
    }
    return OpencodeHealth(healthy: true, version: version);
  }

  @override
  Future<List<OpencodeProject>> projects() async {
    final response = await request('GET', '/project');
    final rows = response is List
        ? response.whereType<Map>().map(jsonObject)
        : _dataRows(response);
    return rows
        .map(
          (row) => OpencodeProject.fromJson({
            ...row,
            'worktree': row['worktree'] ?? row['canonical'],
          }),
        )
        .where((project) => project.worktree.isNotEmpty)
        .toList();
  }

  @override
  Future<List<OpencodeSession>> sessions(String directory) async {
    final sessions = <OpencodeSession>[];
    final cursors = <String>{};
    String? cursor;
    do {
      final response = await request(
        'GET',
        '/session',
        query: {
          if (directory.isNotEmpty) 'directory': directory,
          'cursor': ?cursor,
        },
      );
      final root = jsonObject(response);
      sessions.addAll(
        _dataRows(response)
            .map(OpencodeSession.fromJson)
            .where((session) => session.id.isNotEmpty),
      );
      final next = jsonString(jsonObject(root['cursor'])['next']);
      if (next == null || !cursors.add(next)) break;
      cursor = next;
    } while (true);
    return sessions;
  }

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final response = jsonObject(
      await request(
        'POST',
        '/session',
        body: {
          'location': {'directory': directory},
          'title': ?(title != null && title.trim().isNotEmpty
              ? title.trim()
              : null),
          if (askToolPermission)
            'permissions': [
              {'action': '*', 'resource': '*', 'effect': 'ask'},
            ],
        },
      ),
    );
    final data = jsonObject(response['data']);
    final session = OpencodeSession.fromJson({
      ...data,
      'directory': jsonString(data['directory']) ?? directory,
    });
    if (session.id.isEmpty) {
      throw const FormatException('Phản hồi tạo lane không hợp lệ.');
    }
    return session;
  }

  String _sessionPath(String id) => '/session/${Uri.encodeComponent(id)}';
  Map<String, String> _location(String directory) => {
    if (directory.isNotEmpty) 'location[directory]': directory,
  };

  @override
  Map<String, String> sharedSessionLocation(String directory) =>
      _location(directory);

  @override
  Future<void> deleteSession(String id, {required String directory}) async {
    await request('DELETE', _sessionPath(id));
    _permissionOwners.removeWhere((_, owner) => owner == id);
    _forms.removeWhere((_, form) => form.sessionId == id);
  }

  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    await request(
      'PATCH',
      _sessionPath(id),
      body: {
        if (title != null) 'title': title.trim(),
        if (archivedAt != null || restore) 'archived': !restore,
      },
    );
    return OpencodeSession.fromJson(
      _data(await request('GET', _sessionPath(id))),
    );
  }

  @override
  Future<bool> supportsSessionArchive() async => true;

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    final data = _data(await request('GET', '/session/active'));
    return {
      for (final entry in data.entries)
        if (jsonObject(entry.value)['type'] == 'running')
          entry.key: const OpencodeSessionStatus(type: 'busy'),
    };
  }

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    final response = await request(
      'GET',
      '${_sessionPath(sessionId)}/message',
      query: {
        if (before == null) 'order': 'desc' else 'cursor': before,
        if (limit != null) 'limit': '$limit',
      },
    );
    final rows = _dataRows(response).toList();
    final messages =
        rows
            .map((row) => ChatMessage.fromJson(v2MessageJson(row, sessionId)))
            .toList()
          ..sort(compareChatMessages);
    return MessagePage(
      messages: messages,
      nextCursor: rows.isEmpty
          ? null
          : jsonString(jsonObject(jsonObject(response)['cursor'])['next']),
      // V2 always supplies cursors, including on a full terminal page. An empty
      // next page ends pagination; never fall back to v1's growing limit window.
      limit: null,
    );
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async {
    if (limit != null) {
      return (await messagePage(
        sessionId,
        directory: directory,
        limit: limit,
      )).messages;
    }
    final result = <ChatMessage>[];
    final seen = <String>{};
    String? cursor;
    do {
      final page = await messagePage(
        sessionId,
        directory: directory,
        before: cursor,
      );
      result.addAll(page.messages);
      cursor = page.nextCursor;
    } while (cursor != null && seen.add(cursor));
    return mergeChatMessages(const [], result);
  }

  @override
  Future<ChatMessage> message(
    String sessionId,
    String messageId, {
    required String directory,
  }) async {
    final data = _data(
      await request(
        'GET',
        '${_sessionPath(sessionId)}/message/${Uri.encodeComponent(messageId)}',
      ),
    );
    if (data['id'] != messageId) {
      throw const FormatException('Phản hồi tin nhắn không khớp yêu cầu.');
    }
    return ChatMessage.fromJson(v2MessageJson(data, sessionId));
  }

  Future<void> switchModel(String sessionId, ChatModel model) async {
    await request(
      'POST',
      '${_sessionPath(sessionId)}/model',
      body: {
        'model': {'id': model.modelId, 'providerID': model.providerId},
      },
    );
  }

  Future<void> switchAgent(String sessionId, String agent) async {
    await request(
      'POST',
      '${_sessionPath(sessionId)}/agent',
      body: {'agent': agent},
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
    List<ChatImageAttachment> attachments = const [],
  }) => promptWithAttachments(
    sessionId,
    directory: directory,
    text: text,
    messageId: messageId,
    model: model,
    agent: agent,
    system: system,
    tools: tools,
    noReply: noReply,
    attachments: attachments,
  );

  @override
  Future<void> promptWithAttachments(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
    List<ChatImageAttachment> attachments = const [],
  }) => sendTurn(sessionId, messageId, () async {
    if (attachments.length > maxChatImageCount ||
        attachments.any(
          (attachment) =>
              !attachment.uploaded ||
              attachment.sizeBytes <= 0 ||
              attachment.sizeBytes > maxChatImageBytes,
        ) ||
        attachments.fold<int>(0, (size, image) => size + image.sizeBytes) >
            maxChatImageTotalBytes) {
      throw ArgumentError('Ảnh vượt quá giới hạn gửi cho opencode v2.');
    }
    // Allocate once, before any request, so every prompt has an app-owned ID.
    final id = messageId ?? newMessageId();
    if (agent != null) await switchAgent(sessionId, agent);
    if (model != null) await switchModel(sessionId, model);
    final instructions =
        system ?? (noReply ? null : await defaultSystemPrompt());
    if (instructions != null) {
      await request(
        'PUT',
        '/experimental${_sessionPath(sessionId)}/instructions/entries/remote-cli-system',
        body: {'value': instructions},
      );
    }
    if (instructions == null && !noReply) {
      await request(
        'DELETE',
        '/experimental${_sessionPath(sessionId)}/instructions/entries/remote-cli-system',
      );
    }
    if (tools != null && tools.isNotEmpty) {
      await request(
        'PATCH',
        _sessionPath(sessionId),
        body: {
          'permissions': [
            for (final tool in tools.entries)
              {
                'action': tool.key,
                'resource': '*',
                'effect': tool.value ? 'allow' : 'deny',
              },
          ],
        },
      );
    }
    final Map<String, dynamic> body = {
      'id': id,
      'text': text,
      if (attachments.isNotEmpty)
        'files': [
          for (final attachment in attachments)
            {
              'uri': Uri.file(attachment.remotePath!).toString(),
              'name': _safeFileName(attachment.filename),
            },
        ],
      if (noReply) 'resume': false,
    };
    if (utf8.encode(jsonEncode(body)).length > maxChatImageTotalBytes) {
      throw ArgumentError('Nội dung gửi vượt quá giới hạn API opencode v2.');
    }
    await request('POST', '${_sessionPath(sessionId)}/prompt', body: body);
  });

  String _safeFileName(String filename) {
    final leaf = filename.split(RegExp(r'[/\\]')).last;
    final cleaned = leaf.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final safe = cleaned.replaceAll(RegExp(r'^\.+'), '');
    return safe.isEmpty ? 'image' : safe;
  }

  @override
  Future<void> abort(String sessionId, {required String directory}) =>
      interruptTurn(
        sessionId,
        () async {
          await request('POST', '${_sessionPath(sessionId)}/interrupt');
        },
        reconcile: () => reconcileStoppedTurn(sessionId, directory: directory),
      );

  List<PermissionRequest> _permissions(Object? response) =>
      _dataRows(response).map((row) {
        final mapped = v2Permission(row);
        final request = PermissionRequest.fromJson(mapped);
        _permissionOwners[request.id] = request.sessionId;
        return request;
      }).toList();

  List<QuestionRequest> _questions(Object? response) =>
      _dataRows(response).map((row) {
        final request = QuestionRequest.fromJson(v2Form(row));
        _forms[request.id] = request;
        return request;
      }).toList();

  Future<List<PermissionRequest>> sessionPermissions(String sessionId) async =>
      _permissions(
        await request('GET', '${_sessionPath(sessionId)}/permission'),
      );

  Future<List<QuestionRequest>> sessionForms(String sessionId) async =>
      _questions(await request('GET', '${_sessionPath(sessionId)}/form'));

  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => _permissions(await request('GET', '/permission/request'));

  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => _questions(await request('GET', '/form'));

  @override
  Future<List<PendingRequest>> pendingPermissions({
    String? directory,
  }) async => [
    for (final row in _dataRows(await request('GET', '/permission/request')))
      PendingRequest.fromJson(v2Permission(row)),
  ];

  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async => [
    for (final row in _dataRows(await request('GET', '/form')))
      PendingRequest.fromJson(v2Form(row)),
  ];

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    if (!_permissionOwners.containsKey(requestId)) {
      await permissionRequests(directory: directory);
    }
    final owner = _permissionOwners[requestId];
    if (owner == null) throw StateError('Yêu cầu quyền đã kết thúc.');
    await request(
      'POST',
      '${_sessionPath(owner)}/permission/${Uri.encodeComponent(requestId)}/reply',
      body: {'decision': reply.name, 'message': ?message},
    );
    _permissionOwners.remove(requestId);
  }

  Future<QuestionRequest> _form(String requestId, String directory) async {
    if (!_forms.containsKey(requestId)) {
      await questionRequests(directory: directory);
    }
    final form = _forms[requestId];
    if (form == null) throw StateError('Biểu mẫu đã kết thúc.');
    return form;
  }

  @override
  Future<void> replyQuestion(
    String requestId,
    List<List<String>> answers, {
    required String directory,
  }) async {
    final form = await _form(requestId, directory);
    await request(
      'POST',
      '${_sessionPath(form.sessionId)}/form/${Uri.encodeComponent(requestId)}/reply',
      body: v2FormAnswer(form, answers),
    );
    _forms.remove(requestId);
  }

  @override
  Future<void> rejectQuestion(
    String requestId, {
    required String directory,
  }) async {
    final form = await _form(requestId, directory);
    await request(
      'DELETE',
      '${_sessionPath(form.sessionId)}/form/${Uri.encodeComponent(requestId)}',
    );
    _forms.remove(requestId);
  }

  @override
  Future<List<OpencodeTodo>> todos(
    String sessionId, {
    required String directory,
  }) async => const [];

  @override
  Future<ChatOptions> chatOptions({required String directory}) async {
    final values = await Future.wait([
      request('GET', '/model', query: _location(directory)),
      request('GET', '/agent', query: _location(directory)),
      request('GET', '/model/default', query: _location(directory)),
      serverConfig(directory: directory),
    ]);
    final models = _dataRows(values[0])
        .where((row) => row['enabled'] == true)
        .map((row) => ChatModel.fromJson(v2Model(row)))
        .toList();
    final agents = _dataRows(values[1])
        .where((row) => row['hidden'] != true && row['mode'] != 'subagent')
        .map(
          (row) => ChatAgent.fromJson({
            ...row,
            'name': row['id'],
            if (row['model'] is Map) 'model': v2Model(jsonObject(row['model'])),
          }),
        )
        .toList();
    final defaultModel = jsonObject(values[2])['data'];
    final config = jsonObject(values[3]);
    return ChatOptions(
      models: models,
      agents: agents,
      defaultModel: defaultModel is Map
          ? ChatModel.fromJson(v2Model(jsonObject(defaultModel)))
          : null,
      defaultAgent:
          jsonString(config['default_agent']) ??
          agents.where((agent) => agent.name == 'build').firstOrNull?.name ??
          agents.firstOrNull?.name,
    );
  }

  @override
  Future<ProviderCatalog> providerCatalog() async {
    final values = await Future.wait([
      request('GET', '/provider'),
      request('GET', '/model'),
      request('GET', '/model/default'),
    ]);
    final models = _dataRows(values[1])
        .where((row) => row['enabled'] == true)
        .toList();
    final connected = models
        .map((model) => model['providerID'] as String)
        .toSet();
    return ProviderCatalog(
      providers: [
        for (final provider in _dataRows(values[0]))
          ProviderCatalogEntry(
            id: provider['id'] as String,
            name: provider['name'] as String,
            connected: connected.contains(provider['id']),
            models: {
              for (final model in models.where(
                (model) => model['providerID'] == provider['id'],
              ))
                model['id'] as String: ProviderModelInfo.fromJson(
                  model['id'] as String,
                  {
                    ...model,
                    'cost': {
                      ...?jsonObjects(model['cost']).firstOrNull,
                      'tiers': jsonObjects(model['cost']),
                    },
                  },
                ),
            },
          ),
      ],
      connectedIds: connected,
      defaultModel: jsonObject(values[2])['data'] is Map
          ? ChatModel.fromJson(v2Model(_data(values[2]))).id
          : null,
    );
  }

  @override
  Future<Map<String, dynamic>> serverConfig({String? directory}) async {
    final response = await request(
      'GET',
      '/config',
      query: _location(directory ?? ''),
    );
    final merged = <String, dynamic>{};
    for (final entry in jsonObjects(response)) {
      if (entry['type'] == 'document') merged.addAll(jsonObject(entry['info']));
    }
    final model = merged['model'];
    if (model is Map) {
      final ref = jsonObject(model);
      merged['model'] = '${ref['providerID']}/${ref['model']}';
    }
    return merged;
  }

  @override
  Future<void> setDefaultModel(String model) async =>
      throw const UnsupportedOnV2();
  @override
  Future<Map<String, List<ProviderAuthMethod>>> providerAuthMethods() async =>
      const {};
  @override
  Future<OAuthAuthorization> authorizeProvider({
    required String providerId,
    required int method,
    Map<String, dynamic> inputs = const {},
  }) async => throw const UnsupportedOnV2();
  @override
  Future<void> providerOAuthCallback({
    required String providerId,
    required int method,
    String? code,
    Duration? timeout,
    Future<void>? cancelWhen,
  }) async => throw const UnsupportedOnV2();
  @override
  Future<void> saveProviderApiKey(String providerId, String key) async =>
      throw const UnsupportedOnV2();
  @override
  Future<void> deleteProviderAuth(String providerId) async =>
      throw const UnsupportedOnV2();
  @override
  Future<void> disposeProviders() async {} // v2 applies integration changes live.

  @override
  Future<Map<String, Set<String>>> configuredProviders() async {
    final models = _dataRows(await request('GET', '/model'))
        .where((row) => row['enabled'] == true);
    final result = <String, Set<String>>{};
    for (final model in models) {
      result
          .putIfAbsent(model['providerID'] as String, () => {})
          .add(model['id'] as String);
    }
    return result;
  }

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) {
    return super.request(
      method,
      '/api$path',
      query: query,
      body: body,
      requestTimeout: requestTimeout,
      cancelWhen: cancelWhen,
      onResponse: onResponse,
    );
  }

  static Map<String, dynamic> _data(Object? response) {
    final data = jsonObject(response)['data'];
    if (data is! Map) {
      throw const FormatException('Phản hồi opencode v2 không hợp lệ.');
    }
    return jsonObject(data);
  }

  static Iterable<Map<String, dynamic>> _dataRows(Object? response) {
    final data = jsonObject(response)['data'];
    if (data is! List) {
      throw const FormatException(
        'Phản hồi danh sách opencode v2 không hợp lệ.',
      );
    }
    return data.whereType<Map>().map(jsonObject);
  }
}
