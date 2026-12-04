import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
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
      },
    },
    NotificationKind.idle => {'sessionID': 'lane'},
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
  DateTime? last,
  Set<NotificationKind> disabled = const {},
  String? text,
}) {
  final event = eventFor(kind);
  final before = kind == NotificationKind.created
      ? LaneState(projects: lanes().projects)
      : lanes(
          status: kind == NotificationKind.idle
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
      lastGentleNotificationAt: last,
      disabledKinds: disabled,
      lastAssistantText: text,
    ),
  );
}

void main() {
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
    expect(intent.title, '✅ Sửa API');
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
      expect(intent.title, '⚠️ Xin quyền: Chạy lệnh: npm test');
      expect(intent.actions.map((action) => action.title), [
        'Từ chối',
        'Lần này',
        'Luôn cho phép',
      ]);
      expect(intent.actions.map((action) => action.response.value), [
        'reject',
        'once',
        'always',
      ]);
      expect(
        intent.actions.every((action) => action.response.id == intent.id),
        isTrue,
      );
    },
  );

  test('question title/body/options and nested error message', () {
    final question = decide(NotificationKind.question)!;
    expect(question.title, '❓ Chọn màu');
    expect(question.body, 'Bạn chọn màu nào?');
    expect(question.actions.map((action) => action.title), ['Xanh', 'Đỏ']);
    expect(question.actions.last.response.value, 'Đỏ');
    final error = decide(NotificationKind.error)!;
    expect(error.title, '❌ Sửa API');
    expect(error.body, 'Hết hạn mức');
  });

  for (final kind in NotificationKind.values) {
    test(
      '${kind.name}: foreground banner except the exact open lane; settings disable',
      () {
        expect(decide(kind)!.delivery, NotificationDelivery.system);
        expect(
          decide(kind, foreground: true)!.delivery,
          NotificationDelivery.banner,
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
          isNotNull,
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
          isNotNull,
        );
        expect(decide(kind, open: target), isNotNull); // The screen is locked.
        expect(decide(kind, disabled: {kind}), isNull);
      },
    );

    test(
      '${kind.name}: only gentle notifications obey shared 10 second cooldown',
      () {
        final recent = now.subtract(const Duration(milliseconds: 9999));
        expect(
          decide(kind, last: recent) == null,
          kind == NotificationKind.created || kind == NotificationKind.idle,
        );
        expect(
          decide(kind, last: now.subtract(const Duration(seconds: 10))),
          isNotNull,
        );
      },
    );
  }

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
