import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/ssh/ssh_algorithms.dart';

void main() {
  const defaults = SSHAlgorithms();

  test('prefers ChaCha20, then AES-CTR 256/128, then AES-GCM', () {
    expect(preferredSshAlgorithms.cipher.take(5), [
      SSHCipherType.chacha20poly1305,
      SSHCipherType.aes256ctr,
      SSHCipherType.aes128ctr,
      SSHCipherType.aes256gcm,
      SSHCipherType.aes128gcm,
    ]);
  });

  test('offers exactly the default ciphers without duplicates', () {
    final ciphers = preferredSshAlgorithms.cipher;
    expect(ciphers.toSet(), defaults.cipher.toSet());
    expect(ciphers.length, defaults.cipher.length);
    expect(ciphers.toSet().length, ciphers.length);
  });

  test('keeps default key exchange, host key and MAC preferences', () {
    expect(preferredSshAlgorithms.kex, defaults.kex);
    expect(preferredSshAlgorithms.hostkey, defaults.hostkey);
    expect(preferredSshAlgorithms.mac, defaults.mac);
  });

  test('cipher preferences cannot be mutated between connections', () {
    expect(() => preferredSshAlgorithms.cipher.clear(), throwsUnsupportedError);
  });

  test('diagnostics contain only known cipher names and directions', () {
    for (final cipher in defaults.cipher) {
      expect(
        negotiatedCipherDiagnostic('SSHTransport._clientCipherType: $cipher'),
        'event=cipherNegotiated direction=clientToServer cipher=${cipher.name}',
      );
      expect(
        negotiatedCipherDiagnostic('SSHTransport._serverCipherType: $cipher'),
        'event=cipherNegotiated direction=serverToClient cipher=${cipher.name}',
      );
    }
  });

  test('ignores unrelated, remote, malformed and unknown debug messages', () {
    for (final message in [
      null,
      '',
      'SSHClient._handleUserauthSuccess',
      'Remote: SSHTransport._serverCipherType: '
          'SSHCipherType(chacha20-poly1305@openssh.com)',
      'SSHTransport._serverCipherType: SSHCipherType(unknown)',
      'SSHTransport._serverCipherType: ${SSHCipherType.aes256cbc}',
      'SSHTransport._serverCipherType: ${SSHCipherType.aes256ctr}\nextra',
    ]) {
      expect(negotiatedCipherDiagnostic(message), isNull);
    }
  });
}
