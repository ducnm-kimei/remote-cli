import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../progress/progress_state.dart';

typedef PartAddress = ({String messageId, String partId});
typedef _PartLocation = ({int row, int step});

PartAddress partAddress(String messageId, ChatPart part) =>
    (messageId: messageId, partId: part.id);

enum ActivityKind {
  command,
  read,
  edit,
  search,
  fetch,
  task,
  retry,
  reasoning,
  other,
}

ActivityKind activityKind(ChatPart part) => switch (part.type) {
  'reasoning' => ActivityKind.reasoning,
  'retry' => ActivityKind.retry,
  _ => switch (part.tool) {
    'bash' => ActivityKind.command,
    'read' => ActivityKind.read,
    'edit' || 'write' || 'patch' || 'apply_patch' => ActivityKind.edit,
    'grep' || 'glob' || 'websearch' => ActivityKind.search,
    'webfetch' => ActivityKind.fetch,
    'task' => ActivityKind.task,
    _ => ActivityKind.other,
  },
};

String activityTitle(ChatPart part) =>
    jsonString(part.input['filePath']) ??
    jsonString(part.input['path']) ??
    jsonString(part.input['command']) ??
    jsonString(part.input['pattern']) ??
    jsonString(part.input['query']) ??
    jsonString(part.input['description']) ??
    jsonString(part.input['url']) ??
    jsonString(part.toolState['title']) ??
    part.tool;

String activityVerb(ChatPart part) => switch (activityKind(part)) {
  ActivityKind.command => 'Chạy',
  ActivityKind.read => 'Đọc',
  ActivityKind.edit => 'Sửa',
  ActivityKind.search => 'Tìm',
  ActivityKind.fetch => 'Tải',
  ActivityKind.task => 'Chạy agent con',
  ActivityKind.retry => 'Thử lại',
  ActivityKind.reasoning => 'Suy nghĩ',
  ActivityKind.other => 'Thực hiện',
};

String currentActivityLabel(ChatPart? part) {
  if (part == null || part.type == 'reasoning') return 'Đang suy nghĩ…';
  if (part.type == 'retry') return 'Đang thử lại…';
  final verb = switch (activityKind(part)) {
    ActivityKind.command => 'Đang chạy',
    ActivityKind.read => 'Đang đọc',
    ActivityKind.edit => 'Đang sửa',
    ActivityKind.search => 'Đang tìm',
    ActivityKind.fetch => 'Đang tải',
    ActivityKind.task => 'Đang chạy agent con',
    _ => 'Đang thực hiện',
  };
  return '$verb ${activityTitle(part)}…';
}

enum ToolFailureKind {
  error('lỗi'),
  permissionDenied('bị từ chối'),
  permissionExpired('hết hạn quyền'),
  permissionDisconnected('mất kết nối khi duyệt');

  const ToolFailureKind(this.label);
  final String label;
}

ToolFailureKind? toolFailureKind(ChatPart? part) {
  if (part == null || part.type != 'tool' || part.toolStatus != 'error') {
    return null;
  }
  final state = part.toolState;
  final metadata = part.metadata;
  final text = '${state['error'] ?? ''}\n${state['output'] ?? ''}'
      .toLowerCase();
  // An actual command failure takes precedence, even when stderr contains
  // "permission denied" (for example, a filesystem error from Bash).
  final exitCode =
      metadata['exitCode'] ??
      metadata['exit_code'] ??
      metadata['exit'] ??
      state['exitCode'] ??
      state['exit_code'];
  final outputExit = RegExp(
    r'\bexit(?:ed)?(?:\s+with)?\s+(?:code|status)\s*[:=]?\s*(-?\d+)\b',
  ).firstMatch(text)?.group(1);
  if ((num.tryParse('$exitCode') ?? 0) != 0 ||
      (int.tryParse(outputExit ?? '') ?? 0) != 0) {
    return ToolFailureKind.error;
  }
  final code =
      '${jsonObject(state['error'])['code'] ?? jsonObject(state['error'])['name'] ?? metadata['code'] ?? ''}'
          .toLowerCase();
  if (const {'permission_expired', 'permission_not_found'}.contains(code) ||
      RegExp(
        r'permission (?:request )?.{0,80}(?:expired|timed out|not found|404)|'
        r'hết thời gian chờ duyệt quyền|yêu cầu quyền đã (?:hết hạn|kết thúc)|'
        r'session không còn hoạt động\.',
      ).hasMatch(text)) {
    return ToolFailureKind.permissionExpired;
  }
  if (code == 'permission_disconnected' ||
      RegExp(
        r'permission (?:request )?.{0,80}(?:disconnect|connection lost)|'
        r'mất kết nối.{0,50}(?:duyệt|quyền)|bridge đang đóng\.',
      ).hasMatch(text)) {
    return ToolFailureKind.permissionDisconnected;
  }
  if (const {
        'permission_denied',
        'permission_rejected',
        'permissionrejectederror',
        'rejectederror',
      }.contains(code) ||
      RegExp(
        r'user (?:denied|rejected|refused).{0,80}(?:permission|tool)|'
        r'permission to use.{0,120}(?:denied|rejected)|'
        r"user doesn.t want to proceed with this tool use|"
        r'người dùng từ chối quyền|yêu cầu quyền bị từ chối',
      ).hasMatch(text)) {
    return ToolFailureKind.permissionDenied;
  }
  return ToolFailureKind.error;
}

class ActivitySummary {
  ActivitySummary._(this.counts, this.failures);
  factory ActivitySummary(Iterable<ChatPart> parts) {
    var result = ActivitySummary._(const {}, const {});
    for (final part in parts) {
      result = result.change(null, part);
    }
    return result;
  }

  final Map<ActivityKind, int> counts;
  final Map<ToolFailureKind, int> failures;
  int get errors => failures[ToolFailureKind.error] ?? 0;
  String get failureLabel => [
    for (final kind in ToolFailureKind.values)
      if ((failures[kind] ?? 0) > 0) '${failures[kind]} ${kind.label}',
  ].join(' · ');

  ActivitySummary change(ChatPart? before, ChatPart after) {
    final next = {...counts};
    if (before != null) {
      final kind = activityKind(before);
      next[kind] = next[kind]! - 1;
    }
    final kind = activityKind(after);
    next[kind] = (next[kind] ?? 0) + 1;
    final nextFailures = {...failures};
    final previousFailure = toolFailureKind(before);
    final failure = toolFailureKind(after);
    if (previousFailure != null) {
      nextFailures[previousFailure] = (nextFailures[previousFailure] ?? 0) - 1;
    }
    if (failure != null) {
      nextFailures[failure] = (nextFailures[failure] ?? 0) + 1;
    }
    return ActivitySummary._(
      Map.unmodifiable(next),
      Map.unmodifiable(nextFailures),
    );
  }

  String get label {
    final phrases = <String>[];
    for (final kind in ActivityKind.values) {
      final count = counts[kind] ?? 0;
      if (count == 0 || kind == ActivityKind.reasoning) continue;
      phrases.add(switch (kind) {
        ActivityKind.command => 'chạy $count lệnh',
        ActivityKind.read => 'đọc $count file',
        ActivityKind.edit => 'sửa $count file',
        ActivityKind.search => 'tìm $count lần',
        ActivityKind.fetch => 'tải $count trang',
        ActivityKind.task => 'chạy $count agent con',
        ActivityKind.retry => 'thử lại $count lần',
        _ => 'thực hiện $count thao tác',
      });
    }
    return phrases.isEmpty ? 'Đã suy nghĩ' : 'Đã ${phrases.take(2).join(', ')}';
  }
}

sealed class AgentTimelineItem {
  const AgentTimelineItem(this.id, this.turnId);
  final String id;
  final String? turnId;
}

class UserTimelineItem extends AgentTimelineItem {
  UserTimelineItem(this.message) : super(message.info.id, null);
  final ChatMessage message;
}

class SpeechBlock extends AgentTimelineItem {
  SpeechBlock(String turnId, this.address, this.part)
    : super('speech-${address.messageId}-${address.partId}', turnId);
  final PartAddress address;
  final ChatPart part;
}

class ActivityBlock extends AgentTimelineItem {
  ActivityBlock(String turnId, PartAddress address, ChatPart part)
    : this._('activity-${address.messageId}-${address.partId}', turnId, [
        part,
      ], ActivitySummary([part]));
  ActivityBlock._(
    super.id,
    String super.turnId,
    List<ChatPart> parts,
    this.summary,
  ) : parts = List.unmodifiable(parts);

  final List<ChatPart> parts;
  final ActivitySummary summary;

  ChatPart? get current =>
      parts.reversed
          .where(
            (part) =>
                part.type == 'tool' &&
                !const {'completed', 'error'}.contains(part.toolStatus),
          )
          .firstOrNull ??
      (parts.last.type == 'reasoning' || parts.last.type == 'retry'
          ? parts.last
          : null);

  ActivityBlock append(ChatPart part) => ActivityBlock._(id, turnId!, [
    ...parts,
    part,
  ], summary.change(null, part));

  ActivityBlock replace(int index, ChatPart part) {
    final next = [...parts];
    next[index] = part;
    return ActivityBlock._(
      id,
      turnId!,
      next,
      summary.change(parts[index], part),
    );
  }
}

class RequestTimelineItem extends AgentTimelineItem {
  RequestTimelineItem(this.request, String? turnId)
    : super('request-${request.id}', turnId);
  final ChatRequest request;
}

class SystemTimelineItem extends AgentTimelineItem {
  SystemTimelineItem(this.entry, String? turnId)
    : super('system-${entry.at.microsecondsSinceEpoch}-${entry.text}', turnId);
  final ProgressEntry entry;
}

class ErrorTimelineItem extends AgentTimelineItem {
  ErrorTimelineItem(String messageId, String turnId, this.error)
    : super('error-$messageId', turnId);
  final String error;
}

class TurnFooter extends AgentTimelineItem {
  TurnFooter(String turnId, this.messages) : super('footer-$turnId', turnId);
  final List<MessageInfo> messages;
  int get tokens => messages.fold(0, (sum, info) => sum + info.totalTokens);
  double get cost => messages.fold(0, (sum, info) => sum + info.cost);
  bool get completed => messages.last.completedAt != null;
}

bool _speech(ChatPart part) =>
    part.type == 'text' && !part.partialFields.contains('text');
bool _activity(ChatPart part) =>
    const {'tool', 'reasoning', 'retry'}.contains(part.type);

/// A projection cached with ChatState. Content deltas replace one block and
/// share all other rows and the part index. Structural/history changes rebuild
/// the projection; appending a live part only extends the trailing block.
class AgentTimeline {
  AgentTimeline._(
    List<AgentTimelineItem> items,
    this._locations, {
    Map<String, int>? indices,
  }) : items = List.unmodifiable(items),
       indices =
           indices ??
           Map.unmodifiable({
             for (var i = 0; i < items.length; i++) items[i].id: i,
           });

  factory AgentTimeline.build(
    List<ChatMessage> messages, {
    List<ChatRequest> requests = const [],
    List<ProgressEntry> progressEntries = const [],
    Map<String, PartAddress> requestAnchors = const {},
    Map<ProgressEntry, PartAddress> progressAnchors = const {},
  }) {
    final items = <AgentTimelineItem>[];
    final locations = <PartAddress, _PartLocation>{};
    final anchored = <PartAddress, List<Object>>{};
    final pendingRequests = {
      for (final request in requests) request.id: request,
    };
    final pendingEntries = progressEntries.toSet();
    for (final request in requests) {
      final anchor = requestAnchors[request.id];
      if (anchor != null) (anchored[anchor] ??= []).add(request);
    }
    for (final entry in progressEntries) {
      final anchor = progressAnchors[entry];
      if (anchor != null) (anchored[anchor] ??= []).add(entry);
    }
    String? turn;
    var infos = <MessageInfo>[];
    var activityParts = <ChatPart>[];
    PartAddress? activityAddress;
    void flushActivity() {
      if (activityParts.isEmpty) return;
      items.add(
        ActivityBlock._(
          'activity-${activityAddress!.messageId}-${activityAddress!.partId}',
          turn!,
          activityParts,
          ActivitySummary(activityParts),
        ),
      );
      activityParts = [];
      activityAddress = null;
    }

    void boundary(Object value) {
      if (value is ChatRequest && pendingRequests.remove(value.id) != null) {
        flushActivity();
        items.add(RequestTimelineItem(value, turn));
      } else if (value is ProgressEntry && pendingEntries.remove(value)) {
        flushActivity();
        items.add(SystemTimelineItem(value, turn));
      }
    }

    void after(PartAddress address) {
      for (final value in anchored[address] ?? const []) {
        boundary(value);
      }
    }

    void finish() {
      flushActivity();
      if (turn != null) items.add(TurnFooter(turn!, List.unmodifiable(infos)));
      turn = null;
      infos = [];
    }

    for (final message in messages) {
      final at = message.info.createdAt;
      for (final entry in progressEntries) {
        if (!progressAnchors.containsKey(entry) &&
            at != null &&
            entry.at.isBefore(at)) {
          boundary(entry);
        }
      }
      if (message.parts.any((part) => part.type == 'workerTask')) {
        // A worker progress card sits between rows without ending the turn.
        flushActivity();
        items.add(UserTimelineItem(message));
      } else if (message.info.role != 'assistant') {
        finish();
        items.add(UserTimelineItem(message));
        for (final part in message.parts) {
          after(partAddress(message.info.id, part));
        }
      } else {
        turn ??= message.info.id;
        infos.add(message.info);
        for (final part in message.parts) {
          final address = partAddress(message.info.id, part);
          if (_speech(part)) {
            flushActivity();
            locations[address] = (row: items.length, step: 0);
            items.add(SpeechBlock(turn!, address, part));
          } else if (_activity(part)) {
            activityAddress ??= address;
            locations[address] = (
              row: items.length,
              step: activityParts.length,
            );
            activityParts.add(part);
          }
          after(address);
        }
        if (message.info.error case final error?) {
          flushActivity();
          items.add(ErrorTimelineItem(message.info.id, turn!, error));
        }
      }
      after((messageId: message.info.id, partId: ''));
    }
    // Requests fetched without an SSE anchor stay visible at the tail. Preserve
    // the existing priority: oldest pending request nearest the composer.
    for (final request in requests.reversed) {
      boundary(request);
    }
    for (final entry in progressEntries) {
      boundary(entry);
    }
    finish();
    return AgentTimeline._(items, Map.unmodifiable(locations));
  }

  final List<AgentTimelineItem> items;
  final Map<String, int> indices;
  final Map<PartAddress, _PartLocation> _locations;

  int? get activeBlockIndex {
    var index = items.length - 1;
    if (index >= 0 && items[index] is TurnFooter) index--;
    return index >= 0 && items[index] is ActivityBlock ? index : null;
  }

  AgentTimeline? updatePart(
    String messageId,
    ChatPart? before,
    ChatPart part, {
    required bool appendToLast,
  }) {
    final address = partAddress(messageId, part);
    final location = _locations[address];
    if (before != null && location != null) {
      final row = items[location.row];
      AgentTimelineItem? replacement;
      if (row is SpeechBlock && _speech(part)) {
        replacement = SpeechBlock(row.turnId!, address, part);
      } else if (row is ActivityBlock && _activity(part)) {
        replacement = row.replace(location.step, part);
      }
      if (replacement == null) return null;
      final next = [...items];
      next[location.row] = replacement;
      return AgentTimeline._(next, _locations, indices: indices);
    }
    if (!_speech(part) && !_activity(part)) {
      return location == null ? this : null;
    }
    if (before != null || !appendToLast || items.lastOrNull is! TurnFooter) {
      return null;
    }
    final footer = items.last as TurnFooter;
    if (footer.messages.last.id != messageId) return null;
    final next = [...items]..removeLast();
    final locations = {..._locations};
    final last = next.lastOrNull;
    if (_activity(part) && last is ActivityBlock) {
      locations[address] = (row: next.length - 1, step: last.parts.length);
      next[next.length - 1] = last.append(part);
    } else {
      locations[address] = (row: next.length, step: 0);
      next.add(
        _speech(part)
            ? SpeechBlock(footer.turnId!, address, part)
            : ActivityBlock(footer.turnId!, address, part),
      );
    }
    next.add(footer);
    return AgentTimeline._(next, Map.unmodifiable(locations));
  }
}
