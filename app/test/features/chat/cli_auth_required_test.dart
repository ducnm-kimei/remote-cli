import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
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

class _AuthWire extends RcBridgeClient {
  _AuthWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');

  @override
  Stream<BridgeEvent> get events => const Stream.empty();
}

// A CLI lane needs a backend-scoped client. A bare FakeChatClient is an
// OpenCode client and sessionClient deliberately rejects it for these IDs.
class _AuthClient extends BridgeSessionClient {
  _AuthClient(AgentBackendId backend, this.fake)
    : super(
        _AuthWire(),
        backend,
        BridgeBackendInfo.fromJson({
          'id': backend.name,
          'installed': true,
          'capabilities': {'history': true, 'prompt': true},
        }),
      );

  final FakeChatClient fake;

  @override
  Future<BridgeSession> refreshSession(String id) async =>
      BridgeSession.fromJson({
        'id': local(id),
        'backend': backend.name,
        'directory': '/project',
        'status': 'idle',
      });

  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async => MessagePage(messages: const [], limit: null);

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {};

  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => [];

  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => [];

  @override
  Future<ChatOptions> chatOptions({required String directory}) =>
      fake.chatOptions(directory: directory);

  @override
  Future<void> promptWithAttachments(
    String sessionId, {
    required String directory,
    required String text,
    List<ChatImageAttachment> attachments = const [],
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) => fake.promptWithAttachments(
    sessionId,
    directory: directory,
    text: text,
    attachments: attachments,
    messageId: messageId,
    model: model,
    agent: agent,
    system: system,
    tools: tools,
    noReply: noReply,
  );
}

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
        final backendClient = _AuthClient(backend, client);
        addTearDown(backendClient.bridge.close);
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
            laneClientProvider('server').overrideWithValue(backendClient),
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
        expect(container.read(chatControllerProvider(key)).connected, isTrue);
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
        // Login clears the stale auth banner (#21); the retained failed
        // message still exposes its explicit retry action.
        expect(find.byKey(const ValueKey('chat-auth-required')), findsNothing);
        expect(pending.status, OutboxStatus.failed);
        client.failPrompt = false;
        expect(container.read(chatControllerProvider(key)).connected, isTrue);
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, 'Gửi lại'))
              .onPressed,
          isNotNull,
        );
        await tester.tap(find.text('Gửi lại'));
        await tester.pumpAndSettle();
        expect(
          container
              .read(outboxControllerProvider('server'))
              .items
              .single
              .status,
          OutboxStatus.accepted,
        );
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
