import 'dart:convert';

enum HostKeyDecision { trustRequired, trusted, changed }

class HostKeyPolicy {
  const HostKeyPolicy();

  HostKeyDecision evaluate(String? savedFingerprint, String fingerprint) {
    final presented = normalizeHostKeyFingerprint(fingerprint);
    if (savedFingerprint == null) return HostKeyDecision.trustRequired;
    return savedFingerprint == presented
        ? HostKeyDecision.trusted
        : HostKeyDecision.changed;
  }
}

// dartssh2 4.x supplies the UTF-8 encoded OpenSSH SHA256 fingerprint,
// not raw digest bytes or the MD5 fingerprint used by older releases.
String parseHostKeyFingerprint(List<int> bytes) =>
    normalizeHostKeyFingerprint(utf8.decode(bytes));

String normalizeHostKeyFingerprint(String value) {
  if (!RegExp(r'^SHA256:[A-Za-z0-9+/]{43}=?$').hasMatch(value)) {
    throw const FormatException('Fingerprint SHA256 không hợp lệ.');
  }
  final digest = base64.decode(base64.normalize(value.substring(7)));
  if (digest.length != 32) {
    throw const FormatException('Fingerprint SHA256 không hợp lệ.');
  }
  return 'SHA256:${base64.encode(digest).replaceAll('=', '')}';
}

class HostKeyInfo {
  const HostKeyInfo({
    required this.host,
    required this.port,
    required this.keyType,
    required this.fingerprint,
  });

  final String host;
  final int port;
  final String keyType;
  final String fingerprint;
}
