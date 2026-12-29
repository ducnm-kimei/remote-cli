import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_registry.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

final now = DateTime.utc(2026, 12, 4);
const target = NotificationPayload(serverId: 'server', sessionId: 'lane');
LaneState lanes({LaneStatus status = LaneStatus.idle}) => LaneState(
  projects: [OpencodeProject(id: 'p', worktree: '/repo/project')],
  lanes: {
    'lane': Lane(
      id: 'lane',
      title: 'Sửa API',
      directory: '/repo/project',
      projectId: 'p',
      updatedAt: now,
      status: status,
    ),
  },
);

OpencodeEvent eventFor(NotificationKind kind) => OpencodeEvent(
  type: switch (kind) {
    NotificationKind.created => 'session.created',
    NotificationKind.idle => 'session.idle',
    NotificationKind.permission => 'permission.asked',
    NotificationKind.question => 'question.asked',
    NotificationKind.error => 'session.error',
    NotificationKind.handoff => 'lane.handoff',
    NotificationKind.progress => 'todo.updated',
    NotificationKind.stale => 'session.stale',
  },
  receivedAt: now,
  directory: '/repo/project',
  properties: switch (kind) {
    NotificationKind.created => {
      'info': {
        'id': 'lane',
        'title': 'Sửa API',
        'directory': '/repo/project',
        'projectID': 'p',
        'time': {'created': now.millisecondsSinceEpoch},
      },
    },
    NotificationKind.idle => {'sessionID': 'lane'},
    NotificationKind.progress => {
      'sessionID': 'lane',
      'todos': [
        {'content': 'Viết test', 'status': 'in_progress', 'priority': 'medium'},
      ],
    },
    NotificationKind.stale => {
      'sessionID': 'lane',
      'thresholdMinutes': 60,
      'runID': 'run-1',
    },
    NotificationKind.handoff => {
      'sessionID': 'lane',
      'oldID': 'old',
      'title': 'Sửa API',
    },
    NotificationKind.permission => {
      'id': 'per_1',
      'sessionID': 'lane',
      'permission': 'bash',
      'metadata': {'command': 'npm test'},
    },
    NotificationKind.question => {
      'id': 'que_1',
      'sessionID': 'lane',
      'questions': [
        {
          'header': 'Chọn màu',
          'question': 'Bạn chọn màu nào?',
          'options': [
            {'label': 'Xanh'},
            {'label': 'Đỏ'},
          ],
        },
      ],
    },
    NotificationKind.error => {
      'sessionID': 'lane',
      'error': {
        'name': 'APIError',
        'data': {'message': 'Hết hạn mức'},
      },
    },
  },
);

NotificationIntent? decide(
  NotificationKind kind, {
  bool foreground = false,
  NotificationPayload? open,
  Set<NotificationKind> disabled = const {},
  String? text,
}) {
  final event = eventFor(kind);
  final before = kind == NotificationKind.created
      ? LaneState(projects: lanes().projects)
      : lanes(
          status:
              kind == NotificationKind.idle || kind == NotificationKind.progress
              ? LaneStatus.busy
              : LaneStatus.idle,
        );
  return const NotificationPolicy().evaluate(
    event: event,
    before: before,
    after: apply(before, event),
    context: NotificationContext(
      serverId: 'server',
      foreground: foreground,
      now: now,
      openLane: open,
      disabledKinds: disabled,
      lastAssistantText: text,
    ),
  );
}

void main() {
  test(
    'registry IDs suppress every kind even without a lane or temporary title',
    () {
      for (final kind in NotificationKind.values) {
        final event = eventFor(kind);
        final before = kind == NotificationKind.created
            ? LaneState()
            : lanes(status: LaneStatus.busy);
        expect(
          const NotificationPolicy().evaluate(
            event: event,
            before: before,
            after: apply(before, event),
            context: NotificationContext(
              serverId: 'server',
              foreground: false,
              now: now,
              ephemeralSessionIds: {'lane'},
            ),
          ),
          isNull,
          reason: kind.name,
        );
      }
    },
  );

  test('all known temporary prefixes suppress created, idle and requests without registry IDs', () {
    for (final prefix in temporarySessionTitlePrefixes) {
      for (final kind in NotificationKind.values) {
        final original = eventFor(kind);
        final event = kind == NotificationKind.created
            ? OpencodeEvent(
                type: original.type,
                properties: {
                  'info': {
                    ...jsonObject(original.properties['info']),
                    'title': '$prefix-123',
                  },
                },
              )
            : original;
        final before = kind == NotificationKind.created
            ? LaneState()
            : lanes(status: LaneStatus.busy).copyWith(
                lanes: {
                  'lane': lanes().lanes['lane']!.copyWith(
                    title: '$prefix-123',
                    status: LaneStatus.busy,
                  ),
                },
              );
        expect(
          const NotificationPolicy().evaluate(
            event: event,
            before: before,
            after: apply(before, event),
            context: NotificationContext(
              serverId: 'server',
              foreground: false,
              now: now,
            ),
          ),
          isNull,
          reason: '$prefix / ${kind.name}',
        );
      }
    }
  });

  test(
    'handoff targets suppress only created and retain normal lane intents',
    () {
      for (final kind in NotificationKind.values) {
        final event = eventFor(kind);
        final before = kind == NotificationKind.created
            ? LaneState()
            : lanes(status: LaneStatus.busy);
        final intent = const NotificationPolicy().evaluate(
          event: event,
          before: before,
          after: apply(before, event),
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
            handoffTargetIds: {'lane'},
          ),
        );
        expect(intent?.kind, kind == NotificationKind.created ? null : kind);
      }
    },
  );

  test(
    'noReply handoff marker on an idle source never emits another completion',
    () {
      var state = lanes();
      final events = [
        const OpencodeEvent(
          type: 'message.updated',
          properties: {
            'info': {
              'id': 'marker',
              'sessionID': 'lane',
              'role': 'user',
              'noReply': true,
            },
          },
        ),
        const OpencodeEvent(
          type: 'message.part.updated',
          properties: {
            'part': {
              'id': 'marker-part',
              'sessionID': 'lane',
              'messageID': 'marker',
              'type': 'text',
              'text': '➡️ Đã chuyển sang lane mới: Sửa API (tiếp 1) (next)',
            },
          },
        ),
        const OpencodeEvent(
          type: 'session.updated',
          properties: {
            'info': {'id': 'lane'},
          },
        ),
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'lane',
            'status': {'type': 'idle'},
          },
        ),
        const OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': 'lane'},
        ),
      ];
      for (final event in events) {
        final after = apply(state, event);
        expect(
          const NotificationPolicy().evaluate(
            event: event,
            before: state,
            after: after,
            context: NotificationContext(
              serverId: 'server',
              foreground: false,
              now: now,
            ),
          ),
          isNull,
          reason: event.type,
        );
        expect(after.lanes['lane']!.status, LaneStatus.idle);
        state = after;
      }
    },
  );

  test(
    'root session creates project/title notification; duplicate/child ignored',
    () {
      final intent = decide(NotificationKind.created)!;
      expect(intent.title, '🆕 project');
      expect(intent.body, 'Lane mới: Sửa API');
      expect(intent.target.encode(), target.encode());
      final event = eventFor(NotificationKind.created);
      final existing = lanes();
      expect(
        const NotificationPolicy().evaluate(
          event: event,
          before: existing,
          after: apply(existing, event),
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
          ),
        ),
        isNull,
      );
      final child = OpencodeEvent(
        type: 'session.created',
        properties: {
          'info': {'id': 'child', 'parentID': 'lane', 'title': 'Child'},
        },
      );
      expect(
        const NotificationPolicy().evaluate(
          event: child,
          before: existing,
          after: apply(existing, child),
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
          ),
        ),
        isNull,
      );
    },
  );

  test('busy to idle through either SSE event, preview limited by Unicode characters', () {
    final text = '  ${List.filled(150, '🙂').join()}  ';
    final intent = decide(NotificationKind.idle, text: text)!;
    expect(intent.title, '✅ Đã xong · Sửa API');
    expect(intent.body.runes.length, 140);
    expect(intent.body, List.filled(140, '🙂').join());
    for (final type in ['session.idle', 'session.status']) {
      final event = OpencodeEvent(
        type: type,
        properties: {
          'sessionID': 'lane',
          'status': {'type': 'idle'},
        },
      );
      for (final status in LaneStatus.values) {
        final before = lanes(status: status);
        final result = const NotificationPolicy().evaluate(
          event: event,
          before: before,
          after: apply(before, event),
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
          ),
        );
        expect(
          result?.kind,
          status == LaneStatus.busy ? NotificationKind.idle : null,
        );
      }
    }
  });

  test(
    'permission describes command and supplies all three exact reply values',
    () {
      final intent = decide(NotificationKind.permission)!;
      expect(intent.title, '⚠️ Xin quyền · Sửa API');
      expect(intent.body, 'Chạy lệnh: npm test');
      expect(intent.actions.map((action) => action.title), [
        'Cho phép lần này',
        'Luôn cho phép',
        'Từ chối',
      ]);
      expect(intent.actions.map((action) => action.response.value), [
        'once',
        'always',
        'reject',
      ]);
      expect(
        intent.actions.every((action) => action.response.id == intent.id),
        isTrue,
      );
    },
  );

  test('question title/body/options and nested error message', () {
    final question = decide(NotificationKind.question)!;
    expect(question.title, '❓ Agent hỏi · Sửa API');
    expect(question.body, 'Bạn chọn màu nào?');
    expect(question.actions.map((action) => action.title), ['Xanh', 'Đỏ']);
    expect(question.actions.last.response.value, 'Đỏ');
    final error = decide(NotificationKind.error)!;
    expect(error.title, '❌ Sửa API');
    expect(error.body, 'Hết hạn mức');
  });

  for (final kind in NotificationKind.values) {
    test(
      '${kind.name}: attention events banner outside the exact open lane',
      () {
        final banners = {
          NotificationKind.question,
          NotificationKind.permission,
          NotificationKind.error,
          NotificationKind.stale,
        }.contains(kind);
        expect(decide(kind)!.delivery, NotificationDelivery.system);
        expect(
          decide(kind, foreground: true)?.delivery,
          banners ? NotificationDelivery.banner : null,
        );
        expect(decide(kind, foreground: true, open: target), isNull);
        expect(
          decide(
            kind,
            foreground: true,
            open: const NotificationPayload(
              serverId: 'another',
              sessionId: 'lane',
            ),
          ),
          banners ? isNotNull : isNull,
        );
        expect(
          decide(
            kind,
            foreground: true,
            open: const NotificationPayload(
              serverId: 'server',
              sessionId: 'another',
            ),
          ),
          banners ? isNotNull : isNull,
        );
        expect(decide(kind, open: target), isNotNull); // The screen is locked.
        expect(decide(kind, disabled: {kind}), isNull);
      },
    );
  }

  test('completion preview uses the final paragraph, trims whitespace and Unicode safely', () {
    expect(
      assistantPreview(
        'Đang viết test.\n\nĐã sửa xong API.\n  Kiểm tra đều xanh.\n',
      ),
      'Đã sửa xong API. Kiểm tra đều xanh.',
    );
    expect(assistantPreview(''), '');
  });

  test(
    'finished todos never notify completion before the final idle event',
    () {
      final before = lanes(status: LaneStatus.busy);
      final event = OpencodeEvent(
        type: 'todo.updated',
        properties: {
          'sessionID': 'lane',
          'todos': [
            for (var i = 0; i < 5; i++)
              {'content': 'Bước $i', 'status': 'completed'},
          ],
        },
      );
      expect(
        const NotificationPolicy().evaluate(
          event: event,
          before: before,
          after: apply(before, event),
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
          ),
        ),
        isNull,
      );
    },
  );

  test('non-notifying and malformed events do not produce intents', () {
    for (final event in [
      const OpencodeEvent(
        type: 'message.part.delta',
        properties: {'sessionID': 'lane'},
      ),
      const OpencodeEvent(type: 'session.error'),
    ]) {
      final state = lanes();
      expect(
        const NotificationPolicy().evaluate(
          event: event,
          before: state,
          after: apply(state, event),
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
          ),
        ),
        isNull,
      );
    }
  });

  test('friendly permissions use command/path/patterns and tolerate new permissions', () {
    for (final entry in {
      'bash': 'Chạy lệnh',
      'edit': 'Sửa file',
      'external_directory': 'Truy cập thư mục ngoài project',
      'new-tool': 'new-tool',
    }.entries) {
      expect(
        friendlyPermission(
          PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: entry.key,
            patterns: ['/tmp/file'],
          ),
        ),
        '${entry.value}: /tmp/file',
      );
    }
    expect(
      friendlyPermission(
        PermissionRequest(
          id: 'p',
          sessionId: 's',
          permission: 'edit',
          metadata: {'filepath': '/repo/a.dart'},
        ),
      ),
      'Sửa file: /repo/a.dart',
    );
  });

  test('question actions only for one single choice question with at most three options', () {
    for (final count in [0, 1, 2]) {
      for (final multiple in [false, true]) {
        for (final options in [0, 1, 3, 4]) {
          final request = QuestionRequest(
            id: 'q',
            sessionId: 'lane',
            questions: List.generate(
              count,
              (_) => QuestionInfo(
                question: '?',
                multiple: multiple,
                options: List.generate(
                  options,
                  (i) => QuestionOption(label: 'Lựa chọn $i'),
                ),
              ),
            ),
          );
          final actions = questionActions(
            request,
            target: target,
            directory: '/repo',
          );
          expect(
            actions.length,
            count == 1 && !multiple && options <= 3 ? options : 0,
          );
        }
      }
    }
  });
}
