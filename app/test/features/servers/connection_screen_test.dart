import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/ssh/host_key_policy.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/cli_selection.dart';
import 'package:remote_cli/features/servers/connection_screen.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/router.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';

import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';

void main() {
  late ProviderContainer container;
  late FakeConnectionManager manager;
  final server = testServer();

  setUp(() async {
    manager = FakeConnectionManager();
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        sseClientFactoryProvider.overrideWithValue((uri) => FakeSseClient(uri)),
      ],
    );
    addTearDown(container.dispose);
    await container
        .read(serverRepositoryProvider.notifier)
        .save(server, secret: testPasswordSecret);
    container.read(connectionManagerProvider);
  });

  Future<void> showScreen(WidgetTester tester) =>
      pumpTestApp(tester, container, location: '/servers/${server.id}');

  testWidgets('shows the restart substep while health recovery is running', (
    tester,
  ) async {
    manager.emit(
      server.id,
      const ServerConnection(
        status: ConnectionStatus.openingTunnel,
        restartStatus: OpencodeRestartStatus.running,
      ),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: ConnectionScreen(serverId: server.id)),
      ),
    );
    await tester.pump();
    expect(
      find.text('opencode không phản hồi — đang khởi động lại…'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('restart-opencode')), findsNothing);
  });

  testWidgets(
    'failed health recovery shows details and a working manual restart button',
    (tester) async {
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.failed,
          failedAt: ConnectionStatus.openingTunnel,
          restartStatus: OpencodeRestartStatus.failed,
          error: ConnectionFailure(
            ConnectionErrorCode.opencodeUnresponsive,
            'opencode trên server không phản hồi',
            step: ConnectionStep.health,
            detail: 'Thời gian chờ: 20s\nPID=42 command=opencode serve --port 4096\nstderr: [đã ẩn]',
          ),
        ),
      );
      await showScreen(tester);
      expect(find.text('opencode trên server không phản hồi'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsNWidgets(2));
      await tester.ensureVisible(
        find.byKey(const ValueKey('restart-opencode')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('restart-opencode')));
      expect(manager.restartCalls, [server.id]);
      expect(find.text('Chi tiết'), findsOneWidget);
    },
  );

  testWidgets('starts on entry; ready moves to filtered Chat automatically', (
    tester,
  ) async {
    await showScreen(tester);
    expect(manager.connectCalls, [server.id]);
    expect(find.text('Chưa kết nối server.'), findsOneWidget);
    await tester.tap(find.text('Thử lại'));
    expect(manager.connectCalls, hasLength(2));
    manager.emit(
      server.id,
      const ServerConnection(
        status: ConnectionStatus.ready,
        version: '1.19.6',
        localPort: 54321,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Chưa có session nào'), findsOneWidget);
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/chat',
    );
    expect(find.byKey(ValueKey('filter-${server.id}')), findsOneWidget);
    expect(find.text('Thử lại'), findsNothing);
  });

  testWidgets(
    'CLI selection phase renders all choices with opencode selected',
    (tester) async {
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.locatingOpencode,
          cliSetup: CliSetupPhase.choosing,
          backends: {
            AgentBackendId.opencode: AgentBackendState(
              availability: AgentAvailability.ready,
              binary: '/usr/local/bin/opencode',
              version: '1.19.6',
            ),
            AgentBackendId.claude: AgentBackendState(
              availability: AgentAvailability.missing,
            ),
            AgentBackendId.antigravity: AgentBackendState(
              availability: AgentAvailability.missing,
            ),
          },
        ),
      );

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: ConnectionScreen(
              serverId: server.id,
              autoLeaveOnReady: false,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('cli-selection')), findsOneWidget);
      expect(find.byKey(const ValueKey('select-cli-opencode')), findsOneWidget);
      expect(find.byKey(const ValueKey('select-cli-claude')), findsOneWidget);
      expect(find.byKey(const ValueKey('select-cli-codex')), findsOneWidget);
      expect(find.byKey(const ValueKey('cli-logo-codex')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('select-cli-antigravity')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<CheckboxListTile>(
              find.byKey(const ValueKey('select-cli-opencode')),
            )
            .value,
        isTrue,
      );
    },
  );

  test(
    'installed Claude label includes version without a future-control note',
    () {
      final label = cliStatusLabel(
        AgentBackendId.claude,
        const AgentBackendState(
          availability: AgentAvailability.installed,
          binary: '/home/test/.local/bin/claude',
          version: '2.1.0',
        ),
      );

      expect(label, contains('Đã cài'));
      expect(label, contains('2.1.0'));
      expect(label, isNot(contains('sắp hỗ trợ')));
    },
  );

  testWidgets('ready connection opens CLI selection from its summary', (
    tester,
  ) async {
    manager.sshConnections[server.id] = FakeSshConnection();
    manager.emit(
      server.id,
      const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.opencode},
        backends: {
          AgentBackendId.opencode: AgentBackendState(
            availability: AgentAvailability.ready,
            binary: '/usr/local/bin/opencode',
            version: '1.19.6',
          ),
          AgentBackendId.claude: AgentBackendState(
            availability: AgentAvailability.installed,
            binary: '/home/test/.local/bin/claude',
            version: '2.1.0',
          ),
          AgentBackendId.antigravity: AgentBackendState(
            availability: AgentAvailability.missing,
          ),
        },
      ),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: ConnectionScreen(serverId: server.id, autoLeaveOnReady: false),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Thêm/đổi CLI'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('manage-cli')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('cli-selection')), findsOneWidget);
    expect(find.text('CLI'), findsOneWidget);
    expect(find.text('Lưu và chuẩn bị CLI'), findsOneWidget);
    expect(find.byKey(const ValueKey('select-cli-opencode')), findsOneWidget);
    expect(find.byKey(const ValueKey('select-cli-claude')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('select-cli-antigravity')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const ValueKey('select-cli-opencode')),
          )
          .value,
      isTrue,
    );
  });

  for (final status in [
    ConnectionStatus.connecting,
    ConnectionStatus.verifyingHostKey,
    ConnectionStatus.locatingOpencode,
    ConnectionStatus.startingServer,
    ConnectionStatus.openingTunnel,
  ]) {
    testWidgets(
      'renders current step ${status.name} with completed preceding steps',
      (tester) async {
        manager.emit(server.id, ServerConnection(status: status));
        // Animated progress indicators intentionally never settle.
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(home: ConnectionScreen(serverId: server.id)),
          ),
        );
        await tester.pump();
        final step = find.byKey(ValueKey('step-${status.name}'));
        expect(
          find.descendant(
            of: step,
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );
        expect(
          find.byIcon(Icons.check_circle),
          findsNWidgets(status.index - 1),
        );
        expect(find.text('Thử lại'), findsNothing);
        expect(find.text('Ngắt kết nối'), findsOneWidget);
      },
    );
  }

  for (final failure in [
    const ConnectionFailure(
      ConnectionErrorCode.authenticationFailed,
      'Sai tên người dùng hoặc mật khẩu SSH.',
    ),
    const ConnectionFailure(
      ConnectionErrorCode.hostUnreachable,
      'Không tới được host SSH. Kiểm tra host, cổng và kết nối mạng.',
    ),
    const ConnectionFailure(
      ConnectionErrorCode.hostKeyChanged,
      'Host key đã thay đổi.',
      details:
          'Fingerprint cũ: $testFingerprint\nFingerprint mới: $otherFingerprint',
    ),
    const ConnectionFailure(
      ConnectionErrorCode.opencodeMissing,
      'Server chưa cài opencode.',
    ),
    const ConnectionFailure(
      ConnectionErrorCode.serverStartFailed,
      'Server opencode không khởi động được trong 15 giây.',
      details: 'log khởi động',
    ),
  ]) {
    testWidgets('renders Vietnamese error ${failure.code.name} with retry', (
      tester,
    ) async {
      manager.emit(
        server.id,
        ServerConnection(
          status: ConnectionStatus.failed,
          failedAt: ConnectionStatus.locatingOpencode,
          error: failure,
        ),
      );
      await showScreen(tester);
      expect(find.text(failure.message), findsOneWidget);
      if (failure.details != null) {
        await tester.tap(find.text('Chi tiết'));
        await tester.pumpAndSettle();
        expect(find.text(failure.details!), findsOneWidget);
        expect(find.text('Sao chép'), findsOneWidget);
      }
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      if (failure.code == ConnectionErrorCode.opencodeMissing ||
          failure.code == ConnectionErrorCode.serverStartFailed) {
        await tester.scrollUntilVisible(
          find.text('Thử lại'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
      }
      expect(find.text('Thử lại'), findsOneWidget);
      expect(manager.connectCalls, isEmpty);
    });
  }

  testWidgets(
    'missing opencode offers install and shows a collapsed stream log',
    (tester) async {
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.failed,
          failedAt: ConnectionStatus.locatingOpencode,
          error: ConnectionFailure(
            ConnectionErrorCode.opencodeMissing,
            'Server chưa cài opencode.',
          ),
          operationLog: 'Downloading installer\nInstalling opencode',
        ),
      );
      await showScreen(tester);
      expect(find.text('Server chưa cài opencode'), findsOneWidget);
      expect(find.text('Cài opencode'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('opencode-install-log')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Log cài đặt'), findsOneWidget);
      expect(find.text('Installing opencode'), findsNothing);
      await tester.ensureVisible(
        find.byKey(const ValueKey('opencode-install-log')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('opencode-install-log')));
      await tester.pumpAndSettle();
      expect(
        find.text('Downloading installer\nInstalling opencode'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'details copies the displayed diagnostic and retry starts a new attempt',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.failed,
          failedAt: ConnectionStatus.connecting,
          error: ConnectionFailure(
            ConnectionErrorCode.authenticationFailed,
            'Sai mật khẩu',
            step: ConnectionStep.ssh,
            detail: 'SSHAuthFailError: All authentication methods failed',
          ),
        ),
      );
      await showScreen(tester);
      await tester.tap(find.text('Chi tiết'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.ensureVisible(find.text('Sao chép'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Sao chép'));
      await tester.pump();
      expect(copied, 'SSHAuthFailError: All authentication methods failed');
      await tester.ensureVisible(find.text('Thử lại'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Thử lại'));
      expect(manager.connectCalls, [server.id]);
    },
  );

  for (final accepted in [true, false]) {
    testWidgets(
      'TOFU dialog displays host, key type and fingerprint; consent=$accepted',
      (tester) async {
        await pumpTestApp(tester, container, location: '/chat');
        manager.emit(
          server.id,
          const ServerConnection(
            status: ConnectionStatus.verifyingHostKey,
            hostKey: HostKeyInfo(
              host: 'test.example.com',
              port: 22,
              keyType: 'ssh-ed25519',
              fingerprint: testFingerprint,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Host: test.example.com:22'), findsOneWidget);
        expect(find.text('Loại key: ssh-ed25519'), findsOneWidget);
        expect(find.text(testFingerprint), findsOneWidget);
        await tester.tap(find.text(accepted ? 'Tin cậy & kết nối' : 'Huỷ'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(manager.answers, [accepted]);
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(AlertDialog), findsNothing);
      },
    );
  }

  testWidgets(
    'a failed or cancelled pending handshake dismisses the stale TOFU dialog',
    (tester) async {
      await showScreen(tester);
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.verifyingHostKey,
          hostKey: HostKeyInfo(
            host: 'test.example.com',
            port: 22,
            keyType: 'ssh-ed25519',
            fingerprint: testFingerprint,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsOneWidget);
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.failed,
          failedAt: ConnectionStatus.verifyingHostKey,
          error: ConnectionFailure(
            ConnectionErrorCode.connectionLost,
            'Mất kết nối SSH.',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Mất kết nối SSH.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'fast ready while host-key dialog closes still reaches filtered Chat',
    (tester) async {
      manager.readyAfterHostKey = true;
      manager.clients[server.id] = FakeChatClient();
      await showScreen(tester);
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.verifyingHostKey,
          hostKey: HostKeyInfo(
            host: 'test.example.com',
            port: 22,
            keyType: 'ssh-ed25519',
            fingerprint: testFingerprint,
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.tap(find.text('Tin cậy & kết nối'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(manager.answers, [true]);
      expect(
        container
            .read(routerProvider)
            .routeInformationProvider
            .value
            .uri
            .toString(),
        '/chat?serverId=${server.id}',
      );
      expect(
        find.byKey(ValueKey('session-row-${server.id}/ses_chat')),
        findsOneWidget,
      );
      expect(find.byType(ConnectionScreen), findsNothing);
      await manager.disconnect(server.id);
      await tester.pump();
    },
  );

  testWidgets(
    'returning to list retains ready connection and shows status dot',
    (tester) async {
      manager.emit(
        server.id,
        const ServerConnection(
          status: ConnectionStatus.ready,
          version: '1.19.6',
          localPort: 12345,
        ),
      );
      await pumpTestApp(tester, container);
      await tester.pumpAndSettle();
      expect(manager.disconnectCalls, isEmpty);
      final dot = tester.widget<Icon>(
        find.byKey(ValueKey('status-${server.id}')),
      );
      expect(dot.color, IosColors.statusGreen);
      await tester.tap(find.text(server.name));
      await tester.pumpAndSettle();
      expect(find.text('Chưa có session nào'), findsOneWidget);
      expect(manager.connectCalls, isEmpty);
    },
  );
}
