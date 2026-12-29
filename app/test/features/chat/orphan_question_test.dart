import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/orphan_question.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/request_cards.dart';

ChatMessage message(
  String id,
  String role, [
  List<Map<String, dynamic>> parts = const [],
]) => ChatMessage(
  info: MessageInfo(id: id, sessionId: 's', role: role),
  parts: parts.map(ChatPart.new).toList(),
);

Map<String, dynamic> questionPart(
  String id,
  String status, {
  String? error,
  String question = 'Chọn model dự phòng?',
}) => {
  'id': id,
  'type': 'tool',
  'tool': 'question',
  'state': {
    'status': status,
    'input': {
      'questions': [
        {
          'header': 'Model',
          'question': question,
          'options': [
            {'label': 'A'},
            {'label': 'B'},
          ],
        },
      ],
    },
    'error': ?error,
  },
};

List<QuestionRequest> orphans(
  List<ChatMessage> messages, {
  bool alive = false,
  Set<String> answered = const {},
  List<ChatRequest> existing = const [],
}) => orphanQuestionsFrom(
  messages,
  sessionId: 's',
  holderAlive: alive,
  answered: answered,
  existing: existing,
);

void main() {
  group('orphanQuestionsFrom', () {
    test('a running or aborted question tool part becomes a card', () {
      final running = orphans([
        message('1', 'user'),
        message('2', 'assistant', [questionPart('p1', 'running')]),
      ], alive: true);
      expect(running.single.id, 'orphan:p1');
      expect((running.single as OrphanQuestionRequest).holderAlive, isTrue);
      expect(running.single.questions.single.options.map((o) => o.label), [
        'A',
        'B',
      ]);
      final aborted = orphans([
        message('2', 'assistant', [
          questionPart('p2', 'error', error: 'Tool execution interrupted'),
        ]),
      ], alive: true);
      // The tool ended, so nobody holds it any more.
      expect((aborted.single as OrphanQuestionRequest).holderAlive, isFalse);
    });

    test('answered, completed, later-user and duplicate cards are dropped', () {
      final parts = [questionPart('p1', 'running')];
      expect(
        orphans([message('2', 'assistant', parts)], answered: {'orphan:p1'}),
        isEmpty,
      );
      expect(
        orphans([
          message('2', 'assistant', [questionPart('p1', 'completed')]),
        ]),
        isEmpty,
      );
      expect(
        orphans([
          message('2', 'assistant', [
            questionPart('p1', 'error', error: 'rejected'),
          ]),
        ]),
        isEmpty,
      );
      expect(
        orphans([message('2', 'assistant', parts), message('3', 'user')]),
        isEmpty,
      );
      final live = QuestionRequest(
        id: 'que_1',
        sessionId: 's',
        questions: [const QuestionInfo(question: 'Chọn model dự phòng?')],
      );
      expect(
        orphans([message('2', 'assistant', parts)], existing: [live]),
        isEmpty,
      );
    });

    test('card instances are stable while nothing changes', () {
      final messages = [
        message('2', 'assistant', [questionPart('p1', 'running')]),
      ];
      final first = syncOrphanQuestions(
        const [],
        messages,
        sessionId: 's',
        holderAlive: false,
        answered: const {},
      );
      final second = syncOrphanQuestions(
        first,
        messages,
        sessionId: 's',
        holderAlive: false,
        answered: const {},
      );
      expect(identical(first.single, second.single), isTrue);
      expect(identical(first, second), isFalse);
    });

    test('the answer message quotes the question', () {
      final text = orphanAnswerMessage(
        const [QuestionInfo(header: 'Model', question: 'Chọn?')],
        [
          ['A'],
        ],
      );
      expect(text, contains('> Model: Chọn?'));
      expect(text, contains('Đáp án: A'));
    });
  });

  test('ChatState adds orphan cards and hides answered ones', () {
    final state = ChatState(
      sessionId: 's',
      messages: [
        message('2', 'assistant', [questionPart('p1', 'running')]),
      ],
      status: 'busy',
    );
    final card = state.requests.single as OrphanQuestionRequest;
    expect(card.holderAlive, isTrue);
    expect(
      state.copyWith(status: 'idle').requests.single,
      isA<OrphanQuestionRequest>(),
    );
    expect(
      (state.copyWith(status: 'idle').requests.single as OrphanQuestionRequest)
          .holderAlive,
      isFalse,
    );
    expect(state.copyWith(answeredOrphans: {card.id}).requests, isEmpty);
  });

  testWidgets('orphan card stays tappable and shows its state', (tester) async {
    List<List<String>>? submitted;
    Future<void> pump(bool alive) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: QuestionCard(
              request: OrphanQuestionRequest(
                id: 'orphan:p1',
                sessionId: 's',
                questions: const [
                  QuestionInfo(
                    question: 'Chọn?',
                    options: [
                      QuestionOption(label: 'A'),
                      QuestionOption(label: 'B'),
                    ],
                  ),
                ],
                holderAlive: alive,
              ),
              onReply: (value) => submitted = value,
              onReject: () {},
            ),
          ),
        ),
      ),
    );
    await pump(true);
    expect(find.textContaining('Đang chờ'), findsOneWidget);
    await pump(false);
    expect(find.textContaining('Hết hạn'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('orphan:p1-0-B')));
    expect(submitted, [
      ['B'],
    ]);
  });
}
