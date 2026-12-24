import '../../core/agents/agent_backend_id.dart';
import '../../core/opencode/chat_models.dart';
import '../../core/opencode/todo.dart';
import 'lane_state.dart';
import 'session_preferences.dart';

/// Idle alone is never evidence of success. Bridge backends supply a verified
/// finished state; native OpenCode candidates also need a successful final turn.
bool canAutoCompleteSession(Lane lane, SessionFlags flags) =>
    lane.autoArchiveEligible &&
    const {
      SessionOrigin.workflow,
      SessionOrigin.background,
    }.contains(lane.origin) &&
    !flags.pinned &&
    flags.completionHoldAt == null &&
    lane.updatedAt.millisecondsSinceEpoch > 0 &&
    !isSessionArchived(lane, flags) &&
    lane.status == LaneStatus.idle &&
    !lane.isRunning &&
    !lane.isWaiting &&
    lane.lastError == null &&
    lane.sessionState != AgentSessionState.stopped &&
    (lane.backend == AgentBackendId.opencode ||
        lane.sessionState == AgentSessionState.finished) &&
    !lane.todos.any(
      (todo) =>
          todo.status == TodoStatus.pending ||
          todo.status == TodoStatus.inProgress,
    );

/// Check the final turn, including tools since its latest user message. The
/// stop reason is protocol metadata, never words guessed from the answer.
ChatMessage? successfulSessionTurn(List<ChatMessage> messages) {
  var last = messages.lastOrNull;
  if (last?.info.role == 'system') {
    // OpenCode v2 persists a terminal idle record after the final assistant.
    // Its outcome must succeed; interrupted/failed records cannot be skipped.
    if (last!.info.outcome != 'succeeded') return null;
    last = messages.length > 1 ? messages[messages.length - 2] : null;
  }
  if (last == null ||
      last.info.role != 'assistant' ||
      last.info.error != null ||
      last.info.completedAt == null ||
      last.delivery != MessageDelivery.confirmed ||
      !last.parts.any(
        (part) => part.type == 'text' && part.text.trim().isNotEmpty,
      )) {
    return null;
  }
  final finish = last.parts
      .where((part) => part.type == 'step-finish')
      .lastOrNull
      ?.data['reason'];
  if (finish != 'stop' && finish != 'end_turn') return null;
  final user = messages.lastIndexWhere((row) => row.info.role == 'user');
  for (final message in messages.skip(user < 0 ? 0 : user)) {
    if (message.info.error != null ||
        message.parts.any(
          (part) =>
              part.type == 'tool' &&
              !const {'completed', 'error'}.contains(part.toolStatus),
        )) {
      return null;
    }
  }
  return last;
}

bool belongsToSession(
  String root,
  String candidate,
  Map<String, String> parents,
) {
  final seen = <String>{};
  while (seen.add(candidate)) {
    if (candidate == root) return true;
    final parent = parents[candidate];
    if (parent == null) return false;
    candidate = parent;
  }
  return false;
}
