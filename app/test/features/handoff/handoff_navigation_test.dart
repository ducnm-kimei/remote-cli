import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/handoff/handoff_transcript.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/lanes_screen.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class UiHandoffController extends HandoffController {
  UiHandoffController(super.serverId);
  @override
  Map<String, LaneHandoffState> build() => {};
  @override
  Future<HandoffDecision> inspect(
    String id, {
    ChatModel? selectedModel,
  }) async => const HandoffDecision();
  void emit(LaneHandoffState value) => state = {chatLane.id: value};
}

void main() {
  testWidgets(
    'transfer blocks composer, follows successor route, shows collapsed handoff and return link',
    (tester) async {
      final controller = UiHandoffController('server');
      final client = FakeChatClient();
      final next = Lane(
        id: 'next',
        title: 'Task (tiếp 1)',
        directory: chatLane.directory,
        projectId: chatLane.projectId,
        updatedAt: DateTime.utc(2026),
      );
      final lanes = FakeLanesController(
        'server',
        LaneState(lanes: {chatLane.id: chatLane, next.id: next}),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(() => lanes),
          handoffControllerProvider('server').overrideWith(() => controller),
        ],
      );
      addTearDown(container.dispose);
      final router = GoRouter(
        initialLocation: '/servers/server/lanes/${chatLane.id}',
        routes: [
          GoRoute(
            path: '/servers/:server/lanes/:id',
            builder: (_, state) => LanesScreen(
              serverId: 'server',
              selectedSessionId: state.pathParameters['id'],
            ),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      controller.emit(const LaneHandoffState(transferring: true));
      await tester.pump();
      expect(find.text('Đang tóm tắt context…'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('chat-input')))
            .enabled,
        false,
      );
      final link = LaneLink(
        serverId: 'server',
        oldId: chatLane.id,
        newId: next.id,
        oldTitle: chatLane.title,
        newTitle: next.title,
        directory: chatLane.directory,
        messageId: 'handoff',
        summary: 'full summary',
        reason: 'budget',
      );
      client.history = [
        textMessage(
          'handoff',
          continuationPrompt(chatLane.id, link.summary),
          role: 'user',
        ),
      ];
      await container.read(handoffRepositoryProvider.notifier).link(link);
      controller.emit(LaneHandoffState(link: link));
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.path, endsWith('/next'));
      expect(find.text('← Tiếp nối từ ${chatLane.title}'), findsOneWidget);
      expect(find.text('📋 Ngữ cảnh từ lane trước'), findsOneWidget);
      expect(find.textContaining('### Bản bàn giao'), findsNothing);
      expect(
        find.textContaining('Đã tóm tắt và chuyển sang lane mới.'),
        findsOneWidget,
      );
      await tester.tap(find.text('← Tiếp nối từ ${chatLane.title}'));
      await tester.pumpAndSettle();
      expect(
        router.routeInformationProvider.value.uri.path,
        endsWith('/${chatLane.id}'),
      );
      expect(
        find.text('Lane này đã chuyển sang › ${next.title}'),
        findsOneWidget,
      );
    },
  );
}
