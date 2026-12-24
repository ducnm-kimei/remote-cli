import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/rcc_installer.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

class _Executor implements RemoteExecutor, RemoteStreamExecutor {
  _Executor(this.reply);

  final ExecResult reply;
  final calls = <(String, String)>[];

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async => reply;

  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  }) async {
    calls.add((command, utf8.decode(stdin ?? const [])));
    return reply;
  }
}

ExecResult _result(String stdout, [int exitCode = 0]) =>
    ExecResult(stdout: stdout, stderr: '', exitCode: exitCode);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('rcc ships as an app asset', () async {
    expect(await rootBundle.loadString(rccAsset), contains('def setup('));
  });

  test('install uploads the script over stdin and reads the status', () async {
    final executor = _Executor(
      _result(
        '{"installed":true,"conflict":false,"inPath":false,"aliases":{"claude":"user"}}\n',
      ),
    );
    final status = await RccInstaller(
      executor,
      loadScript: () async => 'print(1)',
    ).install();
    expect(executor.calls.single, (RccInstaller.installCommand, 'print(1)'));
    expect(status.installed, isTrue);
    expect(status.aliases, {'claude': 'user'});
    expect(status.problem, contains('PATH'));
  });

  test('failures are reported, never thrown', () async {
    for (final executor in [
      _Executor(_result('', 1)),
      _Executor(_result('not json')),
    ]) {
      final status = await RccInstaller(
        executor,
        loadScript: () async => '',
      ).install();
      expect(status.problem, contains('Chưa cài được rcc'));
    }
    final missing = await RccInstaller(
      _Executor(_result('{}')),
      loadScript: () async => throw StateError('no asset'),
    ).install();
    expect(missing.error, 'failed');
  });

  test('aliases change only through the explicit call', () async {
    final executor = _Executor(_result('{"installed":true,"inPath":true}'));
    final installer = RccInstaller(executor, loadScript: () async => '');
    await installer.setAliases(true);
    await installer.setAliases(false);
    expect(executor.calls.map((call) => call.$1), [
      RccInstaller.setupCommand('alias-on'),
      RccInstaller.setupCommand('alias-off'),
    ]);
  });
}
