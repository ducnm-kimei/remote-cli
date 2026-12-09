import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/chat/bg_attach_control.dart';

void main() {
  test('button is offered only for bg sessions on a capable server', () {
    expect(shouldOfferBgAttach(supported: true, liveKind: 'bg'), isTrue);
    expect(shouldOfferBgAttach(supported: false, liveKind: 'bg'), isFalse);
    expect(shouldOfferBgAttach(supported: true, liveKind: 'headless'), isFalse);
    expect(shouldOfferBgAttach(supported: true, liveKind: null), isFalse);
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
    expect(find.text('Đã gắn điều khiển'), findsOneWidget);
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
}
