import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/servers/claude_account_card.dart';
import 'package:remote_cli/features/servers/cli_login_steps.dart';

import '../../core/agents/cli_login_test.dart' show LoginSsh;
import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';

Map<String, dynamic> account(
  String id, {
  bool? loggedIn = true,
  String source = 'app',
}) => {
  'id': id,
  'label': id == 'default' ? 'Cá nhân' : id,
  'configDir': '/remote/.claude${id == 'default' ? '' : '-$id'}',
  'loggedIn': loggedIn,
  'createdBy': source,
  'sessionCount': 3,
  if (loggedIn == true) ...{'email': '$id@example.test', 'plan': 'max'},
};

class MemoryAccounts extends RcBridgeClient {
  MemoryAccounts(this.rows)
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final List<Map<String, dynamic>> rows;
  final calls = <String>[];
  bool fail = false;
  Completer<void>? gate;

  @override
  Future<List<BridgeAccount>> accounts({
    bool includeHidden = false,
    bool refresh = false,
  }) async {
    calls.add('list:$includeHidden:$refresh');
    await gate?.future;
    if (fail) {
      throw const RcBridgeException('unavailable', 'Bridge mất kết nối');
    }
    return rows.map(BridgeAccount.fromJson).toList();
  }

  @override
  Future<BridgeAccount> addAccount(String label) async {
    calls.add('add:$label');
    final row = account(label, loggedIn: false);
    rows.add(row);
    return BridgeAccount.fromJson(row);
  }

  AccountActionResult result = const AccountActionResult();

  @override
  Future<AccountActionResult> hideAccount(
    String id, {
    bool force = false,
  }) async {
    calls.add('hide:$id${force ? ':force' : ''}');
    rows.firstWhere((row) => row['id'] == id)['hidden'] = true;
    return result;
  }

  @override
  Future<AccountActionResult> removeAccount(
    String id, {
    bool force = false,
  }) async {
    calls.add('remove:$id${force ? ':force' : ''}');
    rows.removeWhere((row) => row['id'] == id);
    return result;
  }

  @override
  Future<AccountActionResult> closeAccountSessions(String id) async {
    calls.add('close:$id');
    rows.firstWhere((row) => row['id'] == id)['busy'] = false;
    return result;
  }

  @override
  Future<void> restoreAccount(String id) async {
    calls.add('restore:$id');
    rows.firstWhere((row) => row['id'] == id)['hidden'] = false;
  }

  @override
  Future<AccountActionResult> logoutAccount(
    String id, {
    bool force = false,
  }) async {
    calls.add('logout:$id${force ? ':force' : ''}');
    rows.firstWhere((row) => row['id'] == id).addAll({
      'loggedIn': false,
      'email': null,
      'plan': null,
    });
    return result;
  }
}

void main() {
  Future<ProviderContainer> mount(
    WidgetTester tester,
    MemoryAccounts api, {
    LoginSsh? ssh,
  }) async {
    final loginSsh = ssh ?? LoginSsh();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(
        status: ConnectionStatus.ready,
        enabledBackends: {AgentBackendId.claude},
        backends: {
          AgentBackendId.claude: AgentBackendState(
            availability: AgentAvailability.installed,
            binary: '/remote/claude',
          ),
        },
      ),
    })..sshConnections['server'] = loginSsh;
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        cliLoginServiceProvider.overrideWithValue(
          (connection) =>
              CliLoginService(connection, loadScript: () async => '# fixture'),
        ),
        claudeAccountApiProvider('server').overrideWith((ref) async => api),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ClaudeAccountsLogin(serverId: 'server'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return container;
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.pump();
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  for (final brightness in Brightness.values) {
    testWidgets(
      'cards show status, plan, source, details and semantics in $brightness',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final rows = [
          account('default', source: 'auto'),
          account('Alias', loggedIn: false, source: 'alias'),
          account('Unknown', loggedIn: null),
          {
            ...account('Limited'),
            'limit': {
              'blocked': true,
              'until': DateTime(2026, 12, 7, 14, 30).toUtc().toIso8601String(),
              'scope': 'account',
              'warning': true,
            },
          },
          {
            ...account('Warning'),
            'limit': {
              'blocked': false,
              'until': null,
              'scope': 'account',
              'warning': true,
            },
          },
        ];
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    for (final row in rows)
                      ClaudeAccountCard(
                        account: BridgeAccount.fromJson(row),
                        lastVisible: false,
                        onLogin: () {},
                        onLogout: () {},
                        onHide: () {},
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
        expect(find.text('Max'), findsNWidgets(3));
        expect(find.text('mặc định · 3 session'), findsOneWidget);
        expect(find.text('alias · 3 session'), findsOneWidget);
        expect(find.text('tạo bởi app · 3 session'), findsNWidgets(3));
        for (final label in [
          'Cá nhân: Đã đăng nhập',
          'Alias: Cần đăng nhập',
          'Unknown: Không xác định',
          'Limited: Hết limit đến 14:30',
          'Warning: Sắp hết limit',
        ]) {
          await tester.ensureVisible(find.bySemanticsLabel(label));
          expect(find.bySemanticsLabel(label), findsOneWidget);
        }
        expect(
          tester.widget<Text>(find.text('Sắp hết limit')).style?.color,
          Colors.orange.shade800,
        );
        expect(
          tester.widget<Text>(find.text('Hết limit đến 14:30')).style?.color,
          ThemeData(brightness: brightness).colorScheme.error,
        );
        expect(find.text('/remote/.claude'), findsNothing);
        await tap(
          tester,
          find.byKey(const ValueKey('account-details-default')),
        );
        expect(find.text('/remote/.claude'), findsOneWidget);
        await tap(tester, find.byKey(const ValueKey('account-menu-default')));
        expect(find.text('Đăng xuất'), findsOneWidget);
        expect(
          tester
              .getSize(find.byKey(const ValueKey('account-menu-default')))
              .shortestSide,
          greaterThanOrEqualTo(44),
        );
        expect(tester.takeException(), isNull);
        semantics.dispose();
      },
    );
  }

  testWidgets(
    'add validates label, starts scoped login and cancellation leaves a usable card',
    (tester) async {
      final api = MemoryAccounts([account('default')]);
      final ssh = LoginSsh();
      await mount(tester, api, ssh: ssh);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hidden-claude-accounts')),
        findsNothing,
      );
      await tap(tester, find.byKey(const ValueKey('add-claude-account')));
      final input = find.byKey(const ValueKey('claude-account-label'));
      final submit = find.byKey(const ValueKey('confirm-add-claude-account'));
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      for (final value in ['../x', 'a/b', 'Cá nhân']) {
        await tester.enterText(input, value);
        await tester.pump();
        expect(tester.widget<FilledButton>(submit).onPressed, isNull);
      }
      await tester.enterText(input, 'Work');
      await tap(tester, submit);
      expect(api.calls, contains('add:Work'));
      expect(find.text('Work'), findsOneWidget);
      expect(ssh.ptys, hasLength(1));
      expect(
        ssh.commands.where((c) => c.contains('--auth-action login')).single,
        contains('/remote/.claude-Work'),
      );
      await tap(tester, find.byKey(const ValueKey('login-skip-claude')));
      expect(find.text('Work'), findsOneWidget);
      expect(find.byKey(const ValueKey('account-login-Work')), findsOneWidget);
      expect(find.byKey(const ValueKey('login-code-claude')), findsNothing);
      await tap(tester, find.byKey(const ValueKey('account-menu-Work')));
      await tap(tester, find.text('Ẩn khỏi app'));
      expect(
        find.textContaining('Không xoá dữ liệu, không đổi alias trong shell'),
        findsOneWidget,
      );
      await tap(tester, find.widgetWithText(TextButton, 'Ẩn khỏi app'));
      expect(api.calls, contains('hide:Work'));
      expect(find.byKey(const ValueKey('claude-account-Work')), findsNothing);
      await tap(tester, find.byKey(const ValueKey('hidden-claude-accounts')));
      await tap(tester, find.text('Khôi phục'));
      expect(api.calls, contains('restore:Work'));
      expect(find.byKey(const ValueKey('account-login-Work')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'successful new account login refreshes email and plan without leaving screen',
    (tester) async {
      final api = MemoryAccounts([account('default')]);
      final ssh = LoginSsh();
      final container = await mount(tester, api, ssh: ssh);
      await tester.pumpAndSettle();
      await tap(tester, find.byKey(const ValueKey('add-claude-account')));
      await tester.enterText(
        find.byKey(const ValueKey('claude-account-label')),
        'Work',
      );
      await tap(
        tester,
        find.byKey(const ValueKey('confirm-add-claude-account')),
      );
      api.rows.last.addAll({
        'loggedIn': true,
        'email': 'work@example.test',
        'plan': 'pro',
      });
      ssh.loggedIn = true;
      ssh.ptys.single.emit('Login successful\n');
      await tester.pumpAndSettle();
      expect(find.text('work@example.test'), findsOneWidget);
      expect(find.text('Pro'), findsOneWidget);
      expect(find.byKey(const ValueKey('login-code-claude')), findsNothing);
      expect(
        container.read(claudeAccountsProvider('server')).map((a) => a.id),
        ['default', 'Work'],
      );
    },
  );

  testWidgets('logout requires confirmation and updates the same card', (
    tester,
  ) async {
    final api = MemoryAccounts([account('default')]);
    final container = await mount(tester, api);
    await tester.pumpAndSettle();
    await tap(tester, find.byKey(const ValueKey('account-menu-default')));
    expect(find.text('Cần giữ ít nhất một tài khoản hiển thị'), findsOneWidget);
    await tap(tester, find.text('Đăng xuất'));
    expect(api.calls, isNot(contains('logout:default')));
    await tap(tester, find.text('Huỷ'));
    expect(find.text('default@example.test'), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('account-menu-default')));
    await tap(tester, find.text('Đăng xuất'));
    await tap(tester, find.widgetWithText(TextButton, 'Đăng xuất'));
    expect(api.calls, contains('logout:default'));
    expect(find.text('default@example.test'), findsNothing);
    expect(find.text('Cần đăng nhập'), findsOneWidget);
    expect(container.read(claudeAccountsProvider('server')), isEmpty);
  });

  testWidgets(
    'new session account choices contain only visible authenticated accounts',
    (tester) async {
      final api = MemoryAccounts([
        account('default'),
        account('NeedsLogin', loggedIn: false),
        account('Unknown', loggedIn: null),
        {...account('Hidden'), 'hidden': true},
      ]);
      final container = await mount(tester, api);
      await tester.pumpAndSettle();
      expect(
        container.read(claudeAccountsProvider('server')).map((a) => a.id),
        ['default'],
      );
    },
  );

  testWidgets('busy account disables login, logout and hide with a reason', (
    tester,
  ) async {
    final row = BridgeAccount.fromJson({
      ...account('Busy', loggedIn: false),
      'busy': true,
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ClaudeAccountCard(
            account: row,
            lastVisible: false,
            onLogin: () => fail('busy login'),
            onLogout: () => fail('busy logout'),
            onHide: () => fail('busy hide'),
          ),
        ),
      ),
    );
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey('account-login-Busy')),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, find.byKey(const ValueKey('account-menu-Busy')));
    expect(find.text('Tài khoản đang có session chạy'), findsWidgets);
    expect(
      tester
          .widgetList<PopupMenuItem<ClaudeAccountAction>>(
            find.byType(PopupMenuItem<ClaudeAccountAction>),
          )
          .every((item) => !item.enabled),
      isTrue,
    );
  });

  Map<String, dynamic> busy(String id) => {
    ...account(id),
    'busy': true,
    'forceClose': true,
  };

  Future<void> choose(WidgetTester tester, String id, String entry) async {
    await tap(tester, find.byKey(ValueKey('account-menu-$id')));
    await tap(tester, find.text(entry));
  }

  testWidgets('busy account can be logged out after confirmation only', (
    tester,
  ) async {
    final api = MemoryAccounts([account('default'), busy('Work')]);
    await mount(tester, api);
    await tester.pumpAndSettle();
    await choose(tester, 'Work', 'Đăng xuất');
    expect(find.textContaining('bị dừng và lưu trữ'), findsOneWidget);
    await tap(tester, find.text('Huỷ'));
    expect(api.calls.where((call) => call.startsWith('logout')), isEmpty);
    await choose(tester, 'Work', 'Đăng xuất');
    await tap(tester, find.widgetWithText(TextButton, 'Đăng xuất'));
    expect(api.calls, contains('logout:Work:force'));
  });

  testWidgets('removing an alias account reports what was removed', (
    tester,
  ) async {
    final api = MemoryAccounts([account('default'), busy('Work')])
      ..result = const AccountActionResult(
        removedAliases: ['work'],
        aliasRemaining: true,
      );
    await mount(tester, api);
    await tester.pumpAndSettle();
    await choose(tester, 'Work', 'Xoá tài khoản & alias');
    await tap(tester, find.text('Xoá tài khoản'));
    expect(api.calls, contains('remove:Work:force'));
    expect(find.textContaining('Đã xoá alias: work'), findsOneWidget);
    expect(find.textContaining('hãy tự xoá trên server'), findsOneWidget);
  });

  testWidgets('login on a busy account closes its sessions first', (
    tester,
  ) async {
    final api = MemoryAccounts([account('default'), busy('Work')]);
    await mount(tester, api);
    await tester.pumpAndSettle();
    await choose(tester, 'Work', 'Đăng nhập lại / Đổi tài khoản');
    await tap(tester, find.text('Huỷ'));
    expect(api.calls, isNot(contains('close:Work')));
    await choose(tester, 'Work', 'Đăng nhập lại / Đổi tài khoản');
    await tester.tap(find.text('Đóng và đăng nhập'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(api.calls, contains('close:Work'));
    expect(find.byType(CliLoginCard), findsOneWidget);
  });

  testWidgets(
    'loading and bridge failure are explicit and retry recovers cards',
    (tester) async {
      final api = MemoryAccounts([account('default')])
        ..gate = Completer<void>();
      await mount(tester, api);
      await tester.pump();
      expect(find.text('Đang kiểm tra đăng nhập…'), findsOneWidget);
      api.fail = true;
      api.gate!.complete();
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Không tải được tài khoản Claude từ bridge'),
        findsOneWidget,
      );
      expect(find.text('Thử lại'), findsOneWidget);
      api.fail = false;
      await tap(tester, find.text('Thử lại'));
      expect(find.text('default@example.test'), findsOneWidget);
    },
  );
}
