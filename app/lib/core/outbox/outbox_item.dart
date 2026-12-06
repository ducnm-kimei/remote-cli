import '../opencode/chat_models.dart';
import '../opencode/models.dart';

enum OutboxStatus { queued, sending, uploading, accepted, failed, uncertain }

class OutboxItem {
  OutboxItem({
    required this.serverId,
    required this.sessionId,
    required this.messageId,
    required this.directory,
    required this.text,
    required this.createdAt,
    this.model,
    this.agent,
    this.status = OutboxStatus.queued,
    this.attempts = 0,
    this.lastError,
    this.acceptedAt,
    List<ChatImageAttachment> attachments = const [],
  }) : attachments = List.unmodifiable(attachments);

  final String serverId;
  final String sessionId;
  final String messageId;
  // Retain the directory even when the lane snapshot is unavailable offline.
  final String directory;
  final String text;
  final ChatModel? model;
  final String? agent;
  final DateTime createdAt;
  final OutboxStatus status;
  final int attempts;
  final String? lastError;
  final DateTime? acceptedAt;
  final List<ChatImageAttachment> attachments;

  OutboxItem copyWith({
    OutboxStatus? status,
    int? attempts,
    ChatModel? model,
    String? agent,
    String? lastError,
    bool clearError = false,
    DateTime? acceptedAt,
    List<ChatImageAttachment>? attachments,
  }) => OutboxItem(
    serverId: serverId,
    sessionId: sessionId,
    messageId: messageId,
    directory: directory,
    text: text,
    createdAt: createdAt,
    model: model ?? this.model,
    agent: agent ?? this.agent,
    status: status ?? this.status,
    attempts: attempts ?? this.attempts,
    lastError: clearError ? null : lastError ?? this.lastError,
    acceptedAt: acceptedAt ?? this.acceptedAt,
    attachments: attachments ?? this.attachments,
  );

  ChatMessage get message => ChatMessage(
    info: MessageInfo(
      id: messageId,
      sessionId: sessionId,
      role: 'user',
      createdAt: createdAt,
      model: model,
      agent: agent,
    ),
    parts: [
      if (text.isNotEmpty)
        ChatPart({
          'id': 'prt_$messageId',
          'messageID': messageId,
          'sessionID': sessionId,
          'type': 'text',
          'text': text,
          '_optimistic': true,
        }),
      for (final (index, attachment) in attachments.indexed)
        ChatPart({
          'id': 'file_$messageId$index',
          'messageID': messageId,
          'sessionID': sessionId,
          'type': 'file',
          'filename': attachment.filename,
          'mime': attachment.mimeType,
          if (attachment.remotePath != null)
            'url': Uri.file(attachment.remotePath!).toString(),
        }),
    ],
    delivery: switch (status) {
      OutboxStatus.queued || OutboxStatus.sending => MessageDelivery.sending,
      OutboxStatus.uploading => MessageDelivery.uploading,
      OutboxStatus.accepted => MessageDelivery.accepted,
      OutboxStatus.failed => MessageDelivery.failed,
      OutboxStatus.uncertain => MessageDelivery.uncertain,
    },
  );

  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'sessionId': sessionId,
    'messageId': messageId,
    'directory': directory,
    'text': text,
    'model': ?model?.toJson(),
    'agent': ?agent,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'state': status.name,
    'attempts': attempts,
    'lastError': ?lastError,
    'acceptedAt': ?acceptedAt?.millisecondsSinceEpoch,
    'attachments': [for (final attachment in attachments) attachment.toJson()],
  };

  factory OutboxItem.fromJson(Map<String, dynamic> json) => OutboxItem(
    serverId: json['serverId'] as String,
    sessionId: json['sessionId'] as String,
    messageId: json['messageId'] as String,
    directory: json['directory'] as String,
    text: json['text'] as String,
    model: json['model'] is Map
        ? ChatModel.fromJson(jsonObject(json['model']))
        : null,
    agent: json['agent'] as String?,
    createdAt: jsonTime(json['createdAt'])!,
    status: OutboxStatus.values.byName(json['state'] as String),
    attempts: json['attempts'] as int? ?? 0,
    lastError: json['lastError'] as String?,
    acceptedAt: jsonTime(json['acceptedAt']),
    attachments: jsonObjects(json['attachments'])
        .map(ChatImageAttachment.fromJson)
        .toList(),
  );
}

class OutboxState {
  OutboxState({
    List<OutboxItem> items = const [],
    List<ChatMessage> confirmed = const [],
    this.loaded = false,
    this.storageError,
  }) : items = List.unmodifiable(items),
       confirmed = List.unmodifiable(confirmed);

  final List<OutboxItem> items;
  // Small memory cache bridges a confirmation and the next history snapshot.
  // Only unfinished items are persisted.
  final List<ChatMessage> confirmed;
  final bool loaded;
  final String? storageError;

  OutboxState copyWith({
    List<OutboxItem>? items,
    List<ChatMessage>? confirmed,
    bool? loaded,
    String? storageError,
    bool clearError = false,
  }) => OutboxState(
    items: items ?? this.items,
    confirmed: confirmed ?? this.confirmed,
    loaded: loaded ?? this.loaded,
    storageError: clearError ? null : storageError ?? this.storageError,
  );

  String? label(String sessionId) {
    final pending = items.where((item) => item.sessionId == sessionId);
    if (pending.isEmpty) return null;
    return pending.any(
          (item) =>
              item.status == OutboxStatus.failed ||
              item.status == OutboxStatus.uncertain,
        )
        ? 'Gửi lỗi'
        : 'Đang gửi';
  }
}
