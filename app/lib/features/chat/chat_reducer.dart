import '../../core/opencode/chat_models.dart';
import '../../core/agents/session_classification.dart';
import '../../core/opencode/models.dart';
import '../../core/opencode/opencode_event.dart';
import '../progress/progress_state.dart';
import 'agent_timeline.dart';
import 'chat_state.dart';

ChatState apply(ChatState state, OpencodeEvent event) {
  if (event.sessionID != state.sessionId) return state;
  final properties = event.properties;
  switch (event.type) {
    case 'session.updated':
      final info = jsonObject(properties['info']);
      final needsRecovery = info['needsRecovery'];
      return state.copyWith(
        resumeBlocked: needsRecovery is bool ? needsRecovery : null,
        clearSessionError: state.resumeBlocked && needsRecovery == false,
        liveOnTerminal: info['liveOnTerminal'] as bool?,
        liveKind: jsonString(info['liveKind']),
        clearLiveKind: info.containsKey('liveKind') && info['liveKind'] == null,
        sessionState: AgentSessionState.parse(info['state']),
        waitingFor: jsonString(info['waitingFor']),
        clearWaitingFor:
            info.containsKey('waitingFor') && info['waitingFor'] == null,
      );
    case 'session.stale':
      final threshold = properties['thresholdMinutes'];
      final entry = ProgressEntry(
        text:
            '⏹ Đã tự dừng vì không phản hồi ${threshold is int ? threshold : 60} phút.',
        at: event.receivedAt ?? DateTime.now().toUtc(),
      );
      if (state.progressEntries.any(
        (previous) => previous.at == entry.at && previous.text == entry.text,
      )) {
        return state;
      }
      return state.copyWith(
        progressEntries: [...state.progressEntries, entry],
        progressAnchors: {...state.progressAnchors, entry: _tailAnchor(state)},
        revision: state.revision + 1,
      );
    case 'message.updated':
      final info = MessageInfo.fromJson(jsonObject(properties['info']));
      if (info.id.isEmpty) return state;
      final previous = state.messages
          .where((m) => m.info.id == info.id)
          .firstOrNull;
      return _upsert(
        state,
        ChatMessage(info: info, parts: previous?.parts ?? []),
      );
    case 'message.part.updated':
      final part = ChatPart(jsonObject(properties['part']));
      if (part.id.isEmpty || part.messageId.isEmpty) return state;
      final message = _message(state, part.messageId);
      final parts = message.parts
          .where((item) => item.data['_optimistic'] != true)
          .toList();
      final index = parts.indexWhere((item) => item.id == part.id);
      final previousPart = index < 0 ? null : parts[index];
      if (index < 0) {
        parts.add(part);
      } else {
        parts[index] = part;
      }
      return _upsert(
        state,
        message.copyWith(parts: parts),
        before: previousPart,
        part: part,
      );
    case 'message.part.delta':
      final id = jsonString(properties['messageID']);
      final partId = jsonString(properties['partID']);
      final field = jsonString(properties['field']);
      final delta = properties['delta'];
      if (id == null || partId == null || field == null || delta is! String) {
        return state;
      }
      final message = _message(state, id);
      final parts = [...message.parts];
      var index = parts.indexWhere((item) => item.id == partId);
      if (index < 0) {
        parts.add(
          ChatPart({
            'id': partId,
            'messageID': id,
            'sessionID': state.sessionId,
            'type': 'text',
          }),
        );
        index = parts.length - 1;
      }
      final previousPart = parts[index];
      parts[index] = previousPart.append(field, delta);
      return _upsert(
        state,
        message.copyWith(parts: parts),
        before: previousPart,
        part: parts[index],
      );
    case 'message.removed':
      return state.copyWith(
        messages: state.messages
            .where((m) => m.info.id != properties['messageID'])
            .toList(),
        revision: state.revision + 1,
      );
    case 'message.part.removed':
      final id = jsonString(properties['messageID']);
      if (id == null) return state;
      final message = _message(state, id);
      return _upsert(
        state,
        message.copyWith(
          parts: message.parts
              .where((p) => p.id != properties['partID'])
              .toList(),
        ),
      );
    case 'permission.asked':
      return _request(
        state,
        PermissionRequest.fromJson(properties),
        properties,
      );
    case 'question.asked':
      return _request(state, QuestionRequest.fromJson(properties), properties);
    case 'permission.replied':
    case 'question.replied':
    case 'question.rejected':
      final id =
          jsonString(properties['requestID']) ?? jsonString(properties['id']);
      return state.copyWith(
        requests: state.requests.where((r) => r.id != id).toList(),
        replying: {...state.replying}..remove(id),
        requestAnchors: {...state.requestAnchors}..remove(id),
      );
    case 'session.status':
      final status = jsonObject(properties['status']);
      return state.copyWith(
        todos:
            status['type'] == 'busy' && !state.busy && state.progress.isComplete
            ? []
            : null,
        status: jsonString(status['type']) ?? 'idle',
        sessionState: AgentSessionState.parse(status['state']),
        statusMessage: jsonString(status['message']),
        clearStatusMessage: status['message'] == null,
        clearSessionError: true,
        authRequired: status['type'] == 'busy' ? false : null,
        resumeBlocked: status['type'] == 'busy' ? false : null,
      );
    case 'session.idle':
      return state.copyWith(status: 'idle', clearStatusMessage: true);
    case 'session.error':
      return state.copyWith(
        status: 'error',
        resumeBlocked:
            jsonObject(properties['error'])['code'] ==
            'claude_resume_incomplete',
        sessionError: opencodeError(properties['error']) ?? 'Agent gặp lỗi.',
        authRequired: const {
          'auth_required',
          'agy_auth_required',
        }.contains(jsonObject(properties['error'])['code']),
      );
    case 'session.recovered':
      final message = jsonString(properties['message']);
      final promptId = jsonString(properties['promptId']);
      if (message == null ||
          promptId != null && state.recoveryPromptIds.contains(promptId)) {
        return state.copyWith(resumeBlocked: false, clearSessionError: true);
      }
      final entry = ProgressEntry(
        text: message,
        at: event.receivedAt ?? DateTime.now().toUtc(),
      );
      return state.copyWith(
        progressEntries: [...state.progressEntries, entry],
        progressAnchors: {...state.progressAnchors, entry: _tailAnchor(state)},
        revision: state.revision + 1,
        recoveryPromptIds: {...state.recoveryPromptIds, ?promptId},
        resumeBlocked: false,
        clearSessionError: true,
      );
    case 'session.send_blocked':
      return state.copyWith(sessionError: jsonString(properties['message']));
    case 'todo.updated':
      final todos = event.todos;
      if (todos == null) return state;
      final change = ProgressChange.between(
        state.progress,
        ProgressSnapshot(todos),
      );
      final entries = [
        ...state.progressEntries,
        if (change.reportable)
          ProgressEntry(
            text: change.line,
            at:
                event.receivedAt ??
                state.messages.lastOrNull?.info.createdAt ??
                DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          ),
      ];
      return state.copyWith(
        todos: todos.map((todo) => todo.toJson()).toList(),
        progressEntries: entries.length > 100
            ? entries.sublist(entries.length - 100)
            : entries,
        progressAnchors: {
          for (final entry in entries.skip(
            entries.length > 100 ? entries.length - 100 : 0,
          ))
            entry: state.progressAnchors[entry] ?? _tailAnchor(state),
        },
        revision: state.revision + (change.reportable ? 1 : 0),
      );
    default:
      return state;
  }
}

ChatMessage _message(ChatState state, String id) =>
    state.messages.where((message) => message.info.id == id).firstOrNull ??
    ChatMessage(
      info: MessageInfo(id: id, sessionId: state.sessionId, role: 'assistant'),
    );

ChatState _upsert(
  ChatState state,
  ChatMessage message, {
  ChatPart? before,
  ChatPart? part,
}) {
  final messages = [...state.messages];
  final index = messages.indexWhere((item) => item.info.id == message.info.id);
  if (index < 0) {
    messages.add(message);
  } else {
    messages[index] = message;
  }
  messages.sort(compareChatMessages);
  return state.copyWith(
    messages: messages,
    revision: state.revision + 1,
    agentTimeline: part == null
        ? null
        : state.agentTimeline.updatePart(
            message.info.id,
            before,
            part,
            appendToLast:
                index >= 0 &&
                index == state.messages.length - 1 &&
                message.info.role == 'assistant' &&
                message.info.error == null,
          ),
  );
}

PartAddress _tailAnchor(ChatState state) {
  final message = state.messages.lastOrNull;
  return (
    messageId: message?.info.id ?? '',
    partId: message?.parts.lastOrNull?.id ?? '',
  );
}

ChatState _request(
  ChatState state,
  ChatRequest request,
  Map<String, dynamic> data,
) {
  if (request.id.isEmpty) return state;
  final requests = [...state.requests];
  final index = requests.indexWhere((r) => r.id == request.id);
  if (index < 0) {
    requests.add(request);
  } else {
    requests[index] = request;
  }
  final tool = jsonObject(data['tool']);
  final messageId = jsonString(tool['messageID']);
  final callId = jsonString(tool['callID']);
  PartAddress? anchor;
  if (messageId != null && callId != null) {
    final message = _message(state, messageId);
    final part = message.parts
        .where((part) => part.data['callID'] == callId)
        .firstOrNull;
    if (part != null) anchor = partAddress(messageId, part);
  }
  return state.copyWith(
    requests: requests,
    revision: state.revision + 1,
    requestAnchors: {
      ...state.requestAnchors,
      request.id:
          state.requestAnchors[request.id] ?? anchor ?? _tailAnchor(state),
    },
  );
}

// A GET response may already contain deltas received during that request. Replay
// against the known prefix instead of appending the same suffix a second time.
ChatState replaySnapshot(
  ChatState snapshot,
  ChatState before,
  List<OpencodeEvent> events, {
  void Function(String messageId)? onUnanchoredDelta,
}) {
  var live = before;
  for (final event in events) {
    live = apply(live, event);
    if (event.type == 'todo.updated') continue;
    if (event.type == 'message.updated') {
      final info = MessageInfo.fromJson(jsonObject(event.properties['info']));
      final existing = snapshot.messages
          .where((m) => m.info.id == info.id)
          .firstOrNull
          ?.info;
      if (existing?.completedAt != null &&
          (info.completedAt == null ||
              existing!.completedAt!.isAfter(info.completedAt!))) {
        continue;
      }
    }
    if (event.type == 'message.part.delta' ||
        event.type == 'message.part.updated') {
      final data = event.properties;
      final full = jsonObject(data['part']);
      final messageId =
          jsonString(data['messageID']) ?? jsonString(full['messageID']);
      final partId = jsonString(data['partID']) ?? jsonString(full['id']);
      final field = jsonString(data['field']) ?? 'text';
      final incoming = live.messages
          .where((m) => m.info.id == messageId)
          .firstOrNull
          ?.parts
          .where((p) => p.id == partId)
          .firstOrNull;
      final existing = snapshot.messages
          .where((m) => m.info.id == messageId)
          .firstOrNull
          ?.parts
          .where((p) => p.id == partId)
          .firstOrNull;
      if (event.type == 'message.part.delta' &&
          incoming?.partialFields.contains(field) == true) {
        // There is no sequence/offset in a delta. A suffix alone cannot tell
        // whether GET already includes it, even if the strings happen to match.
        // Keep the absolute snapshot and request one bounded message read.
        if (messageId != null) onUnanchoredDelta?.call(messageId);
        if (existing?.data[field] is String &&
            !existing!.partialFields.contains(field)) {
          continue;
        }
        snapshot = apply(snapshot, event);
        continue;
      }
      if (incoming?.type == 'tool' &&
          existing?.type == 'tool' &&
          {'completed', 'error'}.contains(existing!.toolStatus) &&
          {'pending', 'running'}.contains(incoming!.toolStatus)) {
        continue;
      }
      if (incoming != null &&
          existing != null &&
          incoming.data[field] is String &&
          existing.data[field] is String) {
        final current = existing.data[field] as String;
        final next = incoming.data[field] as String;
        if (current.startsWith(next) &&
            (current.length > next.length ||
                event.type == 'message.part.delta')) {
          continue;
        }
        if (next.startsWith(current)) {
          snapshot = apply(
            snapshot,
            OpencodeEvent(
              type: 'message.part.updated',
              properties: {'part': incoming.data},
            ),
          );
          continue;
        }
      }
    }
    snapshot = apply(snapshot, event);
  }
  // These entries were already added on arrival. Preserve their order and avoid
  // generating a second line while replaying the snapshot's buffered events.
  return snapshot.copyWith(
    todos: events.any((event) => event.todos != null)
        ? live.todos
        : snapshot.todos,
    progressEntries: live.progressEntries,
  );
}
