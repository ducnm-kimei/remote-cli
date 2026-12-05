import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';

class LoginPty implements SshPtySession {
  final controller = StreamController<List<int>>();
  final exited = Completer<int>();
  final writes = <String>[];
  bool closed = false;
  void emit(String text) => controller.add(utf8.encode(text));
  @override
  Stream<List<int>> get output => controller.stream;
  @override
  Future<int> get exitCode => exited.future;
  @override
  Future<void> write(List<int> bytes) async => writes.add(utf8.decode(bytes));
  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!exited.isCompleted) exited.complete(0);
    unawaited(controller.close());
  }
}

class LoginSsh extends FakeSshConnection implements SshPtyConnection {
  bool? loggedIn = false;
  bool apiKey = false;
  bool failStatus = false;
  String? receivedKey;
  String? injectedError;
  final commands = <String>[];
  final ptys = <LoginPty>[];
  Completer<SshPtySession>? openGate;
  Completer<ExecResult>? statusGate;

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    commands.add(command);
    if (statusGate case final gate?) return gate.future;
    if (failStatus) throw StateError(injectedError ?? 'status unavailable');
    return ExecResult(
      stdout: jsonEncode({
        'loggedIn': loggedIn,
        'method': apiKey ? 'apiKey' : 'account',
      }),
      stderr: '',
      exitCode: 0,
    );
  }

  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String) onOutput,
  }) async {
    commands.add(command);
    if (command.contains('--auth-action save')) {
      receivedKey = utf8.decode(stdin!);
      loggedIn = true;
      apiKey = true;
      // Even a misbehaving helper must not enter the installer operation log.
      onOutput(receivedKey!);
    }
    return execOutput('changed');
  }

  @override
  Future<SshPtySession> openPty(String command) async {
    commands.add(command);
    if (openGate case final gate?) return gate.future;
    final pty = LoginPty();
    ptys.add(pty);
    return pty;
  }
}

String generatedCredential() =>
    base64UrlEncode(List.generate(32, (_) => Random.secure().nextInt(256)))
        .replaceAll('=', '');

Future<void> flushLogin() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late LoginSsh ssh;
  late CliLoginFlow flow;
  setUp(() {
    ssh = LoginSsh();
    flow = CliLoginFlow(
      AgentBackendId.claude,
      '/remote/bin/claude',
      CliLoginService(ssh, loadScript: () async => '# bridge fixture'),
    );
    addTearDown(() => flow.dispose());
  });

  test(
    'three verdicts only ask for login after an explicit loggedOut',
    () async {
      for (final (value, phase, canContinue) in [
        (null, CliLoginPhase.unknown, true),
        (false, CliLoginPhase.choosing, false),
        (true, CliLoginPhase.loggedIn, true),
      ]) {
        ssh.loggedIn = value;
        await flow.check();
        expect(flow.state.phase, phase);
        expect(flow.state.canContinue, canContinue);
      }
      ssh.failStatus = true;
      ssh.injectedError = generatedCredential();
      await flow.check();
      expect(flow.state.phase, CliLoginPhase.unknown);
      expect(flow.state.canContinue, isTrue);
      expect(flow.state.error, isNull);
    },
  );

  test('cached login stays complete while checking and a new auth error wins over the probe', () async {
    flow.dispose();
    flow = CliLoginFlow(
      AgentBackendId.claude,
      '/remote/claude',
      CliLoginService(ssh, loadScript: () async => '# fixture'),
      previouslyLoggedIn: true,
    );
    ssh.statusGate = Completer<ExecResult>();
    final checking = flow.check();
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.loggedIn);
    expect(flow.state.rechecking, isTrue);
    expect(flow.state.canContinue, isTrue);
    flow.chooseLogin();
    ssh.statusGate!.complete(execOutput('{"loggedIn":true}'));
    await checking;
    expect(flow.state.phase, CliLoginPhase.choosing);
  });

  test(
    'verification errors and unknown status also leave chat available',
    () async {
      ssh.loggedIn = null;
      await flow.verify();
      expect(flow.state.phase, CliLoginPhase.unknown);
      expect(flow.state.canContinue, isTrue);
      ssh.failStatus = true;
      await flow.verify();
      expect(flow.state.phase, CliLoginPhase.unknown);
      expect(flow.state.canContinue, isTrue);
    },
  );

  test('PTY strips split ANSI, detects URL and prompt, sends code and rechecks auth', () async {
    await flow.check();
    expect(flow.state.phase, CliLoginPhase.choosing);
    await flow.start();
    final pty = ssh.ptys.single;
    pty.emit('\x1b[3');
    pty.emit('2mOpen https://claude.ai/oauth/');
    await flushLogin();
    expect(flow.state.url, isNull);
    pty.emit('authorize?state=fixture\x1b[0m\nPaste code: ');
    await flushLogin();
    expect(flow.state.url?.host, 'claude.ai');
    expect(flow.state.url?.queryParameters['state'], 'fixture');
    expect(flow.state.awaitingCode, isTrue);
    expect(flow.state.output, isNot(contains('\x1b')));
    expect(flow.state.output, isNot(contains('state=fixture')));
    final code = generatedCredential();
    await flow.submitCode(' $code ');
    expect(pty.writes.single == '$code\r', isTrue);
    pty.emit(code.substring(0, 8));
    await flushLogin();
    expect(flow.state.output, isNot(contains(code.substring(0, 8))));
    pty.emit('${code.substring(8)}\n');
    ssh.loggedIn = true;
    pty.emit('Login successful\n');
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.loggedIn);
    expect(pty.closed, isTrue);
    expect(flow.state.output, isEmpty);
    expect(
      ssh.commands.where((c) => c.contains('--auth-action status')),
      hasLength(2),
    );
    expect(ssh.commands.any((c) => c.contains(code)), isFalse);
  });

  test('success output alone cannot mark a backend logged in', () async {
    await flow.start();
    ssh.ptys.single.emit('Login successful\n');
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.failed);
    expect(flow.state.error, contains('chưa lưu đăng nhập'));
  });

  test('errors never expose PTY tokens, codes or raw exception details; retry works', () async {
    await flow.start();
    final value = generatedCredential();
    ssh.ptys.single.emit('token=$value\nLogin failed: $value\n');
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.failed);
    expect(
      '${flow.state.output}${flow.state.error}${flow.state.detail}'.contains(
        value,
      ),
      isFalse,
    );
    await flow.start();
    expect(ssh.ptys, hasLength(2));
    ssh.loggedIn = true;
    ssh.ptys.last.emit('Login successful\n');
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.loggedIn);
  });

  test('timeout closes PTY and permits a fresh login', () async {
    flow.dispose();
    flow = CliLoginFlow(
      AgentBackendId.antigravity,
      '/remote/bin/agy',
      CliLoginService(ssh, loadScript: () async => '# fixture'),
      timeout: const Duration(milliseconds: 20),
    );
    await flow.start();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(flow.state.phase, CliLoginPhase.failed);
    expect(flow.state.error, contains('quá thời gian'));
    expect(ssh.ptys.single.closed, isTrue);
    await flow.start();
    expect(flow.state.phase, CliLoginPhase.running);
  });

  test('skip cancels late PTY open, ignores output, and preserves not-logged-in label', () async {
    ssh.openGate = Completer<SshPtySession>();
    final opening = flow.start();
    await flushLogin();
    flow.skip();
    final latePty = LoginPty();
    ssh.openGate!.complete(latePty);
    await opening;
    expect(latePty.closed, isTrue);
    expect(flow.state.phase, CliLoginPhase.skipped);
    expect(flow.state.label, 'Chưa đăng nhập');
    expect(flow.state.canContinue, isTrue);
  });

  test(
    'API key is sent only via stdin and kept out of commands and diagnostics',
    () async {
      await flow.check();
      final key = generatedCredential();
      await flow.saveKey(key);
      expect(ssh.receivedKey == key, isTrue);
      expect(ssh.commands.any((c) => c.contains(key)), isFalse);
      expect(
        '${flow.state.output}${flow.state.detail}${flow.state.error}'.contains(
          key,
        ),
        isFalse,
      );
      expect(flow.state.phase, CliLoginPhase.loggedIn);
      expect(flow.state.apiKey, isTrue);
    },
  );

  test('URL validation rejects shell schemes, userinfo, suffix spoofing, non-TLS and custom ports', () {
    final output = LoginOutput();
    for (final value in [
      'http://claude.ai/login',
      'https://claude.ai.evil.invalid/login',
      'https://name@claude.ai/login',
      'https://claude.ai:444/login',
      'file:///private',
      'javascript:alert(1)',
    ]) {
      output.add('$value\n');
      expect(output.url, isNull);
    }
    output.add(
      '\x1b]0;hidden title\x07https://accounts.google.com/o/oauth2/auth\n',
    );
    expect(output.url?.host, 'accounts.google.com');
    expect(output.display, isNot(contains('hidden title')));
  });

  test(
    'split terminal queries are answered without rendering control sequences',
    () {
      final responses = <String>[];
      final output = LoginOutput(onTerminalQuery: responses.add);
      output.add('\x1b[6');
      output.add('n\x1b[c\x1b]11;?\x07Paste code: ');
      expect(responses, [
        '\x1b[1;1R',
        '\x1b[?1;2c',
        '\x1b]11;rgb:0000/0000/0000\x07',
      ]);
      expect(output.display, contains('Paste'));
      expect(output.display, isNot(contains('\x1b')));
      expect(output.awaitingCode, isTrue);
    },
  );
}
