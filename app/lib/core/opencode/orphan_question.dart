import 'chat_models.dart';

/// Task 187. `opencode run --standalone` owns a private server (stdio, random
/// port and password) and, being non-interactive, cancels the `question` tool
/// at once, so the shared server never lists the form. The tool part stays in
/// the transcript, though. This card is rebuilt from that part and is answered
/// by sending a message which quotes the question, for the agent to read on
/// its next turn.
const orphanQuestionPrefix = 'orphan:';

bool isOrphanQuestionId(String id) => id.startsWith(orphanQuestionPrefix);

class OrphanQuestionRequest extends QuestionRequest {
  OrphanQuestionRequest({
    required super.id,
    required super.sessionId,
    required super.questions,
    required this.holderAlive,
  });

  /// A process may still hold the question (a turn is running). False once the
  /// turn ended: the answer is then delivered into the session as a message.
  final bool holderAlive;

  String get note => holderAlive
      ? 'Đang chờ: phiên chạy nền có thể đọc câu trả lời ở lượt kế tiếp. '
            'Câu trả lời được gửi vào phiên dưới dạng tin nhắn.'
      : 'Hết hạn: tiến trình đã thoát. Câu trả lời sẽ được gửi vào phiên '
            'dưới dạng tin nhắn kèm câu hỏi gốc.';
}

const _lookback = 40;

bool _expiredError(ChatPart part) {
  final text = '${part.toolState['error']}'.toLowerCase();
  return text.contains('abort') ||
      text.contains('interrupt') ||
      text.contains('cancel');
}

/// Question tool parts of the newest turn(s) that nobody answered: no user
/// message follows them.
List<QuestionRequest> orphanQuestionsFrom(
  List<ChatMessage> messages, {
  required String sessionId,
  required bool holderAlive,
  Set<String> answered = const {},
  List<ChatRequest> existing = const [],
}) {
  final live = [
    for (final request in existing)
      if (request is QuestionRequest && !isOrphanQuestionId(request.id))
        for (final question in request.questions) question.question,
  ];
  final reused = {
    for (final request in existing)
      if (request is OrphanQuestionRequest) request.id: request,
  };
  final found = <QuestionRequest>[];
  var scanned = 0;
  for (final message in messages.reversed) {
    if (++scanned > _lookback) break;
    if (message.info.role == 'user') break;
    for (final part in message.parts.reversed) {
      if (part.type != 'tool' || part.tool != 'question') continue;
      final status = part.toolStatus;
      final open = status == 'pending' || status == 'running';
      if (!open && !(status == 'error' && _expiredError(part))) continue;
      final id = '$orphanQuestionPrefix${part.id}';
      if (answered.contains(id)) continue;
      final questions = jsonObjects(part.input['questions'])
          .map(QuestionInfo.fromJson)
          .where((q) => q.question.isNotEmpty)
          .toList();
      if (questions.isEmpty ||
          questions.every((q) => live.contains(q.question))) {
        continue;
      }
      final alive = open && holderAlive;
      final old = reused[id];
      found.add(
        old != null && old.holderAlive == alive
            ? old
            : OrphanQuestionRequest(
                id: id,
                sessionId: sessionId,
                questions: questions,
                holderAlive: alive,
              ),
      );
    }
  }
  return found.reversed.toList();
}

/// [requests] with its orphan cards replaced by the ones [messages] imply.
List<ChatRequest> syncOrphanQuestions(
  List<ChatRequest> requests,
  List<ChatMessage> messages, {
  required String sessionId,
  required bool holderAlive,
  required Set<String> answered,
}) {
  final base = [
    for (final request in requests)
      if (!isOrphanQuestionId(request.id)) request,
  ];
  final orphans = orphanQuestionsFrom(
    messages,
    sessionId: sessionId,
    holderAlive: holderAlive,
    answered: answered,
    existing: requests,
  );
  if (orphans.isEmpty && base.length == requests.length) return requests;
  return [...base, ...orphans];
}

/// The text sent into the session for an answered orphan card.
String orphanAnswerMessage(
  List<QuestionInfo> questions,
  List<List<String>> answers,
) {
  final buffer = StringBuffer(
    'Trả lời câu hỏi (form) bạn đã hỏi trước đó nhưng chưa nhận được kết quả:',
  );
  for (var i = 0; i < questions.length; i++) {
    final q = questions[i];
    final chosen = i < answers.length ? answers[i] : const <String>[];
    buffer
      ..write('\n\n> ')
      ..write(q.header.isEmpty ? q.question : '${q.header}: ${q.question}')
      ..write('\nĐáp án: ')
      ..write(chosen.isEmpty ? '(bỏ qua)' : chosen.join(', '));
  }
  return buffer.toString();
}
