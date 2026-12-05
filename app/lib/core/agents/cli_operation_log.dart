import '../util/redact.dart';

// Buffer complete lines before publishing. A credential split between SSH
// packets must not briefly appear in a progress widget or a diagnostic copy.
class CliOperationLog {
  CliOperationLog(this.knownSecrets);
  final Iterable<String> knownSecrets;
  final List<String> _lines = [];
  String _pending = '';
  bool _privateKey = false;

  String get text => _lines.join('\n');

  void add(String chunk) {
    _pending += chunk.replaceAll('\r', '\n');
    final lines = _pending.split('\n');
    _pending = lines.removeLast();
    for (final line in lines) {
      _publish(line);
    }
    if (_pending.length > 16384) _pending = '[dòng log quá dài đã ẩn]';
  }

  void finish() {
    if (_pending.isNotEmpty) _publish(_pending);
    _pending = '';
  }

  String redact(String value) {
    final masked = SecretMasker.mask(
      value,
      knownSecrets: [
        ...knownSecrets,
        for (final secret in knownSecrets)
          ...secret.split('\n').where((line) => line.isNotEmpty),
      ],
    );
    var text = masked.text;
    for (final placeholder in masked.secrets.keys) {
      text = text.replaceAll(placeholder, '[đã ẩn]');
    }
    return text;
  }

  void _publish(String line) {
    if (line.contains('-----BEGIN') && line.contains('PRIVATE KEY')) {
      _privateKey = true;
    }
    final safe = _privateKey ? '[đã ẩn]' : redact(line);
    if (line.contains('-----END') && line.contains('PRIVATE KEY')) {
      _privateKey = false;
    }
    _lines.add(safe);
    if (_lines.length > 500) _lines.removeAt(0);
  }
}
