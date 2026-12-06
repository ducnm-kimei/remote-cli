import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/message_id.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';

import '../../support/fake_chat.dart';

void main() {
  test('message IDs use the same fixed-width timestamp as server IDs', () {
    final ids = List.generate(20, (_) => newMessageId());
    for (final id in ids) {
      expect(id, matches(RegExp(r'^msg_[0-9a-f]{26}$')));
    }
    expect(ids.toSet(), hasLength(20));
    expect([...ids]..sort(), ids);
  });
  OpencodeEvent info(String id, String role, int time) =>
      chatEvent('message.updated', {
        'info': {
          'id': id,
          'sessionID': chatKey.sessionId,
          'role': role,
          'time': {'created': time},
        },
      });
  OpencodeEvent part(String id, String type, Map<String, dynamic> data) =>
      chatEvent('message.part.updated', {
        'part': {
          'id': id,
          'messageID': 'msg_a',
          'sessionID': chatKey.sessionId,
          'type': type,
          ...data,
        },
      });
  OpencodeEvent delta(String id, String text) => chatEvent(
    'message.part.delta',
    {'messageID': 'msg_a', 'partID': id, 'field': 'text', 'delta': text},
  );

  test('API event sequence: user, assistant, ordered deltas, tool lifecycle, permission, idle', () {
    final initial = ChatState(sessionId: chatKey.sessionId);
    var state = initial;
    final events = [
      info('msg_u', 'user', 1),
      info('msg_a', 'assistant', 2),
      chatEvent('session.status', {
        'status': {'type': 'busy'},
      }),
      part('prt_text', 'text', {'text': ''}),
      delta('prt_text', 'Xin '),
      delta('prt_text', 'chào '),
      delta('prt_text', 'bạn 👋'),
      for (final status in ['pending', 'running', 'completed'])
        part('prt_tool', 'tool', {
          'tool': 'bash',
          'callID': 'call_1',
          'state': {
            'status': status,
            'input': {'command': 'npm test'},
            if (status == 'completed') 'output': 'passed',
          },
        }),
      part('prt_finish', 'step-finish', {
        'cost': .01,
        'tokens': {'input': 5, 'output': 3},
      }),
      chatEvent('permission.asked', {
        'id': 'per_1',
        'permission': 'bash',
        'patterns': ['npm test'],
        'metadata': {},
        'always': [],
      }),
    ];
    for (final event in events) {
      state = apply(state, event);
    }
    expect(initial.messages, isEmpty);
    expect(state.messages.map((m) => m.info.role), ['user', 'assistant']);
    expect(state.messages.last.text, 'Xin chào bạn 👋');
    expect(
      state.messages.last.parts
          .where((p) => p.type == 'tool')
          .single
          .toolStatus,
      'completed',
    );
    expect(
      state.messages.last.parts
          .where((p) => p.type == 'tool')
          .single
          .toolState['output'],
      'passed',
    );
    expect(state.requests.single, isA<PermissionRequest>());
    state = apply(
      state,
      chatEvent('permission.replied', {'requestID': 'per_1', 'reply': 'once'}),
    );
    state = apply(
      state,
      chatEvent('session.status', {
        'status': {'type': 'idle'},
      }),
    );
    expect(state.requests, isEmpty);
    expect(state.busy, isFalse);
  });

  test('interleaved delta fields/parts stay separate; absolute part updates are idempotent', () {
    var state = ChatState(sessionId: chatKey.sessionId);
    state = apply(state, info('msg_a', 'assistant', 1));
    state = apply(state, part('prt_reason', 'reasoning', {'text': ''}));
    for (final event in [
      delta('prt_text', 'po'),
      delta('prt_reason', 'think'),
      delta('prt_text', 'ng'),
    ]) {
      state = apply(state, event);
    }
    final finalPart = part('prt_text', 'text', {'text': 'pong'});
    state = apply(apply(state, finalPart), finalPart);
    expect(state.messages.single.text, 'pong');
    expect(
      state.messages.single.parts
          .where((p) => p.type == 'reasoning')
          .single
          .text,
      'think',
    );
    expect(
      identical(
        state,
        apply(
          state,
          const OpencodeEvent(
            type: 'message.updated',
            properties: {'sessionID': 'other'},
          ),
        ),
      ),
      isTrue,
    );
  });

  test('thinking follows the current turn across reasoning, final streaming and repeated updates', () {
    var state = ChatState(sessionId: chatKey.sessionId, connected: true);
    expect(state.thinking, isFalse);
    state = apply(
      state,
      chatEvent('session.status', {
        'status': {'type': 'busy'},
      }),
    );
    expect(state.thinking, isTrue);
    for (final event in [
      info('msg_u', 'user', 1),
      info('msg_a', 'assistant', 2),
      part('reason-1', 'reasoning', {'text': 'Hidden reasoning'}),
      delta('reason-1', ' suffix'),
      part('reason-2', 'reasoning', {'text': 'Another thought'}),
      part('reason-2', 'reasoning', {
        'text': 'Another thought',
        'time': {'end': 3},
      }),
      info('msg_b', 'assistant', 4),
      info('msg_b', 'assistant', 4),
      chatEvent('message.part.updated', {
        'part': {
          'id': 'reason-3',
          'messageID': 'msg_b',
          'sessionID': chatKey.sessionId,
          'type': 'reasoning',
          'text': 'Later thought',
        },
      }),
    ]) {
      state = apply(state, event);
      expect(state.thinking, isTrue);
    }
    final finalPart = chatEvent('message.part.updated', {
      'part': {
        'id': 'final',
        'messageID': 'msg_b',
        'sessionID': chatKey.sessionId,
        'type': 'text',
        'text': 'Hoàn',
      },
    });
    state = apply(apply(state, finalPart), finalPart);
    for (final delta in [' tất', '!', '!']) {
      state = apply(
        state,
        chatEvent('message.part.delta', {
          'messageID': 'msg_b',
          'partID': 'final',
          'field': 'text',
          'delta': delta,
        }),
      );
    }
    expect(state.messages.last.text, 'Hoàn tất!!');
    expect(state.thinking, isTrue);
    final completed = chatEvent('message.updated', {
      'info': {
        'id': 'msg_b',
        'sessionID': chatKey.sessionId,
        'role': 'assistant',
        'time': {'created': 4, 'completed': 10},
      },
    });
    state = apply(apply(state, completed), completed);
    expect(state.thinking, isFalse);
    expect(state.messages.map((message) => message.info.id), [
      'msg_u',
      'msg_a',
      'msg_b',
    ]);
    expect(
      state.messages.last.parts.where((part) => part.type == 'text'),
      hasLength(1),
    );
    expect(state.messages.last.text, 'Hoàn tất!!');
    state = apply(state, chatEvent('session.idle'));
    expect(state.thinking, isFalse);
    state = apply(state, info('msg_next_user', 'user', 11));
    state = apply(
      state,
      chatEvent('session.status', {
        'status': {'type': 'retry'},
      }),
    );
    expect(state.thinking, isTrue);
    state = apply(state, chatEvent('session.error', {'error': 'Run failed'}));
    expect(state.thinking, isFalse);
  });

  test(
    'optimistic user is reconciled by ID and its temporary part is replaced',
    () {
      final optimistic = textMessage('msg_u', 'hello', role: 'user');
      var state = ChatState(
        sessionId: chatKey.sessionId,
        messages: [
          optimistic.copyWith(
            delivery: MessageDelivery.sending,
            parts: [
              ChatPart({...optimistic.parts.single.data, '_optimistic': true}),
            ],
          ),
        ],
      );
      state = apply(state, info('msg_u', 'user', 1));
      state = apply(
        state,
        chatEvent('message.part.updated', {
          'part': {
            'id': 'prt_real',
            'messageID': 'msg_u',
            'sessionID': chatKey.sessionId,
            'type': 'text',
            'text': 'hello',
          },
        }),
      );
      expect(state.messages.single.delivery, MessageDelivery.confirmed);
      expect(state.messages.single.text, 'hello');
      expect(state.messages.single.parts.single.id, 'prt_real');
    },
  );

  test(
    'removal, request order/deduplication, errors and todo retain long history',
    () {
      var state = ChatState(sessionId: chatKey.sessionId);
      for (var index = 0; index < 105; index++) {
        state = apply(state, info('msg_$index', 'assistant', index));
      }
      expect(state.messages, hasLength(105));
      expect(state.messages.first.info.id, 'msg_0');
      for (final id in ['per_1', 'per_2', 'per_1']) {
        state = apply(state, chatEvent('permission.asked', {'id': id}));
      }
      expect(state.requests.map((r) => r.id), ['per_1', 'per_2']);
      state = apply(
        state,
        chatEvent('question.asked', {'id': 'que_1', 'questions': []}),
      );
      state = apply(
        state,
        chatEvent('question.rejected', {'requestID': 'que_1'}),
      );
      expect(state.requests.map((r) => r.id), ['per_1', 'per_2']);
      state = apply(
        state,
        chatEvent('session.error', {
          'error': {
            'name': 'APIError',
            'data': {'message': 'Mất kết nối'},
          },
        }),
      );
      expect(state.sessionError, 'Mất kết nối');
      expect(state.status, 'error');
      state = apply(
        state,
        chatEvent('todo.updated', {
          'todos': [
            {'content': 'Test', 'status': 'pending'},
          ],
        }),
      );
      expect(state.todos.single['content'], 'Test');
      state = apply(state, part('prt_text', 'text', {'text': 'pong'}));
      state = apply(
        state,
        chatEvent('message.part.removed', {
          'messageID': 'msg_a',
          'partID': 'prt_text',
        }),
      );
      expect(state.messages.last.parts, isEmpty);
      state = apply(
        state,
        chatEvent('message.removed', {'messageID': 'msg_a'}),
      );
      expect(state.messages.any((m) => m.info.id == 'msg_a'), isFalse);
    },
  );

  test('snapshot replay neither duplicates included deltas nor loses newer suffixes', () {
    final before = ChatState(
      sessionId: chatKey.sessionId,
      messages: [textMessage('msg_a', 'po')],
    );
    final snapshot = ChatState(
      sessionId: chatKey.sessionId,
      messages: [textMessage('msg_a', 'pong')],
    );
    final included = chatEvent('message.part.delta', {
      'messageID': 'msg_a',
      'partID': 'prt_msg_a',
      'field': 'text',
      'delta': 'ng',
    });
    final newer = chatEvent('message.part.delta', {
      'messageID': 'msg_a',
      'partID': 'prt_msg_a',
      'field': 'text',
      'delta': '!',
    });
    expect(
      replaySnapshot(snapshot, before, [included, newer]).messages.single.text,
      'pong!',
    );
  });

  for (final missing in ['message', 'part', 'field', 'partial']) {
    for (final snapshotText in ['pong', 'po']) {
      test(
        'unanchored delta keeps the absolute snapshot and requests repair ($missing, $snapshotText)',
        () {
          final empty = ChatState(sessionId: chatKey.sessionId);
          final message = textMessage('msg_a', '');
          final before = switch (missing) {
            'message' => empty,
            'part' => empty.copyWith(messages: [message.copyWith(parts: [])]),
            'field' => empty.copyWith(
              messages: [
                message.copyWith(
                  parts: [
                    ChatPart({...message.parts.single.data}..remove('text')),
                  ],
                ),
              ],
            ),
            _ => apply(empty, delta('prt_msg_a', 'n')),
          };
          final snapshot = empty.copyWith(
            messages: [textMessage('msg_a', snapshotText)],
          );
          final repairs = <String>{};
          final result = replaySnapshot(snapshot, before, [
            delta('prt_msg_a', missing == 'partial' ? 'g' : 'ng'),
          ], onUnanchoredDelta: repairs.add);
          expect(result.messages.single.text, snapshotText);
          expect(result.messages.single.parts, hasLength(1));
          expect(result.messages.single.parts.single.partialFields, isEmpty);
          expect(repairs, {'msg_a'});
          expect(
            before.messages.firstOrNull?.parts.firstOrNull?.data.containsKey(
              'partialFields',
            ),
            isNot(true),
          );
        },
      );
    }
  }

  test('absolute part updates anchor subsequent deltas while missing snapshots retain partial text', () {
    final before = ChatState(sessionId: chatKey.sessionId);
    final partial = replaySnapshot(before, before, [delta('prt_msg_a', 'ng')]);
    expect(partial.messages.single.text, 'ng');
    expect(partial.messages.single.parts.single.partialFields, {'text'});
    final anchored = apply(
      partial,
      part('prt_msg_a', 'text', {'text': 'pong'}),
    );
    expect(anchored.messages.single.parts.single.partialFields, isEmpty);
    final repairs = <String>{};
    final result = replaySnapshot(
      ChatState(
        sessionId: chatKey.sessionId,
        messages: [textMessage('msg_a', 'pong!')],
      ),
      anchored,
      [delta('prt_msg_a', '!')],
      onUnanchoredDelta: repairs.add,
    );
    expect(result.messages.single.text, 'pong!');
    expect(repairs, isEmpty);
  });

  test('unknown JSON fields and new part types are tolerated, including sync envelopes', () {
    final message = ChatMessage.fromJson({
      'info': {
        'id': 'msg_a',
        'role': 'assistant',
        'modelID': 'model',
        'providerID': 'provider',
        'future': true,
        'tokens': {
          'input': 2,
          'output': 3,
          'cache': {'read': 5, 'write': 1},
          'future': 42,
        },
      },
      'parts': [
        {
          'id': 'prt_1',
          'type': 'new-part',
          'future': ['x'],
        },
      ],
    });
    expect(message.info.model!.id, 'provider/model');
    expect(message.info.totalTokens, 11);
    expect(message.parts.single.type, 'new-part');
    expect(
      ChatPart.fromJson({'type': 'text', 'text': 'hello', 'future': 42}).text,
      'hello',
    );
    expect(
      QuestionInfo.fromJson({'question': '?', 'multiple': true, 'future': true})
          .multiple,
      isTrue,
    );
    final event = OpencodeEvent.fromJson({
      'directory': '/project',
      'payload': {
        'type': 'sync',
        'syncEvent': {
          'type': 'message.updated.1',
          'data': {
            'sessionID': chatKey.sessionId,
            'info': {'id': 'msg_a', 'role': 'assistant'},
          },
        },
      },
    });
    expect(
      apply(
        ChatState(sessionId: chatKey.sessionId),
        event,
      ).messages.single.info.id,
      'msg_a',
    );
  });

  test('replay keeps a completed snapshot ahead of buffered running tool/message updates', () {
    final before = ChatState(sessionId: chatKey.sessionId);
    final snapshot = ChatState(
      sessionId: chatKey.sessionId,
      messages: [
        ChatMessage.fromJson({
          'info': {
            'id': 'msg_a',
            'sessionID': chatKey.sessionId,
            'role': 'assistant',
            'time': {'created': 1, 'completed': 10},
            'cost': .01,
          },
          'parts': [
            {
              'id': 'prt_tool',
              'messageID': 'msg_a',
              'sessionID': chatKey.sessionId,
              'type': 'tool',
              'tool': 'bash',
              'state': {'status': 'completed', 'output': 'passed'},
            },
          ],
        }),
      ],
    );
    final result = replaySnapshot(snapshot, before, [
      info('msg_a', 'assistant', 1),
      part('prt_tool', 'tool', {
        'tool': 'bash',
        'state': {'status': 'running'},
      }),
    ]);
    expect(result.messages.single.info.completedAt, isNotNull);
    expect(result.messages.single.info.cost, .01);
    expect(result.messages.single.parts.single.toolStatus, 'completed');
  });
}
