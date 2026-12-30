import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/recovery_notice.dart';
import 'package:remote_cli/features/chat/chat_status_line.dart';

void main() {
  Widget line({bool busy = false, String? error, VoidCallback? onRetry}) =>
      MaterialApp(
        home: Scaffold(
          body: ChatStatusLine(
            busy: busy,
            error: error,
            onRetry: onRetry ?? () {},
          ),
        ),
      );

  testWidgets('shows only a spinner, then retry once loading takes too long', (
    tester,
  ) async {
    var retries = 0;
    await tester.pumpWidget(line(busy: true, onRetry: () => retries++));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(Text), findsNothing);
    await tester.pump(ChatStatusLine.patience);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('Thử lại'));
    await tester.pump();
    expect(retries, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpWidget(line());
    expect(find.byKey(const ValueKey('chat-status-line')), findsNothing);
  });

  testWidgets('an error that retrying cannot hide shares the row with retry', (
    tester,
  ) async {
    await tester.pumpWidget(line(error: 'HTTP 401'));
    expect(find.text('HTTP 401'), findsOneWidget);
    expect(find.text('Thử lại'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('retries by itself with backoff until it is no longer busy', (
    tester,
  ) async {
    var attempts = 0;
    Widget auto(bool busy) => MaterialApp(
      home: Scaffold(
        body: ChatStatusLine(
          busy: busy,
          onRetry: () {},
          onAutoRetry: () => attempts++,
        ),
      ),
    );
    await tester.pumpWidget(auto(true));
    await tester.pump(const Duration(seconds: 2));
    expect(attempts, 1);
    await tester.pump(const Duration(seconds: 5));
    expect(attempts, 2);
    await tester.pumpWidget(auto(false));
    await tester.pump(const Duration(minutes: 1));
    expect(attempts, 2);
  });

  test('keeps only the list errors the user has to read', () {
    expect(
      readableListError(
        'OpenCode: luồng sự kiện bị gián đoạn. Đang thử lại… '
        'rc-bridge: luồng sự kiện của CLI bị gián đoạn. Đang thử lại… '
        'opencode (opencode): không tải được danh sách. Hãy thử lại.',
      ),
      isNull,
    );
    expect(
      readableListError(
        'rc-bridge: Token không hợp lệ. '
        'opencode (opencode): không tải được danh sách. Hãy thử lại.',
      ),
      'rc-bridge: Token không hợp lệ.',
    );
  });

  testWidgets('names what is being retried', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatStatusLine(
            busy: true,
            busyLabel: 'OpenCode',
            onRetry: () {},
          ),
        ),
      ),
    );
    // A gap that heals quickly is not announced.
    expect(find.text('OpenCode · Đang nối lại…'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('OpenCode · Đang nối lại…'), findsOneWidget);
    await tester.pump(ChatStatusLine.patience);
    expect(find.text('OpenCode · Chưa kết nối được'), findsOneWidget);
  });

  test('tells which backend a retried list error belongs to', () {
    expect(
      retriedListSources('OpenCode: luồng sự kiện bị gián đoạn. Đang thử lại…'),
      {ListRetrySource.opencode: false},
    );
    expect(
      retriedListSources(
        'rc-bridge: luồng sự kiện của CLI bị gián đoạn. Đang thử lại… '
        'rc-bridge (Claude Code): không tải được danh sách. Hãy thử lại.',
      ),
      {ListRetrySource.bridge: true},
    );
    expect(
      retriedListSources(
        'Không tải được danh sách lane. Kéo xuống để thử lại.',
      ),
      {ListRetrySource.list: true},
    );
  });
}
