import 'models.dart';

class ProviderModelInfo {
  const ProviderModelInfo({
    required this.id,
    required this.name,
    this.inputCost,
    this.outputCost,
    this.contextLimit = 0,
    this.contextTiers = const [],
  });

  final String id;
  final String name;
  final double? inputCost;
  final double? outputCost;
  final int contextLimit;
  final List<int> contextTiers;

  bool get isFree => inputCost == 0 && outputCost == 0;
  double get cost => (inputCost ?? double.infinity) + (outputCost ?? 0);

  factory ProviderModelInfo.fromJson(String id, Map<String, dynamic> json) {
    final cost = jsonObject(json['cost']);
    return ProviderModelInfo(
      id: id,
      name: jsonString(json['name']) ?? id,
      inputCost: _number(cost['input']),
      outputCost: _number(cost['output']),
      contextLimit:
          (jsonObject(json['limit'])['context'] as num?)?.toInt() ?? 0,
      contextTiers: [
        if (cost['tiers'] is List)
          for (final raw in (cost['tiers'] as List).whereType<Map>())
            if (jsonObject(raw['tier'])['type'] == 'context' &&
                jsonObject(raw['tier'])['size'] is num)
              (jsonObject(raw['tier'])['size'] as num).toInt(),
      ],
    );
  }

  static double? _number(Object? value) =>
      value is num ? value.toDouble() : null;
}

class ProviderCatalogEntry {
  ProviderCatalogEntry({
    required this.id,
    required this.name,
    required Map<String, ProviderModelInfo> models,
    this.connected = false,
  }) : models = Map.unmodifiable(models);

  final String id;
  final String name;
  final Map<String, ProviderModelInfo> models;
  final bool connected;

  factory ProviderCatalogEntry.fromJson(
    String id,
    Map<String, dynamic> json, {
    bool connected = false,
  }) {
    final modelJson = jsonObject(json['models']);
    return ProviderCatalogEntry(
      id: id,
      name: jsonString(json['name']) ?? id,
      connected: connected,
      models: {
        for (final entry in modelJson.entries)
          entry.key: ProviderModelInfo.fromJson(
            entry.key,
            jsonObject(entry.value),
          ),
      },
    );
  }
}

class ProviderCatalog {
  ProviderCatalog({
    required List<ProviderCatalogEntry> providers,
    required Set<String> connectedIds,
    this.defaultModel,
  }) : providers = List.unmodifiable(providers),
       connectedIds = Set.unmodifiable(connectedIds);

  final List<ProviderCatalogEntry> providers;
  final Set<String> connectedIds;
  final String? defaultModel;

  List<ProviderCatalogEntry> get connectedProviders => providers
      .where((provider) => connectedIds.contains(provider.id))
      .toList();

  List<({String providerId, ProviderModelInfo model})> get freeModels => [
    for (final provider in providers)
      if (provider.id == 'opencode')
        for (final model in provider.models.values)
          if (model.isFree) (providerId: provider.id, model: model),
  ];

  factory ProviderCatalog.fromJson(Map<String, dynamic> json) {
    final rawProviders = json['all'] ?? json['providers'];
    final connected =
        (json['connected'] is List ? json['connected'] as List : const [])
            .whereType<String>()
            .toSet();
    final rows = <ProviderCatalogEntry>[];
    if (rawProviders is List) {
      for (final value in rawProviders.whereType<Map>()) {
        final provider = jsonObject(value);
        final id = jsonString(provider['id']) ?? '';
        if (id.isNotEmpty) {
          rows.add(
            ProviderCatalogEntry.fromJson(
              id,
              provider,
              connected: connected.contains(id),
            ),
          );
        }
      }
    } else if (rawProviders is Map) {
      for (final entry in rawProviders.entries) {
        if (entry.key is! String) continue;
        rows.add(
          ProviderCatalogEntry.fromJson(
            entry.key as String,
            jsonObject(entry.value),
            connected: connected.contains(entry.key),
          ),
        );
      }
    }
    return ProviderCatalog(
      providers: rows,
      connectedIds: connected,
      defaultModel: jsonString(json['model']),
    );
  }
}

class ProviderAuthOption {
  const ProviderAuthOption({
    required this.label,
    required this.value,
    this.hint,
  });

  final String label;
  final String value;
  final String? hint;

  factory ProviderAuthOption.fromJson(Map<String, dynamic> json) =>
      ProviderAuthOption(
        label: jsonString(json['label']) ?? '',
        value: jsonString(json['value']) ?? '',
        hint: jsonString(json['hint']),
      );
}

class ProviderAuthPrompt {
  const ProviderAuthPrompt({
    required this.key,
    required this.type,
    this.message,
    this.placeholder,
    this.required = true,
    this.options = const [],
    this.when = const {},
  });

  final String key;
  final String type;
  final String? message;
  final String? placeholder;
  final bool required;
  final List<ProviderAuthOption> options;
  final Map<String, dynamic> when;

  factory ProviderAuthPrompt.fromJson(Map<String, dynamic> json) =>
      ProviderAuthPrompt(
        key: jsonString(json['key']) ?? '',
        type: jsonString(json['type']) ?? 'text',
        message: jsonString(json['message']),
        placeholder: jsonString(json['placeholder']),
        required: json['required'] != false,
        options: (json['options'] is List ? json['options'] as List : const [])
            .whereType<Map>()
            .map((value) => ProviderAuthOption.fromJson(jsonObject(value)))
            .toList(),
        when: jsonObject(json['when']),
      );
}

class ProviderAuthMethod {
  ProviderAuthMethod({
    required this.type,
    required this.label,
    List<ProviderAuthPrompt> prompts = const [],
  }) : prompts = List.unmodifiable(prompts);

  final String type;
  final String label;
  final List<ProviderAuthPrompt> prompts;

  bool get isHeadless => RegExp(
    r'headless|device\s*code|device\s*flow',
    caseSensitive: false,
  ).hasMatch(label);

  factory ProviderAuthMethod.fromJson(Map<String, dynamic> json) =>
      ProviderAuthMethod(
        type: jsonString(json['type']) ?? '',
        label: jsonString(json['label']) ?? 'Đăng nhập',
        prompts: (json['prompts'] is List ? json['prompts'] as List : const [])
            .whereType<Map>()
            .map((prompt) => ProviderAuthPrompt.fromJson(jsonObject(prompt)))
            .toList(),
      );
}

class OAuthAuthorization {
  const OAuthAuthorization({
    required this.url,
    required this.method,
    required this.instructions,
  });

  final String url;
  final String method;
  final String instructions;

  factory OAuthAuthorization.fromJson(Map<String, dynamic> json) =>
      OAuthAuthorization(
        url: jsonString(json['url']) ?? '',
        method: jsonString(json['method']) ?? 'code',
        instructions: jsonString(json['instructions']) ?? '',
      );
}
