import 'models.dart';

const maxChatImageCount = 5;
const maxChatImageBytes = 20 * 1024 * 1024;
const maxChatImageTotalBytes = 30 * 1024 * 1024;

class ChatImageAttachment {
  const ChatImageAttachment({
    required this.localPath,
    required this.filename,
    required this.mimeType,
    required this.sizeBytes,
    this.remotePath,
  });

  final String localPath;
  final String filename;
  final String mimeType;
  final int sizeBytes;
  final String? remotePath;

  bool get uploaded => remotePath != null;

  ChatImageAttachment copyWith({String? remotePath}) => ChatImageAttachment(
    localPath: localPath,
    filename: filename,
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    remotePath: remotePath ?? this.remotePath,
  );

  Map<String, dynamic> toJson() => {
    'localPath': localPath,
    'filename': filename,
    'mimeType': mimeType,
    'sizeBytes': sizeBytes,
    'remotePath': ?remotePath,
  };

  factory ChatImageAttachment.fromJson(Map<String, dynamic> json) =>
      ChatImageAttachment(
        localPath: json['localPath'] as String,
        filename: json['filename'] as String,
        mimeType: json['mimeType'] as String,
        sizeBytes: json['sizeBytes'] as int? ?? 0,
        remotePath: json['remotePath'] as String?,
      );

  Map<String, dynamic> toPromptPart() {
    final path = remotePath;
    if (path == null) throw StateError('Ảnh chưa được tải lên server.');
    return {
      'type': 'file',
      'mime': mimeType,
      'url': Uri.file(path).toString(),
      'filename': filename,
    };
  }
}

List<Map<String, dynamic>> jsonObjects(Object? value) =>
    value is List ? value.whereType<Map>().map(jsonObject).toList() : const [];

List<String> jsonStrings(Object? value) =>
    value is List ? value.whereType<String>().toList() : const [];

String? opencodeError(Object? value) {
  final error = jsonObject(value);
  if (providerUnauthorized(value)) {
    final status = opencodeErrorStatus(value);
    final httpStatus = status == 401 || status == 403 ? ' (HTTP $status)' : '';
    return 'Model bị từ chối xác thực$httpStatus. '
        'Hãy kiểm tra model/provider đã chọn và môi trường runner trên server.';
  }
  if (value is String) return value;
  if (error.isEmpty) return null;
  return jsonString(jsonObject(error['data'])['message']) ??
      jsonString(error['message']) ??
      jsonString(error['name']) ??
      'Agent gặp lỗi.';
}

int? opencodeErrorStatus(Object? value) {
  final error = jsonObject(value);
  final status = jsonObject(error['data'])['statusCode'] ?? error['statusCode'];
  return status is int ? status : null;
}

bool providerUnauthorized(Object? value) {
  final error = jsonObject(value);
  final data = jsonObject(error['data']);
  final status = opencodeErrorStatus(value);
  if (status == 401 || status == 403) return true;
  final message = value is String
      ? value
      : jsonString(data['message']) ?? jsonString(error['message']) ?? '';
  return error['name'] == 'ProviderAuthError' ||
      RegExp(
        r'\b(unauthorized|unauthorised)\b',
        caseSensitive: false,
      ).hasMatch(message);
}

class ChatModel {
  const ChatModel({
    required this.providerId,
    required this.modelId,
    this.name,
    this.imageInput,
  });

  final String providerId;
  final String modelId;
  final String? name;
  final bool? imageInput;
  String get id => '$providerId/$modelId';

  factory ChatModel.fromJson(Map<String, dynamic> json) => ChatModel(
    providerId: jsonString(json['providerID']) ?? '',
    modelId: jsonString(json['modelID']) ?? jsonString(json['id']) ?? '',
    name: jsonString(json['name']),
    imageInput: json['imageInput'] is bool ? json['imageInput'] as bool : null,
  );

  Map<String, dynamic> toJson() => {
    'providerID': providerId,
    'modelID': modelId,
    'imageInput': ?imageInput,
  };
}

class ChatAgent {
  const ChatAgent({required this.name, this.mode = 'primary', this.model});
  final String name;
  final String mode;
  final ChatModel? model;

  factory ChatAgent.fromJson(Map<String, dynamic> json) => ChatAgent(
    name: jsonString(json['name']) ?? '',
    mode: jsonString(json['mode']) ?? '',
    model: json['model'] is Map
        ? ChatModel.fromJson(jsonObject(json['model']))
        : null,
  );
}

class ChatOptions {
  const ChatOptions({
    this.models = const [],
    this.agents = const [],
    this.defaultModel,
    this.defaultAgent,
  });
  final List<ChatModel> models;
  final List<ChatAgent> agents;
  final ChatModel? defaultModel;
  final String? defaultAgent;
}

class MessageInfo {
  MessageInfo({
    required this.id,
    required this.sessionId,
    required this.role,
    this.createdAt,
    this.completedAt,
    this.model,
    this.agent,
    this.error,
    this.outcome,
    this.finish,
    this.sourceType,
    this.turnComplete = false,
    this.cost = 0,
    Map<String, dynamic> tokens = const {},
  }) : tokens = Map.unmodifiable(tokens);

  final String id;
  final String sessionId;
  final String role;
  final DateTime? createdAt;
  final DateTime? completedAt;
  final ChatModel? model;
  final String? agent;
  final String? error;
  final String? outcome;
  final String? finish;
  final String? sourceType;
  final bool turnComplete;
  final double cost;
  final Map<String, dynamic> tokens;

  int get contextTokens {
    final cache = jsonObject(tokens['cache']);
    return [
      tokens['input'],
      cache['read'],
      cache['write'],
    ].whereType<num>().fold(0, (sum, value) => sum + value.toInt());
  }

  int get totalTokens {
    if (tokens['total'] case final num total) return total.toInt();
    final cache = jsonObject(tokens['cache']);
    return [
      tokens['input'],
      tokens['output'],
      tokens['reasoning'],
      cache['read'],
      cache['write'],
    ].whereType<num>().fold(0, (sum, value) => sum + value.toInt());
  }

  factory MessageInfo.fromJson(Map<String, dynamic> json) {
    final time = jsonObject(json['time']);
    final model = json['model'] is Map ? jsonObject(json['model']) : json;
    return MessageInfo(
      id: jsonString(json['id']) ?? '',
      sessionId: jsonString(json['sessionID']) ?? '',
      role: jsonString(json['role']) ?? 'assistant',
      createdAt: jsonTime(time['created']),
      completedAt: jsonTime(time['completed']),
      model: model['modelID'] is String ? ChatModel.fromJson(model) : null,
      agent: jsonString(json['agent']) ?? jsonString(json['mode']),
      error: opencodeError(json['error']),
      outcome: jsonString(json['outcome']),
      finish: jsonString(json['finish']),
      sourceType: jsonString(json['type']),
      turnComplete: json['turnComplete'] == true && json['interrupted'] != true,
      cost: json['cost'] is num ? (json['cost'] as num).toDouble() : 0,
      tokens: jsonObject(json['tokens']),
    );
  }
}

class ChatPart {
  ChatPart(Map<String, dynamic> data, {Set<String> partialFields = const {}})
    : data = Map.unmodifiable(data),
      partialFields = Set.unmodifiable(partialFields);
  factory ChatPart.fromJson(Map<String, dynamic> json) => ChatPart(json);
  final Map<String, dynamic> data;
  // A delta without an absolute prefix is only a suffix. Keep that provenance
  // outside wire data until a full part update or GET supplies the prefix.
  final Set<String> partialFields;
  String get id => jsonString(data['id']) ?? '';
  String get messageId => jsonString(data['messageID']) ?? '';
  String get type => jsonString(data['type']) ?? '';
  String get text => data['text'] is String ? data['text'] as String : '';
  String get tool => jsonString(data['tool']) ?? '';
  Map<String, dynamic> get toolState => jsonObject(data['state']);
  String get toolStatus => jsonString(toolState['status']) ?? 'pending';
  Map<String, dynamic> get input => jsonObject(toolState['input']);
  Map<String, dynamic> get metadata => {
    ...jsonObject(data['metadata']),
    ...jsonObject(toolState['metadata']),
  };

  ChatPart append(String field, String delta) => ChatPart(
    {...data, field: '${data[field] is String ? data[field] : ''}$delta'},
    partialFields: {...partialFields, if (data[field] is! String) field},
  );
}

enum MessageDelivery {
  confirmed,
  sending,
  uploading,
  accepted,
  failed,
  uncertain,
}

class ChatMessage {
  ChatMessage({
    required this.info,
    List<ChatPart> parts = const [],
    this.delivery = MessageDelivery.confirmed,
  }) : parts = List.unmodifiable(parts);

  final MessageInfo info;
  final List<ChatPart> parts;
  final MessageDelivery delivery;
  String get text =>
      parts.where((p) => p.type == 'text').map((p) => p.text).join();

  factory ChatMessage.fromJson(Map<String, dynamic> json) => ChatMessage(
    info: MessageInfo.fromJson(jsonObject(json['info'])),
    parts: jsonObjects(json['parts']).map(ChatPart.new).toList(),
  );

  ChatMessage copyWith({
    MessageInfo? info,
    List<ChatPart>? parts,
    MessageDelivery? delivery,
  }) => ChatMessage(
    info: info ?? this.info,
    parts: parts ?? this.parts,
    delivery: delivery ?? this.delivery,
  );
}

class MessagePage {
  MessagePage({
    required List<ChatMessage> messages,
    this.nextCursor,
    this.limit = 100,
  }) : messages = List.unmodifiable(messages);

  final List<ChatMessage> messages;
  // Opaque server cursor, not a message ID. Never manufacture it from an ID.
  final String? nextCursor;
  final int? limit;

  // Older servers have only a growing `limit` window, without cursor headers.
  bool get hasMore =>
      nextCursor != null || (limit != null && messages.length >= limit!);
}

int compareChatMessages(ChatMessage a, ChatMessage b) {
  final time = (a.info.createdAt?.millisecondsSinceEpoch ?? 8640000000000000)
      .compareTo(b.info.createdAt?.millisecondsSinceEpoch ?? 8640000000000000);
  return time != 0 ? time : a.info.id.compareTo(b.info.id);
}

List<ChatMessage> mergeChatMessages(
  Iterable<ChatMessage> previous,
  Iterable<ChatMessage> incoming,
) => ({
  for (final message in previous) message.info.id: message,
  for (final message in incoming) message.info.id: message,
}.values.toList()..sort(compareChatMessages));

sealed class ChatRequest {
  const ChatRequest({required this.id, required this.sessionId});
  final String id;
  final String sessionId;
}

class PermissionRequest extends ChatRequest {
  PermissionRequest({
    required super.id,
    required super.sessionId,
    required this.permission,
    List<String> patterns = const [],
    List<String> always = const [],
    Map<String, dynamic> metadata = const {},
  }) : patterns = List.unmodifiable(patterns),
       always = List.unmodifiable(always),
       metadata = Map.unmodifiable(metadata);

  final String permission;
  final List<String> patterns;
  final List<String> always;
  final Map<String, dynamic> metadata;

  bool allowsReply(PermissionReply reply) =>
      metadata['supportedReplies'] is! List ||
      (metadata['supportedReplies'] as List).contains(reply.name);

  factory PermissionRequest.fromJson(Map<String, dynamic> json) =>
      PermissionRequest(
        id: jsonString(json['id']) ?? '',
        sessionId: jsonString(json['sessionID']) ?? '',
        permission: jsonString(json['permission']) ?? 'Quyền truy cập',
        patterns: jsonStrings(json['patterns']),
        always: jsonStrings(json['always']),
        metadata: jsonObject(json['metadata']),
      );
}

enum PermissionReply { once, always, reject }

class QuestionOption {
  const QuestionOption({required this.label, this.description = ''});
  final String label;
  final String description;
  factory QuestionOption.fromJson(Map<String, dynamic> json) => QuestionOption(
    label:
        jsonString(json['label']) ??
        jsonString(json['title']) ??
        jsonString(json['name']) ??
        (json['value']?.toString() ?? ''),
    description: jsonString(json['description']) ?? '',
  );
}

class QuestionInfo {
  const QuestionInfo({
    required this.question,
    this.header = '',
    this.options = const [],
    this.multiple = false,
    this.custom = false,
    this.v2Field = const {},
  });
  final String question;
  final String header;
  final List<QuestionOption> options;
  final bool multiple;
  final bool custom;
  final Map<String, dynamic> v2Field;
  factory QuestionInfo.fromJson(Map<String, dynamic> json) => QuestionInfo(
    question: jsonString(json['question']) ?? '',
    header: jsonString(json['header']) ?? '',
    options: jsonObjects(json['options']).map(QuestionOption.fromJson).toList(),
    multiple: json['multiple'] == true,
    custom: json['custom'] == true,
    v2Field: jsonObject(json['v2Field']),
  );
}

class QuestionRequest extends ChatRequest {
  QuestionRequest({
    required super.id,
    required super.sessionId,
    required List<QuestionInfo> questions,
  }) : questions = List.unmodifiable(questions);
  final List<QuestionInfo> questions;
  bool get immediate =>
      questions.length == 1 &&
      !questions.single.multiple &&
      (questions.single.v2Field.isEmpty ||
          (questions.single.v2Field['required'] == true &&
              questions.single.options.isNotEmpty));
  factory QuestionRequest.fromJson(Map<String, dynamic> json) =>
      QuestionRequest(
        id: jsonString(json['id']) ?? '',
        sessionId: jsonString(json['sessionID']) ?? '',
        questions: jsonObjects(json['questions'])
            .map(QuestionInfo.fromJson)
            .toList(),
      );
}
