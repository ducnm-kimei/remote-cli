/// Pure transcript joining and cursor insertion utilities for voice input.
library;

class TextInsertionResult {
  const TextInsertionResult({required this.text, required this.cursorOffset});

  final String text;
  final int cursorOffset;

  @override
  bool operator ==(Object other) =>
      other is TextInsertionResult &&
      other.text == text &&
      other.cursorOffset == cursorOffset;

  @override
  int get hashCode => Object.hash(text, cursorOffset);
}

/// Joins finalized speech recognition segments across restarted sessions
/// without duplicating whitespace or losing words.
String joinTranscriptSegments(String committed, String segment) {
  final left = committed.trim();
  final right = segment.trim();
  if (right.isEmpty) return left;
  if (left.isEmpty) return right;
  return '$left $right';
}

/// Combines already-committed segments with the current in-progress partial
/// transcript for live display.
String composeTranscriptText({
  required String committed,
  required String partial,
}) {
  return joinTranscriptSegments(committed, partial);
}

final _endsOpen = RegExp(r'[\s(\[{"“‘]$');
final _startsClosed = RegExp(r'^[\s.,;:!?…)\]}"”’]');

/// Inserts [insertion] into [originalText] at the cursor/selection range
/// `[selectionStart, selectionEnd]` and returns the updated text plus the
/// new cursor offset positioned right after the inserted text. A space is added
/// on either side when the insertion would otherwise run into a word.
TextInsertionResult insertTextAtCursor({
  required String originalText,
  required int selectionStart,
  required int selectionEnd,
  required String insertion,
}) {
  final len = originalText.length;
  int start;
  int end;
  if (selectionStart < 0 || selectionEnd < 0) {
    start = len;
    end = len;
  } else {
    final clampedStart = selectionStart.clamp(0, len);
    final clampedEnd = selectionEnd.clamp(0, len);
    start = clampedStart <= clampedEnd ? clampedStart : clampedEnd;
    end = clampedStart <= clampedEnd ? clampedEnd : clampedStart;
  }

  final before = originalText.substring(0, start);
  final after = originalText.substring(end);
  if (insertion.isEmpty) {
    return TextInsertionResult(text: '$before$after', cursorOffset: start);
  }

  final lead =
      before.isEmpty ||
          _endsOpen.hasMatch(before) ||
          _startsClosed.hasMatch(insertion)
      ? ''
      : ' ';
  final trail =
      after.isEmpty ||
          _endsOpen.hasMatch(insertion) ||
          _startsClosed.hasMatch(after)
      ? ''
      : ' ';
  final inserted = '$lead$insertion$trail';
  return TextInsertionResult(
    text: '$before$inserted$after',
    cursorOffset: before.length + inserted.length,
  );
}
