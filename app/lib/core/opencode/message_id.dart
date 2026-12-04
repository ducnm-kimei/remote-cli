import 'package:uuid/uuid.dart';

int _lastTimestamp = 0;
int _sequence = 0;

// OpenCode IDs use the low six bytes of (milliseconds * 4096 + sequence),
// followed by 14 random characters. Preserve that width for server-side ordering.
String newMessageId() {
  final timestamp = DateTime.now().millisecondsSinceEpoch;
  if (timestamp != _lastTimestamp) {
    _lastTimestamp = timestamp;
    _sequence = 0;
  }
  final time = ((timestamp * 4096 + ++_sequence) & 0xffffffffffff)
      .toRadixString(16)
      .padLeft(12, '0');
  final random = const Uuid().v4().replaceAll('-', '').substring(0, 14);
  return 'msg_$time$random';
}
