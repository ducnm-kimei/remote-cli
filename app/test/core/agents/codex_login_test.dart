import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/agents/codex_backend.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';
import 'cli_login_test.dart' show LoginSsh, LoginPty, flushLogin;

String generatedDeviceCode() {
  const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  final random = Random.secure();
  String part() =>
      List.generate(4, (_) => alphabet[random.nextInt(alphabet.length)]).join();
  return '${part()}-${part()}';
}

String deviceBanner(String code) =>
    '\nFollow these steps to sign in with ChatGPT using device code authorization:\n'
    '\n1. Open this link in your browser and sign in to your account\n'
    '   \x1b[94m$codexDeviceLoginUrl\x1b[0m\n'
    '\n2. Enter this one-time code \x1b[90m(expires in 15 minutes)\x1b[0m\n'
    '   \x1b[94m$code\x1b[0m\n\n';

class CodexLoginSsh extends LoginSsh {
  int checks = 0;
  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    checks++;
    commands.add(command);
    if (failStatus) throw StateError('Fixture status failure');
    return execOutput(
      '',
      exitCode: loggedIn == false ? 1 : 0,
      stderr: loggedIn == null
          ? 'Unknown future auth output'
          : loggedIn!
          ? 'Logged in using ChatGPT'
          : 'Not logged in',
    );
  }
}

void main() {
  late CodexLoginSsh ssh;
  late CliLoginFlow flow;
  setUp(() {
    ssh = CodexLoginSsh();
    flow = CliLoginFlow(
      AgentBackendId.codex,
      '/remote/codex',
      CliLoginService(
        ssh,
        loadScript: () =>
            throw StateError('Codex setup must not depend on a bridge upload'),
      ),
    );
    addTearDown(flow.dispose);
  });

  test('direct SSH status/device auth works independently of an old bridge and no API key command exists', () async {
    await flow.check();
    expect(flow.state.phase, CliLoginPhase.choosing);
    await flow.start();
    expect(flow.timeout, const Duration(minutes: 15));
    expect(ssh.commands.last, contains('login --device-auth'));
    expect(
      ssh.commands.any((c) => c.contains('rc_bridge') || c.contains('upload')),
      isFalse,
    );
    await expectLater(
      flow.service.saveKey(AgentBackendId.codex, '/remote/codex', ''),
      throwsUnsupportedError,
    );
    flow.chooseLogin();
    await flow.saveKey('');
    expect(flow.state.error, contains('ChatGPT'));
  });

  test('split ANSI banner publishes device code only as transient UI data; success needs status confirmation', () async {
    final code = generatedDeviceCode();
    final parser = LoginOutput(backendId: AgentBackendId.codex);
    for (final character in deviceBanner(code).split('')) {
      parser.add(character);
      expect(parser.display.contains(code), isFalse);
    }
    expect(parser.deviceCode == code, isTrue);
    expect(parser.url.toString(), codexDeviceLoginUrl);
    expect(parser.awaitingCode, isFalse);
    await flow.start();
    final pty = ssh.ptys.single;
    pty.emit(deviceBanner(code));
    await flushLogin();
    expect(flow.state.deviceCode == code, isTrue);
    expect(flow.state.output.contains(code), isFalse);
    await flow.submitCode(code);
    await flow.sendControl('\r');
    expect(pty.writes, isEmpty);
    ssh.loggedIn = true;
    pty.emit('Successfully logged in\n');
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.loggedIn);
    expect(flow.state.deviceCode, isNull);
    expect(pty.closed, isTrue);
    expect(ssh.checks, 1);
    expect(ssh.commands.any((c) => c.contains(code)), isFalse);
  });

  test('success text alone cannot authenticate Codex', () async {
    await flow.start();
    ssh.ptys.single.emit('Successfully logged in\n');
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.failed);
    expect(flow.state.deviceCode, isNull);
  });

  test(
    'cancel clears the code, closes only its PTY, and permits retry',
    () async {
      final other = LoginPty();
      addTearDown(other.close);
      await flow.start();
      ssh.ptys.single.emit(deviceBanner(generatedDeviceCode()));
      await flushLogin();
      flow.chooseLogin();
      expect(flow.state.deviceCode, isNull);
      expect(ssh.ptys.single.closed, isTrue);
      expect(other.closed, isFalse);
      await flow.start();
      expect(ssh.ptys, hasLength(2));
      flow.skip();
      expect(ssh.ptys.last.closed, isTrue);
    },
  );

  test('late PTY after cancel cannot restore a code or login', () async {
    ssh.openGate = Completer<SshPtySession>();
    final starting = flow.start();
    await flushLogin();
    flow.chooseLogin();
    final late = LoginPty();
    ssh.openGate!.complete(late);
    await starting;
    expect(late.closed, isTrue);
    expect(flow.state.phase, CliLoginPhase.choosing);
    expect(flow.state.deviceCode, isNull);
  });

  test(
    'CLI expiry and local deadline clear codes and permit a fresh attempt',
    () async {
      await flow.start();
      ssh.ptys.single.emit(deviceBanner(generatedDeviceCode()));
      ssh.ptys.single.emit(
        'Error logging in with device code: device auth timed out after 15 minutes\n',
      );
      await flushLogin();
      expect(flow.state.phase, CliLoginPhase.failed);
      expect(flow.state.error, contains('hết hạn'));
      expect(flow.state.deviceCode, isNull);
      expect(ssh.ptys.single.closed, isTrue);
      final timed = CliLoginFlow(
        AgentBackendId.codex,
        '/remote/codex',
        flow.service,
        timeout: const Duration(milliseconds: 10),
      );
      addTearDown(timed.dispose);
      await timed.start();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(timed.state.error, contains('hết hạn'));
      expect(timed.state.deviceCode, isNull);
      await flow.start();
      expect(flow.state.phase, CliLoginPhase.running);
    },
  );

  test('only the exact OpenAI device URL can open; unfamiliar banners disclose no code', () {
    for (final value in [
      codexDeviceLoginUrl,
      'https://auth.openai.com/codex/device?code=fixture',
      'https://auth.openai.com/codex/device#fragment',
      'https://auth.openai.com/codex/device/other',
      'https://auth.openai.com.evil.invalid/codex/device',
      'http://auth.openai.com/codex/device',
      'https://name@auth.openai.com/codex/device',
      'https://auth.openai.com:444/codex/device',
      'https://claude.ai/login',
    ]) {
      expect(
        isCompleteLoginUrl(Uri.parse(value), backendId: AgentBackendId.codex),
        value == codexDeviceLoginUrl,
      );
    }
    final code = generatedDeviceCode();
    final output = LoginOutput(backendId: AgentBackendId.codex)
      ..add('$codexDeviceLoginUrl\nUnknown banner\n$code\n');
    expect(output.deviceCode, isNull);
    expect(output.display.contains(code), isFalse);
  });
}
