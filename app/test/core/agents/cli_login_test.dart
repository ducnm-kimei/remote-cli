import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';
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
  Future<SshPtySession> openPty(String command, {int width = 120}) async {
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

  test('URL validation rejects shell schemes, userinfo, suffix spoofing, non-TLS and custom ports', () {
    final output = LoginOutput();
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
  });

  test('Claude short URL fixture survives OSC 8 and split SSH packets', () {
    expect(claudeShortLoginUrl.length, 79);
    expect(Uri.parse(claudeShortLoginUrl).query.length, 45);
    for (final width in [120, CliLoginService.ptyWidth]) {
      final output = LoginOutput(ptyWidth: width);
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
    'opaque Claude queries accept 43 to 128 characters at allowed paths',
    () {
      for (final (host, path) in [
        ('claude.ai', '/oauth/authorize'),
        ('login.claude.ai', '/oauth/authorize'),
        ('console.anthropic.com', '/oauth/authorize'),
        ('platform.claude.com', '/oauth/authorize'),
        ('claude.com', '/cai/oauth/authorize'),
      ]) {
        for (final length in [43, 45, 128]) {
          final uri = Uri.parse(claudeShortLoginUrl).replace(
            host: host,
            path: path,
            query: 'fixture_'.padRight(length, '-'),
          );
          final output = LoginOutput()
            ..add('$uri\nPaste code here if prompted >');
          expect(output.url, uri);
          expect(CliLoginState(url: output.url).canOpenUrl, isTrue);
        }
      }
    },
  );

  test(
    'opaque queries reject truncation, wrong paths, hosts and fragments',
    () {
      final uri = Uri.parse(claudeShortLoginUrl);
      for (final invalid in [
        for (final length in [0, 20, 42, 129]) uri.replace(query: 'a' * length),
        uri.replace(path: '/login'),
        uri.replace(path: '/oauth/authorize/'),
        uri.replace(path: '/cai/oauth/authorize'),
        for (final host in [
          'unknown.invalid',
          'claude.ai.evil.invalid',
          'claude.com',
          'login.claude.com',
          'claude.com.evil.invalid',
          'accounts.google.com',
          'antigravity.google',
          'auth.openai.com',
        ])
          uri.replace(host: host),
        uri.replace(host: 'claude.com', path: '/cai/oauth/authorize/'),
        uri.replace(fragment: ''),
        uri.replace(fragment: 'fixture'),
        uri.replace(query: '${uri.query}='),
        uri.replace(query: '${uri.query}&state=fixture'),
        uri.replace(query: '${uri.query}.invalid'),
        uri.replace(query: '${uri.query}%2F'),
        uri.replace(query: 'client_id=${uri.query}'),
        uri.replace(query: 'client_id=${uri.query}&response_type='),
        Uri.parse(
          claudeLoginUrl.substring(0, claudeLoginUrl.indexOf('&redirect_uri')),
        ),
      ]) {
        expect(isCompleteLoginUrl(invalid), isFalse);
        final output = LoginOutput()
          ..add('$invalid\nPaste code here if prompted >');
        expect(CliLoginState(url: output.url).canOpenUrl, isFalse);
        expect(output.display, isNot(contains(uri.query)));
      }
    },
  );

  test('reassembles five 119-column agy URL rows including response_type on row three', () {
    final expected = googleLoginUrl();
    final rows = loginUrlLines(expected);
    expect(rows, hasLength(5));
    expect(rows.take(4).every((line) => line.length == 119), isTrue);
    expect(rows[2], contains('response_type=code'));
    for (final width in [120, CliLoginService.ptyWidth]) {
      final output = LoginOutput(ptyWidth: width);
      output.add(wrappedLoginUrl(expected));
      expect(output.url.toString(), expected);
      expect(output.url!.queryParameters['response_type'], 'code');
      expect(isCompleteLoginUrl(output.url!), isTrue);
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
    final output = LoginOutput();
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
      final output = LoginOutput();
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
    for (final expected in [googleLoginUrl(), claudeLoginUrl]) {
      final output = LoginOutput();
      output.add('$expected\nThen paste the authorization code: ');
      expect(output.url.toString(), expected);
      expect(isCompleteLoginUrl(output.url!), isTrue);
    }
    final output = LoginOutput();
    output.add('$claudeLoginUrl\n${googleLoginUrl()}\n\n');
    expect(output.url.toString(), googleLoginUrl());
  });

  test('blank rows, whitespace and sentence endings stop continuation', () {
    for (final separator in ['\n\n', '\nThen paste the code: ', ').\n']) {
      final output = LoginOutput();
      output.add('$claudeLoginUrl${separator}instructions\n\n');
      expect(output.url.toString(), claudeLoginUrl);
    }
  });

  test(
    'wrapping preserves encoded characters and stops after the short final row',
    () {
      final expected = '${googleLoginUrl()}&extra=a%2Fb%2B%3D~_-.';
      final output = LoginOutput();
      output.add('${loginUrlLines(expected).join('\n')}\nContinue\n');
      expect(output.url.toString(), expected);
      expect(output.url!.queryParameters['extra'], 'a/b+=~_-.');
    },
  );

  test(
    'untrusted wrapped hosts and URLs above 4096 characters are rejected',
    () {
      final output = LoginOutput();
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
        expect(isCompleteLoginUrl(original), isTrue);
        for (final field in ['client_id', 'response_type', 'redirect_uri']) {
          for (final empty in [false, true]) {
            final parameters = {...original.queryParameters};
            if (empty) {
              parameters[field] = '';
            } else {
              parameters.remove(field);
            }
            expect(
              isCompleteLoginUrl(original.replace(queryParameters: parameters)),
              isFalse,
            );
          }
        }
      }
      expect(
        isCompleteLoginUrl(Uri.parse('https://auth.openai.com/codex/device')),
        isTrue,
      );
      expect(
        isCompleteLoginUrl(Uri.parse('https://claude.ai/oauth/authorize')),
        isFalse,
      );
    },
  );

  test('missing response_type keeps the assembled URL for copying and prevents opening', () async {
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
