import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show MaterialApp, Scaffold;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_auth_controller.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/lanes/claude_account_picker.dart';
import 'package:remote_cli/features/lanes/claude_accounts.dart';
import 'package:remote_cli/features/servers/cli_login_steps.dart';

import '../../core/bridge/bootstrap_test.dart' show FakeBridgeForwarder;
import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';

class _NoLogin extends CliAuthController {
  _NoLogin() : super('s');
  @override
  Map<AgentBackendId, CliLoginState> build() => {};
}

class AccountLoadingWire extends RcBridgeClient {
  AccountLoadingWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');

  int reads = 0;
  bool fail = false;
  final rows = <Map<String, dynamic>>[
    for (final id in ['a', 'b'])
      {
        'id': id,
        'label': 'Tài khoản $id',
        'configDir': '/fixture/$id',
        'loggedIn': true,
      },
  ];

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    expect(path, '/accounts');
    expect(query, containsPair('refresh', '1'));
    reads++;
    if (fail) throw TimeoutException('private fixture diagnostic');
    return rows;
  }
}

void main() {
  for (final transportFailure in [true, false]) {
    for (final connect in [true, false]) {
      testWidgets(
        'retry repairs its failed layer (Connect=$connect, transport=$transportFailure)',
        (tester) async {
          final wire = AccountLoadingWire()..fail = !transportFailure;
          final tunnel = FakeBridgeForwarder(1);
          final ssh = FakeSshConnection();
          final manager = FakeConnectionManager({
            's': const ServerConnection(
              status: ConnectionStatus.ready,
              enabledBackends: {AgentBackendId.claude},
              backends: {
                AgentBackendId.claude: AgentBackendState(
                  availability: AgentAvailability.installed,
                  binary: '/fixture/claude',
                ),
              },
            ),
          })..sshConnections['s'] = ssh;
          var opens = 0;
          final container = ProviderContainer(
            retry: (count, error) => null,
            overrides: [
              cliAuthProvider('s').overrideWith(_NoLogin.new),
              secureStoreProvider.overrideWithValue(FakeSecureStore()),
              connectionManagerProvider.overrideWith(() => manager),
              openBridgeProvider.overrideWithValue((
                connection,
                serverId,
              ) async {
                expect(connection, same(ssh));
                opens++;
                if (transportFailure && opens == 1) {
                  throw TimeoutException('private fixture diagnostic');
                }
                return RcBridgeConnection(
                  wire,
                  tunnel,
                  BridgeInfo.fromJson({
                    'version': '1.3.0',
                    'pid': 1,
                    'backends': [
                      {'id': 'claude', 'installed': true},
                    ],
                  }),
                );
              }),
            ],
          );
          addTearDown(container.dispose);
          addTearDown(wire.close);
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                home: Scaffold(
                  body: SingleChildScrollView(
                    child: connect
                        ? const ClaudeAccountsLogin(serverId: 's')
                        : Consumer(
                            builder: (context, ref, _) => ClaudeAccountPicker(
                              accounts: ref.watch(
                                claudeAccountInfoProvider('s'),
                              ),
                              selectedId: 'b',
                              onSelected: (_) =>
                                  fail('Must keep the selected ID'),
                              onRetry: () => ref.invalidate(
                                claudeAccountInfoProvider('s'),
                              ),
                            ),
                          ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(opens, 1);
          expect(wire.reads, transportFailure ? 0 : 1);
          expect(
            find.textContaining(
              transportFailure
                  ? 'Chưa chuẩn bị được kết nối bridge'
                  : 'Không tải được tài khoản Claude',
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining('private fixture diagnostic'),
            findsNothing,
          );
          final retry = connect
              ? find.text('Thử lại')
              : find.byKey(const ValueKey('retry-claude-accounts'));
          wire.fail = false;
          await tester.tap(retry);
          await tester.pumpAndSettle();
          expect(opens, transportFailure ? 2 : 1);
          expect(wire.reads, transportFailure ? 1 : 2);
          expect(find.text('Tài khoản b'), findsOneWidget);
          expect(manager.disconnectCalls, isEmpty);
          expect(manager.connectCalls, isEmpty);
          expect(tunnel.closed, isFalse);
          if (!connect) {
            expect(
              selectedClaudeAccount(
                container.read(claudeAccountInfoProvider('s')),
                selectedId: 'b',
              )?.id,
              'b',
            );
          }
          wire.rows[1].remove('loggedIn');
          wire.rows[1]['authReason'] = 'checking';
          container.invalidate(claudeAccountInfoProvider('s'));
          final refreshed = await container.read(
            claudeAccountInfoProvider('s').future,
          );
          expect(refreshed[1].loggedIn, isNull);
          expect(refreshed[1].authReason, 'checking');
          await tester.pumpAndSettle();
          expect(
            find.textContaining('Chưa xác minh đăng nhập'),
            findsOneWidget,
          );
          expect(
            selectedClaudeAccount(
              container.read(claudeAccountInfoProvider('s')),
              selectedId: 'b',
            ),
            isNull,
          );
          wire.rows[1]['loggedIn'] = true;
          await tester.tap(
            connect
                ? find.byKey(const ValueKey('recheck-claude-accounts'))
                : retry,
          );
          await tester.pumpAndSettle();
          expect(
            selectedClaudeAccount(
              container.read(claudeAccountInfoProvider('s')),
              selectedId: 'b',
            )?.id,
            'b',
          );
          expect(opens, transportFailure ? 2 : 1);
          expect(tunnel.closed, isFalse);
        },
      );
    }
  }
}
