import 'dart:async';

import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

import 'fake_lanes.dart';

const chatKey = (serverId: 'server', sessionId: 'ses_chat');
const chatModel = ChatModel(providerId: 'xingchi', modelId: 'gpt-6.1-sol');
final chatLane = Lane(
  id: chatKey.sessionId,
  title: 'Sửa ứng dụng',
  directory: '/project',
  projectId: 'p',
  updatedAt: DateTime.utc(2026),
);

ChatMessage textMessage(
  String id,
  String text, {
  String role = 'assistant',
  int created = 1,
}) => ChatMessage.fromJson({
  'info': {
    'id': id,
    'sessionID': chatKey.sessionId,
    'role': role,
    'time': {'created': created},
    'modelID': 'gpt-6.1-sol',
    'providerID': 'xingchi',
    'agent': 'build',
  },
  'parts': [
    {
      'id': 'prt_$id',
      'messageID': id,
      'sessionID': chatKey.sessionId,
      'type': 'text',
      'text': text,
    },
  ],
});

OpencodeEvent chatEvent(
  String type, [
  Map<String, dynamic> properties = const {},
]) => OpencodeEvent.fromJson({
  'directory': '/project',
  'payload': {
    'type': type,
    'properties': {'sessionID': chatKey.sessionId, ...properties},
  },
});

PermissionRequest chatPermission([String id = 'per_1']) => PermissionRequest(
  id: id,
  sessionId: chatKey.sessionId,
  permission: 'bash',
  patterns: ['npm test'],
  metadata: {'command': 'npm test'},
);

QuestionRequest chatQuestion({
  bool multiple = false,
  bool custom = false,
  int count = 1,
}) => QuestionRequest(
  id: 'que_1',
  sessionId: chatKey.sessionId,
  questions: List.generate(
    count,
    (index) => QuestionInfo(
      question: 'Bạn chọn cách nào?',
      header: 'Câu ${index + 1}',
      multiple: multiple,
      custom: custom,
      options: const [
        QuestionOption(label: 'A', description: 'Phương án A'),
        QuestionOption(label: 'B', description: 'Phương án B'),
      ],
    ),
  ),
);

class FakeChatClient extends FakeLaneClient {
  @override
  Future<ProviderCatalog> providerCatalog() async =>
      ProviderCatalog(providers: [], connectedIds: {});
  FakeChatClient() {
    projectList = [OpencodeProject(id: 'p', worktree: '/project')];
    sessionLists = {
      '/project': [
        const OpencodeSession(
          id: 'ses_chat',
          projectId: 'p',
          directory: '/project',
        ),
      ],
    };
  }
  List<ChatMessage> history = [];
  List<PermissionRequest> permissionList = [];
  List<QuestionRequest> questionList = [];
  ChatOptions options = const ChatOptions(
    models: [chatModel],
    agents: [
      ChatAgent(name: 'build'),
      ChatAgent(name: 'plan'),
    ],
    defaultModel: chatModel,
    defaultAgent: 'build',
  );
  final prompts = <Map<String, dynamic>>[];
  final replies = <Map<String, dynamic>>[];
  final historyDirectories = <String>[];
  int aborts = 0;
  int compactions = 0;
  Completer<void>? compactionGate;
  ContextCompactionOutcome compactionOutcome =
      ContextCompactionOutcome.completed;
  @override
  Future<ContextCompactionOutcome> compactSession(
    String sessionId, {
    required String directory,
    ChatModel? model,
  }) async {
    compactions++;
    if (compactionGate != null) await compactionGate!.future;
    return compactionOutcome;
  }

  bool failPrompt = false;
  bool failReply = false;
  Completer<void>? promptGate;
  Completer<void>? replyGate;
  Completer<List<ChatMessage>>? historyGate;

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async => MessagePage(
    messages: await messages(sessionId, directory: directory, limit: limit),
    limit: limit,
  );

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async {
    historyDirectories.add(directory);
    final gate = historyGate;
    historyGate = null;
    return gate == null ? history : gate.future;
  }

  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => permissionList;
  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => questionList;
  @override
  Future<ChatOptions> chatOptions({required String directory}) async => options;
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
    prompts.add({
      'sessionID': sessionId,
      'directory': directory,
      'text': text,
      'messageID': messageId,
      'model': model?.toJson(),
      'agent': agent,
      'system': system,
      'noReply': noReply,
    });
    if (promptGate != null) await promptGate!.future;
    if (failPrompt) throw StateError('Offline');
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
    await promptAsync(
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
    if (attachments.isNotEmpty) prompts.last['attachments'] = attachments;
  }

  Future<void> _reply(Map<String, dynamic> body) async {
    replies.add(body);
    if (replyGate != null) await replyGate!.future;
    if (failReply) throw StateError('Offline');
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) => _reply({'id': requestId, 'directory': directory, 'reply': reply.name});
  @override
  Future<void> replyQuestion(
    String requestId,
    List<List<String>> answers, {
    required String directory,
  }) => _reply({'id': requestId, 'directory': directory, 'answers': answers});
  @override
  Future<void> rejectQuestion(String requestId, {required String directory}) =>
      _reply({'id': requestId, 'directory': directory, 'reject': true});
  @override
  Future<void> abort(String sessionId, {required String directory}) async {
    aborts++;
  }
}
