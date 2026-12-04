import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/ssh/host_key_policy.dart';

import '../../support/fake_ssh.dart';

void main() {
  const policy = HostKeyPolicy();

  test('unknown key requires explicit trust', () {
    expect(
      policy.evaluate(null, testFingerprint),
      HostKeyDecision.trustRequired,
    );
  });

  test('a matching pinned key is trusted', () {
    expect(
      policy.evaluate(testFingerprint, testFingerprint),
      HostKeyDecision.trusted,
    );
  });

  test('a different pinned key is blocked', () {
    expect(
      policy.evaluate(testFingerprint, otherFingerprint),
      HostKeyDecision.changed,
    );
  });

  test('parses dartssh2 UTF-8 SHA256 fingerprint without hashing it again', () {
    const fingerprint = 'SHA256:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8';
    expect(parseHostKeyFingerprint(utf8.encode(fingerprint)), fingerprint);
    expect(parseHostKeyFingerprint(utf8.encode('$fingerprint=')), fingerprint);
  });

  test(
    'rejects MD5, raw digests, malformed fingerprints and control codes',
    () {
      for (final value in [
        'MD5:aa:bb',
        'SHA256:abcd',
        '$testFingerprint\n',
        'SHA256:***',
      ]) {
        expect(
          () => parseHostKeyFingerprint(utf8.encode(value)),
          throwsFormatException,
        );
      }
      expect(
        () => parseHostKeyFingerprint(List.filled(32, 0)),
        throwsFormatException,
      );
    },
  );
}
