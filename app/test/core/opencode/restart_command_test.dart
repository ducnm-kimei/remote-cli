import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';

void main() {
  Future<ProcessResult> runScript(
    String command, {
    String pids = '42',
    String services = '',
  }) => Process.run('/bin/sh', [
    '-c',
    '''
lsof() { printf '%s\\n' ${shellQuote(pids)}; }
ps() { printf '%s\\n' ${shellQuote(command)}; }
kill() { case "\$1" in -0) return 1 ;; *) printf 'KILL %s\\n' "\$*" ;; esac; }
launchctl() { return 1; }
systemctl() { return 1; }
$services
${OpencodeBootstrap.restartScript}
''',
  ]);

  for (final command in [
    '/bin/opencode serve --hostname 127.0.0.1 --port 4096',
    '/bin/opencode serve --port=4096',
    '/usr/bin/node /usr/local/bin/opencode serve --port 4096',
  ]) {
    test('only signals a verified opencode listener: $command', () async {
      final result = await runScript(command);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('PID=42'));
      expect(result.stdout, contains('KILL 42'));
    });
  }

  for (final command in [
    'python server.py --port 4096',
    'python --label opencode serve --port 4096',
    '/bin/not-opencode serve --port 4096',
    '/bin/opencode run serve --port 4096',
    '/bin/opencode serve --port 40960',
    '/bin/opencode serve --title 4096',
  ]) {
    test('refuses foreign or ambiguous listener: $command', () async {
      final result = await runScript(command);
      expect(result.exitCode, 73);
      expect(result.stdout, isNot(contains('KILL')));
      expect(result.stderr, contains('Không dừng tiến trình lạ'));
    });
  }

  test(
    'no listener is a normal startup, without signalling anything',
    () async {
      final result = await runScript('', pids: '');
      expect(result.exitCode, 0);
      expect(result.stdout, isNot(contains('KILL')));
    },
  );

  for (final service in ['launchctl', 'systemctl']) {
    test('uses $service only when its MainPID owns the verified listener', () async {
      final services = service == 'launchctl'
          ? r'''launchctl() { case "$1" in print) printf '  pid = 42\n' ;; kickstart) printf RESTART ;; esac; }'''
          : r'''systemctl() { case "$2" in show) printf 42 ;; restart) printf RESTART ;; esac; }''';
      final result = await runScript(
        '/bin/opencode serve --port 4096',
        services: services,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('RESTART'));
      expect(result.stdout, isNot(contains('KILL')));
    });
  }

  test('all PIDs are validated before any process is stopped', () async {
    final result = await runScript(
      '/bin/opencode serve --port 4096',
      pids: '42\n43',
      services: r'''
ps() { if [ "$2" = 43 ]; then printf python; else printf '/bin/opencode serve --port 4096'; fi; }
''',
    );
    expect(result.exitCode, 73);
    expect(result.stdout, isNot(contains('KILL')));
  });
}
