import 'dart:convert';

import '../../core/opencode/onboarding_models.dart';
import '../servers/provider_profile.dart';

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

class AssistantProviderDraft {
  const AssistantProviderDraft({
    required this.profile,
    required this.explanation,
    this.apiKeyPlaceholder,
  });

  final ProviderProfile profile;
  final String explanation;
  final String? apiKeyPlaceholder;

  ProviderProfile restoreProfile(MaskedInput masked) {
    final placeholder = apiKeyPlaceholder;
    if (placeholder != null) masked.restore(placeholder);
    final references = <String, String>{
      ?placeholder: '{file:~/.config/opencode/${profile.providerKey}.key}',
    };
    return ProviderProfile(
      id: profile.id,
      name: masked.restore(profile.name),
      providerKey: masked.restore(profile.providerKey),
      npm: masked.restore(profile.npm),
      baseURL: masked.restore(profile.baseURL),
      models: profile.models.map(masked.restore).toList(),
      defaultModel: profile.defaultModel == null
          ? null
          : masked.restore(profile.defaultModel!),
      headers: {
        for (final entry in profile.headers.entries)
          entry.key: masked.restore(entry.value, references: references),
      },
      setAsDefault: profile.setAsDefault,
    );
  }
}

class AssistantProviderParser {
  static AssistantProviderDraft parse(String response) {
    final jsonText = _extractJson(response.trim());
    final decoded = jsonDecode(jsonText);
    if (decoded is! Map) {
      throw const FormatException('Trợ lý chưa trả về một object JSON.');
    }
    final value = Map<String, dynamic>.from(decoded);
    final models = value['models'];
    final headers = value['headers'];
    if (value['providerKey'] is! String ||
        value['name'] is! String ||
        value['npm'] is! String ||
        value['baseURL'] is! String ||
        models is! List ||
        headers is! Map ||
        value['defaultModel'] is! String ||
        models.any((model) => model is! String) ||
        headers.entries.any(
          (entry) => entry.key is! String || entry.value is! String,
        ) ||
        (value['explanation'] != null && value['explanation'] is! String) ||
        (value['explanationVi'] != null && value['explanationVi'] is! String) ||
        (value['apiKeyPlaceholder'] != null &&
            (value['apiKeyPlaceholder'] is! String ||
                !RegExp(r'^<SECRET_\d+>$')
                    .hasMatch(value['apiKeyPlaceholder'] as String)))) {
      throw const FormatException(
        'JSON của trợ lý thiếu trường cấu hình bắt buộc.',
      );
    }
    final profile = ProviderProfile(
      id: 'assistant-${DateTime.now().microsecondsSinceEpoch}',
      name: value['name'] as String,
      providerKey: value['providerKey'] as String,
      npm: value['npm'] as String,
      baseURL: value['baseURL'] as String,
      headers: {
        for (final entry in headers.entries)
          if (entry.key is String && entry.value is String)
            entry.key as String: entry.value as String,
      },
      models: models.whereType<String>().toList(),
      defaultModel: value['defaultModel'] as String,
    );
    final validation = profile.validate();
    if (validation != null) throw FormatException(validation);
    return AssistantProviderDraft(
      profile: profile,
      explanation:
          value['explanation'] as String? ??
          value['explanationVi'] as String? ??
          '',
      apiKeyPlaceholder: value['apiKeyPlaceholder'] as String?,
    );
  }

  static String _extractJson(String response) {
    final fenced = RegExp(
      r'```(?:json)?\s*([\s\S]*?)```',
      caseSensitive: false,
    ).firstMatch(response);
    if (fenced != null) return fenced.group(1)!.trim();
    final start = response.indexOf('{');
    if (start < 0) {
      throw const FormatException('Không tìm thấy JSON trong phản hồi.');
    }
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var index = start; index < response.length; index++) {
      final char = response[index];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (char == r'\') {
          escaped = true;
        } else if (char == '"') {
          inString = false;
        }
        continue;
      }
      if (char == '"') inString = true;
      if (char == '{') depth++;
      if (char == '}' && --depth == 0) {
        return response.substring(start, index + 1);
      }
    }
    throw const FormatException('JSON của trợ lý chưa hoàn chỉnh.');
  }
}

bool isAuthPromptVisible(
  ProviderAuthPrompt prompt,
  Map<String, dynamic> inputs,
) {
  if (prompt.when.isEmpty) return true;
  final current = inputs[prompt.when['key']];
  return switch (prompt.when['op']) {
    'eq' => current == prompt.when['value'],
    'neq' => current != prompt.when['value'],
    _ => false,
  };
}

List<ProviderAuthMethod> preferredOAuthMethods(
  List<ProviderAuthMethod> methods,
) {
  final oauth = methods.where((method) => method.type == 'oauth').toList();
  if (oauth.any((method) => method.isHeadless)) {
    oauth.removeWhere(
      (method) => method.label.toLowerCase().contains('browser'),
    );
  }
  oauth.sort((left, right) {
    if (left.isHeadless == right.isHeadless) return 0;
    return left.isHeadless ? -1 : 1;
  });
  return oauth;
}

List<String> preferredOAuthProviders(Iterable<String> providerIds) {
  final ids = providerIds.toSet();
  const priority = ['openai', 'github-copilot', 'github'];
  return [
    ...priority.where(ids.contains),
    ...ids.where((id) => !priority.contains(id)).toList()..sort(),
  ];
}

String? findDeviceCode(String instructions) {
  final match = RegExp(r'\b[A-Z0-9]{4,8}-[A-Z0-9]{4,8}\b')
      .firstMatch(instructions);
  if (match != null) return match.group(0);
  final labeled = RegExp(
    r'(?:code|mã)\s*[:：]?\s*([A-Z0-9]{6,12})\b',
    caseSensitive: false,
  ).firstMatch(instructions);
  return labeled?.group(1);
}

({String providerId, ProviderModelInfo model})? chooseFreeZenModel(
  List<({String providerId, ProviderModelInfo model})> models,
) {
  const preferred = [
    'deepseek-v4.1-flash-free',
    'big-pickle',
    'mimo-v2.6-flash-free',
  ];
  for (final id in preferred) {
    for (final candidate in models) {
      if (candidate.model.id == id) return candidate;
    }
  }
  return models.firstOrNull;
}

const assistantSystemPrompt = '''You configure custom providers for opencode.
The opencode.json provider format uses npm @ai-sdk/openai for the Responses API,
@ai-sdk/openai-compatible for /chat/completions, and @ai-sdk/anthropic for /messages.
Use options.baseURL, options.headers, and models keyed by model ID. Never guess or
invent an API key. Return exactly one JSON object with keys providerKey, name, npm,
baseURL, headers, models (array of IDs), defaultModel, apiKeyPlaceholder, explanation.
Use only the supported npm package names. apiKeyPlaceholder must be a supplied
<SECRET_n> placeholder or null. Preserve all supplied placeholders in header values
and baseURL query parameters. Header and URL secrets can differ from the API key.
For example, wire_api = "responses" in Codex config means npm @ai-sdk/openai.
Never read files, call tools, or modify the server. Use only the pasted information.
Write a short explanation in Vietnamese.
''';
