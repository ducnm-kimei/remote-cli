import 'dart:async';

import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

const assistantFixture =
    '''{"providerKey":"relay","name":"Relay","npm":"@ai-sdk/openai","baseURL":"https://api.example-relay.test/v1","headers":{"User-Agent":"fixture"},"models":["gpt-example"],"defaultModel":"gpt-example","apiKeyPlaceholder":"<SECRET_1>","explanation":"Cấu hình Responses API."}''';

class FakeOnboardingClient extends OpencodeClient {
  FakeOnboardingClient() : super(baseUrl: Uri.parse('http://127.0.0.1:1'));

  Set<String> connected = {'opencode'};
  String? defaultModel = 'opencode/big-pickle';
  String reply = 'ok';
  bool replyReady = true;
  final failingModels = <String>{};
  final retryingModels = <String>{};
  final retryStatuses = <String, OpencodeSessionStatus>{};
  final permissions = <PendingRequest>[];
  final questions = <PendingRequest>[];
  final otherStatuses = <String, OpencodeSessionStatus>{};
  bool failActivityCheck = false;
  final deletedAuth = <String>[];
  final permissionReplies =
      <({String id, PermissionReply reply, String directory})>[];
  final deleted = <String>[];
  final aborted = <String>[];
  final created = <({String id, String? title, bool askToolPermission})>[];
  final prompts =
      <
        ({
          String id,
          String text,
          String? system,
          ChatModel? model,
          Map<String, bool>? tools,
        })
      >[];
  final savedKeys = <String, String>{};
  int? authorizedMethod;
  Map<String, dynamic>? authorizedInputs;
  int? callbackMethod;
  String? callbackCode;
  Duration? callbackTimeout;
  bool callbackCancelled = false;
  int disposeCalls = 0;
  Completer<void>? callbackGate;
  OAuthAuthorization authorization = const OAuthAuthorization(
    url: '',
    method: 'code',
    instructions: 'Enter code: ABCD-EFGH',
  );

  @override
  Future<ProviderCatalog> providerCatalog() async => ProviderCatalog.fromJson({
    'connected': connected.toList(),
    'all': [
      {
        'id': 'opencode',
        'name': 'OpenCode Zen',
        'models': {
          for (final id in ['big-pickle', 'deepseek-v4.1-flash-free'])
            id: {
              'name': id,
              'cost': {'input': 0, 'output': 0},
            },
          'paid': {
            'cost': {'input': 1, 'output': 2},
          },
          'unknown': {},
        },
      },
      {
        'id': 'openai',
        'name': 'OpenAI',
        'models': {
          'expensive': {
            'cost': {'input': 10, 'output': 30},
          },
          'cheap': {
            'name': 'Cheap',
            'cost': {'input': 0.1, 'output': 0.2},
          },
        },
      },
    ],
  });

  @override
  Future<Map<String, dynamic>> serverConfig() async => {'model': defaultModel};

  @override
  Future<Map<String, List<ProviderAuthMethod>>> providerAuthMethods() async => {
    'openai': [
      ProviderAuthMethod(type: 'api', label: 'API key'),
      ProviderAuthMethod(type: 'oauth', label: 'ChatGPT (browser)'),
      ProviderAuthMethod(type: 'oauth', label: 'ChatGPT (headless)'),
    ],
  };

  @override
  Future<void> setDefaultModel(String model) async => defaultModel = model;

  @override
  Future<void> disposeProviders() async => disposeCalls++;

  @override
  Future<void> saveProviderApiKey(String providerId, String key) async {
    savedKeys[providerId] = key;
    connected.add(providerId);
  }

  @override
  Future<void> deleteProviderAuth(String providerId) async {
    deletedAuth.add(providerId);
    connected.remove(providerId);
  }

  @override
  Future<List<OpencodeSession>?> globalSessions() async {
    if (failActivityCheck) throw StateError('Fixture activity check failed');
    return [
      for (final session in created)
        OpencodeSession(id: session.id, directory: '/fixture'),
      for (final id in otherStatuses.keys)
        OpencodeSession(id: id, directory: '/fixture/other'),
    ];
  }

  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async => [
    ...questions,
  ];

  @override
  Future<OAuthAuthorization> authorizeProvider({
    required String providerId,
    required int method,
    Map<String, dynamic> inputs = const {},
  }) async {
    authorizedMethod = method;
    authorizedInputs = inputs;
    return authorization;
  }

  @override
  Future<void> providerOAuthCallback({
    required String providerId,
    required int method,
    String? code,
    Duration? timeout,
    Future<void>? cancelWhen,
  }) async {
    callbackMethod = method;
    callbackCode = code;
    callbackTimeout = timeout;
    if (callbackGate != null) {
      await Future.any([
        callbackGate!.future,
        if (cancelWhen != null)
          cancelWhen.then((_) {
            callbackCancelled = true;
            throw StateError('Cancelled');
          }),
      ]);
    }
    connected.add(providerId);
  }

  @override
  Future<List<OpencodeProject>> projects() async => [
    OpencodeProject(id: 'p', worktree: '/fixture'),
  ];

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final id = 'ses_${created.length}';
    created.add((id: id, title: title, askToolPermission: askToolPermission));
    return OpencodeSession(id: id, directory: directory);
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
  }) async => prompts.add((
    id: sessionId,
    text: text,
    system: system,
    model: model,
    tools: tools,
  ));

  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      [...permissions];

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    permissionReplies.add((id: requestId, reply: reply, directory: directory));
    permissions.removeWhere((permission) => permission.id == requestId);
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async {
    final modelId = prompts
        .where((p) => p.id == sessionId)
        .lastOrNull
        ?.model
        ?.modelId;
    return [
      ChatMessage(
        info: MessageInfo(
          id: 'msg_$sessionId',
          sessionId: sessionId,
          role: 'assistant',
          completedAt: replyReady ? DateTime.utc(2026) : null,
          error: failingModels.contains(modelId) ? 'HTTP 503' : null,
        ),
        parts: [
          ChatPart({'type': 'text', 'text': reply}),
        ],
      ),
    ];
  }

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {
    ...otherStatuses,
    for (final session in created)
      session.id:
          retryStatuses[prompts
              .where((p) => p.id == session.id)
              .lastOrNull
              ?.model
              ?.modelId] ??
          (retryingModels.contains(
                prompts
                    .where((p) => p.id == session.id)
                    .lastOrNull
                    ?.model
                    ?.modelId,
              )
              ? const OpencodeSessionStatus(
                  type: 'retry',
                  message: 'Free usage exceeded',
                )
              : OpencodeSessionStatus(type: replyReady ? 'idle' : 'busy')),
  };

  @override
  Future<void> abort(String sessionId, {required String directory}) async =>
      aborted.add(sessionId);

  @override
  Future<void> deleteSession(String id, {required String directory}) async =>
      deleted.add(id);
}
