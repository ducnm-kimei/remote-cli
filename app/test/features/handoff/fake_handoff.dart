import 'dart:async';

import 'package:remote_cli/core/opencode/opencode_client.dart';

import '../../support/fake_chat.dart';

/// Fixture server storage, independent from the list controller's local state.
class ArchiveChatClient extends FakeChatClient {
  bool failArchive = false;
  bool loseArchiveResponse = false;
  final received = <String, List<ChatMessage>>{};

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final session = await super.createSession(directory, title: title);
    sessionLists[directory] = [...?sessionLists[directory], session];
    return session;
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async => [
    if (sessionId == chatLane.id)
      ...await super.messages(sessionId, directory: directory, limit: limit),
    ...?received[sessionId],
  ];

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
    received
        .putIfAbsent(sessionId, () => [])
        .add(
          ChatMessage(
            info: MessageInfo(
              id: messageId ?? 'marker',
              sessionId: sessionId,
              role: 'user',
            ),
            parts: [
              ChatPart({'type': 'text', 'text': text}),
            ],
          ),
        );
  }

  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    final session = await super.updateSession(
      id,
      directory: directory,
      title: title,
      archivedAt: archivedAt,
      restore: restore,
    );
    if (failArchive) throw OpencodeHttpException(503, 'PATCH', '/session/$id');
    sessionLists[directory] = [
      for (final old in sessionLists[directory] ?? <OpencodeSession>[])
        if (old.id == id) session else old,
    ];
    if (loseArchiveResponse) throw TimeoutException('archive response lost');
    return session;
  }
}
