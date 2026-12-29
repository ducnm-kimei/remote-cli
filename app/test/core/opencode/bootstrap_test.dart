import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/semver.dart';

import '../../support/fake_ssh.dart';

void main() {
  const binary = '/home/user/.opencode/bin/opencode';
  const healthy = '{"healthy":true,"version":"1.19.6"}\n200';
  const launchd = OpencodeService(
    OpencodeServiceKind.launchd,
    home: '/home/user',
    path: '/home/user/Library/LaunchAgents/dev.remotecli.opencode.plist',
  );
  final managedRestart = OpencodeBootstrap.serviceRestartCommand(
    launchd,
    reload: true,
  );
  final v2Start = OpencodeBootstrap.startCommand(
    binary,
    protocol: OpencodeProtocol.v2,
  );

  group('installed v2.5.1 with a running v1.19.6 server', () {
    late String password;
    late FakeExecutor exec;
    late bool managed;
    late bool restarted;
    late bool failRestart;
    late String sessions;
    late String permissions;
    late String questions;
    late bool busyWorktree;

    setUp(() {
      password = OpencodeBootstrap.generateServerPassword();
      managed = true;
      restarted = false;
      failRestart = false;
      sessions = '{}';
      permissions = '[]';
      questions = '[]';
      busyWorktree = false;
      exec = FakeExecutor((command) {
        if (command == '${shellQuote(binary)} --version') {
          return execOutput('v2.5.1');
        }
        if (command == OpencodeBootstrap.healthCommand) {
          return execOutput(healthy);
        }
        if (command == OpencodeBootstrap.v1SessionStatusCommand) {
          return execOutput('$sessions\n200');
        }
        if (command == OpencodeBootstrap.v1PermissionCommand) {
          return execOutput('$permissions\n200');
        }
        if (command == OpencodeBootstrap.v1QuestionCommand) {
          return execOutput('$questions\n200');
        }
        if (command == OpencodeBootstrap.v1GlobalSessionsCommand()) {
          return execOutput(
            busyWorktree
                ? 'HTTP/1.1 200 OK\r\nX-Next-Cursor: page2\r\n\r\n[]\n200'
                : 'HTTP/1.1 200 OK\r\n\r\n[]\n200',
          );
        }
        if (command ==
            OpencodeBootstrap.v1GlobalSessionsCommand(cursor: 'page2')) {
          return execOutput(
            'HTTP/1.1 200 OK\r\n\r\n'
            '[{"directory":"/home/user/work tree"}]\n200',
          );
        }
        if (command.contains('/session/status?directory=')) {
          expect(
            command,
            contains(Uri.encodeQueryComponent('/home/user/work tree')),
          );
          return execOutput('{"ses_other":{"type":"retry"}}\n200');
        }
        if (command == OpencodeBootstrap.serviceInspectCommand) {
          return execOutput(
            managed ? '${launchd.home}\nlaunchd\n-\n${launchd.path}' : '',
          );
        }
        if (command == managedRestart ||
            command == OpencodeBootstrap.restartCommand) {
          if (failRestart) {
            return execOutput(
              '',
              exitCode: 1,
              stderr: 'manager failed $password',
            );
          }
          restarted = managed;
        }
        if (command == v2Start) restarted = true;
        if (command == OpencodeBootstrap.v2HealthCommand) {
          expect(restarted, isTrue);
          expect(utf8.decode(exec.streamedInput!), contains(password));
          return execOutput('{"version":"2.5.1"}\n200\napplication/json');
        }
        return execOutput('');
      });
    });

    test(
      'reloads the LaunchAgent and reconnects with authenticated v2',
      () async {
        final bootstrap = OpencodeBootstrap(exec);
        await bootstrap.ensureServer(
          knownBinary: binary,
          ensureV2Password: () async => password,
        );
        expect(exec.commands.first, OpencodeBootstrap.healthCommand);
        expect(exec.commands, contains(managedRestart));
        expect(
          exec.commands,
          isNot(contains(OpencodeBootstrap.restartCommand)),
        );
        expect(exec.commands, isNot(contains(v2Start)));
        expect(bootstrap.protocol, OpencodeProtocol.v2);
        expect(bootstrap.update.state, OpencodeUpdateState.current);
        final write = exec.streamedCommands.indexOf(
          OpencodeBootstrap.writePasswordCommand,
        );
        final plist = exec.streamedCommands.indexOf(
          OpencodeBootstrap.serviceFileWriteCommand(launchd.path!, plist: true),
        );
        expect(utf8.decode(exec.streamedInputs[write]!), '$password\n');
        final config = utf8.decode(exec.streamedInputs[plist]!);
        expect(config, contains(opencodePasswordFile));
        expect(config, isNot(contains(password)));
        expect(exec.commands.join('\n'), isNot(contains(password)));
      },
    );

    for (final activity in ['session', 'permission', 'question']) {
      test('keeps speaking v1 when a $activity is pending', () async {
        switch (activity) {
          case 'session':
            sessions = '{"ses_1":{"type":"busy"}}';
          case 'permission':
            permissions = '[{"id":"req_1"}]';
          case 'question':
            questions = '[{"id":"que_1"}]';
        }
        final bootstrap = OpencodeBootstrap(exec);
        await bootstrap.ensureServer(knownBinary: binary);
        expect(bootstrap.protocol, OpencodeProtocol.v1);
        expect(bootstrap.update.state, OpencodeUpdateState.stale);
        expect(bootstrap.update.running, '1.19.6');
        expect(bootstrap.update.installed, '2.5.1');
        expect(
          exec.commands,
          isNot(contains(OpencodeBootstrap.serviceInspectCommand)),
        );
      });
    }

    test(
      'stops and starts an unmanaged listener with the detached command',
      () async {
        managed = false;
        final bootstrap = OpencodeBootstrap(exec);
        await bootstrap.ensureServer(
          knownBinary: binary,
          knownPassword: password,
        );
        expect(
          exec.commands,
          containsAllInOrder([OpencodeBootstrap.restartCommand, v2Start]),
        );
        expect(bootstrap.protocol, OpencodeProtocol.v2);
      },
    );

    test('checks paginated worktree activity before restarting v1', () async {
      busyWorktree = true;
      final bootstrap = OpencodeBootstrap(exec);
      await bootstrap.ensureServer(knownBinary: binary);
      expect(bootstrap.protocol, OpencodeProtocol.v1);
      expect(bootstrap.update.stale, isTrue);
      expect(exec.commands, isNot(contains(managedRestart)));
    });

    test(
      'reports a failed manager restart once and redacts its output',
      () async {
        failRestart = true;
        await expectLater(
          OpencodeBootstrap(exec)
              .ensureServer(knownBinary: binary, knownPassword: password),
          throwsA(
            isA<ConnectionFailure>().having(
              (failure) => failure.detail,
              'details',
              allOf(contains('manager failed'), isNot(contains(password))),
            ),
          ),
        );
        expect(
          exec.commands.where((command) => command == managedRestart),
          hasLength(1),
        );
        expect(exec.commands, isNot(contains(v2Start)));
      },
    );
  });

  test(
    'service restart scripts use their manager before inspecting PIDs',
    () async {
      final home = await Directory('test').absolute.createTemp('opencode-');
      addTearDown(() => home.delete(recursive: true));
      for (final executable in ['launchctl', 'systemctl', 'lsof']) {
        final file = File('${home.path}/$executable');
        await file.writeAsString(
          '#!/bin/sh\n[ "\$1" != print ] || exit 1\n'
          'printf "%s %s\\n" $executable "\$*"\n',
        );
        await Process.run('chmod', ['700', file.path]);
      }
      const systemd = OpencodeService(
        OpencodeServiceKind.systemd,
        unit: 'opencode-remote.service',
      );
      for (final (command, expected) in [
        (managedRestart, ['launchctl bootout', 'launchctl bootstrap']),
        (
          OpencodeBootstrap.serviceRestartCommand(launchd),
          ['launchctl kickstart -k'],
        ),
        (
          OpencodeBootstrap.serviceRestartCommand(systemd, reload: true),
          [
            'systemctl --user daemon-reload',
            'systemctl --user restart opencode-remote.service',
          ],
        ),
      ]) {
        final result = await Process.run(
          '/bin/sh',
          ['-c', command],
          environment: {
            'HOME': home.path,
            'PATH': '${home.path}:/usr/bin:/bin',
          },
        );
        expect(result.exitCode, 0, reason: result.stderr as String);
        expect(
          (result.stdout as String).trim().split('\n'),
          orderedEquals(expected.map(startsWith)),
        );
      }
    },
  );

  test(
    'writes the service password through stdin to an actual mode 0600 file',
    () async {
      final home = await Directory('test').absolute.createTemp('opencode-');
      addTearDown(() => home.delete(recursive: true));
      final password = OpencodeBootstrap.generateServerPassword();
      final process = await Process.start(
        '/bin/sh',
        ['-c', OpencodeBootstrap.writePasswordCommand],
        environment: {'HOME': home.path},
      );
      process.stdin.writeln(password);
      await process.stdin.close();
      final output = await Future.wait([
        utf8.decoder.bind(process.stdout).join(),
        utf8.decoder.bind(process.stderr).join(),
      ]);
      expect(output, ['', '']);
      expect(await process.exitCode, 0);
      final file = File('${home.path}/$opencodePasswordFile');
      expect((await file.stat()).mode & 0x1ff, 0x180);
      expect(await file.readAsString() == '$password\n', isTrue);
      final unit = OpencodeBootstrap.systemdUnit(binary, password: true);
      expect(unit, contains(opencodePasswordFile));
      expect(unit.contains(password), isFalse);
    },
  );

  test('locates an executable absolute path via -lc and stops', () async {
    final exec = FakeExecutor(
      (command) =>
          command.contains('-lc') ? execOutput('$binary\n') : execOutput(''),
    );
    expect(await OpencodeBootstrap(exec).locateBinary(), binary);
    expect(exec.commands, hasLength(2));
    expect(exec.commands.any((command) => command.contains('-lic')), isFalse);
  });

  test(
    'interactive lookup extracts ONLY the markers despite iTerm escapes',
    () async {
      const nvmBinary = '/Users/test/.nvm/versions/node/v20.19.0/bin/opencode';
      final exec = FakeExecutor((command) {
        if (command.contains('-lc')) return execOutput('');
        if (command.contains('-lic')) {
          return execOutput(
            '\x1b]1337;CurrentDir=/wrong/path\x07\r\n'
            '__RC_BEGIN__$nvmBinary\n__RC_END__\x1b]133;D;0\x07',
          );
        }
        expect(command, contains(shellQuote(nvmBinary)));
        expect(command, isNot(contains('1337')));
        return execOutput('');
      });
      expect(await OpencodeBootstrap(exec).locateBinary(), nvmBinary);
    },
  );

  test('rejects relative, missing and non-executable lookup results', () async {
    final exec = FakeExecutor((command) {
      if (command.contains('-lc')) return execOutput('/missing/opencode');
      if (command.contains('-lic')) {
        return execOutput('__RC_BEGIN__opencode__RC_END__');
      }
      if (command == OpencodeBootstrap.probeCommand) {
        return execOutput('/usr/local/bin/opencode\n');
      }
      return execOutput('', exitCode: command.contains('/missing/') ? 1 : 0);
    });
    expect(
      await OpencodeBootstrap(exec).locateBinary(),
      '/usr/local/bin/opencode',
    );
  });

  test('probes paths and chooses newest numeric nvm version', () async {
    final exec = FakeExecutor((command) {
      if (command.contains('-lc') || command.contains('-lic')) {
        return execOutput('');
      }
      if (command == OpencodeBootstrap.probeCommand) {
        return execOutput(
          '/home/test/.nvm/versions/node/v9.9.9/bin/opencode\n'
          '/home/test/.nvm/versions/node/v20.9.0/bin/opencode\n'
          '/home/test/.nvm/versions/node/v20.19.0/bin/opencode\n'
          '/opt/homebrew/bin/opencode\n',
        );
      }
      return execOutput('');
    });
    expect(
      await OpencodeBootstrap(exec).locateBinary(),
      '/home/test/.nvm/versions/node/v20.19.0/bin/opencode',
    );
  });

  test('prefers the binary installed in ~/.opencode/bin', () async {
    final candidate = '/home/test/.opencode/bin/opencode';
    final exec = FakeExecutor((command) {
      if (command.contains('-lc') || command.contains('-lic')) {
        return execOutput('');
      }
      if (command == OpencodeBootstrap.probeCommand) {
        return execOutput('/usr/local/bin/opencode\n$candidate\n');
      }
      return execOutput('', exitCode: command.contains(candidate) ? 0 : 1);
    });
    expect(await OpencodeBootstrap(exec).locateBinary(), candidate);
  });

  test('interactive output without markers is not treated as a path', () async {
    final exec = FakeExecutor(
      (command) =>
          execOutput(command.contains('-lic') ? '/do/not/trust/opencode' : ''),
    );
    await expectLater(
      OpencodeBootstrap(exec).locateBinary(),
      throwsA(
        isA<ConnectionFailure>().having(
          (failure) => failure.code,
          'code',
          ConnectionErrorCode.opencodeMissing,
        ),
      ),
    );
    expect(
      exec.commands.any((command) => command.contains('test -f')),
      isFalse,
    );
  });

  test(
    'missing opencode reports opencodeMissing and never installs it',
    () async {
      final exec = FakeExecutor((_) => execOutput('', exitCode: 1));
      await expectLater(
        OpencodeBootstrap(exec).ensureServer(),
        throwsA(
          isA<ConnectionFailure>().having(
            (failure) => failure.code,
            'code',
            ConnectionErrorCode.opencodeMissing,
          ),
        ),
      );
      expect(exec.commands, hasLength(5));
    },
  );

  test(
    'installer command supports curl and wget and uses a five-minute timeout',
    () async {
      expect(
        OpencodeBootstrap.installCommand('curl'),
        contains('curl -fsSL https://opencode.ai/install | bash'),
      );
      expect(
        OpencodeBootstrap.installCommand('wget'),
        contains('wget -qO- https://opencode.ai/install | bash'),
      );
      expect(
        OpencodeBootstrap.installCommand('curl', home: '/tmp/rc test'),
        contains('export HOME='),
      );
      expect(
        OpencodeBootstrap.installCommand('curl', home: '/tmp/rc test'),
        contains('/tmp/rc test'),
      );
      expect(opencodeInstallTimeout, const Duration(minutes: 5));
    },
  );

  test('install streams output, rediscovers binary and sets timeout', () async {
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.installerToolCommand) {
        return execOutput('curl');
      }
      if (command == OpencodeBootstrap.installCommand('curl')) {
        return execOutput('downloaded\n');
      }
      if (command.contains('-lc')) return execOutput(binary);
      if (command.contains('test -f')) return execOutput('');
      return execOutput('');
    });
    final log = StringBuffer();
    expect(await OpencodeBootstrap(exec).install(onOutput: log.write), binary);
    expect(log.toString(), 'downloaded\n');
    expect(exec.timeouts, contains(opencodeInstallTimeout));
  });

  test(
    'existing healthy server is reused without starting a process',
    () async {
      final exec = FakeExecutor((command) {
        if (command.contains('-lc')) return execOutput(binary);
        if (command == OpencodeBootstrap.healthCommand) {
          return execOutput(healthy);
        }
        return execOutput('');
      });
      final stages = <BootstrapStage>[];
      await OpencodeBootstrap(exec).ensureServer(onStage: stages.add);
      expect(stages, [BootstrapStage.locatingOpencode]);
      expect(
        exec.commands.any((command) => command.contains('nohup')),
        isFalse,
      );
    },
  );

  test(
    'detects the installed CLI protocol from its --version output',
    () async {
      final exec = FakeExecutor((command) {
        if (command == "${shellQuote(binary)} --version") {
          return execOutput('opencode v2.4.4');
        }
        return execOutput('');
      });
      final detected = await OpencodeBootstrap(exec).detectVersion(binary);
      expect(detected.value, '2.4.4');
      expect(detected.protocol, OpencodeProtocol.v2);
    },
  );

  test('v2 health accepts JSON info and uses stdin credentials', () async {
    final password = OpencodeBootstrap.generateServerPassword();
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.v2HealthCommand) {
        return execOutput('{"version":"2.4.4"}\n200\napplication/json');
      }
      return execOutput('');
    });
    final bootstrap = OpencodeBootstrap(exec, startTimeout: Duration.zero);
    await bootstrap.ensureServer(
      knownBinary: binary,
      knownVersion: OpencodeVersion.parseOutput('opencode v2.4.4'),
      knownPassword: password,
    );
    expect(bootstrap.protocol, OpencodeProtocol.v2);
    expect(bootstrap.detectedVersion?.value, '2.4.4');
    expect(exec.streamedCommand, OpencodeBootstrap.v2HealthCommand);
    expect(utf8.decode(exec.streamedInput!), contains(password));
    expect(exec.commands.join('\n'), isNot(contains(password)));
  });

  test(
    'reuses the remote v2 credential even when the disk version is unreadable',
    () async {
      final password = OpencodeBootstrap.generateServerPassword();
      var healthCalls = 0;
      final exec = FakeExecutor((command) {
        if (command == OpencodeBootstrap.readPasswordCommand) {
          return execOutput('$password\n');
        }
        if (command == OpencodeBootstrap.v2HealthCommand) {
          return execOutput(
            ++healthCalls == 1
                ? '{}\n401\napplication/json'
                : '{"version":"2.5.1"}\n200\napplication/json',
          );
        }
        if (command.endsWith(' --version')) return execOutput('unavailable');
        return execOutput('');
      });
      final bootstrap = OpencodeBootstrap(exec);
      await bootstrap.ensureServer(knownBinary: binary);
      expect(bootstrap.protocol, OpencodeProtocol.v2);
      expect(bootstrap.update.state, OpencodeUpdateState.unknown);
      expect(utf8.decode(exec.streamedInput!).contains(password), isTrue);
      expect(
        exec.commands,
        isNot(contains(OpencodeBootstrap.serviceInspectCommand)),
      );
    },
  );

  test('a protocol mismatch above the tested v2 release suggests upgrading the app', () {
    final failure = OpencodeBootstrap.protocolMismatchFailure(
      installedVersion: '2.5.1',
    );
    expect(
      failure.message,
      contains('opencode 2.5.1 mới hơn bản app đã kiểm (≤ $maxTestedOpencode)'),
    );
  });

  test('v2 401 only restarts verified opencode serve and starts with stdin password', () async {
    final password = OpencodeBootstrap.generateServerPassword();
    var healthy = false;
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.v2HealthCommand) {
        return execOutput(
          healthy
              ? '{"version":"2.4.4"}\n200\napplication/json'
              : '{"error":"unauthorized"}\n401\napplication/json',
        );
      }
      if (command == OpencodeBootstrap.v2ListenerCheckCommand ||
          command == OpencodeBootstrap.restartCommand) {
        return execOutput('');
      }
      if (command ==
          OpencodeBootstrap.startCommand(
            binary,
            protocol: OpencodeProtocol.v2,
          )) {
        healthy = true;
      }
      return execOutput('');
    });
    await OpencodeBootstrap(exec).ensureServer(
      knownBinary: binary,
      knownVersion: OpencodeVersion.parseOutput('2.4.4'),
      knownPassword: password,
    );
    expect(
      exec.commands.where(
        (command) => command == OpencodeBootstrap.restartCommand,
      ),
      hasLength(1),
    );
    final startIndex = exec.streamedCommands.indexOf(
      OpencodeBootstrap.startCommand(binary, protocol: OpencodeProtocol.v2),
    );
    expect(startIndex, greaterThanOrEqualTo(0));
    expect(utf8.decode(exec.streamedInputs[startIndex]!), '$password\n');
    expect(exec.commands.join('\n'), isNot(contains(password)));
  });

  test('v2 401 on an unverified listener fails without stopping it', () async {
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.v2HealthCommand) {
        return execOutput('{"error":"unauthorized"}\n401\napplication/json');
      }
      if (command == OpencodeBootstrap.v2ListenerCheckCommand) {
        return execOutput('', exitCode: 73);
      }
      return execOutput('');
    });
    await expectLater(
      OpencodeBootstrap(exec).ensureServer(
        knownBinary: binary,
        knownVersion: OpencodeVersion.parseOutput('2.4.4'),
        knownPassword: OpencodeBootstrap.generateServerPassword(),
      ),
      throwsA(
        isA<ConnectionFailure>().having(
          (failure) => failure.code,
          'code',
          ConnectionErrorCode.opencodeV2PasswordMismatch,
        ),
      ),
    );
    expect(exec.commands, contains(OpencodeBootstrap.v2ListenerCheckCommand));
    expect(exec.commands, isNot(contains(OpencodeBootstrap.restartCommand)));
    expect(
      exec.streamedCommands,
      isNot(
        contains(
          OpencodeBootstrap.startCommand(binary, protocol: OpencodeProtocol.v2),
        ),
      ),
    );
  });

  test('v2 HTML health is reported as a protocol mismatch', () async {
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.v2HealthCommand) {
        return execOutput('<html>web ui</html>\n200\ntext/html');
      }
      return execOutput('');
    });
    await expectLater(
      OpencodeBootstrap(exec).ensureServer(
        knownBinary: binary,
        knownVersion: OpencodeVersion.parseOutput('2.4.4'),
        knownPassword: OpencodeBootstrap.generateServerPassword(),
      ),
      throwsA(
        isA<ConnectionFailure>().having(
          (failure) => failure.code,
          'code',
          ConnectionErrorCode.opencodeProtocolMismatch,
        ),
      ),
    );
    expect(
      exec.streamedCommands,
      isNot(
        contains(
          OpencodeBootstrap.startCommand(binary, protocol: OpencodeProtocol.v2),
        ),
      ),
    );
  });

  test('v2 health timeout shares the one-restart recovery budget', () async {
    var now = DateTime.utc(2026);
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.v2HealthCommand) {
        throw TimeoutException('test timeout');
      }
      return execOutput('');
    });
    await expectLater(
      OpencodeBootstrap(
        exec,
        startTimeout: const Duration(seconds: 1),
        recoveryTimeout: const Duration(seconds: 1),
        pollInterval: const Duration(milliseconds: 500),
        now: () => now,
        delay: (duration) async => now = now.add(duration),
      ).ensureServer(
        knownBinary: binary,
        knownVersion: OpencodeVersion.parseOutput('2.4.4'),
        knownPassword: OpencodeBootstrap.generateServerPassword(),
      ),
      throwsA(
        isA<ConnectionFailure>().having(
          (failure) => failure.code,
          'code',
          ConnectionErrorCode.opencodeUnresponsive,
        ),
      ),
    );
    expect(
      exec.commands.where(
        (command) => command == OpencodeBootstrap.restartCommand,
      ),
      hasLength(1),
    );
    expect(
      exec.streamedCommands.where(
        (command) =>
            command ==
            OpencodeBootstrap.startCommand(
              binary,
              protocol: OpencodeProtocol.v2,
            ),
      ),
      hasLength(1),
    );
  });

  test('v2 password output is filtered from startup diagnostics', () async {
    final password = OpencodeBootstrap.generateServerPassword();
    final exec = FakeExecutor((command) {
      if (command == OpencodeBootstrap.v2HealthCommand) {
        return execOutput('{"version":"2.4.4"}\n503\napplication/json');
      }
      if (command == OpencodeBootstrap.logCommand) {
        return execOutput('ordinary log\nserver password $password\nlast line');
      }
      if (command ==
          OpencodeBootstrap.startCommand(
            binary,
            protocol: OpencodeProtocol.v2,
          )) {
        return execOutput('', stderr: 'server password $password');
      }
      return execOutput('');
    });
    try {
      await OpencodeBootstrap(exec, startTimeout: Duration.zero).ensureServer(
        knownBinary: binary,
        knownVersion: OpencodeVersion.parseOutput('2.4.4'),
        knownPassword: password,
      );
      fail('Expected startup to fail while health remains unavailable.');
    } on ConnectionFailure catch (failure) {
      expect(failure.detail, isNot(contains(password)));
      expect(failure.detail, isNot(contains('server password')));
    }
  });

  test('starts a server and polls until HTTP 200 with healthy true', () async {
    var healthCalls = 0;
    var now = DateTime.utc(2026);
    final exec = FakeExecutor((command) {
      if (command.contains('-lc')) return execOutput(binary);
      if (command == OpencodeBootstrap.healthCommand) {
        healthCalls++;
        return execOutput(switch (healthCalls) {
          1 => '{"healthy":true}\n503',
          2 => '{"healthy":false}\n200',
          _ => healthy,
        });
      }
      return execOutput('');
    });
    final stages = <BootstrapStage>[];
    await OpencodeBootstrap(
      exec,
      now: () => now,
      delay: (duration) async {
        now = now.add(duration);
      },
    ).ensureServer(onStage: stages.add);
    expect(healthCalls, 3);
    expect(stages, [
      BootstrapStage.locatingOpencode,
      BootstrapStage.startingServer,
    ]);
    final command = exec.commands.singleWhere(
      (command) => command.contains('nohup'),
    );
    expect(
      command,
      contains('serve --hostname 127.0.0.1 --port $opencodeRemotePort'),
    );
    expect(command, contains('opencode.log 2>&1 < /dev/null &'));
  });

  test(
    'startup deadline retains health diagnostics and final 20 log lines',
    () async {
      final startedAt = DateTime.utc(2026);
      var now = startedAt;
      final exec = FakeExecutor((command) {
        if (command.contains('-lc')) return execOutput(binary);
        if (command == OpencodeBootstrap.logCommand) {
          return execOutput(List.generate(30, (i) => 'log $i').join('\n'));
        }
        if (command == OpencodeBootstrap.healthCommand) {
          return execOutput('not JSON\n200');
        }
        return execOutput('');
      });
      await expectLater(
        OpencodeBootstrap(
          exec,
          now: () => now,
          delay: (duration) async {
            now = now.add(duration);
          },
        ).ensureServer(),
        throwsA(
          isA<ConnectionFailure>()
              .having(
                (failure) => failure.code,
                'code',
                ConnectionErrorCode.opencodeUnhealthy,
              )
              .having(
                (failure) => failure.detail,
                'health diagnostics',
                contains('FormatException'),
              )
              .having(
                (failure) => failure.details,
                'last log',
                endsWith('log 29'),
              ),
        ),
      );
      expect(now.difference(startedAt), const Duration(seconds: 15));
    },
  );

  test('health exec timeouts trigger only one restart within the recovery deadline', () async {
    var now = DateTime.utc(2026);
    final exec = FakeExecutor((command) {
      if (command.contains('-lc')) return execOutput(binary);
      if (command == OpencodeBootstrap.healthCommand) {
        throw TimeoutException('test');
      }
      return execOutput('');
    });
    await expectLater(
      OpencodeBootstrap(
        exec,
        now: () => now,
        delay: (duration) async {
          now = now.add(duration);
        },
      ).ensureServer(),
      throwsA(
        isA<ConnectionFailure>().having(
          (failure) => failure.code,
          'code',
          ConnectionErrorCode.opencodeUnresponsive,
        ),
      ),
    );
    expect(
      exec.timeouts,
      everyElement(lessThanOrEqualTo(const Duration(seconds: 30))),
    );
    expect(
      exec.commands.where(
        (command) => command == OpencodeBootstrap.restartCommand,
      ),
      hasLength(1),
    );
  });

  test(
    'probe and detached startup commands are valid POSIX shell scripts',
    () async {
      for (final command in [
        OpencodeBootstrap.probeCommand,
        OpencodeBootstrap.startCommand(r"/home/a b/o'c/$(literal)/opencode"),
        OpencodeBootstrap.startCommand(
          r"/home/a b/o'c/$(literal)/opencode",
          protocol: OpencodeProtocol.v2,
        ),
      ]) {
        // Validate the inner script too: sh -n alone does not parse -c strings
        // nested inside the outer /bin/sh invocation.
        final arguments = await Process.run('/bin/sh', [
          '-c',
          'set -- ${command.substring('/bin/sh '.length)}; printf \'%s\' "\$2"',
        ]);
        final syntax = await Process.run('/bin/sh', [
          '-n',
          '-c',
          arguments.stdout as String,
        ]);
        expect(syntax.exitCode, 0, reason: syntax.stderr as String);
      }
    },
  );

  test(
    'shell quoting keeps spaces, quotes and shell expansions literal',
    () async {
      const value = r"/home/a b/o'c/$(command)/opencode";
      final result = await Process.run('/bin/sh', [
        '-c',
        "printf '%s' ${shellQuote(value)}",
      ]);
      expect(result.exitCode, 0);
      expect(result.stdout, value);
    },
  );
}
