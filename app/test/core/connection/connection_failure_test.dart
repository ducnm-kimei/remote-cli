import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';

import '../../support/fake_ssh.dart';

Future<ConnectionFailure> failureFrom(Future<Object?> operation) async {
  try {
    await operation;
  } on ConnectionFailure catch (failure) {
    return failure;
  }
  throw StateError('Expected a connection failure.');
}

void main() {
  group('connection failure classification', () {
    test(
      'password and keyboard-interactive auth errors retain SSH details',
      () {
        for (final error in [
          SSHAuthFailError('All authentication methods failed'),
          SSHAuthFailError(
            'keyboard-interactive: All authentication methods failed',
          ),
        ]) {
          final failure = classifyConnectionError(
            error,
            step: ConnectionStep.ssh,
          );
          expect(failure.code, ConnectionErrorCode.authenticationFailed);
          expect(failure.step, ConnectionStep.ssh);
          expect(failure.message, contains('Sai'));
          expect(failure.detail, contains('SSHAuthFailError'));
        }
      },
    );

    test('host refused errors identify the endpoint and keep root detail', () {
      final failure = classifyConnectionError(
        const SocketException('Connection refused', port: 22),
        step: ConnectionStep.ssh,
        address: '100.104.220.44:22',
      );
      expect(failure.message, contains('100.104.220.44:22'));
      expect(failure.detail, contains('SocketException'));
      expect(failure.step, ConnectionStep.ssh);
    });

    test('a socket close before host-key verification is unreachable', () {
      final failure = classifyConnectionError(
        const SocketException('Connection reset'),
        step: ConnectionStep.ssh,
        address: '100.127.166.37:22',
      );
      expect(failure.code, ConnectionErrorCode.hostUnreachable);
      expect(failure.message, contains('Không tới được'));
      expect(failure.step, ConnectionStep.ssh);
    });

    test(
      'a socket close after host-key verification is an SSH login error',
      () {
        final failure = classifyConnectionError(
          const SocketException('Connection reset'),
          step: ConnectionStep.ssh,
          address: '100.127.166.37:22',
          hostKeyVerified: true,
        );
        expect(failure.code, ConnectionErrorCode.authenticationFailed);
        expect(
          failure.message,
          'Server đóng kết nối khi đăng nhập — kiểm tra tên người dùng hoặc quyền SSH.',
        );
        expect(failure.step, ConnectionStep.ssh);
      },
    );

    test('timeout and DNS failures have distinct short messages', () {
      final timeout = classifyConnectionError(
        TimeoutException('Connection timed out'),
        step: ConnectionStep.ssh,
        address: 'host.example:22',
      );
      final dns = classifyConnectionError(
        const SocketException("Failed host lookup: 'missing.example'"),
        step: ConnectionStep.ssh,
        address: 'missing.example:22',
      );
      expect(timeout.message, contains('Hết thời gian'));
      expect(timeout.detail, contains('TimeoutException'));
      expect(dns.message, contains('phân giải'));
      expect(dns.detail, contains('SocketException'));
    });

    test('rejected host key includes the technical error and step', () {
      final failure = classifyConnectionError(
        SSHHostkeyError('Host key verification rejected'),
        step: ConnectionStep.ssh,
      );
      expect(failure.code, ConnectionErrorCode.hostKeyRejected);
      expect(failure.step, ConnectionStep.hostKey);
      expect(failure.detail, contains('SSHHostkeyError'));
    });

    test('secret values are masked from raw transport detail', () {
      final failure = classifyConnectionError(
        SSHAuthFailError('password=sample-secret-value'),
        step: ConnectionStep.ssh,
        knownSecrets: const ['sample-secret-value'],
      );
      expect(failure.detail, isNot(contains('sample-secret-value')));
      expect(failure.detail, contains('<SECRET_'));
    });
  });

  test('keyboard-interactive sends the password only to password prompts', () {
    final password = passwordResponsesForUserInfo(
      SSHUserInfoRequest('Password', '', [
        SSHUserInfoPrompt('Password:', false),
      ]),
      'fake-password',
    );
    final mixed = passwordResponsesForUserInfo(
      SSHUserInfoRequest('Login', '', [
        SSHUserInfoPrompt('Password:', false),
        SSHUserInfoPrompt('Verification code:', false),
      ]),
      'fake-password',
    );
    expect(password, ['fake-password']);
    expect(mixed, isNull);
  });

  test('missing opencode preserves exit 127 diagnostics and step', () async {
    final executor = FakeExecutor((command) {
      if (command == OpencodeBootstrap.loginLookup ||
          command == OpencodeBootstrap.interactiveLookup) {
        return execOutput('', exitCode: 127, stderr: 'command not found');
      }
      return execOutput('');
    });
    final failure = await failureFrom(
      OpencodeBootstrap(executor).locateBinary(),
    );
    expect(failure.code, ConnectionErrorCode.opencodeMissing);
    expect(failure.step, ConnectionStep.locateOpencode);
    expect(failure.detail, contains('exit code 127'));
    expect(failure.detail, contains('command not found'));
  });

  test('unhealthy opencode has health-step diagnostics', () async {
    final executor = FakeExecutor((command) {
      if (command == OpencodeBootstrap.loginLookup) {
        return execOutput('/usr/bin/opencode');
      }
      if (command.startsWith('test -f')) return execOutput('');
      if (command == OpencodeBootstrap.healthCommand) {
        return execOutput('{"healthy":false,"version":"1.0.0"}\n200');
      }
      if (command == OpencodeBootstrap.logCommand) {
        return execOutput('startup log unavailable');
      }
      return execOutput('');
    });
    final failure = await failureFrom(
      OpencodeBootstrap(executor, startTimeout: Duration.zero).ensureServer(),
    );
    expect(failure.code, ConnectionErrorCode.opencodeUnhealthy);
    expect(failure.step, ConnectionStep.health);
    expect(failure.message, 'opencode trên server không phản hồi');
    expect(failure.detail, contains('healthy=false'));
  });
}
