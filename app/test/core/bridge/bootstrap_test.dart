import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/storage/secure_store.dart';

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
  const healthy =
      '{"version":"1.1.0","pid":42,"backends":[{"id":"claude","installed":true}]}\n200';

  test(
    'bundle asset is byte-identical to the canonical server script',
    () async {
      expect(
        await rootBundle.loadString(rcBridgeAsset),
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
          return execOutput('unchanged');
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
          return execOutput('changed');
        }
        if (command == RcBridgeBootstrap.healthCommand) {
          return execOutput(healthy);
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

  test('401 never stops an unverified process on the bridge port', () async {
    final exec = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('Python 3.10.0');
      }
      if (command == RcBridgeBootstrap.uploadCommand) {
        return execOutput('unchanged');
      }
      if (command == RcBridgeBootstrap.healthCommand) {
        return execOutput('{}\n401');
      }
      if (command == RcBridgeBootstrap.checkListenerCommand) {
        return execOutput('', exitCode: 73);
      }
      return execOutput('');
    });
    await expectLater(
      RcBridgeBootstrap(
        exec,
        secureStore: MemorySecrets(),
        serverId: 'a',
        loadScript: () async => 'script',
      ).ensureServer(),
      throwsA(
        isA<RcBridgeException>().having((e) => e.code, 'code', 'port_occupied'),
      ),
    );
    expect(
      exec.commands,
      isNot(contains(RcBridgeBootstrap.stopListenerCommand)),
    );
    expect(exec.commands, isNot(contains(RcBridgeBootstrap.startCommand)));
  });

  test('old daemon restarts even when the login helper already uploaded the new script', () async {
    var probes = 0;
    final exec = FakeExecutor((command) {
      if (command == RcBridgeBootstrap.pythonCommand) {
        return execOutput('Python 3.12.1');
      }
      if (command == RcBridgeBootstrap.uploadCommand) {
        return execOutput('unchanged');
      }
      if (command == RcBridgeBootstrap.healthCommand) {
        return execOutput(
          probes++ == 0 ? healthy.replaceFirst('1.1.0', '1.0.0') : healthy,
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

  test('checksum uploader only writes on difference and atomically replaces private file', () async {
    final temp = await Directory('test/core/bridge').createTemp('upload-');
    try {
      Future<String> upload(String source) async {
        final process = await Process.start(
          'python3',
          ['-c', RcBridgeBootstrap.uploadScript],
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

      expect(await upload('first'), 'changed');
      final target = File(
        '${temp.path}/.local/share/remote-cli/bridge/rc_bridge.py',
      );
      final modified = (await target.stat()).modified;
      expect(await upload('first'), 'unchanged');
      expect((await target.stat()).modified, modified);
      expect(await upload('second'), 'changed');
      expect(await target.readAsString(), 'second');
      expect((await target.stat()).mode & 0x1ff, 0x180);
    } finally {
      await temp.delete(recursive: true);
    }
  });

  test('detached startup preserves stdin without putting it in argv', () async {
    final temp = await Directory('test/core/bridge').createTemp('start-');
    try {
      final binary = File('${temp.path}/python3');
      await binary.writeAsString(
        '#!/bin/sh\nIFS= read -r rc_value || exit 1\nprintf "%s" "\$rc_value" > "\$RC_CAPTURE_PATH"\n',
      );
      expect((await Process.run('chmod', ['700', binary.path])).exitCode, 0);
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
          'PATH': '${temp.absolute.path}:${Platform.environment['PATH']}',
          'RC_CAPTURE_PATH': capture.absolute.path,
        },
      );
      process.stdin.add(utf8.encode('$input\n'));
      await process.stdin.close();
      expect(await process.exitCode, 0);
      for (
        var attempt = 0;
        attempt < 100 && !await capture.exists();
        attempt++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await capture.readAsString(), input);
      expect(await utf8.decoder.bind(process.stdout).join(), isEmpty);
      expect(await utf8.decoder.bind(process.stderr).join(), isEmpty);
    } finally {
      await temp.delete(recursive: true);
    }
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
        return execOutput('unchanged');
      }
      return execOutput(healthy);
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
      await connection.close();
      expect(tunnel.closed, isTrue);
    } finally {
      await server.close(force: true);
    }
  });
}
