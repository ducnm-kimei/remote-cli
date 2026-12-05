import 'dart:convert';

class MaskedInput {
  const MaskedInput({required this.text, required this.secrets});

  final String text;
  final Map<String, String> secrets;

  String? reveal(String placeholder) => secrets[placeholder];

  String redact(String value) =>
      SecretMasker.mask(value, secrets: secrets).text;

  String restore(
    String value, {
    Map<String, String> references = const {},
  }) => value.replaceAllMapped(SecretMasker.placeholderPattern, (match) {
    final placeholder = Uri.decodeComponent(match.group(0)!);
    final secret = secrets[placeholder];
    if (secret == null) {
      throw const FormatException(
        'Trợ lý tham chiếu secret placeholder không có trong nội dung đã che.',
      );
    }
    return references[placeholder] ?? secret;
  });
}

class SecretMasker {
  static final placeholderPattern = RegExp(
    r'<SECRET_\d+>|%3[Cc]SECRET_\d+%3[Ee]',
  );
  static final _assignment = RegExp(
    r'''(?<![\w?&%./:-])(?=(["']?([\w.-]+)["']?\s*[:=]\s*)(?:"((?:\\.|[^"\\\r\n])*)"|'([^'\r\n]*)'|([^"',;}\]\r\n]+)))''',
    caseSensitive: false,
  );
  static final _secretName = RegExp(
    r'authorization|api[-_]?key|key|token|secret|password|bearer|cookie|session|signature|x-.*-key',
    caseSensitive: false,
  );
  static final _opaqueValue = RegExp(r'^[A-Za-z0-9_.-]{20,}$');
  static final _secretPrefix = RegExp(
    r'^(?:sk-|Bearer\s)',
    caseSensitive: false,
  );
  static final _querySecret = RegExp(
    r'''([?&](?:key|token)=)([^&#\s"'`<>]*)''',
    caseSensitive: false,
  );
  static final _bearer = RegExp(
    r'''\bBearer[ \t]+([^\s"',;`}\])]+)''',
    caseSensitive: false,
  );
  static final _apiKey = RegExp(r'sk-[A-Za-z0-9_-]{16,}');
  static final _encoded = RegExp(
    r'(?<![A-Za-z0-9_./:-])[A-Za-z0-9+/_-]{32,}={0,2}(?![A-Za-z0-9_./:-])',
  );
  static final _publicValue = RegExp(
    r'''(?:["']?(?:model|model_id|defaultModel|model_provider|name|provider|providerKey|npm|id)["']?\s*[:=]\s*)(?:"([^"\r\n]*)"|'([^'\r\n]*)'|([^\s"',;}\]\r\n]+))''',
    caseSensitive: false,
  );
  static final _publicName = RegExp(
    r'^(?:model|model_id|defaultModel|model_provider|name|provider|providerKey|npm|id|apiKeyPlaceholder)$',
    caseSensitive: false,
  );
  static final _headerBlock = RegExp(
    r'''["']?(?:http_headers|headers)["']?\s*[:=]\s*\{[\s\S]*?\}''',
    caseSensitive: false,
  );
  static final _headerLine = RegExp(
    r'''(?:^|[\r\n]|(?:-H|--header)\s+["'])([\w.-]+):[ \t]*([^"'\r\n]+)''',
  );

  static bool _looksSecret(String value) =>
      _opaqueValue.hasMatch(value) || _secretPrefix.hasMatch(value);

  static Iterable<String> sensitiveHeaderValues(Map<String, String> headers) =>
      headers.entries
          .where(
            (entry) =>
                _secretName.hasMatch(entry.key) || _looksSecret(entry.value),
          )
          .map((entry) {
            final bearer = _bearer.firstMatch(entry.value);
            return bearer?.start == 0 ? bearer!.group(1)! : entry.value;
          });

  static MaskedInput mask(
    String input, {
    Map<String, String> secrets = const {},
    Iterable<String> knownSecrets = const [],
  }) {
    final savedSecrets = {...secrets};
    String placeholderFor(String secret) {
      final existing = savedSecrets.entries
          .where((entry) => entry.value == secret)
          .firstOrNull;
      if (existing != null) return existing.key;
      var number = savedSecrets.length + 1;
      while (input.contains('<SECRET_$number>') ||
          input.contains(Uri.encodeComponent('<SECRET_$number>')) ||
          savedSecrets.containsKey('<SECRET_$number>')) {
        number++;
      }
      final placeholder = '<SECRET_$number>';
      savedSecrets[placeholder] = secret;
      return placeholder;
    }

    for (final value in knownSecrets) {
      if (value.isNotEmpty && !placeholderPattern.hasMatch(value)) {
        placeholderFor(value);
      }
    }
    final spans = <({int start, int end, String? secret})>[];
    for (final value in savedSecrets.values) {
      if (value.isEmpty || placeholderPattern.hasMatch(value)) continue;
      final escaped = jsonEncode(value);
      for (final variant in {
        value,
        escaped.substring(1, escaped.length - 1),
        Uri.encodeComponent(value),
        Uri.encodeQueryComponent(value),
      }) {
        var offset = 0;
        while (true) {
          final start = input.indexOf(variant, offset);
          if (start < 0) break;
          spans.add((start: start, end: start + variant.length, secret: value));
          offset = start + variant.length;
        }
      }
    }
    for (final match in _headerLine.allMatches(input)) {
      final value = match.group(2)!;
      if (!_secretName.hasMatch(match.group(1)!)) continue;
      final bearer = _bearer.firstMatch(value);
      final start = match.end - value.length;
      spans.add((
        start: bearer?.start == 0
            ? start + bearer!.end - bearer.group(1)!.length
            : start,
        end: bearer?.start == 0 ? start + bearer!.end : match.end,
        secret: null,
      ));
    }
    final headerBlocks = _headerBlock.allMatches(input).toList();
    bool inHeaders(int offset) => headerBlocks.any(
      (block) => offset >= block.start && offset < block.end,
    );
    for (final match in _assignment.allMatches(input)) {
      final name = match.group(2)!;
      final value =
          match.group(3) ??
          match.group(4) ??
          match.group(5)!.split(RegExp(r'\s+#')).first.trimRight();
      if ((_publicName.hasMatch(name) && !inHeaders(match.start)) ||
          (match.group(5) != null &&
              {'null', 'true', 'false'}.contains(value)) ||
          (!_secretName.hasMatch(name) && !_looksSecret(value))) {
        continue;
      }
      var start = match.start + match.group(1)!.length;
      if (match.group(3) != null || match.group(4) != null) start++;
      final bearer = _bearer.firstMatch(value);
      if (bearer != null && bearer.start == 0) {
        start += bearer.end - bearer.group(1)!.length;
        spans.add((
          start: start,
          end: start + bearer.group(1)!.length,
          secret: null,
        ));
      } else if (value.toLowerCase() != 'bearer') {
        String? decoded;
        if (match.group(3) != null) {
          try {
            decoded = jsonDecode('"$value"') as String;
          } on FormatException {
            // Non-JSON pasted formats can use different string escapes.
          }
        }
        spans.add((start: start, end: start + value.length, secret: decoded));
      }
    }
    for (final match in _querySecret.allMatches(input)) {
      spans.add((
        start: match.start + match.group(1)!.length,
        end: match.end,
        secret: null,
      ));
    }
    for (final match in _bearer.allMatches(input)) {
      spans.add((
        start: match.end - match.group(1)!.length,
        end: match.end,
        secret: null,
      ));
    }
    spans.addAll(
      _apiKey
          .allMatches(input)
          .map((m) => (start: m.start, end: m.end, secret: null)),
    );
    final publicValues = _publicValue.allMatches(input).toList();
    for (final match in _encoded.allMatches(input)) {
      if (!inHeaders(match.start) &&
          publicValues.any(
            (value) => match.start >= value.start && match.end <= value.end,
          )) {
        continue;
      }
      spans.add((start: match.start, end: match.end, secret: null));
    }
    spans.sort(
      (a, b) => a.start != b.start
          ? a.start.compareTo(b.start)
          : b.end.compareTo(a.end),
    );
    final result = StringBuffer();
    var offset = 0;
    for (final span in spans) {
      if (span.start < offset) continue;
      var secret = span.secret ?? input.substring(span.start, span.end);
      if (secret.isEmpty || placeholderPattern.stringMatch(secret) == secret) {
        continue;
      }
      if (placeholderPattern.hasMatch(secret)) {
        secret = MaskedInput(text: '', secrets: savedSecrets).restore(secret);
      }
      final placeholder = placeholderFor(secret);
      result.write(input.substring(offset, span.start));
      result.write(placeholder);
      offset = span.end;
    }
    result.write(input.substring(offset));
    return MaskedInput(
      text: result.toString(),
      secrets: Map.unmodifiable(savedSecrets),
    );
  }
}
