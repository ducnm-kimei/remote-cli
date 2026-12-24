import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import 'provider_config.dart';
import 'provider_profile.dart';
import 'provider_repository.dart';

Future<bool> showProviderProfileForm(
  BuildContext context, {
  ProviderProfile? profile,
  String? serverId,
  String? initialSecret,
  bool requireSecret = false,
  bool allowSetDefault = true,
}) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => ProviderProfileFormDialog(
        profile: profile,
        serverId: serverId,
        initialSecret: initialSecret,
        requireSecret: requireSecret,
        allowSetDefault: allowSetDefault,
      ),
    ) ??
    false;

class ProviderProfileFormDialog extends ConsumerStatefulWidget {
  const ProviderProfileFormDialog({
    super.key,
    this.profile,
    this.serverId,
    this.initialSecret,
    this.requireSecret = false,
    this.allowSetDefault = true,
  });

  final ProviderProfile? profile;
  final String? serverId;
  final String? initialSecret;
  final bool requireSecret;
  final bool allowSetDefault;

  @override
  ConsumerState<ProviderProfileFormDialog> createState() =>
      _ProviderProfileFormDialogState();
}

class _ProviderProfileFormDialogState
    extends ConsumerState<ProviderProfileFormDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _id = widget.profile?.id ?? ProviderRepository.newProfile().id;
  late final _name = TextEditingController(text: widget.profile?.name ?? '');
  late final _providerKey = TextEditingController(
    text: widget.profile?.providerKey ?? '',
  );
  late final _baseURL = TextEditingController(
    text: widget.profile?.baseURL ?? '',
  );
  late final _models = TextEditingController(
    text: widget.profile?.models.join('\n') ?? '',
  );
  late final _defaultModel = TextEditingController(
    text: widget.profile?.defaultModel ?? '',
  );
  late final _secret = TextEditingController(text: widget.initialSecret ?? '');
  late final _maxTurns = TextEditingController(
    text: widget.profile?.maxTurns?.toString() ?? '',
  );
  late final _contextLimit = TextEditingController(
    text: (widget.profile?.contextLimit ?? ProviderProfile.defaultContextLimit)
        .toString(),
  );
  late final _outputLimit = TextEditingController(
    text: (widget.profile?.outputLimit ?? ProviderProfile.defaultOutputLimit)
        .toString(),
  );
  late String _npm =
      widget.profile?.npm ?? ProviderNpm.openaiCompatible.packageName;
  late bool _setAsDefault = widget.profile?.setAsDefault ?? false;
  late final List<_HeaderControllers> _headers = widget.profile == null
      ? []
      : [
          for (final entry in widget.profile!.headers.entries)
            _HeaderControllers(entry.key, entry.value),
        ];
  bool _saving = false;
  bool _fetching = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _providerKey.dispose();
    _baseURL.dispose();
    _models.dispose();
    _defaultModel.dispose();
    _secret.dispose();
    _maxTurns.dispose();
    _contextLimit.dispose();
    _outputLimit.dispose();
    for (final header in _headers) {
      header.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving && !_fetching,
    child: Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 760),
        child: Form(
          key: _formKey,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.profile == null
                            ? 'Hồ sơ provider mới'
                            : 'Sửa hồ sơ provider',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Đóng',
                      onPressed: _saving || _fetching
                          ? null
                          : () => Navigator.pop(context, false),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextFormField(
                        key: const ValueKey('provider-name'),
                        controller: _name,
                        enabled: !_saving,
                        decoration: const InputDecoration(
                          labelText: 'Tên hiển thị',
                        ),
                        validator: (value) =>
                            value == null || value.trim().isEmpty
                            ? 'Hãy nhập tên hồ sơ provider.'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: const ValueKey('provider-key'),
                        controller: _providerKey,
                        enabled: !_saving,
                        autocorrect: false,
                        enableSuggestions: false,
                        obscureText: ProviderProfile.looksLikeApiKey(
                          _providerKey.text,
                        ),
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(
                          labelText: 'Khoá provider',
                          hintText: 'xingchi',
                        ),
                        validator: (value) =>
                            value == null ||
                                !RegExp(ProviderProfile.providerKeyPattern)
                                    .hasMatch(value)
                            ? 'Chỉ dùng chữ thường, số và dấu gạch ngang.'
                            : null,
                      ),
                      if (ProviderProfile.looksLikeApiKey(_providerKey.text))
                        const Text(
                          'Khoá provider trông giống API key. Hãy dùng tên định danh như xingchi; nhập bí mật vào ô API key.',
                          key: ValueKey('provider-key-warning'),
                        ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        key: const ValueKey('provider-npm'),
                        initialValue: _npm,
                        decoration: const InputDecoration(
                          labelText: 'NPM provider',
                        ),
                        items: [
                          for (final npm in ProviderNpm.values)
                            DropdownMenuItem(
                              value: npm.packageName,
                              child: Text(npm.packageName),
                            ),
                        ],
                        onChanged: _saving
                            ? null
                            : (value) => setState(() => _npm = value!),
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: const ValueKey('provider-base-url'),
                        controller: _baseURL,
                        enabled: !_saving && !_fetching,
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                        onChanged: (_) => setState(() {}),
                        decoration: const InputDecoration(
                          labelText: 'Base URL',
                        ),
                        validator: (value) {
                          final uri = Uri.tryParse(value?.trim() ?? '');
                          if (uri == null ||
                              !uri.hasAuthority ||
                              !{'http', 'https'}.contains(uri.scheme)) {
                            return 'Nhập URL http:// hoặc https:// hợp lệ.';
                          }
                          return null;
                        },
                      ),
                      if (_npm == ProviderNpm.anthropic.packageName &&
                          !(Uri.tryParse(_baseURL.text.trim())?.pathSegments
                                  .contains('v1') ??
                              false))
                        const Text(
                          'NPM Anthropic thường cần Base URL có /v1. Kiểm tra URL của nhà cung cấp trước khi lưu.',
                          key: ValueKey('provider-anthropic-url-warning'),
                        ),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: const ValueKey('provider-api-key'),
                        controller: _secret,
                        enabled: !_saving && !_fetching,
                        obscureText: true,
                        autocorrect: false,
                        decoration: InputDecoration(
                          labelText:
                              widget.profile == null || widget.requireSecret
                              ? 'API key'
                              : 'API key mới (để trống để giữ key đã lưu)',
                        ),
                        validator: (value) =>
                            (widget.profile == null || widget.requireSecret) &&
                                (value == null || value.isEmpty)
                            ? 'Hãy nhập API key.'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: const ValueKey('provider-models'),
                        controller: _models,
                        enabled: !_saving && !_fetching,
                        minLines: 2,
                        maxLines: 4,
                        decoration: const InputDecoration(
                          labelText: 'Model ID (mỗi dòng hoặc cách nhau bằng dấu phẩy)',
                        ),
                        validator: (value) => _modelIds.isEmpty
                            ? 'Hãy nhập ít nhất một model.'
                            : null,
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          key: const ValueKey('provider-fetch-models'),
                          onPressed: _saving || _fetching ? null : _fetchModels,
                          icon: _fetching
                              ? const SizedBox.square(
                                  dimension: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.download_outlined),
                          label: Text(
                            _fetching
                                ? 'Đang lấy model…'
                                : 'Lấy danh sách model',
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: const ValueKey('provider-default-model'),
                        controller: _defaultModel,
                        enabled: !_saving,
                        decoration: const InputDecoration(
                          labelText: 'Model mặc định (tuỳ chọn)',
                        ),
                        validator: (value) =>
                            value != null &&
                                value.trim().isNotEmpty &&
                                !_modelIds.contains(value.trim())
                            ? 'Model mặc định phải có trong danh sách.'
                            : null,
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        key: const ValueKey('provider-max-turns'),
                        controller: _maxTurns,
                        enabled: !_saving,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Giới hạn lượt mỗi lane (tuỳ chọn)',
                        ),
                        validator: (value) =>
                            value == null ||
                                value.trim().isEmpty ||
                                (int.tryParse(value.trim()) ?? 0) > 0
                            ? null
                            : 'Nhập số nguyên lớn hơn 0.',
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        key: const ValueKey('provider-context-limit'),
                        controller: _contextLimit,
                        enabled: !_saving,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Giới hạn context (token)',
                        ),
                        validator: (value) =>
                            (int.tryParse(value?.trim() ?? '') ?? 0) > 0
                            ? null
                            : 'Nhập số nguyên lớn hơn 0.',
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        key: const ValueKey('provider-output-limit'),
                        controller: _outputLimit,
                        enabled: !_saving,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Giới hạn output (token)',
                        ),
                        validator: (value) =>
                            (int.tryParse(value?.trim() ?? '') ?? 0) > 0
                            ? null
                            : 'Nhập số nguyên lớn hơn 0.',
                      ),
                      Text(
                        'Headers',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      for (var index = 0; index < _headers.length; index++)
                        _headerRow(index),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: _saving
                              ? null
                              : () => setState(
                                  () =>
                                      _headers.add(_HeaderControllers('', '')),
                                ),
                          icon: const Icon(Icons.add),
                          label: const Text('Thêm header'),
                        ),
                      ),
                      if (widget.allowSetDefault)
                        CheckboxListTile(
                          key: const ValueKey('provider-set-default'),
                          contentPadding: EdgeInsets.zero,
                          value: _setAsDefault,
                          title: const Text(
                            'Đặt model này làm mặc định server',
                          ),
                          onChanged: _saving
                              ? null
                              : (value) =>
                                    setState(() => _setAsDefault = value!),
                        ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            _error!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 24, 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _saving || _fetching
                          ? null
                          : () => Navigator.pop(context, false),
                      child: const Text('Huỷ'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey('provider-save'),
                      onPressed: _saving || _fetching ? null : _save,
                      child: Text(_saving ? 'Đang lưu…' : 'Lưu hồ sơ'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _headerRow(int index) {
    final header = _headers[index];
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              key: ValueKey('provider-header-name-$index'),
              controller: header.name,
              enabled: !_saving,
              autocorrect: false,
              decoration: const InputDecoration(labelText: 'Tên'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: TextField(
              key: ValueKey('provider-header-value-$index'),
              controller: header.value,
              enabled: !_saving,
              decoration: const InputDecoration(labelText: 'Giá trị'),
            ),
          ),
          IconButton(
            tooltip: 'Xoá header',
            onPressed: _saving
                ? null
                : () => setState(() {
                    _headers.removeAt(index).dispose();
                  }),
            icon: const Icon(Icons.remove_circle_outline),
          ),
        ],
      ),
    );
  }

  List<String> get _modelIds => _models.text
      .split(RegExp(r'[,\n]'))
      .map((model) => model.trim())
      .where((model) => model.isNotEmpty)
      .toSet()
      .toList();

  Map<String, String> get _headerValues => {
    for (final header in _headers)
      if (header.name.text.trim().isNotEmpty)
        header.name.text.trim(): header.value.text.replaceAll(
          '{file:~/.config/opencode/${widget.profile?.providerKey}.key}',
          '{file:~/.config/opencode/${_providerKey.text.trim()}.key}',
        ),
  };

  ProviderProfile _profile() => ProviderProfile(
    id: _id,
    name: _name.text.trim(),
    providerKey: _providerKey.text.trim(),
    npm: _npm,
    baseURL: _baseURL.text.trim(),
    models: _modelIds,
    defaultModel: _defaultModel.text.trim().isEmpty
        ? null
        : _defaultModel.text.trim(),
    headers: _headerValues,
    setAsDefault: widget.allowSetDefault && _setAsDefault,
    maxTurns: int.tryParse(_maxTurns.text.trim()),
    contextLimit: int.tryParse(_contextLimit.text.trim()) ?? 0,
    outputLimit: int.tryParse(_outputLimit.text.trim()) ?? 0,
  );

  Future<void> _fetchModels() async {
    final profile = _profile();
    final endpoint = Uri.tryParse(profile.baseURL);
    if (endpoint == null ||
        !endpoint.hasAuthority ||
        !{'http', 'https'}.contains(endpoint.scheme)) {
      setState(() => _error = 'Nhập Base URL hợp lệ trước khi lấy model.');
      return;
    }
    setState(() {
      _fetching = true;
      _error = null;
    });
    try {
      final ssh = widget.serverId == null
          ? null
          : ref
                .read(connectionManagerProvider.notifier)
                .sshFor(widget.serverId!);
      var connectedSsh = ssh;
      if (connectedSsh == null && widget.serverId != null) {
        final manager = ref.read(connectionManagerProvider.notifier);
        await manager.connect(widget.serverId!);
        if (!mounted) return;
        connectedSsh = manager.sshFor(widget.serverId!);
      }
      if (connectedSsh == null) {
        throw StateError('Hãy kết nối server trước khi lấy danh sách model.');
      }
      final secret = _secret.text.isNotEmpty
          ? _secret.text
          : widget.profile == null
          ? null
          : await ref
                .read(providerRepositoryProvider.notifier)
                .readSecret(widget.profile!.id);
      if (secret == null || secret.isEmpty) {
        throw StateError('Nhập API key để lấy danh sách model.');
      }
      final models = await ProviderInstaller().fetchModels(
        connectedSsh,
        profile,
        secret,
      );
      if (!mounted) return;
      setState(() {
        _models.text = models.join('\n');
        if (_defaultModel.text.trim().isEmpty) {
          _defaultModel.text = models.first;
        }
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is StateError || error is ArgumentError
              ? error.toString().replaceFirst('Bad state: ', '')
              : 'Không lấy được danh sách model. Kiểm tra Base URL, API key và kết nối SSH.';
        });
      }
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    for (final header in _headers) {
      final name = header.name.text.trim();
      final value = header.value.text;
      if (name.isEmpty && value.isEmpty) continue;
      if (name.isEmpty) {
        setState(() => _error = 'Hãy nhập tên cho mỗi header.');
        return;
      }
    }
    final headerNames = _headerValues.keys
        .map((name) => name.toLowerCase())
        .toList();
    if (headerNames.toSet().length != headerNames.length) {
      setState(() => _error = 'Tên header không được trùng lặp.');
      return;
    }
    final profile = _profile();
    final validation = profile.validate();
    if (validation != null) {
      setState(() => _error = validation);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref
          .read(providerRepositoryProvider.notifier)
          .save(profile, secret: _secret.text.isEmpty ? null : _secret.text);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = error is ArgumentError
              ? error.message.toString()
              : 'Không lưu được hồ sơ provider.';
        });
      }
    }
  }
}

class _HeaderControllers {
  _HeaderControllers(String name, String value)
    : name = TextEditingController(text: name),
      value = TextEditingController(text: value);

  final TextEditingController name;
  final TextEditingController value;

  void dispose() {
    name.dispose();
    value.dispose();
  }
}
