import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_widgets.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

void main() {
  for (final brightness in Brightness.values) {
    for (final size in [const Size(390, 844), const Size(1180, 820)]) {
      testWidgets(
        'chat progress, checklist and timeline in $brightness $size',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final client = FakeChatClient()
            ..history = [textMessage('u', 'Thêm tính năng', role: 'user')];
          final lanes = FakeLanesController(
            'server',
            LaneState(lanes: {chatLane.id: chatLane}),
          );
          final container = ProviderContainer(
            overrides: [
              secureStoreProvider.overrideWithValue(FakeSecureStore()),
              laneClientProvider('server').overrideWithValue(client),
              lanesControllerProvider('server').overrideWith(() => lanes),
            ],
          );
          addTearDown(container.dispose);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: IosTheme.material(brightness),
                home: ChatScreen(serverId: 'server', lane: chatLane),
              ),
            ),
          );
          await tester.pumpAndSettle();
          lanes.emitEvent(
            chatEvent('todo.updated', {
              'todos': [
                {'content': 'Viết model', 'status': 'in_progress'},
                {'content': 'Viết test', 'status': 'pending'},
                {'content': 'Đã bỏ', 'status': 'cancelled'},
                {'content': 'Chạy smoke', 'status': 'pending'},
              ],
            }),
          );
          lanes.emitEvent(
            chatEvent('todo.updated', {
              'todos': [
                {'content': 'Viết model', 'status': 'completed'},
                {'content': 'Viết test', 'status': 'in_progress'},
                {'content': 'Đã bỏ', 'status': 'cancelled'},
                {'content': 'Chạy smoke', 'status': 'pending'},
              ],
            }),
          );
          await tester.pumpAndSettle();
          expect(find.text('Bước 2/3 · Viết test'), findsOneWidget);
          expect(
            find.text('✓ Xong: Viết model · ▶ Bước 2/3: Viết test'),
            findsOneWidget,
          );
          expect(find.byType(ProgressSystemLine), findsNWidgets(2));
          expect(
            tester
                .widget<LinearProgressIndicator>(
                  find.descendant(
                    of: find.byType(ProgressCard),
                    matching: find.byType(LinearProgressIndicator),
                  ),
                )
                .value,
            closeTo(1 / 3, .001),
          );
          await tester.tap(
            find.byKey(const ValueKey('progress-checklist-toggle')),
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('progress-checklist')),
            findsOneWidget,
          );
          expect(find.text('✓'), findsOneWidget);
          expect(find.text('●'), findsOneWidget);
          expect(find.text('○'), findsOneWidget);
          expect(
            tester.widget<Text>(find.text('Đã bỏ')).style!.decoration,
            TextDecoration.lineThrough,
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
