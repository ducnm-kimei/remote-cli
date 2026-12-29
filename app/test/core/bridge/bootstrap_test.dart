import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_ssh.dart';

class MemorySecrets implements SecureStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class FakeBridgeForwarder implements PortForwarder {
  FakeBridgeForwarder(this.localPort);
  @override
  final int localPort;
  int? remotePort;
  bool closed = false;
  @override
  Future<int> start(int remotePort) async {
    this.remotePort = remotePort;
    return localPort;
  }

  @override
  Future<void> close() async => closed = true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final sha = 'a' * 64;
  final healthy =
      '{"version":"1.3.0","pid":42,"scriptSha256":"$sha",'
      '"backends":[{"id":"claude","installed":true}]}\n200';

  test(
    'same-version managed bridge missing capabilities enters guarded upgrade',
    () async {
      var upgraded = false;
      final executor = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.9.0');
        }
        if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
          return execOutput('');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            '${jsonEncode({
              'version': '1.5.4',
              'pid': upgraded ? 43 : 42,
              'managedBridge': true,
              'scriptSha256': upgraded ? 'b' * 64 : sha,
              'backends': [
                {
                  'id': 'claude',
                  'installed': true,
                  'capabilities': {'forceArchive': upgraded},
                },
              ],
            })}\n200',
          );
        }
        if (command == RcBridgeBootstrap.guardedUpgradeCommand) {
          upgraded = true;
          return execOutput('updated');
        }
        fail('Unexpected SSH command');
      });
      final info = await RcBridgeBootstrap(
        executor,
        secureStore: MemorySecrets(),
        serverId: 'same-version',
        loadScript: () async => 'VERSION = "1.5.4"\n# updated source\n',
      ).ensureServer();
      expect(info.pid, 43);
      expect(info.backends.single.capabilities!['forceArchive'], isTrue);
      expect(
        executor.commands,
        containsAllInOrder([
          RcBridgeBootstrap.healthCommand,
          RcBridgeBootstrap.guardedUpgradeCommand,
          RcBridgeBootstrap.healthCommand,
        ]),
      );
      expect(
        executor.commands,
        isNot(contains(RcBridgeBootstrap.uploadManagedCommand)),
      );
    },
  );

  test(
    'older bundle never invokes an upgrade for a newer managed bridge',
    () async {
      final executor = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.9.0');
        }
        if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
          return execOutput('');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            healthy
                .replaceFirst('1.3.0', '1.5.6')
                .replaceFirst('"pid":42', '"pid":42,"managedBridge":true'),
          );
        }
        fail('Unexpected SSH command');
      });
      final info = await RcBridgeBootstrap(
        executor,
        secureStore: MemorySecrets(),
        serverId: 'newer',
        loadScript: () async => 'VERSION = "1.5.5"\n',
      ).ensureServer();
      expect(info.version, '1.5.6');
      expect(executor.commands, hasLength(3));
    },
  );

  for (final scenario in [
    'same',
    'different',
    'busy',
    'missing',
    'unknown',
    'rollback',
    'older',
  ]) {
    test('managed runtime SHA guarded upgrade: $scenario', () async {
      final home = await Directory('test/core/bridge')
          .createTemp('runtime-sha-');
      addTearDown(() => home.delete(recursive: true));
      final bridgeDir = Directory(
        '${home.path}/.local/share/remote-cli/bridge',
      );
      await bridgeDir.create(recursive: true);
      final managed = File('${bridgeDir.path}/rc_bridge_managed.py');
      const previous = 'VERSION = "1.5.4"\n# old runtime; listener fixture\n';
      final source = scenario == 'same'
          ? previous
          : 'VERSION = "${scenario == 'older' ? '1.5.3' : '1.5.4'}"\n# new runtime\n';
      Future<String> digest(String value) async {
        final result = await Process.run('python3', [
          '-c',
          'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())',
          value,
        ]);
        expect(result.exitCode, 0);
        return (result.stdout as String).trim();
      }

      final previousSha = await digest(previous);
      final sourceSha = await digest(source);
      await managed.writeAsString(previous);
      // A legacy helper matching the bundle must never stand in for runtime SHA.
      await File('${bridgeDir.path}/rc_bridge.py').writeAsString(source);
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      var prepared = 0;
      http.listen((request) async {
        expect(request.uri.path, anyOf('/info', '/upgrade/prepare'));
        if (request.uri.path == '/upgrade/prepare') {
          prepared++;
          expect(request.method, 'POST');
          request.response.statusCode = scenario == 'busy' ? 409 : 200;
          request.response.write(jsonEncode({'ready': scenario != 'busy'}));
        } else {
          expect(request.uri.queryParameters, {
            'auth': 'false',
            'bootstrap': 'managed',
          });
          final installed = await managed.readAsString() == source;
          request.response.write(
            jsonEncode({
              'version': '1.5.4',
              'managedBridge': true,
              'guardedUpgrade': true,
              if (scenario != 'missing')
                'scriptSha256': scenario == 'unknown'
                    ? 'unknown'
                    : installed
                    ? sourceSha
                    : previousSha,
            }),
          );
        }
        await request.response.close();
      });
      final guard = RcBridgeBootstrap.guardedUpgradeScript.replaceAll(
        '127.0.0.1:4097',
        '127.0.0.1:${http.port}',
      );
      final process = await Process.start(
        'python3',
        [
          '-c',
          guard,
          'touch stopped',
          scenario == 'rollback'
              ? 'if [ ! -f started ]; then touch started; exit 1; fi'
              : 'true',
          'true',
        ],
        workingDirectory: home.absolute.path,
        environment: {'HOME': home.absolute.path},
      );
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.transform(utf8.decoder).join();
      process.stdin.write(
        jsonEncode({'source': source, 'password': 'fixture'}),
      );
      await process.stdin.close();
      expect(await process.exitCode, 0, reason: await errors);
      expect((await output).trim(), switch (scenario) {
        'busy' => 'busy',
        'missing' || 'unknown' => 'runtime_sha_unknown',
        'rollback' => 'rolled_back',
        'older' => 'unchanged',
        _ => 'updated',
      });
      final shouldStop = scenario == 'different' || scenario == 'rollback';
      expect(await File('${home.path}/stopped').exists(), shouldStop);
      expect(prepared, shouldStop || scenario == 'busy' ? 1 : 0);
      expect(
        await managed.readAsString(),
        scenario == 'different' ? source : previous,
      );
      final backup = File('${bridgeDir.path}/rc_bridge_rollback.py');
      if (shouldStop || scenario == 'busy') {
        expect(await backup.readAsString(), previous);
      } else {
        expect(await backup.exists(), isFalse);
      }
      expect(
        await File('${bridgeDir.path}/rc_bridge.py').readAsString(),
        source,
      );
    });
  }

  test('newer bridge upgrade defers and keeps the running bridge', () async {
    const script = 'VERSION = "1.4.0"\n';
    var old = true;
    final executor = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('Python 3.9.0');
      }
      if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
        return execOutput('');
      }
      if (command == RcBridgeBootstrap.healthCommand) {
        return execOutput(
          old
              ? healthy
              : healthy.replaceFirst(
                  '"version":"1.3.0"',
                  '"version":"1.4.0","managedBridge":true',
                ),
        );
      }
      if (command == RcBridgeBootstrap.guardedUpgradeCommand) {
        if (old) {
          old = false;
          return execOutput('busy');
        }
        return execOutput('updated');
      }
      fail('Unexpected SSH command');
    });
    final bootstrap = RcBridgeBootstrap(
      executor,
      secureStore: MemorySecrets(),
      serverId: 'fixture',
      loadScript: () async => script,
    );
    expect((await bootstrap.ensureServer()).version, '1.3.0');
    expect((await bootstrap.ensureServer()).version, '1.4.0');
    expect(executor.commands, isNot(contains(RcBridgeBootstrap.uploadCommand)));
  });

  test(
    'guarded upgrade leaves uncoordinated legacy listener running',
    () async {
      final home = (await Directory(
        'test/core/bridge',
      ).createTemp('rc-legacy-upgrade-')).absolute;
      addTearDown(() => home.delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        requests++;
        expect(request.method, 'GET');
        expect(request.uri.queryParameters['bootstrap'], 'managed');
        request.response.write('{"version":"1.3.0","pid":42}');
        await request.response.close();
      });
      final bridgeDir = Directory(
        '${home.path}/.local/share/remote-cli/bridge',
      );
      await bridgeDir.create(recursive: true);
      final legacy = File('${bridgeDir.path}/rc_bridge.py');
      await legacy.writeAsString('legacy');
      final guard = RcBridgeBootstrap.guardedUpgradeScript.replaceAll(
        '127.0.0.1:4097',
        '127.0.0.1:${server.port}',
      );
      const unexpected = 'touch unexpected.stop';
      final process = await Process.start(
        'python3',
        ['-c', guard, unexpected, unexpected, unexpected],
        workingDirectory: home.path,
        environment: {'HOME': home.path},
      );
      final output = process.stdout.transform(utf8.decoder).join();
      final error = process.stderr.transform(utf8.decoder).join();
      process.stdin.write(
        jsonEncode({'password': 'fixture', 'source': 'VERSION = "1.4.0"\n'}),
      );
      await process.stdin.close();
      expect(await process.exitCode, 0, reason: await error);
      expect((await output).trim(), 'legacy');
      expect(requests, 1);
      expect(await legacy.readAsString(), 'legacy');
      expect(await File('${home.path}/unexpected.stop').exists(), isFalse);
      expect(
        await File('${bridgeDir.path}/rc_bridge_managed.py').exists(),
        isFalse,
      );
    },
  );

  test(
    'rolled back bridge remains usable without the legacy upload path',
    () async {
      final executor = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.9.0');
        }
        if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
          return execOutput('');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(healthy);
        }
        if (command == RcBridgeBootstrap.guardedUpgradeCommand) {
          return execOutput('rolled_back');
        }
        fail('Unexpected SSH command');
      });
      final bootstrap = RcBridgeBootstrap(
        executor,
        secureStore: MemorySecrets(),
        serverId: 'fixture',
        loadScript: () async => 'VERSION = "1.4.0"\n',
      );
      expect((await bootstrap.ensureServer()).version, '1.3.0');
      expect(
        executor.commands,
        isNot(contains(RcBridgeBootstrap.uploadCommand)),
      );
    },
  );

  test(
    'an overwritten legacy launcher can migrate only with its exact rollback',
    () async {
      final home = await Directory('test/core/bridge').createTemp('migration-');
      addTearDown(() => home.delete(recursive: true));
      final bridgeDir = Directory(
        '${home.path}/.local/share/remote-cli/bridge',
      );
      await bridgeDir.create(recursive: true);
      final legacy = File('${bridgeDir.path}/rc_bridge.py');
      final managed = File('${bridgeDir.path}/rc_bridge_managed.py');
      final rollback = File('${bridgeDir.path}/rc_bridge_rollback.py');
      final stopped = File('${home.path}/stopped');
      const runningSource = 'VERSION = "1.3.0"\n';
      const uploadedSource = 'VERSION = "1.5.0"\n';
      const runningSha =
          '6164c269e42ff8bcfcc207f8edc5c0bf2400d3464ffa2d356eff2278f8340b46';
      const uploadedSha =
          'c82959531fc3f88a7dbd07c705038bdd0669e5063d4eb8de256a1b955ca86f4e';
      await legacy.writeAsString(uploadedSource);
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => http.close(force: true));
      http.listen((request) async {
        final runningManaged = await managed.exists();
        request.response.write(
          jsonEncode({
            'version': runningManaged ? '1.5.0' : '1.3.0',
            'scriptSha256': runningManaged ? uploadedSha : runningSha,
            'managedBridge': runningManaged,
          }),
        );
        await request.response.close();
      });
      final guard = RcBridgeBootstrap.guardedUpgradeScript.replaceAll(
        '127.0.0.1:4097',
        '127.0.0.1:${http.port}',
      );
      Future<String> migrate() async {
        final process = await Process.start(
          'python3',
          ['-c', guard, 'touch stopped', 'true', 'true'],
          workingDirectory: home.absolute.path,
          environment: {'HOME': home.absolute.path},
        );
        final output = process.stdout.transform(utf8.decoder).join();
        final error = process.stderr.transform(utf8.decoder).join();
        process.stdin.write(
          jsonEncode({
            'password': 'fixture',
            'source': uploadedSource,
            'migrateLegacy': true,
          }),
        );
        await process.stdin.close();
        expect(await process.exitCode, 0, reason: await error);
        return (await output).trim();
      }

      expect(await migrate(), 'rollback_missing');
      await rollback.writeAsString(uploadedSource);
      expect(await migrate(), 'rollback_missing');
      expect(await stopped.exists(), isFalse);
      expect(await managed.exists(), isFalse);
      expect(await legacy.readAsString(), uploadedSource);
      await rollback.writeAsString(runningSource);
      expect(await migrate(), 'updated');
      expect(await stopped.exists(), isTrue);
      expect(await managed.readAsString(), uploadedSource);
      expect(await legacy.readAsString(), runningSource);
      expect(await rollback.readAsString(), runningSource);
    },
  );

  test('discovery requests recovery only for an unknown schema', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'fixture',
    );
    addTearDown(client.close);
    var reason = 'schema_generation_failed';
    var posts = 0;
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      if (request.method == 'POST') {
        posts++;
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(request.uri.path, '/codex/recovery');
        expect(body['schemaSha256'], sha);
        request.response.write(jsonEncode({'status': 'installing'}));
      } else {
        request.response.write(
          jsonEncode({
            'version': '1.4.0',
            'pid': 42,
            'backends': [
              {
                'id': 'codex',
                'installed': true,
                'compatibilityReason': reason,
                'schemaSha256': sha,
                if (reason == 'ready') 'capabilities': {'prompt': true},
              },
            ],
          }),
        );
      }
      await request.response.close();
    });
    await client.info();
    expect(posts, 0);
    reason = 'unknown_schema';
    final starting = (await client.info()).backends.single;
    expect(starting.discoveryPending, isTrue);
    expect(starting.recoveryStatus, 'installing');
    await client.info();
    expect(posts, 1);
    reason = 'ready';
    expect((await client.info()).backends.single.capabilities!.prompt, isTrue);
  });

  test(
    'bundle asset is byte-identical to the canonical server script',
    () async {
      expect(
        await loadRcBridgeScript(),
        await File('../bridge/rc_bridge.py').readAsString(),
      );
    },
  );

  test(
    'Python missing or older than 3.8 reports an actionable error',
    () async {
      for (final output in ['', 'Python 2.7.18', 'Python 3.7.9']) {
        final exec = FakeExecutor(
          (_) => execOutput(output, exitCode: output.isEmpty ? 127 : 0),
        );
        final bootstrap = RcBridgeBootstrap(
          exec,
          secureStore: MemorySecrets(),
          serverId: 'a',
          loadScript: () async => 'script',
        );
        await expectLater(
          bootstrap.ensureServer(),
          throwsA(
            isA<RcBridgeException>().having(
              (e) => e.code,
              'code',
              'python_missing',
            ),
          ),
        );
        expect(exec.commands, [RcBridgeBootstrap.pythonCommand]);
      }
    },
  );

  test(
    'unchanged checksum reuses server and secrets are only sent via stdin',
    () async {
      final store = MemorySecrets();
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.8.20');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(healthy);
        }
        return execOutput('');
      });
      for (final id in ['a', 'a', 'b']) {
        await RcBridgeBootstrap(
          exec,
          secureStore: store,
          serverId: id,
          loadScript: () async => 'script',
        ).ensureServer();
      }
      final password = store.values['rc.bridge.password.a']!;
      expect(store.values['rc.bridge.password.b'], isNot(password));
      expect(exec.commands.any((c) => c.contains('nohup')), isFalse);
      expect(exec.commands.join('\n'), isNot(contains(password)));
      expect(
        exec.streamedInputs.whereType<List<int>>().map(utf8.decode),
        contains('user = "rc:$password"\n'),
      );
    },
  );

  test(
    'changed script restarts only a verified bridge and starts with stdin',
    () async {
      final store = MemorySecrets();
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('changed $sha');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          // The process that was already running loaded the previous script.
          return execOutput(healthy.replaceFirst(sha, 'b' * 64));
        }
        return execOutput('');
      });
      await RcBridgeBootstrap(
        exec,
        secureStore: store,
        serverId: 'a',
        loadScript: () async => 'script',
      ).ensureServer();
      expect(
        exec.commands,
        containsAllInOrder([
          RcBridgeBootstrap.uploadCommand,
          RcBridgeBootstrap.healthCommand,
          RcBridgeBootstrap.checkListenerCommand,
          RcBridgeBootstrap.stopListenerCommand,
          RcBridgeBootstrap.startCommand,
          RcBridgeBootstrap.healthCommand,
        ]),
      );
      final index = exec.streamedCommands.indexOf(
        RcBridgeBootstrap.startCommand,
      );
      expect(
        utf8.decode(exec.streamedInputs[index]!),
        '${store.values.values.single}\n',
      );
      expect(
        exec.commands.join('\n'),
        isNot(contains(store.values.values.single)),
      );
    },
  );

  test(
    'restartSafely explains exit 73 and never stops an unverified PID',
    () async {
      final exec = FakeExecutor((_) => execOutput('', exitCode: 73));
      await expectLater(
        RcBridgeBootstrap(
          exec,
          secureStore: MemorySecrets(),
          serverId: 'mac',
        ).restartSafely(),
        throwsA(
          isA<RcBridgeException>()
              .having((e) => e.code, 'code', 'port_occupied')
              .having((e) => e.message, 'port', contains('4097'))
              .having(
                (e) => e.message,
                'possible cause',
                contains('ứng dụng khác'),
              )
              .having(
                (e) => e.message,
                'inspect listener',
                contains('lsof -nP -iTCP:4097 -sTCP:LISTEN'),
              )
              .having(
                (e) => e.message,
                'inspect command',
                contains('ps -p <PID> -ww -o command='),
              )
              .having(
                (e) => e.message,
                'verify exact script',
                contains(r'$HOME/.local/share/remote-cli/bridge/rc_bridge.py'),
              )
              .having(
                (e) => e.message,
                'finish active turns',
                contains('đã kết thúc các lượt đang chạy'),
              )
              .having(
                (e) => e.message,
                'stop only verified PID',
                contains('kill -TERM <PID>'),
              ),
        ),
      );
      expect(exec.commands, [RcBridgeBootstrap.checkListenerCommand]);
    },
  );

  test(
    'restartSafely stops the verified listener when the check exits 0',
    () async {
      final exec = FakeExecutor((_) => execOutput(''));
      await RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'mac',
      ).restartSafely();
      expect(exec.commands, [
        RcBridgeBootstrap.checkListenerCommand,
        RcBridgeBootstrap.stopListenerCommand,
      ]);
    },
  );

  group('device passwords (task 156)', () {
    FakeExecutor build({
      required List<String> healths,
      int registerExit = 0,
      bool listener = true,
      String uploaded = 'unchanged',
    }) {
      var probes = 0;
      return FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.10.0');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('$uploaded $sha');
        }
        if (command == RcBridgeBootstrap.registerPasswordCommand) {
          return execOutput('{"ok":true}', exitCode: registerExit);
        }
        if (command == RcBridgeBootstrap.checkListenerCommand) {
          return execOutput('', exitCode: listener ? 0 : 73);
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          final index = probes < healths.length ? probes : healths.length - 1;
          probes++;
          final value = healths[index];
          return value == 'timeout'
              ? execOutput('', exitCode: 28)
              : execOutput(value);
        }
        return execOutput('');
      });
    }

    RcBridgeBootstrap make(FakeExecutor exec, {String id = 'a'}) =>
        RcBridgeBootstrap(
          exec,
          secureStore: MemorySecrets(),
          serverId: id,
          loadScript: () async => 'script',
          startTimeout: const Duration(milliseconds: 200),
          pollInterval: const Duration(milliseconds: 20),
          registerRetryDelay: const Duration(milliseconds: 5),
        );

    void expectNoRestart(FakeExecutor exec) {
      expect(
        exec.commands,
        isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
      );
      expect(exec.commands, isNot(contains(RcBridgeBootstrap.startCommand)));
    }

    test('401 registers the password and retries without restarting', () async {
      final exec = build(healths: ['{}\n401', '{}\n401', healthy]);
      final bootstrap = make(exec);
      await bootstrap.ensureServer();
      expect(
        exec.commands,
        containsAllInOrder([
          RcBridgeBootstrap.healthCommand,
          RcBridgeBootstrap.registerPasswordCommand,
          RcBridgeBootstrap.healthCommand,
        ]),
      );
      final index = exec.streamedCommands.indexOf(
        RcBridgeBootstrap.registerPasswordCommand,
      );
      expect(utf8.decode(exec.streamedInputs[index]!), endsWith('\n'));
      expectNoRestart(exec);
    });

    test('persistent 401 reports unauthorized and never restarts', () async {
      final exec = build(healths: ['{}\n401']);
      await expectLater(
        make(exec).ensureServer(),
        throwsA(
          isA<RcBridgeException>().having(
            (e) => e.code,
            'code',
            'unauthorized',
          ),
        ),
      );
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.healthCommand),
        hasLength(greaterThanOrEqualTo(4)),
      );
      expectNoRestart(exec);
    });

    test('registration failure is reported and never restarts', () async {
      final exec = build(healths: ['{}\n401'], registerExit: 255);
      await expectLater(
        make(exec).ensureServer(),
        throwsA(
          isA<RcBridgeException>().having(
            (e) => e.code,
            'code',
            'register_failed',
          ),
        ),
      );
      expectNoRestart(exec);
    });

    test(
      'slow /info with a listening port waits, then health_timeout',
      () async {
        final exec = build(healths: ['timeout']);
        await expectLater(
          make(exec).ensureServer(),
          throwsA(
            isA<RcBridgeException>().having(
              (e) => e.code,
              'code',
              'health_timeout',
            ),
          ),
        );
        expectNoRestart(exec);
      },
    );

    test('slow /info that recovers is reused without restart', () async {
      final exec = build(healths: ['timeout', 'timeout', healthy]);
      await make(exec).ensureServer();
      expectNoRestart(exec);
    });

    test('different scriptSha256 still restarts gracefully', () async {
      final exec = build(
        healths: [healthy.replaceFirst(sha, 'b' * 64), healthy],
        uploaded: 'changed',
      );
      await make(exec).ensureServer();
      expect(
        exec.commands,
        containsAllInOrder([
          RcBridgeBootstrap.stopListenerCommand,
          RcBridgeBootstrap.startCommand,
        ]),
      );
    });

    test('forceRestart restarts', () async {
      final exec = build(healths: [healthy]);
      await make(exec).ensureServer(forceRestart: true);
      expect(
        exec.commands,
        containsAllInOrder([
          RcBridgeBootstrap.stopListenerCommand,
          RcBridgeBootstrap.startCommand,
        ]),
      );
    });

    test('no listener starts a new bridge without stopping', () async {
      final exec = build(healths: ['timeout', healthy], listener: false);
      await make(exec).ensureServer();
      expect(exec.commands, contains(RcBridgeBootstrap.startCommand));
      expect(
        exec.commands,
        isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
      );
    });

    test(
      'two devices alternating ten times never restart the bridge',
      () async {
        final exec = build(healths: [healthy]);
        final store = MemorySecrets();
        for (var i = 0; i < 10; i++) {
          await RcBridgeBootstrap(
            exec,
            secureStore: store,
            serverId: i.isEven ? 'phone' : 'sim',
            loadScript: () async => 'script',
          ).ensureServer();
        }
        expectNoRestart(exec);
        expect(
          exec.commands,
          isNot(contains(RcBridgeBootstrap.registerPasswordCommand)),
        );
      },
    );
  });

  test('old daemon restarts even when the login helper already uploaded the new script', () async {
    var probes = 0;
    final exec = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('Python 3.12.1');
      }
      if (command == RcBridgeBootstrap.uploadCommand) {
        return execOutput('unchanged $sha');
      }
      if (command == RcBridgeBootstrap.healthCommand) {
        return execOutput(
          probes++ == 0 ? healthy.replaceFirst('1.3.0', '1.2.0') : healthy,
        );
      }
      return execOutput('');
    });
    await RcBridgeBootstrap(
      exec,
      secureStore: MemorySecrets(),
      serverId: 'upgrade',
      loadScript: () async => 'script',
    ).ensureServer();
    expect(
      exec.commands,
      containsAllInOrder([
        RcBridgeBootstrap.checkListenerCommand,
        RcBridgeBootstrap.stopListenerCommand,
        RcBridgeBootstrap.startCommand,
      ]),
    );
  });

  for (final (name, running) in [
    ('a bridge that reports no script hash', ''),
    ('a bridge still running older code', '"scriptSha256":"${'b' * 64}",'),
  ]) {
    test('unchanged file still restarts $name', () async {
      var restarted = false;
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.startCommand) restarted = true;
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            restarted
                ? healthy
                : healthy.replaceFirst('"scriptSha256":"$sha",', running),
          );
        }
        return execOutput('');
      });
      final bootstrap = RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'stale',
        loadScript: () async => 'script',
      );
      expect((await bootstrap.ensureServer()).scriptSha256, sha);
      await bootstrap.ensureServer();
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.stopListenerCommand),
        hasLength(1),
      );
      expect(
        exec.timeouts[exec.commands.indexOf(
          RcBridgeBootstrap.stopListenerCommand,
        )],
        const Duration(seconds: 30),
      );
    });
  }

  test('checksum uploader only writes on difference and atomically replaces private file', () async {
    final temp = await Directory('test/core/bridge').createTemp('upload-');
    try {
      Future<String> upload(String source, [String? purpose]) async {
        final process = await Process.start(
          'python3',
          ['-c', RcBridgeBootstrap.uploadScript, ?purpose],
          environment: {'HOME': temp.absolute.path},
        );
        process.stdin.add(utf8.encode(source));
        await process.stdin.close();
        final output = await utf8.decoder.bind(process.stdout).join();
        expect(
          await process.exitCode,
          0,
          reason: await utf8.decoder.bind(process.stderr).join(),
        );
        return output.trim();
      }

      expect(await upload('first'), matches(r'^changed [0-9a-f]{64}$'));
      final target = File(
        '${temp.path}/.local/share/remote-cli/bridge/rc_bridge.py',
      );
      final modified = (await target.stat()).modified;
      expect(await upload('first'), matches(r'^unchanged [0-9a-f]{64}$'));
      expect((await target.stat()).modified, modified);
      expect(await upload('second'), matches(r'^changed [0-9a-f]{64}$'));
      expect(await target.readAsString(), 'second');
      expect((await target.stat()).mode & 0x1ff, 0x180);
      expect(await upload('managed bridge', 'managed'), startsWith('changed '));
      final managed = File('${target.parent.path}/rc_bridge_managed.py');
      final rollback = File('${target.parent.path}/rc_bridge_rollback.py');
      await rollback.writeAsString('verified old bridge');
      expect(await upload('login helper', 'auth'), startsWith('changed '));
      final auth = File('${target.parent.path}/rc_bridge_auth.py');
      expect(await auth.readAsString(), 'login helper');
      expect(await target.readAsString(), 'second');
      expect(await managed.readAsString(), 'managed bridge');
      expect(await rollback.readAsString(), 'verified old bridge');
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('detached startup preserves stdin without putting it in argv', () async {
    final temp = await Directory('test/core/bridge').createTemp('start-');
    try {
      final uname = File('${temp.path}/uname');
      await uname.writeAsString('#!/bin/sh\nprintf \'Linux\\n\'\n');
      expect((await Process.run('chmod', ['700', uname.path])).exitCode, 0);
      final script = File(
        '${temp.path}/.local/share/remote-cli/bridge/rc_bridge.py',
      );
      await script.parent.create(recursive: true);
      await script.writeAsString(r'''
import os, pathlib, sys
pathlib.Path(os.environ['RC_CAPTURE_PATH']).write_bytes(sys.stdin.buffer.readline())
''');
      final extracted = await Process.run('/bin/sh', [
        '-c',
        'set -- ${RcBridgeBootstrap.startCommand}; printf \'%s\' "\$3"',
      ]);
      final capture = File('${temp.path}/received');
      final input = DateTime.now().microsecondsSinceEpoch.toString();
      final process = await Process.start(
        '/bin/sh',
        ['-c', extracted.stdout as String],
        environment: {
          'HOME': temp.absolute.path,
          'PATH': '${temp.absolute.path}:${Platform.environment['PATH']}',
          'RC_CAPTURE_PATH': capture.absolute.path,
        },
      );
      process.stdin.add(utf8.encode('$input\n'));
      await process.stdin.close();
      expect(await process.exitCode, 0);
      for (
        var attempt = 0;
        attempt < 200 && !await capture.exists();
        attempt++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await capture.readAsString(), '$input\n');
      expect(await utf8.decoder.bind(process.stdout).join(), isEmpty);
      expect(await utf8.decoder.bind(process.stderr).join(), isEmpty);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('Linux start command uses a shell-agnostic Python launcher', () {
    final command = RcBridgeBootstrap.startCommand;
    expect(command, isNot(contains('<&3')));
    expect(command, contains(r'"$rc_python" -c'));
    expect(command, isNot(contains('python3 -c')));
    expect(command, contains('/opt/homebrew/bin/python3.12'));
    expect(command, contains('/opt/homebrew/bin/python3.11'));
    expect(command, contains('import select, sqlite3, ssl, zoneinfo, socket'));
    expect(command, contains('subprocess.Popen'));
    expect(command, contains('start_new_session=True'));
    expect(command, isNot(contains('nohup python3')));
  });

  test(
    'Linux startup preserves stdin under each available login shell',
    () async {
      final temp = await Directory('test/core/bridge').createTemp('shells-');
      try {
        final uname = File('${temp.path}/uname');
        await uname.writeAsString('#!/bin/sh\nprintf \'Linux\\n\'\n');
        expect((await Process.run('chmod', ['700', uname.path])).exitCode, 0);
        final script = File(
          '${temp.path}/.local/share/remote-cli/bridge/rc_bridge.py',
        );
        await script.parent.create(recursive: true);
        await script.writeAsString(r'''
import os, pathlib, sys
pathlib.Path(os.environ['RC_CAPTURE_PATH']).write_bytes(sys.stdin.buffer.readline())
''');
        final extracted = await Process.run('/bin/sh', [
          '-c',
          'set -- ${RcBridgeBootstrap.startCommand}; printf \'%s\' "\$3"',
        ]);
        for (final shell in ['/bin/sh', '/bin/bash', '/bin/zsh', '/bin/dash']) {
          if (!await File(shell).exists()) continue;
          final capture = File(
            '${temp.path}/received-${shell.replaceAll('/', '_')}',
          );
          final input = DateTime.now().microsecondsSinceEpoch.toString();
          final process = await Process.start(
            shell,
            ['-c', extracted.stdout as String],
            environment: {
              'HOME': temp.absolute.path,
              'PATH': '${temp.absolute.path}:${Platform.environment['PATH']}',
              'RC_CAPTURE_PATH': capture.absolute.path,
            },
          );
          process.stdin.add(utf8.encode('$input\n'));
          await process.stdin.close();
          expect(await process.exitCode, 0, reason: shell);
          for (
            var attempt = 0;
            attempt < 200 && !await capture.exists();
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(await capture.readAsString(), '$input\n', reason: shell);
        }
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );

  test(
    'Linux launcher detaches and pipes the password to the bridge',
    () async {
      final temp = await Directory('test/core/bridge').createTemp('linux-');
      try {
        final script = File(
          '${temp.path}/.local/share/remote-cli/bridge/rc_bridge.py',
        );
        await script.parent.create(recursive: true);
        await script.writeAsString(r'''
import pathlib, sys
pathlib.Path(__file__).with_name('received').write_bytes(sys.stdin.buffer.readline())
''');
        final password = 'pw-${DateTime.now().microsecondsSinceEpoch}';
        final process = await Process.start(
          'python3',
          ['-c', RcBridgeBootstrap.linuxLauncherScript],
          environment: {
            'HOME': temp.absolute.path,
            'PATH': Platform.environment['PATH']!,
          },
        );
        process.stdin.writeln(password);
        await process.stdin.close();
        expect(
          await process.exitCode,
          0,
          reason: await utf8.decoder.bind(process.stderr).join(),
        );
        final received = File('${script.parent.path}/received');
        for (
          var attempt = 0;
          attempt < 200 && !await received.exists();
          attempt++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await received.readAsString(), '$password\n');
      } finally {
        await temp.delete(recursive: true);
      }
    },
  );

  for (final (platform, session) in [
    ('Darwin', 'Background'),
    ('Darwin', 'Unknown'),
    ('Darwin', 'Aqua'),
    ('Linux', null),
  ]) {
    test('$platform reuses unchanged $session bridge across reconnects', () async {
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.platformCommand) {
          return execOutput(platform);
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            session == null
                ? healthy
                : healthy.replaceFirst(
                    '"pid":42',
                    '"pid":42,"session":"$session","keychain":${session == 'Aqua'}',
                  ),
          );
        }
        return execOutput('');
      });
      final bootstrap = RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'migration',
        loadScript: () async => 'script',
      );
      for (var attempt = 0; attempt < 2; attempt++) {
        final info = await bootstrap.ensureServer();
        expect(info.pid, 42);
        expect(info.version, '1.3.0');
        expect(
          exec.commands,
          isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
        );
        expect(exec.commands, isNot(contains(RcBridgeBootstrap.startCommand)));
      }
    });
  }

  test(
    'Darwin migrates a legacy daemon once and reuses its Background fallback',
    () async {
      var healthChecks = 0;
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.platformCommand) {
          return execOutput('Darwin');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            healthChecks++ == 0
                ? healthy
                : healthy.replaceFirst(
                    '"pid":42',
                    '"pid":43,"session":"Background","keychain":false',
                  ),
          );
        }
        return execOutput('');
      });
      final bootstrap = RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'migration',
        loadScript: () async => 'script',
      );
      expect((await bootstrap.ensureServer()).pid, 43);
      expect((await bootstrap.ensureServer()).pid, 43);
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.stopListenerCommand),
        hasLength(1),
      );
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.startCommand),
        hasLength(1),
      );
      expect(
        exec.commands,
        containsAllInOrder([
          RcBridgeBootstrap.stopListenerCommand,
          RcBridgeBootstrap.startCommand,
        ]),
      );
    },
  );

  test(
    'explicit forceRestart still restarts a known Background fallback',
    () async {
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            healthy.replaceFirst(
              '"pid":42',
              '"pid":42,"session":"Background","keychain":false',
            ),
          );
        }
        return execOutput('');
      });
      final bootstrap = RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'manual',
        loadScript: () async => 'script',
      );
      await bootstrap.ensureServer();
      expect(
        exec.commands,
        isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
      );
      await bootstrap.ensureServer(forceRestart: true);
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.stopListenerCommand),
        hasLength(1),
      );
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.startCommand),
        hasLength(1),
      );
    },
  );

  test(
    'each health response replaces metadata from the previous ensureServer',
    () async {
      var healthChecks = 0;
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.platformCommand) {
          return execOutput('Darwin');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            healthChecks++ == 0
                ? healthy.replaceFirst(
                    '"pid":42',
                    '"pid":42,"session":"Aqua","keychain":true',
                  )
                : healthy,
          );
        }
        return execOutput('');
      });
      final bootstrap = RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'metadata',
        loadScript: () async => 'script',
      );
      await bootstrap.ensureServer();
      expect(
        exec.commands,
        isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
      );
      await bootstrap.ensureServer();
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.stopListenerCommand),
        hasLength(1),
      );
      expect(
        exec.commands.where((c) => c == RcBridgeBootstrap.startCommand),
        hasLength(1),
      );
    },
  );

  test('Darwin builds a private secret-free plist and falls back if GUI bootstrap fails', () async {
    final extracted = await Process.run('/bin/sh', [
      '-c',
      'set -- ${RcBridgeBootstrap.startCommand}; printf \'%s\' "\$3"',
    ]);
    for (final fail in [false, true]) {
      final temp = await Directory('test/core/bridge')
          .createTemp("Aqua home ' & ");
      final home = temp.absolute.path;
      try {
        final script = File(
          '$home/.local/share/remote-cli/bridge/rc_bridge.py',
        );
        await script.parent.create(recursive: true);
        await script.writeAsString('''
import os, pathlib, sys
pathlib.Path(os.environ['HOME'], 'received').write_bytes(sys.stdin.buffer.readline())
''');
        final uname = File('$home/uname');
        await uname.writeAsString('#!/bin/sh\nprintf \'Darwin\\n\'\n');
        final launchctl = File('$home/launchctl');
        await launchctl.writeAsString(r'''#!/usr/bin/env python3
import json, os, pathlib, plistlib, subprocess, sys
home = pathlib.Path(os.environ['HOME'])
with (home / 'calls').open('a') as stream:
    stream.write(json.dumps(sys.argv[1:]) + '\n')
if sys.argv[1] == 'print':
    sys.exit(1)
if sys.argv[1] == 'bootstrap':
    if os.environ['RC_TEST_FAIL'] == 'true':
        sys.exit(1)
    with open(sys.argv[3], 'rb') as stream:
        config = plistlib.load(stream)
    subprocess.Popen(config['ProgramArguments'], env=config['EnvironmentVariables'],
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
sys.exit(0)
''');
        for (final executable in [uname, launchctl]) {
          expect(
            (await Process.run('chmod', ['700', executable.path])).exitCode,
            0,
          );
        }
        final password = 'test-${DateTime.now().microsecondsSinceEpoch}';
        final process = await Process.start(
          '/bin/sh',
          ['-c', extracted.stdout as String],
          environment: {
            'HOME': home,
            'PATH': '$home:${Platform.environment['PATH']}',
            'RC_TEST_FAIL': '$fail',
          },
        );
        process.stdin.writeln(password);
        await process.stdin.close();
        final output = utf8.decoder.bind(process.stdout).join();
        final errors = utf8.decoder.bind(process.stderr).join();
        expect(await process.exitCode, 0, reason: await errors);
        expect(await output, isEmpty);
        expect(await errors, isEmpty);
        final capture = File('$home/received');
        for (
          var attempt = 0;
          attempt < 200 && !await capture.exists();
          attempt++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await capture.readAsString(), '$password\n');
        final plist = File(
          '$home/Library/LaunchAgents/dev.remotecli.bridge.plist',
        );
        expect((await plist.stat()).mode & 0x1ff, 0x180);
        final xml = await plist.readAsString();
        expect(xml, contains('<string>dev.remotecli.bridge</string>'));
        expect(xml, contains('<key>SuccessfulExit</key>'));
        expect(xml, contains('<key>RunAtLoad</key>'));
        expect(xml, isNot(contains(password)));
        expect(xml, isNot(contains('RC_TEST_FAIL')));
        final decoded = await Process.run('python3', [
          '-c',
          '''
import json, plistlib, sys
with open(sys.argv[1], 'rb') as stream:
    config = plistlib.load(stream)
print(json.dumps(config))
''',
          plist.path,
        ]);
        expect(decoded.exitCode, 0);
        final config =
            jsonDecode(decoded.stdout as String) as Map<String, dynamic>;
        expect(config['KeepAlive'], {'SuccessfulExit': false});
        expect(config['LimitLoadToSessionType'], 'Aqua');
        final programArguments = (config['ProgramArguments'] as List)
            .cast<String>();
        expect(programArguments[3], script.path);
        expect(programArguments[0], isNot('/usr/bin/python3'));
        expect(
          programArguments[0],
          isNot(contains('/Applications/Xcode.app/')),
        );
        if (File('/opt/homebrew/bin/python3.11').existsSync() &&
            !File('/opt/homebrew/bin/python3.12').existsSync()) {
          expect(programArguments[0], '/opt/homebrew/bin/python3.11');
        }
        final environment = (config['EnvironmentVariables'] as Map)
            .cast<String, String>();
        expect(environment['HOME'], home);
        final pythonDir = programArguments[0].substring(
          0,
          programArguments[0].lastIndexOf('/'),
        );
        expect(environment['PATH']!.split(':').first, pythonDir);
        expect(environment['PATH'], contains(home));
        final calls = (await File(
          '$home/calls',
        ).readAsLines()).map((line) => jsonDecode(line) as List).toList();
        expect(
          calls.any(
            (call) =>
                call[0] == 'bootstrap' &&
                (call[1] as String).startsWith('gui/') &&
                call[2] == plist.path,
          ),
          isTrue,
        );
        expect(calls.toString(), isNot(contains(password)));
        final state = Directory('$home/.local/state/remote-cli');
        expect(await state.list().isEmpty, isTrue);
        final args = (config['ProgramArguments'] as List).cast<String>();
        final retry = await Process.run(
          args.first,
          args.sublist(1),
          environment: (config['EnvironmentVariables'] as Map)
              .cast<String, String>(),
        );
        expect(retry.exitCode, 0);
        expect(retry.stdout, isEmpty);
        expect(retry.stderr, isEmpty);
      } finally {
        await temp.delete(recursive: true);
      }
    }
  });

  test(
    'selects validated Homebrew Python instead of Xcode /usr/bin/python3',
    () async {
      final result = await Process.run('/bin/sh', [
        '-c',
        RcBridgeBootstrap.pythonCommand,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final lines = LineSplitter.split(result.stdout as String).toList();
      expect(lines.first, startsWith('/'));
      expect(lines.first, isNot('/usr/bin/python3'));
      expect(lines.first, isNot(contains('/Applications/Xcode.app/')));
      if (File('/opt/homebrew/bin/python3.11').existsSync() &&
          !File('/opt/homebrew/bin/python3.12').existsSync()) {
        expect(lines.first, '/opt/homebrew/bin/python3.11');
      }
      expect(result.stdout as String, contains(RegExp(r'Python 3\.\d+')));
    },
  );

  test(
    'Darwin restarts a healthy bridge whose plist uses Xcode Python',
    () async {
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('/opt/homebrew/bin/python3.11\nPython 3.11.9');
        }
        if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
          return execOutput('stale', exitCode: 1);
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('unchanged $sha');
        }
        if (command == RcBridgeBootstrap.platformCommand) {
          return execOutput('Darwin');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(
            healthy.replaceFirst(
              '"pid":42',
              '"pid":42,"session":"Aqua","keychain":true',
            ),
          );
        }
        return execOutput('');
      });
      await RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'xcode-python',
        loadScript: () async => 'script',
      ).ensureServer();
      expect(
        exec.commands,
        containsAllInOrder([
          RcBridgeBootstrap.launchAgentCheckCommand,
          RcBridgeBootstrap.checkListenerCommand,
          RcBridgeBootstrap.stopListenerCommand,
          RcBridgeBootstrap.startCommand,
        ]),
      );
    },
  );

  test('Darwin keeps a valid Homebrew plist without restarting', () async {
    final exec = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('/opt/homebrew/bin/python3.11\nPython 3.11.9');
      }
      if (command == RcBridgeBootstrap.launchAgentCheckCommand) {
        return execOutput('');
      }
      if (command == RcBridgeBootstrap.uploadCommand) {
        return execOutput('unchanged $sha');
      }
      if (command == RcBridgeBootstrap.platformCommand) {
        return execOutput('Darwin');
      }
      if (command == RcBridgeBootstrap.healthCommand) {
        return execOutput(
          healthy.replaceFirst(
            '"pid":42',
            '"pid":42,"session":"Aqua","keychain":true',
          ),
        );
      }
      return execOutput('');
    });
    await RcBridgeBootstrap(
      exec,
      secureStore: MemorySecrets(),
      serverId: 'homebrew-python',
      loadScript: () async => 'script',
    ).ensureServer();
    expect(
      exec.commands,
      isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
    );
    expect(exec.commands, isNot(contains(RcBridgeBootstrap.startCommand)));
  });

  test('opens port 4097 and checks health through the tunnel', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      expect(request.uri.path, '/info');
      request.response.headers.contentType = ContentType.json;
      request.response.write(healthy.substring(0, healthy.lastIndexOf('\n')));
      await request.response.close();
    });
    final exec = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('Python 3.9.1');
      }
      if (command == RcBridgeBootstrap.uploadCommand) {
        return execOutput('unchanged $sha');
      }
      return execOutput(
        healthy.replaceFirst(
          '"pid":42',
          '"pid":42,"session":"Background","keychain":false',
        ),
      );
    });
    final tunnel = FakeBridgeForwarder(server.port);
    try {
      final connection = await RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'a',
        loadScript: () async => 'script',
      ).connect(forwarder: tunnel);
      expect(tunnel.remotePort, 4097);
      expect(connection.info.pid, 42);
      expect(connection.session, 'Background');
      expect(connection.keychain, isFalse);
      await connection.close();
      expect(tunnel.closed, isTrue);
    } finally {
      await server.close(force: true);
    }
  });

  for (final status in [503, 401]) {
    test(
      '/info HTTP $status survives bootstrap with the correct retry policy',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var responseStatus = status;
        server.listen((request) async {
          expect(request.uri.path, '/info');
          request.response.statusCode = responseStatus;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            responseStatus == 200
                ? healthy.split('\n').first
                : '{"error":{"code":"http_error","message":"raw-info-body"}}',
          );
          await request.response.close();
        });
        final exec = FakeExecutor((command) {
          if (command == RcBridgeBootstrap.pythonCommand) {
            return execOutput('Python 3.9.1');
          }
          if (command == RcBridgeBootstrap.uploadCommand) {
            return execOutput('unchanged $sha');
          }
          return execOutput(healthy);
        });
        final store = MemorySecrets();
        final tunnels = <FakeBridgeForwarder>[];
        final manager = FakeConnectionManager({
          'a': const ServerConnection(status: ConnectionStatus.ready),
        })..sshConnections['a'] = FakeSshConnection();
        final container = ProviderContainer(
          overrides: [
            connectionManagerProvider.overrideWith(() => manager),
            openBridgeProvider.overrideWithValue((_, id) {
              final tunnel = FakeBridgeForwarder(server.port);
              tunnels.add(tunnel);
              return RcBridgeBootstrap(
                exec,
                secureStore: store,
                serverId: id,
                loadScript: () async => 'script',
              ).connect(forwarder: tunnel);
            }),
          ],
        );
        addTearDown(container.dispose);
        final provider = bridgeTransportProvider('a');
        final subscription = container.listen(provider, (_, _) {});
        await expectLater(
          container.read(provider.future),
          throwsA(
            isA<BridgeOpenException>()
                .having((error) => error.status, 'HTTP status', status)
                .having(
                  (error) => '$error',
                  'message',
                  isNot(contains('raw-info-body')),
                ),
          ),
        );
        expect(tunnels.single.closed, isTrue);
        responseStatus = 200;

        if (status == 503) {
          final recovered = Completer<RcBridgeConnection>();
          final recovery = container.listen(provider, (_, next) {
            if (next.asData?.value case final connection?) {
              recovered.complete(connection);
            }
          });
          addTearDown(recovery.close);
          expect(
            (await recovered.future.timeout(const Duration(seconds: 8)))
                .info
                .pid,
            42,
          );
          expect(tunnels, hasLength(2));
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 5500));
          expect(subscription.read().hasError, isTrue);
          expect(tunnels, hasLength(1));
        }
      },
    );
  }

  test('every bootstrap code maps to an explicit open stage', () {
    expect(RcBridgeBootstrap.stageFor('python_missing'), BridgeOpenStage.ssh);
    expect(
      RcBridgeBootstrap.stageFor('upload_failed'),
      BridgeOpenStage.bootstrap,
    );
    expect(
      RcBridgeBootstrap.stageFor('register_failed'),
      BridgeOpenStage.register,
    );
    expect(
      RcBridgeBootstrap.stageFor('unauthorized'),
      BridgeOpenStage.register,
    );
    expect(RcBridgeBootstrap.stageFor('port_occupied'), BridgeOpenStage.tunnel);
    expect(RcBridgeBootstrap.stageFor('start_failed'), BridgeOpenStage.tunnel);
    expect(RcBridgeBootstrap.stageFor('health_timeout'), BridgeOpenStage.info);
  });

  test(
    'connect surfaces the bootstrap stage without leaking the password',
    () async {
      final exec = FakeExecutor((command) {
        if (command == RcBridgeBootstrap.pythonCommand) {
          return execOutput('Python 3.12.1');
        }
        if (command == RcBridgeBootstrap.uploadCommand) {
          return execOutput('', exitCode: 1);
        }
        return execOutput('');
      });
      final bootstrap = RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'a',
        loadScript: () async => 'script',
      );
      await expectLater(
        bootstrap.connect(forwarder: FakeBridgeForwarder(1)),
        throwsA(
          isA<BridgeOpenException>()
              .having(
                (error) => error.stage,
                'stage',
                BridgeOpenStage.bootstrap,
              )
              .having(
                (error) => error.message,
                'message',
                isNot(contains('script')),
              ),
        ),
      );
    },
  );
}
