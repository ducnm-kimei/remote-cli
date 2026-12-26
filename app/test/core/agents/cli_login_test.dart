import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';
import '../../support/login_url_fixtures.dart';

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
  final ptyWidths = <int>[];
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
  Future<SshPtySession> openPty(
    String command, {
    int width = 120,
    int height = 40,
    String term = 'xterm-256color',
  }) async {
    commands.add(command);
    ptyWidths.add(width);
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
    'login checks and PTY use the separately uploaded auth helper',
    () async {
      await flow.check();
      await flow.start();
      expect(
        ssh.commands.where(
          (command) => command == RcBridgeBootstrap.uploadAuthCommand,
        ),
        hasLength(1),
      );
      expect(ssh.commands, isNot(contains(RcBridgeBootstrap.uploadCommand)));
      expect(
        ssh.commands,
        isNot(contains(RcBridgeBootstrap.uploadManagedCommand)),
      );
      final actions = ssh.commands.where(
        (command) => command.contains('--auth-action'),
      );
      expect(actions, hasLength(2));
      expect(
        actions.every((command) => command.contains('rc_bridge_auth.py')),
        isTrue,
      );
    },
  );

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
    pty.emit('2mOpen ${claudeLoginUrl.substring(0, 31)}');
    await flushLogin();
    expect(flow.state.url, isNull);
    pty.emit('${claudeLoginUrl.substring(31)}\x1b[0m\nPaste code: ');
    await flushLogin();
    expect(flow.state.url?.host, 'claude.ai');
    expect(flow.state.url?.queryParameters['state'], 'fixture');
    expect(flow.state.canOpenUrl, isTrue);
    expect(ssh.ptyWidths.single, 1000);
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

  test('short Claude login submits the code to its own account PTY', () async {
    final other = CliLoginFlow(
      AgentBackendId.claude,
      '/remote/bin/claude',
      flow.service.forConfigDir('/remote/accounts/other'),
    );
    addTearDown(other.dispose);
    await other.start();
    await flow.start();
    final pty = ssh.ptys.last;
    pty.emit(claudeShortLoginOutput);
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.running);
    expect(flow.state.url.toString(), claudeShortLoginUrl);
    expect(flow.state.canOpenUrl, isTrue);
    expect(flow.state.urlError, isNull);
    expect(flow.state.awaitingCode, isTrue);
    final code = generatedCredential();
    await flow.submitCode(code);
    expect(pty.writes.single == '$code\r', isTrue);
    expect(ssh.ptys.first.writes, isEmpty);
    expect(pty.closed, isFalse);
    expect(flow.state.output, isNot(contains(claudeShortLoginUrl)));
    expect(ssh.commands.any((command) => command.contains(code)), isFalse);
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

  test(
    'antigravity retains URL host, userinfo, scheme and port restrictions',
    () {
      final output = LoginOutput(backendId: AgentBackendId.antigravity);
      for (final value in [
        'http://claude.ai/login',
        'https://claude.ai.evil.invalid/login',
        'https://name@claude.ai/login',
        'https://claude.ai:444/login',
        claudeLoginUrl.replaceFirst('claude.ai', 'claude.com'),
        claudeLoginUrl.replaceFirst('claude.ai', 'login.claude.com'),
        claudeLoginUrl.replaceFirst('claude.ai', 'claude.com.evil.invalid'),
        'file:///private',
        'javascript:alert(1)',
      ]) {
        output.add('$value\n');
        expect(output.url, isNull);
      }
      output.add(
        '\x1b]0;hidden title\x07https://accounts.google.com/o/oauth2/auth\n\n',
      );
      expect(output.url?.host, 'accounts.google.com');
      expect(output.display, isNot(contains('hidden title')));
    },
  );

  test('Claude short URL fixture survives OSC 8 and split SSH packets', () {
    expect(claudeShortLoginUrl.length, 79);
    expect(Uri.parse(claudeShortLoginUrl).query.length, 45);
    for (final width in [120, CliLoginService.ptyWidth]) {
      final output = LoginOutput(
        backendId: AgentBackendId.claude,
        ptyWidth: width,
      );
      for (
        var offset = 0;
        offset < claudeShortLoginOutput.length;
        offset += 7
      ) {
        output.add(
          claudeShortLoginOutput.substring(
            offset,
            (offset + 7).clamp(0, claudeShortLoginOutput.length),
          ),
        );
        expect(
          output.url == null || output.url.toString() == claudeShortLoginUrl,
          isTrue,
        );
        expect(output.display, isNot(contains('fixture_')));
      }
      final state = CliLoginState(
        backendId: AgentBackendId.claude,
        url: output.url,
        awaitingCode: output.awaitingCode,
      );
      expect(state.url.toString(), claudeShortLoginUrl);
      expect(state.canOpenUrl, isTrue);
      expect(state.urlError, isNull);
      expect(state.awaitingCode, isTrue);
      expect(output.display, contains('Paste code here if prompted >'));
      expect(output.display, isNot(contains('\x1b')));
    }
  });

  test(
    'Claude accepts CLI HTTPS links independently of host, path and query',
    () {
      final original = Uri.parse(claudeShortLoginUrl);
      for (final uri in [
        Uri.parse(arbitraryLoginUrl),
        for (final length in [0, 20, 42, 129])
          original.replace(query: 'a' * length),
        original.replace(path: '/login'),
        original.replace(host: 'unknown.invalid'),
        original.replace(host: 'login.claude.com', path: '/new-login'),
        original.replace(host: 'claude.com', path: '/different-path'),
        original.replace(fragment: 'fixture'),
        original.replace(userInfo: 'fixture-user', port: 8443),
        original.replace(query: 'client_id=fixture-client&response_type='),
      ]) {
        for (final text in [
          '$uri\nPaste code here if prompted >',
          hyperlinkLoginOutput(uri.toString()),
        ]) {
          final output = LoginOutput(backendId: AgentBackendId.claude)
            ..add(text);
          final state = CliLoginState(
            backendId: AgentBackendId.claude,
            url: output.url,
          );
          expect(output.url, uri);
          expect(state.canOpenUrl, isTrue);
          expect(state.urlError, isNull);
          expect(output.display, isNot(contains(uri.toString())));
        }
      }
    },
  );

  for (final terminator in ['\x07', '\x1b\\']) {
    test(
      'OSC 8 target takes priority over its displayed label; terminator=${terminator.length}',
      () {
        final output = LoginOutput(backendId: AgentBackendId.claude);
        output.add(
          hyperlinkLoginOutput(
            arbitraryLoginUrl,
            label: claudeShortLoginUrl,
            terminator: terminator,
          ),
        );
        expect(output.url.toString(), arbitraryLoginUrl);
        output.add('\r\n$claudeLoginUrl\r\n\r\n');
        expect(output.url.toString(), arbitraryLoginUrl);
        expect(output.awaitingCode, isTrue);
        expect(output.display, isNot(contains(arbitraryLoginUrl)));
        expect(output.display, isNot(contains(claudeShortLoginUrl)));
        output.clear();
        output.add('$claudeLoginUrl\n\n');
        expect(output.url.toString(), claudeLoginUrl);
      },
    );

    test(
      'split OSC 8 waits for its full terminator; terminator=${terminator.length}',
      () {
        final output = LoginOutput(backendId: AgentBackendId.claude);
        final sequence = '\x1b]8;id=login;$arbitraryLoginUrl$terminator';
        for (var index = 0; index < sequence.length - 1; index++) {
          output.add(sequence[index]);
          expect(output.url, isNull);
          expect(output.display, isEmpty);
        }
        output.add(sequence[sequence.length - 1]);
        expect(output.url.toString(), arbitraryLoginUrl);
        output.add(
          'Mở liên kết\x1b]8;;$terminator\nPaste code here if prompted >',
        );
        expect(output.url.toString(), arbitraryLoginUrl);
        expect(output.awaitingCode, isTrue);
        expect(output.display, isNot(contains(arbitraryLoginUrl)));
      },
    );
  }

  test(
    'all backends reject non-HTTPS OSC 8 targets even with an HTTPS label',
    () {
      for (final backendId in [
        AgentBackendId.claude,
        AgentBackendId.antigravity,
      ]) {
        for (final target in [
          'http://login.example.invalid/signin',
          'file:///private/fixture',
          'javascript:alert(1)',
          'remotecli://login',
        ]) {
          final output = LoginOutput(backendId: backendId);
          output.add(hyperlinkLoginOutput(target, label: claudeLoginUrl));
          expect(output.url, isNull);
          expect(
            isCompleteLoginUrl(Uri.parse(target), backendId: backendId),
            isFalse,
          );
          output.clear();
          output.add('$target\nPaste code here if prompted >');
          expect(output.url, isNull);
        }
      }
    },
  );

  test(
    'Claude keeps the 4096-character limit and hides oversized OSC payloads',
    () {
      const prefix = 'https://login.example.invalid/';
      final atLimit = '$prefix${'x' * (4096 - prefix.length)}';
      final output = LoginOutput(backendId: AgentBackendId.claude);
      output.add(hyperlinkLoginOutput(atLimit));
      expect(output.url.toString(), atLimit);
      for (final length in [4097, 9000]) {
        final target = '$prefix${'x' * (length - prefix.length)}';
        for (final terminator in ['\x07', '\x1b\\']) {
          output.clear();
          output.add(hyperlinkLoginOutput(target, terminator: terminator));
          expect(output.url, isNull);
          expect(output.display, isNot(contains('xxxxxxxx')));
          expect(output.awaitingCode, isTrue);
        }
        expect(
          isCompleteLoginUrl(
            Uri.parse(target),
            backendId: AgentBackendId.claude,
          ),
          isFalse,
        );
      }
    },
  );

  test(
    'Claude plain HTTPS links wait for complete wrapped rows across packets',
    () {
      final expected =
          'https://login.example.invalid/custom?ticket=${'x' * 360}&v=3';
      final text = wrappedLoginUrl(expected);
      for (final width in [120, CliLoginService.ptyWidth]) {
        final output = LoginOutput(
          backendId: AgentBackendId.claude,
          ptyWidth: width,
        );
        for (var offset = 0; offset < text.length; offset += 7) {
          output.add(
            text.substring(offset, (offset + 7).clamp(0, text.length)),
          );
          expect(
            output.url == null || output.url.toString() == expected,
            isTrue,
          );
          expect(output.display, isNot(contains('ticket=')));
        }
        expect(output.url.toString(), expected);
        expect(
          CliLoginState(
            backendId: AgentBackendId.claude,
            url: output.url,
          ).canOpenUrl,
          isTrue,
        );
      }
    },
  );

  test('antigravity validates OSC 8 hosts and required OAuth fields', () {
    final original = Uri.parse(googleLoginUrl());
    for (final (uri, canOpen) in [
      (original, true),
      (Uri.parse(arbitraryLoginUrl), false),
      (original.replace(query: 'ticket=fixture'), false),
      (original.replace(fragment: 'fixture'), false),
    ]) {
      final output = LoginOutput(backendId: AgentBackendId.antigravity);
      output.add(hyperlinkLoginOutput(uri.toString()));
      expect(
        CliLoginState(
          backendId: AgentBackendId.antigravity,
          url: output.url,
        ).canOpenUrl,
        canOpen,
      );
    }
  });

  test('reassembles five 119-column agy URL rows including response_type on row three', () {
    final expected = googleLoginUrl();
    final rows = loginUrlLines(expected);
    expect(rows, hasLength(5));
    expect(rows.take(4).every((line) => line.length == 119), isTrue);
    expect(rows[2], contains('response_type=code'));
    for (final width in [120, CliLoginService.ptyWidth]) {
      final output = LoginOutput(
        backendId: AgentBackendId.antigravity,
        ptyWidth: width,
      );
      output.add(wrappedLoginUrl(expected));
      expect(output.url.toString(), expected);
      expect(output.url!.queryParameters['response_type'], 'code');
      expect(
        isCompleteLoginUrl(output.url!, backendId: AgentBackendId.antigravity),
        isTrue,
      );
      expect(output.awaitingCode, isTrue);
      expect(output.display, contains('Then paste the authorization'));
      expect(output.display, isNot(contains('response_type')));
      expect(output.display, isNot(contains('fixture-state')));
      expect(output.display, isNot(contains('code_challenge')));
    }
  });

  test('wrapped URL and split CRLF/ANSI stay private and pending across SSH packets', () {
    final expected = googleLoginUrl();
    final text = loginUrlLines(expected)
        .map((line) => '  \x1b[36m$line\x1b[0m  \r\n')
        .join();
    final output = LoginOutput(backendId: AgentBackendId.antigravity);
    for (var offset = 0; offset < text.length; offset += 7) {
      output.add(text.substring(offset, (offset + 7).clamp(0, text.length)));
      expect(output.url == null || output.url.toString() == expected, isTrue);
      expect(output.display, isNot(contains('fixture-state')));
      expect(output.display, isNot(contains('response_type')));
    }
    output.add('\r\nThen paste the authorization code: ');
    expect(output.url.toString(), expected);
    expect(output.display, isNot(contains('\x1b')));
    expect(output.url.toString(), isNot(contains('Then')));
  });

  test(
    'even a prefix with all mandatory OAuth parameters waits for wrapped state',
    () {
      final expected = '$claudeLoginUrl&extra=${'s' * 360}';
      final rows = loginUrlLines(expected);
      final output = LoginOutput(backendId: AgentBackendId.claude);
      for (final row in rows.take(rows.length - 1)) {
        output.add('$row\n');
        expect(output.url, isNull);
      }
      output.add(rows.last.substring(0, 3));
      expect(output.url, isNull);
      output.add('${rows.last.substring(3)}\n\n');
      expect(output.url.toString(), expected);
    },
  );

  test('single-line agy ACP and Claude URLs stop before instructions or another URL', () {
    for (final (backendId, expected) in [
      (AgentBackendId.antigravity, googleLoginUrl()),
      (AgentBackendId.claude, claudeLoginUrl),
    ]) {
      final output = LoginOutput(backendId: backendId);
      output.add('$expected\nThen paste the authorization code: ');
      expect(output.url.toString(), expected);
      expect(isCompleteLoginUrl(output.url!, backendId: backendId), isTrue);
    }
    final output = LoginOutput(backendId: AgentBackendId.claude);
    output.add('$claudeLoginUrl\n${googleLoginUrl()}\n\n');
    expect(output.url.toString(), googleLoginUrl());
  });

  test('blank rows, whitespace and sentence endings stop continuation', () {
    for (final separator in ['\n\n', '\nThen paste the code: ', ').\n']) {
      final output = LoginOutput(backendId: AgentBackendId.claude);
      output.add('$claudeLoginUrl${separator}instructions\n\n');
      expect(output.url.toString(), claudeLoginUrl);
    }
  });

  test(
    'wrapping preserves encoded characters and stops after the short final row',
    () {
      final expected = '${googleLoginUrl()}&extra=a%2Fb%2B%3D~_-.';
      final output = LoginOutput(backendId: AgentBackendId.antigravity);
      output.add('${loginUrlLines(expected).join('\n')}\nContinue\n');
      expect(output.url.toString(), expected);
      expect(output.url!.queryParameters['extra'], 'a/b+=~_-.');
    },
  );

  test(
    'untrusted wrapped hosts and URLs above 4096 characters are rejected',
    () {
      final output = LoginOutput(backendId: AgentBackendId.antigravity);
      for (final value in [
        googleLoginUrl().replaceFirst(
          'accounts.google.com',
          'accounts.google.com.evil.invalid',
        ),
        '${googleLoginUrl()}&padding=${'a' * 4096}',
      ]) {
        output.clear();
        output.add(wrappedLoginUrl(value));
        expect(output.url, isNull);
        expect(output.display, isNot(contains('fixture-state')));
      }
    },
  );

  test(
    'required OAuth fields are checked for each allowed authorization host',
    () {
      for (final host in [
        'claude.ai',
        'console.anthropic.com',
        'platform.claude.com',
        'claude.com',
        'accounts.google.com',
        'antigravity.google',
        'auth.openai.com',
      ]) {
        final original = Uri.parse(claudeLoginUrl).replace(
          host: host,
          path: host == 'claude.com'
              ? '/cai/oauth/authorize'
              : '/oauth/authorize',
        );
        expect(
          isCompleteLoginUrl(original, backendId: AgentBackendId.antigravity),
          isTrue,
        );
        for (final field in ['client_id', 'response_type', 'redirect_uri']) {
          for (final empty in [false, true]) {
            final parameters = {...original.queryParameters};
            if (empty) {
              parameters[field] = '';
            } else {
              parameters.remove(field);
            }
            expect(
              isCompleteLoginUrl(
                original.replace(queryParameters: parameters),
                backendId: AgentBackendId.antigravity,
              ),
              isFalse,
            );
          }
        }
      }
      expect(
        isCompleteLoginUrl(
          Uri.parse('https://auth.openai.com/codex/device'),
          backendId: AgentBackendId.antigravity,
        ),
        isTrue,
      );
      expect(
        isCompleteLoginUrl(
          Uri.parse('https://claude.ai/oauth/authorize'),
          backendId: AgentBackendId.antigravity,
        ),
        isFalse,
      );
    },
  );

  test('missing response_type keeps the assembled URL for copying and prevents opening', () async {
    flow.dispose();
    flow = CliLoginFlow(
      AgentBackendId.antigravity,
      '/remote/bin/agy',
      CliLoginService(ssh, loadScript: () async => '# fixture'),
    );
    final uri = Uri.parse(googleLoginUrl());
    final parameters = {...uri.queryParameters}..remove('response_type');
    final expected = uri.replace(queryParameters: parameters).toString();
    await flow.start();
    ssh.ptys.single.emit(wrappedLoginUrl(expected));
    await flushLogin();
    expect(flow.state.phase, CliLoginPhase.running);
    expect(flow.state.url.toString(), expected);
    expect(flow.state.canOpenUrl, isFalse);
    expect(flow.state.urlError, truncatedLoginLinkError);
    expect(flow.state.output, isNot(contains('fixture-state')));
    flow.chooseLogin();
    await flow.start();
    ssh.ptys.last.emit(wrappedLoginUrl(googleLoginUrl()));
    await flushLogin();
    expect(flow.state.canOpenUrl, isTrue);
    expect(flow.state.urlError, isNull);
  });

  test(
    'split terminal queries are answered without rendering control sequences',
    () {
      final responses = <String>[];
      final output = LoginOutput(
        backendId: AgentBackendId.claude,
        onTerminalQuery: responses.add,
      );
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
