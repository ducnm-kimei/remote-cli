import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/chat/bg_attach_control.dart';

void main() {
  test('button is offered only for bg sessions without a terminal', () {
    bool offer({
      bool supported = true,
      String? liveKind = 'bg',
      bool terminalSynced = true,
      bool? injectable,
    }) => shouldOfferBgAttach(
      supported: supported,
      liveKind: liveKind,
      terminalSynced: terminalSynced,
      injectable: injectable,
    );

    expect(offer(), isTrue);
    expect(offer(injectable: true), isFalse);
    expect(offer(terminalSynced: false), isFalse);
    expect(offer(supported: false), isFalse);
    expect(offer(liveKind: 'headless'), isFalse);
    expect(offer(liveKind: null), isFalse);
  });

  testWidgets('confirming attaches once and updates the label', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BgAttachControl(
            attach: () async {
              calls++;
              return {'attached': true};
            },
          ),
        ),
      ),
    );
    expect(find.text('Gắn điều khiển'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('bg-attach-button')));
    await tester.pumpAndSettle();
    expect(find.text('Gắn điều khiển?'), findsOneWidget);

    await tester.tap(find.text('Gắn'));
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('Đã gắn'), findsOneWidget);
    expect(find.text('Gắn điều khiển'), findsNothing);
  });

  testWidgets('cancelling the confirmation never calls the endpoint', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BgAttachControl(
            attach: () async {
              calls++;
              return {'attached': true};
            },
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('bg-attach-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();
    expect(calls, 0);
    expect(find.text('Gắn điều khiển'), findsOneWidget);
  });

  testWidgets('an unconfirmed attachment leaves the action available', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BgAttachControl(
            background: false,
            attach: () async => {'attached': false},
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('bg-attach-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gắn'));
    await tester.pumpAndSettle();
    expect(find.text('Gắn điều khiển'), findsOneWidget);
    expect(find.text('Đã gắn'), findsNothing);
  });
}
