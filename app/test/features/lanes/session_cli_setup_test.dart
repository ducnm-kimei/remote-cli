import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/agents/cli_logo.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/global_lanes_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_cli_picker.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../core/agents/cli_login_test.dart' show LoginSsh;
import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/sheet_test_support.dart';

const _opencode = AgentBackendState(availability: AgentAvailability.ready);
const _initial = ServerConnection(
  status: ConnectionStatus.ready,
  backends: {AgentBackendId.opencode: _opencode},
);

class _SetupManager extends FakeConnectionManager {
  _SetupManager(super.initial);
  final selections = <Set<AgentBackendId>>[];
  Completer<void>? installGate;
  bool failInstall = false;
  bool chooseOnConnect = false;
  Completer<void>? _choice;

  @override
  Future<void> connect(String serverId) async {
    connectCalls.add(serverId);
    if (chooseOnConnect) {
      _choice = Completer<void>();
      emit(
        serverId,
        const ServerConnection(
          status: ConnectionStatus.locatingOpencode,
          cliSetup: CliSetupPhase.choosing,
        ),
      );
      await _choice!.future;
    }
    emit(serverId, _initial);
  }

  @override
  Future<void> selectBackends(
    String serverId,
    Set<AgentBackendId> selected,
  ) async {
    selections.add({...selected});
    final repository = ref.read(serverRepositoryProvider.notifier);
    final profile = (await repository.get(serverId))!;
    await repository.save(profile.withBackends(selected));
    if (_choice case final choice? when !choice.isCompleted) {
      choice.complete();
      return;
    }
    emit(
      serverId,
      ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: selected,
        cliSetup: CliSetupPhase.preparing,
        operationBusy: true,
        operationLog: 'Đang tải bộ cài\nĐang cài Claude Code',
        backends: {
          AgentBackendId.opencode: _opencode,
          AgentBackendId.claude: const AgentBackendState(
            availability: AgentAvailability.installing,
          ),
        },
      ),
    );
    await installGate?.future;
    emit(
      serverId,
      ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: selected,
        cliSetup: CliSetupPhase.complete,
        backends: {
          AgentBackendId.opencode: _opencode,
          AgentBackendId.claude: AgentBackendState(
            availability: failInstall
                ? AgentAvailability.failed
                : AgentAvailability.installed,
            binary: failInstall ? null : '/remote/claude',
            error: failInstall ? 'Cài Claude Code thất bại.' : null,
          ),
        },
      ),
    );
  }
}

Finder get _scrollable => find
    .descendant(
      of: find.byKey(const ValueKey('new-session-scroll')),
      matching: find.byType(Scrollable),
    )
    .first;
Finder _cli(AgentBackendId id) =>
    find.byKey(ValueKey('session-cli-${id.name}'));
Finder get _create => find.byKey(const ValueKey('create-session'));

Future<void> _show(
  WidgetTester tester,
  _SetupManager manager,
  LoginSsh ssh, {
  bool offline = false,
}) async {
  usePhoneViewport(tester);
  final client = FakeChatClient()
    ..options = ChatOptions(
      models: sixtyModels,
      defaultModel: sixtyModels.first,
    );
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(FakeSecureStore()),
      connectionManagerProvider.overrideWith(() => manager),
      laneClientProvider('server').overrideWithValue(client),
      bridgeBackendsProvider('server').overrideWith((ref) async => null),
      claudeAccountInfoProvider('server').overrideWith((ref) async {
        final login = ref.watch(
          cliAuthProvider('server'),
        )[AgentBackendId.claude];
        return [
          if (login?.phase == CliLoginPhase.loggedIn)
            BridgeAccount.fromJson({
              'id': 'setup-account',
              'label': 'Claude setup',
              'configDir': '/fixture/claude',
              'loggedIn': true,
            }),
        ];
      }),
      controllableBackendsProvider('server').overrideWith((ref) {
        final connection = ref.watch(connectionManagerProvider)['server'];
        return {
          ...?connection?.readyBackends,
          if (connection?.backends[AgentBackendId.claude]?.installed == true)
            AgentBackendId.claude,
        };
      }),
      cliLoginServiceProvider.overrideWithValue(
        (connection) =>
            CliLoginService(connection, loadScript: () async => '# fixture'),
      ),
      lanesControllerProvider('server').overrideWith(
        () => FakeLanesController(
          'server',
          LaneState(
            projects: [
              OpencodeProject(id: 'project', worktree: '/workspace/project'),
            ],
          ),
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  manager.clients['server'] = client;
  manager.sshConnections['server'] = ssh;
  final repository = container.read(serverRepositoryProvider.notifier);
  await repository.save(
    testServer(id: 'server', name: 'Mac mini'),
    secret: testPasswordSecret,
  );
  if (offline) {
    await repository.save(
      testServer(id: 'online', name: 'Server đã kết nối'),
      secret: testPasswordSecret,
    );
  }
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const SheetTestApp(
        home: GlobalLanesScreen(initialServerId: 'server'),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(
    tester
        .widget<CupertinoButton>(find.byKey(const ValueKey('new-session')))
        .onPressed,
    isNotNull,
  );
  await tester.tap(find.byKey(const ValueKey('new-session')));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(loadSheetTestFonts);

  testWidgets(
    'add, install and log in to Claude in the sheet, preserving draft and model',
    (tester) async {
      final manager = _SetupManager({'server': _initial});
      final ssh = LoginSsh();
      await _show(tester, manager, ssh);
      final picker = find.byType(SessionCliPicker);
      expect(
        find.descendant(of: picker, matching: find.byType(CliLogo)),
        findsNWidgets(4),
      );
      expect(
        tester.widget<CupertinoButton>(_cli(AgentBackendId.codex)).onPressed,
        isNotNull,
      );
      expect(
        find.descendant(
          of: _cli(AgentBackendId.claude),
          matching: find.text('Thêm'),
        ),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.text('Model'),
        250,
        scrollable: _scrollable,
      );
      await tester.tap(find.text('Model'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('picker-search')),
        'MODEL 59',
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(ValueKey('picker-option-${sixtyModels.last.id}')),
      );
      await tester.pumpAndSettle();
      final message = find.byKey(const ValueKey('first-session-message'));
      await tester.ensureVisible(message);
      await tester.enterText(message, 'Giữ nguyên nội dung đang soạn.');
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        _cli(AgentBackendId.claude),
        -300,
        scrollable: _scrollable,
      );
      manager.installGate = Completer<void>();
      await tester.tap(_cli(AgentBackendId.claude));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(manager.selections.single, {
        AgentBackendId.opencode,
        AgentBackendId.claude,
      });
      expect(find.text('Đang cài…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('session-cli-install-log')),
        findsOneWidget,
      );
      expect(tester.widget<CupertinoButton>(_create).onPressed, isNull);
      manager.installGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('cli-login-claude')), findsOneWidget);
      expect(find.byKey(const ValueKey('cli-login-antigravity')), findsNothing);
      expect(tester.widget<CupertinoButton>(_create).onPressed, isNull);
      final account = find.byKey(const ValueKey('login-account-claude'));
      await tester.scrollUntilVisible(account, 150, scrollable: _scrollable);
      await tester.tap(account);
      await tester.pump();
      await tester.pump();
      ssh.loggedIn = true;
      ssh.ptys.single.emit('Login successful\n');
      await tester.pumpAndSettle();
      expect(tester.widget<CupertinoButton>(_create).onPressed, isNotNull);
      expect(find.byKey(const ValueKey('new-session-capture')), findsOneWidget);
      await tester.scrollUntilVisible(message, 200, scrollable: _scrollable);
      expect(
        tester.widget<CupertinoTextField>(message).controller!.text,
        'Giữ nguyên nội dung đang soạn.',
      );
      expect(find.text('Model 59'), findsOneWidget);
      await tester.scrollUntilVisible(
        _cli(AgentBackendId.claude),
        -250,
        scrollable: _scrollable,
      );
      expect(
        find.descendant(
          of: _cli(AgentBackendId.claude),
          matching: find.byIcon(Icons.check),
        ),
        findsOneWidget,
      );
      expect(manager.disconnectCalls, isEmpty);
      expect(manager.restartCalls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SSH ready without a backend still opens the sheet; install error retries',
    (tester) async {
      final manager = _SetupManager({
        'server': const ServerConnection(
          status: ConnectionStatus.ready,
          enabledBackends: {},
          backends: {},
        ),
      })..failInstall = true;
      await _show(tester, manager, LoginSsh());
      expect(tester.widget<CupertinoButton>(_create).onPressed, isNull);
      await tester.tap(_cli(AgentBackendId.claude));
      await tester.pumpAndSettle();
      expect(find.text('Cài Claude Code thất bại.'), findsOneWidget);
      expect(
        find.descendant(
          of: _cli(AgentBackendId.claude),
          matching: find.text('Thử lại'),
        ),
        findsOneWidget,
      );
      manager.failInstall = false;
      await tester.tap(_cli(AgentBackendId.claude));
      await tester.pumpAndSettle();
      expect(manager.selections, hasLength(2));
      expect(find.byKey(const ValueKey('cli-login-claude')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'SSH remains usable when the legacy opencode bootstrap reports a missing binary',
    (tester) async {
      final manager = _SetupManager({
        'server': const ServerConnection(
          status: ConnectionStatus.failed,
          error: ConnectionFailure(
            ConnectionErrorCode.opencodeMissing,
            'Chưa cài opencode.',
          ),
        ),
      });
      await _show(tester, manager, LoginSsh());
      await tester.tap(_cli(AgentBackendId.claude));
      await tester.pumpAndSettle();
      expect(manager.connectCalls, isEmpty);
      expect(manager.selections.single, {
        AgentBackendId.opencode,
        AgentBackendId.claude,
      });
      expect(find.byKey(const ValueKey('cli-login-claude')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'offline server requests connection and completes first-time CLI choice in place',
    (tester) async {
      final manager = _SetupManager({
        'server': const ServerConnection(),
        'online': const ServerConnection(status: ConnectionStatus.ready),
      })..chooseOnConnect = true;
      await _show(tester, manager, LoginSsh(), offline: true);
      expect(find.text('Cần kết nối server'), findsNWidgets(4));
      expect(tester.widget<CupertinoButton>(_create).onPressed, isNull);
      await tester.tap(_cli(AgentBackendId.claude));
      await tester.pumpAndSettle();
      expect(manager.connectCalls, ['server']);
      expect(manager.selections.first, contains(AgentBackendId.claude));
      expect(find.byKey(const ValueKey('cli-login-claude')), findsOneWidget);
      expect(find.byKey(const ValueKey('new-session-capture')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
