import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/bridge_keychain_warning.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/cli_login_steps.dart';

import '../../core/agents/cli_login_test.dart'
    show LoginSsh, generatedCredential;
import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

void main() {
  for (final backend in [AgentBackendId.claude, AgentBackendId.antigravity]) {
    testWidgets(
      '${backend.name} auth banner opens its login flow and retries retained text',
      (tester) async {
        tester.view.physicalSize = const Size(430, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final lane = Lane(
          id: '${backend.name}:session',
          backend: backend,
          title: 'Auth',
          directory: '/project',
          projectId: 'p',
          updatedAt: DateTime.utc(2026),
        );
        final key = (serverId: 'server', sessionId: lane.id);
        final ssh = LoginSsh()..loggedIn = null;
        final manager = FakeConnectionManager({
          'server': ServerConnection(
            status: ConnectionStatus.ready,
            enabledBackends: {
              AgentBackendId.claude,
              AgentBackendId.antigravity,
            },
            backends: {
              for (final id in [
                AgentBackendId.claude,
                AgentBackendId.antigravity,
              ])
                id: AgentBackendState(
                  availability: AgentAvailability.ready,
                  binary: '/remote/${id.name}',
                ),
            },
          ),
        })..sshConnections['server'] = ssh;
        final client = FakeChatClient()..failPrompt = true;
        final lanes = FakeLanesController(
          'server',
          LaneState(lanes: {lane.id: lane}),
        );
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            bridgeKeychainProvider('server').overrideWithValue(null),
            connectionManagerProvider.overrideWith(() => manager),
            cliLoginServiceProvider.overrideWithValue(
              (connection) => CliLoginService(
                connection,
                loadScript: () async => '# fixture',
              ),
            ),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(() => lanes),
          ],
        );
        addTearDown(container.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              home: ChatScreen(serverId: 'server', lane: lane),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final controller = container.read(chatControllerProvider(key).notifier);
        final sending = controller.send('Nội dung cần giữ');
        await tester.pumpAndSettle();
        expect(await sending, isFalse);
        lanes.emitEvent(
          OpencodeEvent(
            type: 'session.error',
            properties: {
              'sessionID': lane.id,
              'error': {
                'code': 'auth_required',
                'message': '${backend.label} trên server chưa đăng nhập',
              },
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('${backend.label} trên server chưa đăng nhập'),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('chat-auth-action')));
        await tester.pumpAndSettle();
        final card = tester.widget<CliLoginCard>(find.byType(CliLoginCard));
        expect(card.flow.id, backend);
        await tester.tap(find.text('Dùng API key'));
        await tester.pumpAndSettle();
        final input = find.byKey(ValueKey('login-key-${backend.name}'));
        await tester.ensureVisible(input);
        await tester.enterText(input, generatedCredential());
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(card.flow.state.phase, CliLoginPhase.loggedIn);
        await tester.tap(find.text('Quay lại chat'));
        await tester.pumpAndSettle();
        final pending = container
            .read(outboxControllerProvider('server'))
            .items
            .single;
        client.failPrompt = false;
        await tester.tap(find.byKey(const ValueKey('chat-auth-action')));
        await tester.pumpAndSettle();
        expect(client.prompts, hasLength(2));
        expect(client.prompts.map((row) => row['messageID']).toSet(), {
          pending.messageId,
        });
        expect(client.prompts.last['text'], 'Nội dung cần giữ');
        lanes.emitEvent(
          OpencodeEvent(
            type: 'message.updated',
            properties: {
              'sessionID': lane.id,
              'info': {
                'id': pending.messageId,
                'sessionID': lane.id,
                'role': 'user',
              },
            },
          ),
        );
        lanes.emitEvent(
          OpencodeEvent(
            type: 'session.status',
            properties: {
              'sessionID': lane.id,
              'status': {'type': 'busy'},
            },
          ),
        );
        await tester.pump();
        expect(find.byKey(const ValueKey('chat-auth-required')), findsNothing);
        expect(
          container.read(outboxControllerProvider('server')).items,
          isEmpty,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
