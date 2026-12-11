import 'package:flutter/material.dart';

import '../../core/opencode/chat_models.dart';
import '../../ui/theme/ios_theme.dart';

String _two(int value) => value.toString().padLeft(2, '0');

DateTime _local(DateTime value, Duration? offset) =>
    offset == null ? value.toLocal() : value.toUtc().add(offset);

/// A short clock for a chat message, in the device's local timezone.
///
/// Today: `HH:mm`. Another day this year: `dd/MM HH:mm`. Another year adds
/// `yyyy`. A message without a usable timestamp returns null.
String? formatChatTimestamp(
  DateTime? createdAt, {
  DateTime? now,
  Duration? timeZoneOffset,
}) {
  if (createdAt == null) return null;
  final local = _local(createdAt, timeZoneOffset);
  final current = _local(now ?? DateTime.now(), timeZoneOffset);
  final clock = '${_two(local.hour)}:${_two(local.minute)}';
  if (local.year == current.year &&
      local.month == current.month &&
      local.day == current.day) {
    return clock;
  }
  final date = '${_two(local.day)}/${_two(local.month)}';
  return local.year == current.year
      ? '$date $clock'
      : '$date/${local.year} $clock';
}

bool _sameLocalMinute(DateTime a, DateTime b, Duration? offset) {
  final left = _local(a, offset);
  final right = _local(b, offset);
  return left.year == right.year &&
      left.month == right.month &&
      left.day == right.day &&
      left.hour == right.hour &&
      left.minute == right.minute;
}

/// Timestamp labels for the messages currently in a transcript.
///
/// Consecutive messages from the same side within one local minute share a
/// single label, shown on the last message of the run.
class ChatTimestampIndex {
  ChatTimestampIndex._(this._labels, this._visible);

  factory ChatTimestampIndex.fromMessages(
    List<ChatMessage> messages, {
    DateTime? now,
    Duration? timeZoneOffset,
  }) {
    final labels = <String, String?>{};
    final visible = <String, bool>{};
    for (var index = 0; index < messages.length; index++) {
      final message = messages[index];
      final id = message.info.id;
      final label = formatChatTimestamp(
        message.info.createdAt,
        now: now,
        timeZoneOffset: timeZoneOffset,
      );
      labels[id] = label;
      final next = index + 1 < messages.length ? messages[index + 1] : null;
      visible[id] =
          label != null &&
          (next == null ||
              next.info.role != message.info.role ||
              next.info.createdAt == null ||
              !_sameLocalMinute(
                message.info.createdAt!,
                next.info.createdAt!,
                timeZoneOffset,
              ));
    }
    return ChatTimestampIndex._(
      Map.unmodifiable(labels),
      Map.unmodifiable(visible),
    );
  }

  final Map<String, String?> _labels;
  final Map<String, bool> _visible;

  String? labelFor(String messageId) => _labels[messageId];

  bool shows(String messageId) => _visible[messageId] ?? false;

  String? visibleLabel(String messageId) =>
      shows(messageId) ? labelFor(messageId) : null;
}

/// Small secondary text used by message bubbles and tool cards.
class ChatTimestamp extends StatelessWidget {
  const ChatTimestamp({
    super.key,
    required this.label,
    this.color,
    this.fontSize = 11,
  });

  final String label;
  final Color? color;
  final double fontSize;

  @override
  Widget build(BuildContext context) => Text(
    label,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(
      fontSize: fontSize,
      height: 1.1,
      color: color ?? IosColors.resolve(IosColors.secondaryLabel, context),
    ),
  );
}
