import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'message_id.dart';
import 'chat_models.dart';
import 'onboarding_models.dart';
import 'semver.dart';
import 'todo.dart';
import 'tunnel_http.dart';

export 'models.dart';
export 'chat_models.dart';
export 'todo.dart';

class OpencodeHttpException extends HttpException {
  OpencodeHttpException(this.statusCode, this.method, this.path)
    : super('opencode $method $path: HTTP $statusCode.');

  final int statusCode;
  final String method;
  final String path;
}

class OpencodeProtocolMismatchException implements Exception {
  const OpencodeProtocolMismatchException();

  @override
  String toString() => 'Phiên bản opencode không khớp giao thức.';
}

class UnsupportedOnV2 implements Exception {
  const UnsupportedOnV2();

  static const message = 'Tính năng này không có trên opencode v2.';

  @override
  String toString() => message;
}

// Display reads tolerate bad rows. The destructive provider check opts into
// fail-closed parsing for the same requests (and client fakes keep one API).
const _strictParsing = #opencodeStrictParsing;
bool get _strict => Zone.current[_strictParsing] == true;
Future<T> strictParsing<T>(Future<T> Function() read) =>
    runZoned(read, zoneValues: {_strictParsing: true});

class OpencodeHealth {
  const OpencodeHealth({required this.healthy, required this.version});

  final bool healthy;
  final String version;

  factory OpencodeHealth.fromJson(Map<String, dynamic> json) {
    if (json['healthy'] is! bool ||
        json['version'] is! String ||
        (json['version'] as String).isEmpty) {
      throw const FormatException('Phản hồi health không hợp lệ.');
    }
    return OpencodeHealth(
      healthy: json['healthy'] as bool,
      version: json['version'] as String,
    );
  }
}

enum ContextCompactionOutcome { completed, queued }

class OpencodeClient {
  const OpencodeClient({
    required this.baseUrl,
    this.timeout = const Duration(seconds: 5),
  });

  final Uri baseUrl;
  final Duration timeout;

  static final _turnActions = Expando<_TurnActions>();
  _TurnActions get _actions => _turnActions[this] ??= _TurnActions();

  // Shared by recovery, native fallback and bridge adapters. Caller timeouts
  // never release a delivery while its underlying action still owns the slot.
  Future<void> sendTurn(
    String sessionId,
    String? messageId,
    Future<void> Function() send,
  ) {
    final actions = _actions;
    final key = (sessionId, messageId ?? Object());
    final pending = actions.deliveries[key];
    if (pending != null) return pending;
    final previous = actions.queues[sessionId] ?? Future<void>.value();
    final interrupt = actions.interrupts[sessionId];
    late final Future<void> operation;
    operation = previous
        .catchError((Object _) {})
        .then((_) async {
          await interrupt;
          await actions.interrupts[sessionId];
          final reconcile = actions.unconfirmed[sessionId];
          if (reconcile != null) {
            await reconcile();
            if (identical(actions.unconfirmed[sessionId], reconcile)) {
              actions.unconfirmed.remove(sessionId);
            }
          }
          await send();
        })
        .whenComplete(() {
          actions.deliveries.remove(key);
          if (identical(actions.queues[sessionId], operation)) {
            actions.queues.remove(sessionId);
          }
        });
    actions.deliveries[key] = operation;
    actions.queues[sessionId] = operation;
    return operation;
  }

  Future<void> interruptTurn(
    String sessionId,
    Future<void> Function() interrupt, {
    Future<void> Function()? reconcile,
  }) {
    final actions = _actions;
    if (actions.interrupts[sessionId] case final pending?) return pending;
    if (reconcile != null) actions.unconfirmed[sessionId] = reconcile;
    late final Future<void> operation;
    operation =
        Future<void>(() async {
          // Interrupt must reach a running prompt before its HTTP reply completes.
          await interrupt();
          await reconcile?.call();
          actions.unconfirmed.remove(sessionId);
        }).whenComplete(() {
          if (identical(actions.interrupts[sessionId], operation)) {
            actions.interrupts.remove(sessionId);
          }
        });
    actions.interrupts[sessionId] = operation;
    return operation;
  }

  Future<void> reconcileStoppedTurn(
    String sessionId, {
    required String directory,
  }) async {
    // Acknowledgement can precede idle on older native servers. A fresh status
    // is also required on retry after an uncertain interrupt; never abort again.
    for (var attempt = 0; ; attempt++) {
      final statuses = await sessionStatus(directory: directory);
      if (statuses[sessionId]?.isBusy != true) {
        final permissions = await pendingPermissions(directory: directory);
        final questions = await pendingQuestions(directory: directory);
        if (!permissions.any((request) => request.sessionId == sessionId) &&
            !questions.any((request) => request.sessionId == sessionId)) {
          return;
        }
      }
      if (attempt == 20) {
        throw OpencodeHttpException(409, 'POST', '/session/{id}/abort');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  OpencodeProtocol get protocol => OpencodeProtocol.v1;
  bool get supportsImageInput => protocol == OpencodeProtocol.v1;
  Map<String, String> get requestHeaders => const {};
  String get eventPath => '/global/event';
  bool get supportsTodos => true;
  bool get supportsProviderLogin => true;
  bool get supportsDefaultModelUpdate => true;
  bool get supportsContextCompaction => true;
  String? get contextCompactionUnavailableReason => null;

  // Keep the transport's const construction and identity stable when settings
  // change. The resolver also covers deferred delivery after a lane handoff.
  static final _systemPrompts = Expando<Future<String?> Function()>();
  static final _scopes = Expando<TunnelHttpScope>();
  static final _globalSessionSupport = Expando<bool>();

  TunnelHttpScope get _scope =>
      _scopes[this] ??= TunnelHttpScope.forUrl(baseUrl);

  void close() => _scope.close();

  void setDefaultSystemPrompt(Future<String?> Function() resolver) {
    _systemPrompts[this] = resolver;
  }

  Future<String?> defaultSystemPrompt() async => _systemPrompts[this]?.call();

  Future<OpencodeHealth> health() async => OpencodeHealth.fromJson(
    jsonObject(await _request('GET', '/global/health')),
  );

  Future<ProviderCatalog> providerCatalog() async =>
      ProviderCatalog.fromJson(jsonObject(await _request('GET', '/provider')));

  Future<Map<String, List<ProviderAuthMethod>>> providerAuthMethods() async {
    final response = jsonObject(await _request('GET', '/provider/auth'));
    return {
      for (final entry in response.entries)
        entry.key: (entry.value is List ? entry.value as List : const [])
            .whereType<Map>()
            .map((method) => ProviderAuthMethod.fromJson(jsonObject(method)))
            .toList(),
    };
  }

  Future<OAuthAuthorization> authorizeProvider({
    required String providerId,
    required int method,
    Map<String, dynamic> inputs = const {},
  }) async => OAuthAuthorization.fromJson(
    jsonObject(
      await _request(
        'POST',
        '/provider/${Uri.encodeComponent(providerId)}/oauth/authorize',
        body: {'method': method, if (inputs.isNotEmpty) 'inputs': inputs},
      ),
    ),
  );

  Future<void> providerOAuthCallback({
    required String providerId,
    required int method,
    String? code,
    Duration? timeout,
    Future<void>? cancelWhen,
  }) async {
    final result = await _request(
      'POST',
      '/provider/${Uri.encodeComponent(providerId)}/oauth/callback',
      body: {'method': method, 'code': ?code},
      requestTimeout: timeout,
      cancelWhen: cancelWhen,
    );
    if (result != true) {
      throw const FormatException('Đăng nhập OAuth chưa hoàn tất.');
    }
  }

  Future<void> saveProviderApiKey(String providerId, String key) async {
    await _request(
      'PUT',
      '/auth/${Uri.encodeComponent(providerId)}',
      body: {'type': 'api', 'key': key},
    );
  }

  Future<void> deleteProviderAuth(String providerId) async {
    await _request('DELETE', '/auth/${Uri.encodeComponent(providerId)}');
  }

  Future<Map<String, dynamic>> serverConfig() async =>
      jsonObject(await _request('GET', '/config'));

  Future<void> setDefaultModel(String model) async {
    await _request('PATCH', '/config', body: {'model': model});
  }

  Future<List<OpencodeProject>> projects() async {
    final rows = _activityObjects(await _request('GET', '/project'));
    final projects = rows.map(OpencodeProject.fromJson).toList();
    if (_strict &&
        (projects.any((project) => project.worktree.isEmpty) ||
            rows.any((row) {
              final sandboxes = row['sandboxes'];
              return sandboxes != null &&
                  (sandboxes is! List ||
                      sandboxes.any((path) => path is! String || path.isEmpty));
            }))) {
      throw const FormatException('Phản hồi project không hợp lệ.');
    }
    return projects.where((project) => project.worktree.isNotEmpty).toList();
  }

  Future<List<OpencodeSession>> sessions(String directory) async =>
      _activityObjects(
        await _request(
          'GET',
          '/session',
          query: {'directory': directory, 'scope': 'project'},
        ),
      ).map(_activitySession).nonNulls.toList();

  // null means this v1 server needs directory-scoped discovery. Cache only an
  // unsupported route; transport/server failures must still fail the refresh.
  Future<List<OpencodeSession>?> globalSessions() async {
    if (_globalSessionSupport[this] == false) return null;
    final sessions = <String, OpencodeSession>{};
    final cursors = <String>{};
    String? cursor;
    do {
      String? nextCursor;
      Object? response;
      try {
        response = await _request(
          'GET',
          '/experimental/session',
          query: {
            'limit': '200',
            // Include archives for the existing archive/restore UI, and keep
            // children so their status can protect a running parent.
            'archived': 'true',
            'cursor': ?cursor,
          },
          onResponse: (headers) {
            nextCursor = jsonString(headers.value('x-next-cursor'));
            if (nextCursor != null) return;
            for (final match in RegExp(
              r'<([^>]+)>;\s*rel="?next"?',
            ).allMatches(headers.value('link') ?? '')) {
              nextCursor = jsonString(
                Uri.tryParse(match.group(1)!)?.queryParameters['cursor'],
              );
              if (nextCursor != null) return;
            }
          },
        );
      } on OpencodeHttpException catch (error) {
        if (cursor == null &&
            const {404, 405, 501}.contains(error.statusCode)) {
          _globalSessionSupport[this] = false;
          return null;
        }
        rethrow;
      } on OpencodeProtocolMismatchException {
        // Older servers can return the web app HTML for an unknown API route.
        if (cursor != null) rethrow;
        _globalSessionSupport[this] = false;
        return null;
      }
      for (final row in _activityObjects(response)) {
        final session = _activitySession(row);
        if (session != null) sessions.putIfAbsent(session.id, () => session);
      }
      if (nextCursor == null) break;
      if (!cursors.add(nextCursor!)) {
        throw const FormatException('Con trỏ danh sách session bị lặp.');
      }
      cursor = nextCursor;
    } while (true);
    return sessions.values.toList();
  }

  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final session = OpencodeSession.fromJson(
      jsonObject(
        await _request(
          'POST',
          '/session',
          query: {'directory': directory},
          body: {
            if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
            if (askToolPermission)
              'permission': [
                {'permission': '*', 'pattern': '*', 'action': 'ask'},
              ],
          },
        ),
      ),
    );
    if (session.id.isEmpty) {
      throw const FormatException('Phản hồi tạo lane không hợp lệ.');
    }
    return session;
  }

  Future<void> deleteSession(String id, {required String directory}) async {
    await _request(
      'DELETE',
      '/session/${Uri.encodeComponent(id)}',
      query: {'directory': directory},
    );
  }

  Future<Map<String, dynamic>> attachSharedSession(
    String id, {
    required String directory,
  }) async {
    final value = jsonObject(
      await request(
        'GET',
        '/session/${Uri.encodeComponent(id)}',
        query: sharedSessionLocation(directory),
      ),
    );
    final session = value['data'] is Map ? jsonObject(value['data']) : value;
    if (session['id'] != id) {
      throw const FormatException('Server không xác nhận đúng phiên OpenCode.');
    }
    return {'attached': true, 'status': 'already'};
  }

  Map<String, String> sharedSessionLocation(String directory) => {
    if (directory.isNotEmpty) 'directory': directory,
  };

  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async => OpencodeSession.fromJson(
    jsonObject(
      await _request(
        'PATCH',
        '/session/${Uri.encodeComponent(id)}',
        query: {'directory': directory},
        body: {
          if (title != null) 'title': title.trim(),
          if (archivedAt != null || restore)
            'time': {'archived': archivedAt?.millisecondsSinceEpoch ?? 0},
        },
      ),
    ),
  );

  // Discover support without changing a real session to probe the server.
  Future<bool> supportsSessionArchive() async {
    Map<String, dynamic> document;
    try {
      document = jsonObject(await _request('GET', '/doc'));
    } on OpencodeHttpException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 405) return false;
      rethrow;
    }
    Map<String, dynamic> resolve(Object? value) {
      var schema = jsonObject(value);
      final seen = <String>{};
      while (true) {
        final reference = schema[r'$ref'];
        if (reference is! String) break;
        if (!reference.startsWith('#/') || !seen.add(reference)) return {};
        Object? target = document;
        for (final part in reference.substring(2).split('/')) {
          target = jsonObject(
            target,
          )[part.replaceAll('~1', '/').replaceAll('~0', '~')];
        }
        schema = jsonObject(target);
      }
      return schema;
    }

    final paths = jsonObject(document['paths']);
    final session = jsonObject(paths['/session/{sessionID}']);
    final patch = jsonObject(session['patch']);
    final body = resolve(patch['requestBody']);
    final content = jsonObject(jsonObject(body['content'])['application/json']);
    final properties = jsonObject(resolve(content['schema'])['properties']);
    return jsonObject(resolve(properties['time'])['properties'])
        .containsKey('archived');
  }

  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    final response = await _request(
      'GET',
      '/session/status',
      query: _directory(directory),
    );
    if (_strict &&
        (response is! Map ||
            response.keys.any((key) => key is! String || key.isEmpty) ||
            response.values.any(
              (value) => value is! Map || jsonString(value['type']) == null,
            ))) {
      throw const FormatException('Phản hồi trạng thái session không hợp lệ.');
    }
    final json = jsonObject(response);
    return {
      for (final entry in json.entries)
        entry.key: OpencodeSessionStatus.fromJson(jsonObject(entry.value)),
    };
  }

  Future<List<PendingRequest>> pendingPermissions({String? directory}) =>
      _pending('/permission', directory);

  Future<List<PendingRequest>> pendingQuestions({String? directory}) =>
      _pending('/question', directory);

  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async => (await messagePage(
    sessionId,
    directory: directory,
    limit: limit,
  )).messages;

  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    String? nextCursor;
    final response = await _request(
      'GET',
      '/session/${Uri.encodeComponent(sessionId)}/message',
      query: {
        'directory': directory,
        if (limit != null) 'limit': '$limit',
        'before': ?before,
      },
      onResponse: (headers) {
        nextCursor = headers.value('x-next-cursor');
        if (nextCursor?.isEmpty == true) nextCursor = null;
        if (nextCursor != null) return;
        final link = headers.value('link') ?? '';
        for (final match in RegExp(
          r'<([^>]+)>;\s*rel="?next"?',
        ).allMatches(link)) {
          nextCursor = Uri.tryParse(match.group(1)!)?.queryParameters['before'];
          if (nextCursor != null) return;
        }
      },
    );
    final rows = _objects(response).map(ChatMessage.fromJson).toList();
    if (rows.any(
      (message) =>
          message.info.sessionId.isNotEmpty &&
          message.info.sessionId != sessionId,
    )) {
      throw const FormatException('Lịch sử thuộc session khác.');
    }
    return MessagePage(
      messages: rows.where((message) => message.info.id.isNotEmpty).toList(),
      nextCursor: nextCursor,
      limit: limit,
    );
  }

  Future<ChatMessage> message(
    String sessionId,
    String messageId, {
    required String directory,
  }) async {
    final message = ChatMessage.fromJson(
      jsonObject(
        await _request(
          'GET',
          '/session/${Uri.encodeComponent(sessionId)}/message/${Uri.encodeComponent(messageId)}',
          query: {'directory': directory},
        ),
      ),
    );
    if (message.info.id != messageId || message.info.sessionId != sessionId) {
      throw const FormatException('Phản hồi tin nhắn không khớp yêu cầu.');
    }
    return message;
  }

  Future<List<OpencodeTodo>> todos(
    String sessionId, {
    required String directory,
  }) async => OpencodeTodo.parse(
    await _request(
      'GET',
      '/session/${Uri.encodeComponent(sessionId)}/todo',
      query: {'directory': directory},
    ),
  );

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
  );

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
    if (attachments.isNotEmpty && !supportsImageInput) {
      throw UnsupportedError('Backend chưa hỗ trợ nhận ảnh.');
    }
    await _request(
      'POST',
      '/session/${Uri.encodeComponent(sessionId)}/prompt_async',
      query: {'directory': directory},
      body: {
        'messageID': ?messageId,
        'parts': [
          if (text.isNotEmpty) {'type': 'text', 'text': text},
          for (final attachment in attachments) attachment.toPromptPart(),
        ],
        if (model != null) 'model': model.toJson(),
        'agent': ?agent,
        'system':
            ?(system ?? (noReply ? null : await _systemPrompts[this]?.call())),
        'tools': ?tools,
        if (noReply) 'noReply': true,
      },
    );
  });

  Future<ContextCompactionOutcome> compactSession(
    String sessionId, {
    required String directory,
    ChatModel? model,
  }) => runContextCompaction(
    sessionId,
    directory: directory,
    compact: () async {
      if (protocol == OpencodeProtocol.v2) {
        await request(
          'POST',
          '/session/${Uri.encodeComponent(sessionId)}/compact',
          body: {'id': newMessageId(), 'delivery': 'queue'},
        );
        return false;
      }
      final selected =
          model ?? (await chatOptions(directory: directory)).defaultModel;
      if (selected == null) {
        throw StateError('Hãy chọn model trước khi nén context.');
      }
      final result = await request(
        'POST',
        '/session/${Uri.encodeComponent(sessionId)}/summarize',
        query: {'directory': directory},
        body: {
          'providerID': selected.providerId,
          'modelID': selected.modelId,
          'auto': false,
        },
        requestTimeout: const Duration(minutes: 2),
      );
      if (result != true) {
        throw StateError('CLI chưa xác nhận yêu cầu nén context.');
      }
      return false;
    },
  );

  Future<ContextCompactionOutcome> runContextCompaction(
    String sessionId, {
    required String directory,
    required Future<bool> Function() compact,
  }) async {
    if (!supportsContextCompaction) {
      throw UnsupportedError(
        contextCompactionUnavailableReason ?? 'CLI chưa hỗ trợ nén context.',
      );
    }
    final actions = _actions;
    if (actions.queues.containsKey(sessionId) ||
        actions.interrupts.containsKey(sessionId) ||
        actions.unconfirmed.containsKey(sessionId)) {
      throw StateError('Phiên đang bận; hãy chờ trước khi nén context.');
    }
    var queued = false;
    await sendTurn(sessionId, null, () async {
      final statuses = await sessionStatus(directory: directory);
      final permissions = await pendingPermissions(directory: directory);
      final questions = await pendingQuestions(directory: directory);
      if (statuses[sessionId]?.isBusy == true ||
          permissions.any((request) => request.sessionId == sessionId) ||
          questions.any((request) => request.sessionId == sessionId)) {
        throw StateError(
          'Phiên đang chạy hoặc chờ phản hồi; chưa thể nén context.',
        );
      }
      queued = await compact();
    });
    return queued
        ? ContextCompactionOutcome.queued
        : ContextCompactionOutcome.completed;
  }

  Future<void> abort(String sessionId, {required String directory}) =>
      interruptTurn(
        sessionId,
        () async {
          await _request(
            'POST',
            '/session/${Uri.encodeComponent(sessionId)}/abort',
            query: {'directory': directory},
          );
        },
        reconcile: () => reconcileStoppedTurn(sessionId, directory: directory),
      );

  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => _objects(
    await _request('GET', '/permission', query: {'directory': directory}),
  ).map(PermissionRequest.fromJson).toList();

  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => _objects(
    await _request('GET', '/question', query: {'directory': directory}),
  ).map(QuestionRequest.fromJson).toList();

  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    await _request(
      'POST',
      '/permission/${Uri.encodeComponent(requestId)}/reply',
      query: {'directory': directory},
      body: {'reply': reply.name, 'message': ?message},
    );
  }

  Future<void> replyQuestion(
    String requestId,
    List<List<String>> answers, {
    required String directory,
  }) async {
    await _request(
      'POST',
      '/question/${Uri.encodeComponent(requestId)}/reply',
      query: {'directory': directory},
      body: {'answers': answers},
    );
  }

  Future<void> rejectQuestion(
    String requestId, {
    required String directory,
  }) async {
    await _request(
      'POST',
      '/question/${Uri.encodeComponent(requestId)}/reject',
      query: {'directory': directory},
    );
  }

  Future<ChatOptions> chatOptions({required String directory}) async {
    final responses = await Future.wait([
      _request('GET', '/config/providers', query: {'directory': directory}),
      _request('GET', '/agent', query: {'directory': directory}),
      _request('GET', '/config', query: {'directory': directory}),
    ]);
    final providers = jsonObject(responses[0]);
    final config = jsonObject(responses[2]);
    final models = <ChatModel>[];
    for (final provider in _objects(providers['providers'])) {
      for (final entry in jsonObject(provider['models']).entries) {
        models.add(
          ChatModel.fromJson({
            ...jsonObject(entry.value),
            'providerID': provider['id'],
            'modelID': entry.key,
          }),
        );
      }
    }
    final agents = _objects(responses[1])
        .where((json) => json['hidden'] != true)
        .map(ChatAgent.fromJson)
        .where(
          (agent) =>
              agent.name.isNotEmpty &&
              (agent.mode == 'primary' || agent.mode == 'all'),
        )
        .toList();
    final configured = jsonString(config['model']);
    final separator = configured?.indexOf('/') ?? -1;
    final configuredModel = separator > 0 && separator < configured!.length - 1
        ? ChatModel(
            providerId: configured.substring(0, separator),
            modelId: configured.substring(separator + 1),
          )
        : null;
    final defaultAgent =
        jsonString(config['default_agent']) ??
        agents.where((agent) => agent.name == 'build').firstOrNull?.name ??
        agents.firstOrNull?.name;
    return ChatOptions(
      models: models,
      agents: agents,
      defaultModel:
          models.where((model) => model.id == configured).firstOrNull ??
          configuredModel ??
          agents
              .where((agent) => agent.name == defaultAgent)
              .firstOrNull
              ?.model,
      // `providers.default` is a default PER provider, not the server's chosen
      // provider. If no model is configured, let OpenCode resolve its default.
      defaultAgent: defaultAgent,
    );
  }

  Future<void> disposeProviders() async {
    try {
      await _request('POST', '/global/dispose');
    } on HttpException {
      await _request('POST', '/instance/dispose');
    }
  }

  Future<Map<String, Set<String>>> configuredProviders() async {
    Object? response;
    try {
      response = await _request('GET', '/config/providers');
    } on HttpException {
      response = await _request('GET', '/provider');
    }
    final root = response is List
        ? {'providers': response}
        : jsonObject(response);
    final providerValue = root['providers'] ?? response;
    final rows = <Map<String, dynamic>>[];
    if (providerValue is List) {
      rows.addAll(providerValue.whereType<Map>().map(jsonObject));
    } else if (providerValue is Map) {
      for (final entry in providerValue.entries) {
        if (entry.value is Map) {
          rows.add({'id': entry.key, ...jsonObject(entry.value)});
        }
      }
    }
    final result = <String, Set<String>>{};
    for (final provider in rows) {
      final id =
          jsonString(provider['id']) ??
          jsonString(provider['providerID']) ??
          jsonString(provider['name']);
      if (id == null || id.isEmpty) continue;
      final modelValue = provider['models'];
      final models = modelValue is Map
          ? modelValue.keys.map((key) => '$key').toSet()
          : modelValue is List
          ? modelValue
                .whereType<Map>()
                .map((model) => jsonString(model['id']))
                .whereType<String>()
                .toSet()
          : <String>{};
      result[id] = models;
    }
    return result;
  }

  Future<bool> hasProvider(
    String providerKey, {
    Set<String> modelIds = const {},
  }) async {
    final providers = await configuredProviders();
    final models = providers[providerKey];
    return models != null && modelIds.every(models.contains);
  }

  Future<List<PendingRequest>> _pending(String path, String? directory) async {
    final requests = _activityObjects(
      await _request('GET', path, query: _directory(directory)),
    ).map(PendingRequest.fromJson).toList();
    bool invalid(PendingRequest request) =>
        request.id.isEmpty || request.sessionId.isEmpty;
    if (_strict && requests.any(invalid)) {
      throw const FormatException('Phản hồi quyền/câu hỏi không hợp lệ.');
    }
    return requests.where((request) => !invalid(request)).toList();
  }

  // Dropping malformed rows could make a destructive provider reload look safe,
  // so strict discovery and pending requests fail closed.
  List<Map<String, dynamic>> _activityObjects(Object? value) {
    if (_strict && (value is! List || value.any((row) => row is! Map))) {
      throw const FormatException(
        'Phản hồi danh sách session/project không hợp lệ.',
      );
    }
    return _objects(value);
  }

  OpencodeSession? _activitySession(Map<String, dynamic> row) {
    final session = OpencodeSession.fromJson(row);
    if (session.id.isNotEmpty) return session;
    if (_strict) throw const FormatException('Phản hồi session không hợp lệ.');
    return null;
  }

  Map<String, String> _directory(String? directory) => {
    'directory': ?directory,
  };

  List<Map<String, dynamic>> _objects(Object? value) {
    if (value is! List) {
      throw const FormatException('Phản hồi danh sách không hợp lệ.');
    }
    return value.whereType<Map>().map(jsonObject).toList();
  }

  Future<Object?> _request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) => request(
    method,
    path,
    query: query,
    body: body,
    requestTimeout: requestTimeout,
    cancelWhen: cancelWhen,
    onResponse: onResponse,
  );

  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    final effectiveTimeout = requestTimeout ?? timeout;
    final operation = _scope.open(
      exclusive: path == '/global/health' || path == '/api/info'
          ? 'health'
          : null,
    );
    operation.http.connectionTimeout = effectiveTimeout;
    final cancellation = cancelWhen?.asStream().listen((_) {
      operation.close();
    });
    try {
      return await operation
          .bind(
            (() async {
              final request = await operation.open(
                method,
                baseUrl
                    .resolve(path)
                    .replace(queryParameters: query.isEmpty ? null : query),
              );
              request.followRedirects = false;
              request.headers.set(HttpHeaders.acceptHeader, 'application/json');
              requestHeaders.forEach(request.headers.set);
              if (body != null) {
                request.headers.contentType = ContentType.json;
                request.write(jsonEncode(body));
              }
              final response = await request.close();
              if (response.statusCode < 200 || response.statusCode >= 300) {
                throw OpencodeHttpException(response.statusCode, method, path);
              }
              onResponse?.call(response.headers);
              final responseBody = await utf8.decoder.bind(response).join();
              if (responseBody.isEmpty) return null;
              try {
                return jsonDecode(responseBody);
              } on FormatException {
                if (responseBody.trimLeft().startsWith('<')) {
                  throw const OpencodeProtocolMismatchException();
                }
                rethrow;
              }
            })(),
          )
          .timeout(effectiveTimeout);
    } finally {
      operation.close();
      await cancellation?.cancel();
    }
  }
}

class _TurnActions {
  final deliveries = <(String, Object), Future<void>>{};
  final queues = <String, Future<void>>{};
  final interrupts = <String, Future<void>>{};
  final unconfirmed = <String, Future<void> Function()>{};
}

// Explicit versioned name for callers that choose a transport from bootstrap.
// OpencodeClient remains the v1-compatible constructor used by existing app code.
class OpencodeV1Client extends OpencodeClient {
  const OpencodeV1Client({required super.baseUrl, super.timeout});
}
