import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/agent_timeline.dart';
import 'package:remote_cli/features/chat/message_view.dart';

ChatPart failedTool(
  String id, {
  String output = '',
  Object? error,
  Map<String, dynamic> metadata = const {},
}) => ChatPart({
  'id': id,
  'type': 'tool',
  'tool': 'Bash',
  'state': {
    'status': 'error',
    'input': {'command': 'pwd'},
    'output': output,
    'error': ?error,
    'metadata': metadata,
  },
});

void main() {
  for (final sample in [
    (text: 'Người dùng từ chối quyền.', kind: ToolFailureKind.permissionDenied),
    (
      text: 'User denied permission to use Bash',
      kind: ToolFailureKind.permissionDenied,
    ),
    (
      text: 'The user rejected permission to use this specific tool call.',
      kind: ToolFailureKind.permissionDenied,
    ),
    (
      text: "The user doesn't want to proceed with this tool use.",
      kind: ToolFailureKind.permissionDenied,
    ),
    (
      text: 'Permission to use Bash has been denied.',
      kind: ToolFailureKind.permissionDenied,
    ),
    (
      text: 'Hết thời gian chờ duyệt quyền (30 phút).',
      kind: ToolFailureKind.permissionExpired,
    ),
    (
      text: 'Yêu cầu quyền đã kết thúc.',
      kind: ToolFailureKind.permissionExpired,
    ),
    (
      text: 'Permission request expired (HTTP 404)',
      kind: ToolFailureKind.permissionExpired,
    ),
    (
      text: 'Mất kết nối — không thể duyệt. Đang kết nối lại…',
      kind: ToolFailureKind.permissionDisconnected,
    ),
    (text: 'Bridge đang đóng.', kind: ToolFailureKind.permissionDisconnected),
    (
      text: 'Permission request failed: connection lost',
      kind: ToolFailureKind.permissionDisconnected,
    ),
    (text: 'Exit code 1\nTests failed', kind: ToolFailureKind.error),
    (
      text: 'Command exited with code 2\nPermission denied',
      kind: ToolFailureKind.error,
    ),
    (text: 'bash: ./script.sh: Permission denied', kind: ToolFailureKind.error),
    (text: 'curl: HTTP 404 Not Found', kind: ToolFailureKind.error),
    (text: 'Connection lost to database', kind: ToolFailureKind.error),
  ]) {
    test('classifies ${sample.text}', () {
      expect(
        toolFailureKind(failedTool('output', output: sample.text)),
        sample.kind,
      );
      expect(
        toolFailureKind(failedTool('error', error: sample.text)),
        sample.kind,
      );
    });
  }

  test(
    'structured permission failures differ from actual nonzero command exits',
    () {
      expect(
        toolFailureKind(
          failedTool('denied', error: {'code': 'permission_denied'}),
        ),
        ToolFailureKind.permissionDenied,
      );
      expect(
        toolFailureKind(
          failedTool(
            'expired',
            error: {'code': 'permission_not_found', 'status': 404},
          ),
        ),
        ToolFailureKind.permissionExpired,
      );
      expect(
        toolFailureKind(
          failedTool('offline', metadata: {'code': 'permission_disconnected'}),
        ),
        ToolFailureKind.permissionDisconnected,
      );
      for (final key in ['exit', 'exitCode', 'exit_code']) {
        expect(
          toolFailureKind(
            failedTool(
              'command',
              error: 'Người dùng từ chối quyền.',
              metadata: {key: 1},
            ),
          ),
          ToolFailureKind.error,
        );
      }
      expect(
        toolFailureKind(
          failedTool(
            'command',
            output: 'Exit code 1\nUser denied permission to use Bash',
          ),
        ),
        ToolFailureKind.error,
      );
    },
  );

  test(
    'summary counts each failure once and replaces classifications on updates',
    () {
      final denied = failedTool('denied', output: 'Người dùng từ chối quyền.');
      final expired = failedTool(
        'expired',
        output: 'Hết thời gian chờ duyệt quyền (30 phút).',
      );
      final offline = failedTool('offline', output: 'Bridge đang đóng.');
      final command = failedTool('command', output: 'Exit code 1');
      final summary = ActivitySummary([denied, expired, offline, command]);
      expect(summary.errors, 1);
      expect(
        summary.failureLabel,
        '1 lỗi · 1 bị từ chối · 1 hết hạn quyền · 1 mất kết nối khi duyệt',
      );
      final replaced = summary.change(denied, expired);
      expect(
        replaced.failureLabel,
        '1 lỗi · 2 hết hạn quyền · 1 mất kết nối khi duyệt',
      );
      final completed = ChatPart({
        ...expired.data,
        'state': {'status': 'completed'},
      });
      final repaired = replaced.change(expired, completed);
      expect(
        repaired.failureLabel,
        '1 lỗi · 1 hết hạn quyền · 1 mất kết nối khi duyệt',
      );
    },
  );

  testWidgets(
    'collapsed groups and individual tools distinguish permission outcomes from errors',
    (tester) async {
      var block = ActivityBlock('turn', (
        messageId: 'a',
        partId: 'denied',
      ), failedTool('denied', output: 'Người dùng từ chối quyền.'));
      block = block.append(
        failedTool(
          'expired',
          output: 'Hết thời gian chờ duyệt quyền (30 phút).',
        ),
      );
      block = block.append(failedTool('offline', output: 'Bridge đang đóng.'));
      block = block.append(failedTool('command', output: 'Exit code 1'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: ActivityBlockView(block: block)),
          ),
        ),
      );
      expect(
        find.text(
          ' · 1 lỗi · 1 bị từ chối · 1 hết hạn quyền · 1 mất kết nối khi duyệt',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text(block.summary.label));
      await tester.pumpAndSettle();
      for (final kind in ToolFailureKind.values) {
        expect(find.text(kind.label), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    },
  );
}
