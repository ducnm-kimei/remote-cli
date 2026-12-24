enum ProviderNpm {
  openai('@ai-sdk/openai'),
  openaiCompatible('@ai-sdk/openai-compatible'),
  anthropic('@ai-sdk/anthropic');

  const ProviderNpm(this.packageName);

  final String packageName;

  static ProviderNpm fromPackageName(String value) => values.firstWhere(
    (npm) => npm.packageName == value,
    orElse: () => throw FormatException('NPM provider không hợp lệ: $value'),
  );
}

class ProviderProfile {
  const ProviderProfile({
    required this.id,
    required this.name,
    required this.providerKey,
    required this.npm,
    required this.baseURL,
    required this.models,
    this.defaultModel,
    this.headers = const {},
    this.setAsDefault = false,
    this.maxTurns,
    this.contextLimit = defaultContextLimit,
    this.outputLimit = defaultOutputLimit,
  });

  static const defaultContextLimit = 162000;
  static const defaultOutputLimit = 32000;

  final String id;
  final String name;
  final String providerKey;
  final String npm;
  final String baseURL;
  final List<String> models;
  final String? defaultModel;
  final Map<String, String> headers;
  final bool setAsDefault;
  final int? maxTurns;
  final int contextLimit;
  final int outputLimit;

  static const providerKeyPattern = r'^[a-z0-9-]+$';
  static bool looksLikeApiKey(String value) =>
      value.trim().toLowerCase().startsWith('sk-');
  static String displayKey(String value) =>
      looksLikeApiKey(value) ? '(khoá provider đã che)' : value;
  String get displayProviderKey => displayKey(providerKey);
  static final _headerNamePattern = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");

  String? validate() {
    if (maxTurns != null && maxTurns! <= 0) {
      return 'Giới hạn lượt phải lớn hơn 0.';
    }
    if (contextLimit <= 0 || outputLimit <= 0) {
      return 'Giới hạn context và output phải lớn hơn 0.';
    }
    if (name.trim().isEmpty) return 'Hãy nhập tên hồ sơ provider.';
    if (!RegExp(providerKeyPattern).hasMatch(providerKey)) {
      return 'Khoá provider chỉ được chứa chữ thường, số và dấu gạch ngang.';
    }
    try {
      ProviderNpm.fromPackageName(npm);
    } on FormatException {
      return 'Hãy chọn npm provider được hỗ trợ.';
    }
    final uri = Uri.tryParse(baseURL.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return 'Base URL phải bắt đầu bằng http:// hoặc https://.';
    }
    if (models.isEmpty || models.any((model) => model.trim().isEmpty)) {
      return 'Hãy nhập ít nhất một model.';
    }
    if (models.toSet().length != models.length) {
      return 'Danh sách model không được trùng lặp.';
    }
    if (defaultModel != null && !models.contains(defaultModel)) {
      return 'Model mặc định phải có trong danh sách model.';
    }
    if (setAsDefault && defaultModel == null) {
      return 'Chọn model mặc định để đặt làm mặc định server.';
    }
    return validateHeaders(headers);
  }

  static String? validateHeaders(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (!_headerNamePattern.hasMatch(entry.key) ||
          entry.key.trim() != entry.key) {
        return 'Tên header “${entry.key}” không hợp lệ.';
      }
      if (RegExp(r'[\r\n\x00]').hasMatch(entry.value)) {
        return 'Giá trị header không được chứa dòng mới.';
      }
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'providerKey': providerKey,
    'npm': npm,
    'baseURL': baseURL,
    'models': models,
    'defaultModel': defaultModel,
    'headers': headers,
    'setAsDefault': setAsDefault,
    'maxTurns': maxTurns,
    'contextLimit': contextLimit,
    'outputLimit': outputLimit,
  };

  factory ProviderProfile.fromJson(Map<String, dynamic> json) =>
      ProviderProfile(
        id: json['id'] as String,
        name: json['name'] as String,
        providerKey: json['providerKey'] as String,
        npm: json['npm'] as String,
        baseURL: json['baseURL'] as String,
        models: (json['models'] as List<dynamic>).cast<String>(),
        defaultModel: json['defaultModel'] as String?,
        headers: (json['headers'] as Map<String, dynamic>? ?? {}).map(
          (key, value) => MapEntry(key, value as String),
        ),
        setAsDefault: json['setAsDefault'] as bool? ?? false,
        maxTurns: (json['maxTurns'] as num?)?.toInt(),
        contextLimit:
            (json['contextLimit'] as num?)?.toInt() ?? defaultContextLimit,
        outputLimit:
            (json['outputLimit'] as num?)?.toInt() ?? defaultOutputLimit,
      );
}
