import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/codex_backend.dart';
import 'package:remote_cli/core/agents/installable_backend.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';

class CodexExecutor extends FakeExecutor {
  CodexExecutor() : super((_) => throw StateError('Unexpected command'));
  bool installed = false;
  String version = 'codex-cli 0.161.0';
  int versionExit = 0;
  int installExit = 0;
  String installError = 'Fixture download failed';
  int installations = 0;
  ExecResult status = execOutput('', stderr: 'Logged in using ChatGPT');
  final observed = <String>[];

  ExecResult answer(String command) {
    observed.add(command);
    if (command == const CodexBackend().lookupCommand) {
      return installed
          ? execOutput(
              '__RC_BINARY__/remote/home with spaces/.local/bin/codex\n',
            )
          : execOutput('', exitCode: 1);
    }
    if (command.endsWith(' --version')) {
      return execOutput(version, exitCode: versionExit);
    }
    if (command.endsWith(' login status')) return status;
    if (command == const CodexBackend().installCommand) {
      installations++;
      if (installExit != 0) {
        return execOutput(
          'Fixture progress\n',
          exitCode: installExit,
          stderr: installError,
        );
      }
      installed = true;
      return execOutput('Fixture download\nFixture installed\n');
    }
    throw StateError('Unexpected fixture command');
  }

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async => answer(command);

  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String) onOutput,
  }) async {
    final result = answer(command);
    onOutput(result.stdout);
    onOutput(result.stderr);
    return result;
  }
}

void main() {
  const backend = CodexBackend();
  test('missing Codex only does lookup; known version and stderr ChatGPT status are detected', () async {
    final ssh = CodexExecutor();
    expect((await backend.detect(ssh)).availability, AgentAvailability.missing);
    expect(ssh.observed, [backend.lookupCommand]);
    expect(ssh.installations, 0);
    ssh.installed = true;
    final detected = await backend.detect(ssh);
    expect(detected.version, minSupportedCodex);
    expect(detected.login, AgentLoginStatus.loggedIn);
    expect(detected.availability, AgentAvailability.installed);
    expect(detected.ready, isFalse);
    expect(backend.supportsControl, isFalse);
    expect(detected.detail, codexSetupOnly);
    expect(
      ssh.observed,
      contains("'/remote/home with spaces/.local/bin/codex' --version"),
    );
    expect(await backend.open(FakeSshConnection()), isNull);
  });

  test('old, prerelease, unrelated or failed version never probes auth or enables control', () async {
    for (final (version, exit) in [
      ('codex-cli 0.160.0', 0),
      ('codex-cli 0.161.0-alpha.1', 0),
      ('different-cli 0.161.0', 0),
      ('codex-cli 0.161.0', 1),
    ]) {
      final ssh = CodexExecutor()
        ..installed = true
        ..version = version
        ..versionExit = exit;
      final state = await backend.detect(ssh);
      expect(state.installed, isTrue);
      expect(state.availability, AgentAvailability.failed);
      expect(state.error, isNotEmpty);
      expect(ssh.observed.any((c) => c.endsWith(' login status')), isFalse);
    }
  });

  test('auth parser requires the known ChatGPT verdict and never treats a failing command as logged in', () {
    for (final (result, expected) in [
      (execOutput('Logged in using ChatGPT'), AgentLoginStatus.loggedIn),
      (
        execOutput('', stderr: 'Logged in using ChatGPT'),
        AgentLoginStatus.loggedIn,
      ),
      (
        execOutput('', exitCode: 1, stderr: 'Not logged in'),
        AgentLoginStatus.loggedOut,
      ),
      (execOutput('Logged in using an API key'), AgentLoginStatus.loggedOut),
      (
        execOutput('Logged in using workload identity'),
        AgentLoginStatus.loggedOut,
      ),
      (
        execOutput('Logged in using ChatGPT', exitCode: 1),
        AgentLoginStatus.unknown,
      ),
      (execOutput('Future auth renderer'), AgentLoginStatus.unknown),
    ]) {
      expect(parseCodexLoginStatus(result), expected);
    }
  });

  test('standalone installation streams progress, validates version and reruns without another download', () async {
    final ssh = CodexExecutor();
    final output = <String>[];
    final state = await backend.install(ssh, onOutput: output.add);
    expect(state.installed, isTrue);
    expect(state.version, minSupportedCodex);
    expect(output.join(), contains('Fixture installed'));
    expect(ssh.observed.last, endsWith(' login status'));
    await backend.install(ssh, onOutput: output.add);
    expect(ssh.installations, 1);
    expect(
      backend.installScript,
      contains('https://chatgpt.com/codex/install.sh'),
    );
    expect(backend.installScript, contains('CODEX_NON_INTERACTIVE=1'));
    expect(backend.binaryName, 'codex');
    expect(
      const InstallableBackend(AgentBackendId.claude).binaryName,
      'claude',
    );
    expect(
      const InstallableBackend(AgentBackendId.antigravity).binaryName,
      'agy',
    );
  });

  test(
    'download error and missing prerequisite are actionable and retryable',
    () async {
      for (final (exit, error) in [
        (1, 'Fixture network error'),
        (20, 'Cần curl hoặc wget; không cần Node hoặc sudo'),
      ]) {
        final ssh = CodexExecutor()
          ..installExit = exit
          ..installError = error;
        await expectLater(
          backend.install(ssh, onOutput: (_) {}),
          throwsA(
            isA<AgentInstallFailure>().having(
              (e) => e.detail,
              'detail',
              contains(error),
            ),
          ),
        );
        expect(ssh.installed, isFalse);
        ssh.installExit = 0;
        expect(
          (await backend.install(ssh, onOutput: (_) {})).installed,
          isTrue,
        );
        expect(ssh.installations, 2);
      }
    },
  );

  test('installer success is rejected when the downloaded executable fails verification', () async {
    final ssh = CodexExecutor()..versionExit = 1;
    await expectLater(
      backend.install(ssh, onOutput: (_) {}),
      throwsA(isA<AgentInstallFailure>()),
    );
  });

  test('installer timeout has a bounded, retryable error', () async {
    final ssh = FakeExecutor((command) {
      if (command == backend.lookupCommand) return execOutput('', exitCode: 1);
      throw TimeoutException('Fixture timeout');
    });
    await expectLater(
      backend.install(ssh, onOutput: (_) {}),
      throwsA(
        isA<AgentInstallFailure>().having(
          (e) => e.message,
          'message',
          contains('5 phút'),
        ),
      ),
    );
  });

  test(
    'installer exit zero without a discoverable binary is not success',
    () async {
      final ssh = FakeExecutor(
        (command) => command == backend.lookupCommand
            ? execOutput('', exitCode: 1)
            : execOutput('Fixture installer exited zero'),
      );
      await expectLater(
        backend.install(ssh, onOutput: (_) {}),
        throwsA(
          isA<AgentInstallFailure>().having(
            (e) => e.message,
            'message',
            contains('chưa tìm thấy Codex'),
          ),
        ),
      );
    },
  );

  test('installer shell detects prerequisites, preserves download failure, and can use wget without Node', () async {
    final fixture = await Directory('test/core/agents')
        .createTemp('.codex-installer-');
    addTearDown(() => fixture.delete(recursive: true));
    Future<void> tool(String name, int exitCode) async {
      final file = File('${fixture.path}/$name');
      await file.writeAsString('#!/bin/sh\nexit $exitCode\n');
      final result = await Process.run('chmod', ['u+x', file.path]);
      expect(result.exitCode, 0);
    }

    Future<ProcessResult> runInstaller() => Process.run('bash', [
      '-o',
      'pipefail',
      '-c',
      'PATH=${shellQuote(fixture.absolute.path)}\n${backend.installScript}',
    ]);
    final missingTar = await runInstaller();
    expect(missingTar.exitCode, 20);
    expect(missingTar.stderr.toString(), contains('Thiếu tar'));
    await tool('tar', 0);
    await tool('mktemp', 0);
    final missingChecksum = await runInstaller();
    expect(missingChecksum.exitCode, 20);
    expect(missingChecksum.stderr.toString(), contains('sha256sum'));
    await tool('sha256sum', 0);
    final missingDownload = await runInstaller();
    expect(missingDownload.exitCode, 20);
    expect(missingDownload.stderr.toString(), contains('curl hoặc wget'));
    await tool('sh', 0);
    await tool('curl', 7);
    expect((await runInstaller()).exitCode, 7);
    await File('${fixture.path}/curl').delete();
    await tool('wget', 0);
    expect((await runInstaller()).exitCode, 0);
    expect(await File('${fixture.path}/node').exists(), isFalse);
  });
}
