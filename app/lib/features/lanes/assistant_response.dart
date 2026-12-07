import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../core/opencode/opencode_event.dart';

/// Bounded protocol evidence, independent of arrival order. Deltas are never
/// evidence of complete visible content. No conversation text is retained here.
class ResponseEvidence {
  const ResponseEvidence({this.info = const {}, this.parts = const {}});
  final Map<String, dynamic> info;
  final Map<String, Map<String, dynamic>> parts;

  ResponseEvidence update(OpencodeEvent event) {
    if (event.type == 'message.updated') {
      final incoming = jsonObject(event.properties['info']);
      return ResponseEvidence(
        info: {
          ...info,
          ...incoming,
          'time': {
            ...jsonObject(info['time']),
            ...jsonObject(incoming['time']),
          },
          if (info['error'] != null) 'error': info['error'],
          if (info['interrupted'] == true) 'interrupted': true,
        },
        parts: parts,
      );
    }
    final part = ChatPart(jsonObject(event.properties['part']));
    if (part.id.isEmpty) return this;
    return ResponseEvidence(
      info: info,
      parts: {
        ...parts,
        part.id: {
          'type': part.type,
          'text': part.type == 'text' && part.text.trim().isNotEmpty,
          'finish': part.data['reason'],
          'pending':
              part.type == 'tool' &&
              !const {'completed', 'error'}.contains(part.toolStatus),
        },
      },
    );
  }

  AssistantResponse? get response {
    final message = MessageInfo.fromJson(info);
    final finish =
        message.finish ??
        parts.values
            .where((p) => p['type'] == 'step-finish')
            .lastOrNull?['finish'];
    if (message.id.isEmpty ||
        message.role != 'assistant' ||
        message.completedAt == null ||
        message.completedAt!.millisecondsSinceEpoch <= 0 ||
        message.error != null ||
        info['interrupted'] == true ||
        (const {'assistant', 'bridge'}.contains(message.sourceType) &&
            !message.turnComplete) ||
        (!message.turnComplete &&
            !const {'stop', 'end_turn'}.contains(finish)) ||
        parts.values.any((part) => part['pending'] == true) ||
        !parts.values.any((part) => part['text'] == true)) {
      return null;
    }
    return AssistantResponse(id: message.id, at: message.completedAt!);
  }
}

AssistantResponse? responseFromHistory(
  List<ChatMessage> messages, {
  bool requireOutcome = false,
}) {
  var rows = messages;
  final terminal = rows.lastOrNull;
  if (terminal?.info.role == 'system') {
    if (terminal!.info.outcome != 'succeeded' || terminal.info.error != null) {
      return null;
    }
    rows = rows.sublist(0, rows.length - 1);
  } else if (requireOutcome) {
    {
      return null;
    }
  }
  final last = rows.lastOrNull;
  if (last == null ||
      last.info.role != 'assistant' ||
      last.info.error != null ||
      last.info.completedAt == null ||
      last.info.completedAt!.millisecondsSinceEpoch <= 0 ||
      last.delivery != MessageDelivery.confirmed ||
      !last.parts.any(
        (part) => part.type == 'text' && part.text.trim().isNotEmpty,
      )) {
    return null;
  }
  final finish =
      last.info.finish ??
      last.parts
          .where((p) => p.type == 'step-finish')
          .lastOrNull
          ?.data['reason'];
  if ((last.info.sourceType == 'bridge' && !last.info.turnComplete) ||
      !last.info.turnComplete && !const {'stop', 'end_turn'}.contains(finish)) {
    return null;
  }
  final user = rows.lastIndexWhere((m) => m.info.role == 'user');
  if (rows
      .skip(user < 0 ? 0 : user)
      .any(
        (m) =>
            m.info.error != null ||
            m.parts.any(
              (p) =>
                  p.type == 'tool' &&
                  !const {'completed', 'error'}.contains(p.toolStatus),
            ),
      )) {
    return null;
  }
  return AssistantResponse(id: last.info.id, at: last.info.completedAt!);
}

AssistantResponse? latestResponseFromHistory(
  List<ChatMessage> messages, {
  bool requireOutcome = false,
}) {
  AssistantResponse? latest;
  var start = 0;
  for (var end = 1; end <= messages.length; end++) {
    if (end < messages.length && messages[end].info.role != 'user') continue;
    final response = responseFromHistory(
      messages.sublist(start, end),
      requireOutcome: requireOutcome,
    );
    latest = latest?.advance(response) ?? response;
    start = end;
  }
  return latest;
}
