import 'package:dartssh2/dartssh2.dart';

const _defaults = SSHAlgorithms();
const _cipherOrder = [
  SSHCipherType.chacha20poly1305,
  SSHCipherType.aes256ctr,
  SSHCipherType.aes128ctr,
  SSHCipherType.aes256gcm,
  SSHCipherType.aes128gcm,
];

// Decryption runs on the UI isolate. Prefer the faster packet ciphers while
// preserving exactly the library's default offer, including future additions.
final preferredSshAlgorithms = SSHAlgorithms(
  cipher: List.unmodifiable([
    for (final cipher in _cipherOrder)
      if (_defaults.cipher.contains(cipher)) cipher,
    for (final cipher in _defaults.cipher)
      if (!_cipherOrder.contains(cipher)) cipher,
  ]),
);

// dartssh2 4.2 exposes negotiated ciphers through printDebug, without a getter.
// Only accept exact, known cipher messages; never forward arbitrary SSH logs.
final _cipherDiagnostics = {
  for (final cipher in preferredSshAlgorithms.cipher) ...{
    'SSHTransport._clientCipherType: $cipher':
        'event=cipherNegotiated direction=clientToServer cipher=${cipher.name}',
    'SSHTransport._serverCipherType: $cipher':
        'event=cipherNegotiated direction=serverToClient cipher=${cipher.name}',
  },
};

String? negotiatedCipherDiagnostic(String? message) =>
    _cipherDiagnostics[message];
