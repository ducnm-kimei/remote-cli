import 'dart:async';

import 'package:remote_cli/core/opencode/opencode_client.dart';

import '../../support/fake_chat.dart';

class HistoryClient extends FakeChatClient {
  @override
  Duration get timeout => const Duration(milliseconds: 250);

  final calls =
      <({String sessionId, String directory, int? limit, String? before})>[];
  final failures = <String, List<Object>>{};
  final counts = <String, int>{};
  final gates = <String, Completer<void>>{};
  Future<MessagePage> Function(int? limit, String? before)? page;
  Completer<ChatOptions>? optionsGate;
  Future<ChatMessage> Function(String messageId)? messageSnapshot;
  final messageCalls =
      <({String sessionId, String messageId, String directory})>[];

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
    await _check('prompt');
    await super.promptAsync(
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
  Future<ChatMessage> message(
    String sessionId,
    String messageId, {
    required String directory,
  }) async {
    messageCalls.add((
      sessionId: sessionId,
      messageId: messageId,
      directory: directory,
    ));
    await _check('messageSnapshot');
    final snapshot = messageSnapshot;
    if (snapshot == null) throw StateError('Missing message snapshot fixture');
    return snapshot(messageId);
  }

  Future<void> _check(String endpoint) async {
    counts.update(endpoint, (count) => count + 1, ifAbsent: () => 1);
    await gates[endpoint]?.future;
    final errors = failures[endpoint];
    if (errors != null && errors.isNotEmpty) throw errors.removeAt(0);
  }

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async {
    calls.add((
      sessionId: sessionId,
      directory: directory,
      limit: limit,
      before: before,
    ));
    await _check('message');
    return page == null
        ? super.messagePage(
            sessionId,
            directory: directory,
            limit: limit,
            before: before,
          )
        : page!(limit, before);
  }

  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async {
    await _check('permission');
    return super.permissionRequests(directory: directory);
  }

  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async {
    await _check('question');
    return super.questionRequests(directory: directory);
  }

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    await _check('status');
    return super.sessionStatus(directory: directory);
  }

  @override
  Future<List<OpencodeTodo>> todos(
    String sessionId, {
    required String directory,
  }) async {
    await _check('todo');
    return super.todos(sessionId, directory: directory);
  }

  @override
  Future<ChatOptions> chatOptions({required String directory}) async {
    await _check('options');
    return optionsGate == null ? options : optionsGate!.future;
  }
}

List<ChatMessage> longHistory([int count = 235]) => List.generate(
  count,
  (index) => textMessage(
    'msg_${index.toString().padLeft(4, '0')}',
    'Tin $index\n${'nội dung\n' * 3}',
    role: index.isEven ? 'user' : 'assistant',
    // Equal timestamps exercise deterministic ordering at page boundaries.
    created: index ~/ 2,
  ),
);

void overlappingPages(HistoryClient client, List<ChatMessage> history) {
  client.page = (limit, before) async => switch (before) {
    null => MessagePage(
      messages: history.sublist(135),
      nextCursor: 'opaque+one/==',
    ),
    'opaque+one/==' => MessagePage(
      messages: history.sublist(40, 140),
      nextCursor: 'opaque=two',
    ),
    'opaque=two' => MessagePage(messages: history.sublist(0, 45)),
    _ => throw StateError('Unexpected cursor'),
  };
}
