import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
}
