import 'dart:convert';

import '../../core/opencode/onboarding_models.dart';
import '../../core/util/redact.dart';
import '../servers/provider_profile.dart';

export '../../core/util/redact.dart' show MaskedInput, SecretMasker;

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
      maxTurns: profile.maxTurns,
      contextLimit: profile.contextLimit,
      outputLimit: profile.outputLimit,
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
