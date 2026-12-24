import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/ephemeral_session_provider.dart';
import '../../core/opencode/onboarding_models.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/ssh/local_forwarder.dart';
import '../../core/ssh/ssh_connector.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/widgets.dart';
import '../servers/provider_config.dart';
import '../servers/provider_apply_notice.dart';
import '../servers/provider_profile.dart';
import '../servers/provider_profile_form.dart';
import '../servers/provider_repository.dart';
import 'onboarding_logic.dart';
import 'device_login_view.dart';
import 'model_picker_content.dart';
import 'temporary_prompt.dart';

enum _ProviderSetupAction { oauth, apiKey }

class ModelProviderScreen extends ConsumerStatefulWidget {
  const ModelProviderScreen({
    super.key,
    required this.serverId,
    this.initialAction,
  });

  final String serverId;
  final ModelSetupAction? initialAction;

  @override
  ConsumerState<ModelProviderScreen> createState() =>
      _ModelProviderScreenState();
}

class _ModelProviderScreenState extends ConsumerState<ModelProviderScreen> {
  ProviderCatalog? _catalog;
  Map<String, List<ProviderAuthMethod>> _authMethods = const {};
  String? _defaultModel;
  Set<String> _customProviderIds = const {};
  bool _loading = true;
  bool _busy = false;
  String? _error;

  OpencodeClient? get _client =>
      ref.read(connectionManagerProvider.notifier).clientFor(widget.serverId);

  SshConnection? get _ssh =>
      ref.read(connectionManagerProvider.notifier).sshFor(widget.serverId);

  @override
  void initState() {
    super.initState();
    unawaited(
      _refresh().then((_) {
        if (mounted &&
            _catalog != null &&
            widget.initialAction != null &&
            (_client?.supportsProviderLogin ?? true)) {
          _setup(widget.initialAction!);
        }
      }),
    );
  }

  Future<void> _refresh() async {
    final client = _client;
    if (client == null) {
      setState(() {
        _loading = false;
        _error = 'Server chưa sẵn sàng.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final values = await Future.wait([
        client.providerCatalog(),
        client.providerAuthMethods(),
        client.serverConfig(),
      ]);
      if (!mounted) return;
      setState(() {
        _catalog = values[0] as ProviderCatalog;
        _authMethods = values[1] as Map<String, List<ProviderAuthMethod>>;
        _defaultModel = (values[2] as Map<String, dynamic>)['model'] as String?;
        _customProviderIds = jsonObject(
          (values[2] as Map<String, dynamic>)['provider'],
        ).keys.toSet();
        _loading = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Không tải được thông tin model và provider.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: CupertinoPageScaffold(
      backgroundColor: IosColors.resolve(IosColors.groupedBackground, context),
      navigationBar: CupertinoNavigationBar(
        backgroundColor: IosColors.resolve(IosColors.cell, context),
        automaticallyImplyLeading: false,
        leading: Navigator.of(context).canPop()
            ? const _ModelBackButton(label: 'Quay lại')
            : null,
        middle: const Text('Chọn model'),
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          onPressed: _busy || _loading ? null : _refresh,
          child: const Icon(Icons.refresh_rounded, semanticLabel: 'Làm mới'),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 800),
            child: _loading
                ? const Center(child: CupertinoActivityIndicator())
                : _error != null
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!),
                        CupertinoButton(
                          onPressed: _refresh,
                          child: const Text('Thử lại'),
                        ),
                      ],
                    ),
                  )
                : ModelPickerContent(
                    providerLogin: _client?.supportsProviderLogin ?? true,
                    models: [
                      for (final provider in _catalog!.connectedProviders)
                        for (final model in provider.models.values)
                          ModelPickerItem(
                            model: ChatModel(
                              providerId: provider.id,
                              modelId: model.id,
                              name: model.name,
                            ),
                            providerName: provider.name,
                            free: model.isFree,
                          ),
                    ],
                    selectedId: _defaultModel,
                    enabled: !_busy,
                    onSelect: (model) {
                      if (_client?.supportsDefaultModelUpdate ?? true) {
                        unawaited(_setDefaultModel(model.id));
                      } else {
                        _message(
                          'Chọn model cho từng lane trong màn hình chat.',
                        );
                      }
                    },
                    onSetup: _setup,
                    footer: Column(
                      children: [
                        ProviderApplyNotice(
                          serverId: widget.serverId,
                          enabled: !_busy,
                          onApplied: _refresh,
                        ),
                        if ((_client?.supportsDefaultModelUpdate ?? true) &&
                            _defaultModel != null &&
                            !_catalog!.connectedIds.contains(
                              _defaultModel!.split('/').first,
                            ))
                          GroupedSection(
                            footer: Text(
                              'Model mặc định $_defaultModel chưa kết nối.',
                            ),
                            children: [
                              GroupedRow(
                                title: const Text('Dùng model miễn phí'),
                                onTap: _busy
                                    ? null
                                    : () {
                                        final free = chooseFreeZenModel(
                                          _catalog!.freeModels,
                                        );
                                        if (free != null) {
                                          _setDefaultModel(
                                            '${free.providerId}/${free.model.id}',
                                          );
                                        }
                                      },
                              ),
                            ],
                          ),
                        if (_client?.supportsProviderLogin ?? true)
                          GroupedSection(
                            title: 'Quản lý provider',
                            children: [
                              for (final provider
                                  in _catalog!.connectedProviders)
                                GroupedRow(
                                  title: Text(provider.name),
                                  trailing: const Text(
                                    'Đăng xuất',
                                    style: TextStyle(fontSize: 15),
                                  ),
                                  onTap: _busy
                                      ? null
                                      : () => _disconnectProvider(
                                          provider,
                                          isCustom: _customProviderIds.contains(
                                            provider.id,
                                          ),
                                        ),
                                ),
                              GroupedRow(
                                title: const Text(
                                  'Quản lý hồ sơ provider đã lưu',
                                ),
                                chevron: true,
                                onTap: _busy ? null : _openProfiles,
                              ),
                            ],
                          ),
                        if (_busy)
                          const Padding(
                            padding: EdgeInsets.all(12),
                            child: CupertinoActivityIndicator(),
                          ),
                      ],
                    ),
                  ),
          ),
        ),
      ),
    ),
  );

  void _setup(ModelSetupAction action) {
    if (!(_client?.supportsProviderLogin ?? true)) return;
    switch (action) {
      case ModelSetupAction.chatgpt:
        unawaited(_chooseOAuthProvider('openai'));
      case ModelSetupAction.copilot:
        unawaited(_chooseOAuthProvider('github-copilot'));
      case ModelSetupAction.apiKey:
        unawaited(_chooseApiKeyProvider());
      case ModelSetupAction.custom:
        unawaited(_openAssistant());
    }
  }

  Future<void> _setDefaultModel(String model) async {
    final client = _client;
    if (client == null) return;
    setState(() => _busy = true);
    try {
      await client.setDefaultModel(model);
      await _refresh();
      if (mounted) _message('Đã đổi model mặc định.');
    } catch (_) {
      _message('Không đổi được model mặc định.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseOAuthProvider([String? preferred]) async {
    final providers = preferredOAuthProviders(
      _authMethods.entries
          .where((entry) => entry.value.any((method) => method.type == 'oauth'))
          .map((entry) => entry.key),
    );
    if (providers.isEmpty) {
      _message('Không có provider OAuth trong catalog.');
      return;
    }
    if (preferred != null && !providers.contains(preferred)) {
      _message(
        'Server chưa hỗ trợ đăng nhập ${preferred == 'openai' ? 'ChatGPT' : 'GitHub Copilot'}.',
      );
      return;
    }
    final selected =
        preferred ??
        await showCupertinoModalPopup<String>(
          context: context,
          builder: (context) => CupertinoActionSheet(
            title: const Text('Chọn tài khoản để đăng nhập'),
            actions: [
              for (final id in providers)
                CupertinoActionSheetAction(
                  onPressed: () => Navigator.pop(context, id),
                  child: Text(_providerName(id)),
                ),
            ],
            cancelButton: CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context),
              child: const Text('Huỷ'),
            ),
          ),
        );
    if (selected == null || !mounted) return;
    final provider = _catalog!.providers
        .where((item) => item.id == selected)
        .firstOrNull;
    final loggedIn = await Navigator.of(context).push<bool>(
      CupertinoPageRoute(
        builder: (_) => OAuthSetupScreen(
          serverId: widget.serverId,
          providerId: selected,
          providerName: selected == 'openai'
              ? 'ChatGPT Plus/Pro'
              : selected == 'github-copilot'
              ? 'GitHub Copilot'
              : provider?.name ?? _providerName(selected),
          methods: _authMethods[selected] ?? const [],
          onDone: _refresh,
        ),
      ),
    );
    if (mounted) await _refresh();
    if (loggedIn == true && mounted) {
      final models =
          _catalog?.providers
              .where((p) => p.id == selected)
              .firstOrNull
              ?.models
              .values
              .toList()
            ?..sort((a, b) => a.cost.compareTo(b.cost));
      if (models != null && models.isNotEmpty) {
        await _suggestDefault('$selected/${models.first.id}');
      }
    }
  }

  String _providerName(String id) =>
      _catalog!.providers
          .where((provider) => provider.id == id)
          .firstOrNull
          ?.name ??
      id;

  Future<void> _chooseApiKeyProvider() async {
    final chosen = await showDialog<ProviderCatalogEntry>(
      context: context,
      builder: (_) => _ProviderCatalogDialog(catalog: _catalog!),
    );
    if (chosen != null && mounted) await _enterApiKey(chosen);
  }

  Future<void> _enterApiKey(ProviderCatalogEntry provider) async {
    final key = await showDialog<String>(
      context: context,
      builder: (_) => _ApiKeyDialog(providerName: provider.name),
    );
    if (key == null || !mounted) return;
    final client = _client;
    if (client == null || key.isEmpty) return;
    setState(() => _busy = true);
    var verified = false;
    try {
      await client.saveProviderApiKey(provider.id, key);
      final application = await const ProviderApplier().apply(
        client: client,
        ssh: _ssh,
        changes: [
          ProviderChange(
            providerKey: provider.id,
            shouldExist: true,
            auth: true,
          ),
        ],
      );
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .record(widget.serverId, application);
      if (!application.applied) {
        _message(application.message);
        await _refresh();
        return;
      }
      final selectedModel = provider.models.values.toList()
        ..sort((a, b) => a.cost.compareTo(b.cost));
      if (selectedModel.isEmpty) {
        _message('Đã lưu API key; catalog chưa cung cấp model để kiểm tra.');
      } else {
        final result = await const TemporaryPromptRunner().run(
          client: client,
          registry: ref.read(ephemeralSessionRegistryProvider(widget.serverId)),
          model: ChatModel(
            providerId: provider.id,
            modelId: selectedModel.first.id,
          ),
          prompt: 'Chỉ trả lời: ok',
          titlePrefix: 'api-key-test',
        );
        verified = result.trim().isNotEmpty;
        _message(
          verified
              ? 'API key hoạt động. Câu trả lời: ${result.trim()}'
              : 'API key đã lưu nhưng model chưa trả lời.',
        );
      }
      await _refresh();
      if (verified && mounted) {
        await _suggestDefault('${provider.id}/${selectedModel.first.id}');
      }
    } on ProviderApplyException catch (error) {
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .failed(widget.serverId, error);
      _message(error.message);
    } catch (_) {
      _message(
        'Không kiểm tra được API key. Kiểm tra quyền, key và model provider.',
      );
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _suggestDefault(String model) async {
    if (!mounted) return;
    final use = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Đặt model mặc định?'),
        content: Text('Dùng $model cho các lane mới?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Để sau'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Đặt mặc định'),
          ),
        ],
      ),
    );
    if (use == true) await _setDefaultModel(model);
  }

  Future<void> _disconnectProvider(
    ProviderCatalogEntry provider, {
    required bool isCustom,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Đăng xuất ${provider.name}?'),
        content: Text(
          isCustom
              ? 'Cấu hình provider sẽ được sao lưu rồi gỡ khỏi server.'
              : 'Thông tin đăng nhập sẽ bị xoá khỏi server.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Đăng xuất'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final client = _client;
    if (client == null) return;
    setState(() => _busy = true);
    try {
      ProviderApplyResult application;
      if (isCustom) {
        final ssh = _ssh;
        if (ssh == null) {
          throw StateError('Server chưa sẵn sàng.');
        }
        final result = await ProviderInstaller().remove(
          ssh: ssh,
          client: client,
          providerKey: provider.id,
        );
        application = result.application;
      } else {
        await client.deleteProviderAuth(provider.id);
        application = await const ProviderApplier().apply(
          client: client,
          ssh: _ssh,
          changes: [
            ProviderChange(
              providerKey: provider.id,
              shouldExist: false,
              auth: true,
            ),
          ],
        );
      }
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .record(widget.serverId, application);
      await _refresh();
      _message(
        application.applied
            ? 'Đã đăng xuất ${provider.name}.'
            : application.message,
      );
    } on ProviderApplyException catch (error) {
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .failed(widget.serverId, error);
      _message(error.message);
    } catch (_) {
      _message('Không thể đăng xuất provider.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openAssistant() async {
    final action = await Navigator.of(context).push<_ProviderSetupAction>(
      MaterialPageRoute(
        builder: (_) => ProviderAssistantScreen(serverId: widget.serverId),
      ),
    );
    if (mounted) await _refresh();
    if (!mounted) return;
    switch (action) {
      case _ProviderSetupAction.oauth:
        await _chooseOAuthProvider();
      case _ProviderSetupAction.apiKey:
        await _chooseApiKeyProvider();
      case null:
        break;
    }
  }

  void _openProfiles() {
    context.push(
      Uri(
        path: '/providers',
        queryParameters: {'serverId': widget.serverId},
      ).toString(),
    );
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }
}

class _ModelBackButton extends StatelessWidget {
  const _ModelBackButton({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) => CupertinoButton(
    padding: EdgeInsets.zero,
    minimumSize: const Size(44, 44),
    onPressed: () => Navigator.of(context).maybePop(),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.arrow_back_ios_new_rounded, size: 20),
        const SizedBox(width: 4),
        Text(label),
      ],
    ),
  );
}

class _ProviderCatalogDialog extends StatefulWidget {
  const _ProviderCatalogDialog({required this.catalog});
  final ProviderCatalog catalog;

  @override
  State<_ProviderCatalogDialog> createState() => _ProviderCatalogDialogState();
}

class _ProviderCatalogDialogState extends State<_ProviderCatalogDialog> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const popular = [
      'openai',
      'anthropic',
      'google',
      'openrouter',
      'deepseek',
      'xai',
      'opencode',
    ];
    final filtered =
        widget.catalog.providers
            .where(
              (provider) =>
                  provider.name.toLowerCase().contains(
                    _search.text.toLowerCase(),
                  ) ||
                  provider.id.toLowerCase().contains(
                    _search.text.toLowerCase(),
                  ),
            )
            .toList()
          ..sort((a, b) {
            final ai = popular.indexOf(a.id);
            final bi = popular.indexOf(b.id);
            final priority = (ai < 0 ? popular.length : ai).compareTo(
              bi < 0 ? popular.length : bi,
            );
            return priority == 0 ? a.name.compareTo(b.name) : priority;
          });
    return AlertDialog(
      title: const Text('Chọn provider'),
      content: SizedBox(
        width: 520,
        height: 420,
        child: Column(
          children: [
            TextField(
              key: const ValueKey('provider-catalog-search'),
              controller: _search,
              decoration: const InputDecoration(labelText: 'Tìm provider'),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: filtered.length,
                itemBuilder: (context, index) {
                  final provider = filtered[index];
                  return ListTile(
                    title: Text(provider.name),
                    subtitle: Text(provider.id),
                    onTap: () => Navigator.pop(context, provider),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ],
    );
  }
}

class _ApiKeyDialog extends StatefulWidget {
  const _ApiKeyDialog({required this.providerName});
  final String providerName;

  @override
  State<_ApiKeyDialog> createState() => _ApiKeyDialogState();
}

class _ApiKeyDialogState extends State<_ApiKeyDialog> {
  final _key = TextEditingController();

  @override
  void dispose() {
    _key.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('API key · ${widget.providerName}'),
    content: TextField(
      key: const ValueKey('provider-api-key-input'),
      controller: _key,
      obscureText: true,
      autocorrect: false,
      enableSuggestions: false,
      decoration: const InputDecoration(labelText: 'API key'),
      onChanged: (_) => setState(() {}),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Huỷ'),
      ),
      FilledButton(
        onPressed: _key.text.trim().isEmpty
            ? null
            : () => Navigator.pop(context, _key.text.trim()),
        child: const Text('Lưu & kiểm tra'),
      ),
    ],
  );
}

class FreeModelBanner extends ConsumerStatefulWidget {
  const FreeModelBanner({
    super.key,
    required this.serverId,
    required this.onOpen,
  });

  final String serverId;
  final FutureOr<void> Function() onOpen;

  @override
  ConsumerState<FreeModelBanner> createState() => _FreeModelBannerState();
}

class _FreeModelBannerState extends ConsumerState<FreeModelBanner> {
  ProviderCatalog? _catalog;
  String? _defaultModel;
  bool _checked = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final client = ref
        .read(connectionManagerProvider.notifier)
        .clientFor(widget.serverId);
    if (client == null) return;
    if (!client.supportsProviderLogin) {
      if (mounted) setState(() => _checked = true);
      return;
    }
    try {
      final results = await Future.wait([
        client.providerCatalog(),
        client.serverConfig(),
      ]);
      if (!mounted) return;
      setState(() {
        _catalog = results[0] as ProviderCatalog;
        _defaultModel =
            (results[1] as Map<String, dynamic>)['model'] as String?;
        _checked = true;
      });
    } catch (_) {
      if (mounted) setState(() => _checked = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final catalog = _catalog;
    if (!_checked || catalog == null) {
      return const SizedBox.shrink();
    }
    final free = chooseFreeZenModel(catalog.freeModels);
    if (free == null) return const SizedBox.shrink();
    final defaultProvider = _defaultModel?.split('/').firstOrNull;
    final defaultUnavailable =
        _defaultModel != null &&
        !catalog.connectedIds.contains(defaultProvider);
    if (!defaultUnavailable &&
        catalog.connectedIds.any((id) => id != 'opencode')) {
      return const SizedBox.shrink();
    }
    return Card(
      color: Theme.of(context).colorScheme.tertiaryContainer,
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: ListTile(
        key: const ValueKey('free-model-onboarding-banner'),
        leading: const Icon(Icons.auto_awesome),
        title: Text(
          defaultUnavailable
              ? 'Model mặc định chưa kết nối · ${free.model.id} có thể thay thế'
              : 'Đang dùng model miễn phí · Thiết lập model riêng ›',
        ),
        subtitle: Text(
          defaultUnavailable
              ? 'Đặt model miễn phí làm mặc định hoặc kết nối provider.'
              : 'OpenCode Zen · ${free.model.id}',
        ),
        trailing: defaultUnavailable
            ? TextButton(
                onPressed: _saving
                    ? null
                    : () async {
                        setState(() => _saving = true);
                        final client = ref
                            .read(connectionManagerProvider.notifier)
                            .clientFor(widget.serverId);
                        try {
                          await client?.setDefaultModel(
                            '${free.providerId}/${free.model.id}',
                          );
                          if (mounted) await _load();
                        } catch (_) {
                          if (mounted) {
                            ScaffoldMessenger.of(this.context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Không đổi được model. Hãy thử lại.',
                                ),
                              ),
                            );
                          }
                        } finally {
                          if (mounted) setState(() => _saving = false);
                        }
                      },
                child: const Text('Dùng miễn phí'),
              )
            : const Icon(Icons.chevron_right),
        onTap: () async {
          await widget.onOpen();
          if (mounted) await _load();
        },
      ),
    );
  }
}

class OAuthSetupScreen extends ConsumerStatefulWidget {
  const OAuthSetupScreen({
    super.key,
    required this.serverId,
    required this.providerId,
    required this.providerName,
    required this.methods,
    required this.onDone,
  });

  final String serverId;
  final String providerId;
  final String providerName;
  final List<ProviderAuthMethod> methods;
  final Future<void> Function() onDone;

  @override
  ConsumerState<OAuthSetupScreen> createState() => _OAuthSetupScreenState();
}

class _OAuthSetupScreenState extends ConsumerState<OAuthSetupScreen> {
  final Map<String, TextEditingController> _inputs = {};
  final _code = TextEditingController();
  ProviderAuthMethod? _method;
  int? _methodIndex;
  OAuthAuthorization? _authorization;
  bool _authorizing = false;
  bool _waiting = false;
  bool _cancelled = false;
  Completer<void>? _callbackCancellation;
  String? _error;

  OpencodeClient? get _client =>
      ref.read(connectionManagerProvider.notifier).clientFor(widget.serverId);

  @override
  void dispose() {
    _cancelled = true;
    _cancelCallback();
    _code.dispose();
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final methods = preferredOAuthMethods(widget.methods);
    final currentInputs = {
      for (final entry in _inputs.entries) entry.key: entry.value.text,
    };
    return Scaffold(
      body: CupertinoPageScaffold(
        backgroundColor: IosColors.resolve(
          IosColors.groupedBackground,
          context,
        ),
        navigationBar: CupertinoNavigationBar(
          backgroundColor: IosColors.resolve(
            IosColors.groupedBackground,
            context,
          ),
          automaticallyImplyLeading: false,
          leading: Navigator.of(context).canPop()
              ? const _ModelBackButton(label: 'Model')
              : null,
          middle: _authorization == null
              ? Text('Đăng nhập · ${widget.providerName}')
              : null,
        ),
        child: SafeArea(
          top: false,
          child: _authorization != null
              ? DeviceLoginView(
                  providerId: widget.providerId,
                  providerName: widget.providerName,
                  authorization: _authorization!,
                  waiting: _waiting && _error == null,
                  completing: _authorizing,
                  onOpen: () => _openOAuthWebView(_authorization!.url),
                  onCancel: _cancelLogin,
                  error: _error,
                  verificationForm: _authorization!.method == 'code'
                      ? Column(
                          children: [
                            TextField(
                              key: const ValueKey('oauth-code-input'),
                              controller: _code,
                              autocorrect: false,
                              decoration: const InputDecoration(
                                labelText: 'Dán mã xác thực',
                              ),
                            ),
                            const SizedBox(height: 10),
                            PrimaryButton(
                              onPressed: _authorizing ? null : _submitCode,
                              busy: _authorizing,
                              child: const Text('Xác nhận mã'),
                            ),
                          ],
                        )
                      : null,
                )
              : ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    Text(
                      'Phương thức đăng nhập',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Material(
                      type: MaterialType.transparency,
                      child: RadioGroup<int>(
                        groupValue: _methodIndex,
                        onChanged: (index) {
                          if (_authorization != null ||
                              _authorizing ||
                              index == null) {
                            return;
                          }
                          setState(() {
                            _method = widget.methods[index];
                            _methodIndex = index;
                            for (final controller in _inputs.values) {
                              controller.clear();
                            }
                          });
                        },
                        child: Column(
                          children: [
                            for (final method in methods)
                              RadioListTile<int>(
                                value: widget.methods.indexOf(method),
                                title: Text(method.label),
                                subtitle: method.isHeadless
                                    ? const Text(
                                        'Khuyên dùng · hoạt động tốt trên iPhone',
                                      )
                                    : null,
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (_method != null)
                      for (final prompt in _method!.prompts)
                        if (isAuthPromptVisible(prompt, currentInputs))
                          _promptField(prompt),
                    if (_error != null)
                      Text(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    if (_authorization == null)
                      PrimaryButton(
                        onPressed: _method == null || _authorizing
                            ? null
                            : _authorize,
                        child: Text(
                          _authorizing ? 'Đang kết nối…' : 'Tiếp tục',
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _promptField(ProviderAuthPrompt prompt) {
    if (prompt.type == 'select' && prompt.options.isNotEmpty) {
      final value = _inputs[prompt.key]?.text;
      return DropdownButtonFormField<String>(
        key: ValueKey('oauth-prompt-${prompt.key}'),
        initialValue: prompt.options.any((option) => option.value == value)
            ? value
            : null,
        decoration: InputDecoration(labelText: prompt.message ?? prompt.key),
        items: [
          for (final option in prompt.options)
            DropdownMenuItem(value: option.value, child: Text(option.label)),
        ],
        onChanged: _authorizing || _authorization != null
            ? null
            : (selected) =>
                  setState(() => _setInput(prompt.key, selected ?? '')),
      );
    }
    return TextField(
      key: ValueKey('oauth-prompt-${prompt.key}'),
      controller: _inputs.putIfAbsent(prompt.key, TextEditingController.new),
      enabled: !_authorizing && _authorization == null,
      decoration: InputDecoration(
        labelText: prompt.message ?? prompt.key,
        hintText: prompt.placeholder,
      ),
      onChanged: (_) => setState(() {}),
    );
  }

  void _setInput(String key, String value) {
    _inputs.putIfAbsent(key, TextEditingController.new).text = value;
  }

  Future<void> _authorize() async {
    final client = _client;
    final index = _methodIndex;
    if (client == null || index == null) return;
    final inputs = <String, dynamic>{
      for (final prompt in _method!.prompts)
        if (isAuthPromptVisible(prompt, {
              for (final entry in _inputs.entries) entry.key: entry.value.text,
            }) &&
            _inputs[prompt.key]?.text.isNotEmpty == true)
          prompt.key: _inputs[prompt.key]!.text,
    };
    for (final prompt in _method!.prompts) {
      if (isAuthPromptVisible(prompt, inputs) &&
          prompt.required &&
          (inputs[prompt.key]?.toString().isEmpty ?? true)) {
        setState(() => _error = 'Hãy điền ${prompt.message ?? prompt.key}.');
        return;
      }
    }
    setState(() {
      _authorizing = true;
      _error = null;
    });
    try {
      final authorization = await client.authorizeProvider(
        providerId: widget.providerId,
        method: index,
        inputs: inputs,
      );
      if (!mounted) return;
      setState(() {
        _authorization = authorization;
        _authorizing = false;
      });
      if (authorization.method == 'auto') unawaited(_completeAutoLogin());
    } catch (_) {
      if (mounted) {
        setState(() {
          _authorizing = false;
          _error = 'Không bắt đầu được đăng nhập OAuth.';
        });
      }
    }
  }

  Future<void> _completeAutoLogin() async {
    final client = _client;
    final index = _methodIndex;
    if (client == null || index == null) return;
    _cancelled = false;
    _callbackCancellation = Completer<void>();
    setState(() => _waiting = true);
    try {
      await client.providerOAuthCallback(
        providerId: widget.providerId,
        method: index,
        timeout: const Duration(minutes: 10),
        cancelWhen: _callbackCancellation!.future,
      );
      if (!mounted || _cancelled) return;
      await _finishLogin(client);
    } on ProviderApplyException catch (error) {
      _savedLoginError(error);
    } catch (_) {
      if (mounted && !_cancelled) {
        setState(
          () => _error = 'Đăng nhập chưa hoàn tất hoặc đã hết thời gian chờ.',
        );
      }
    } finally {
      if (mounted) setState(() => _waiting = false);
    }
  }

  Future<void> _submitCode() async {
    final client = _client;
    final index = _methodIndex;
    if (client == null || index == null || _code.text.trim().isEmpty) return;
    setState(() {
      _authorizing = true;
      _error = null;
    });
    try {
      await client.providerOAuthCallback(
        providerId: widget.providerId,
        method: index,
        code: _code.text.trim(),
      );
      await _finishLogin(client);
    } on ProviderApplyException catch (error) {
      _savedLoginError(error);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Mã xác thực không hợp lệ hoặc đã hết hạn.');
      }
    } finally {
      if (mounted) setState(() => _authorizing = false);
    }
  }

  Future<void> _finishLogin(OpencodeClient client) async {
    final result = await const ProviderApplier().apply(
      client: client,
      ssh: ref.read(connectionManagerProvider.notifier).sshFor(widget.serverId),
      changes: [
        ProviderChange(
          providerKey: widget.providerId,
          shouldExist: true,
          auth: true,
        ),
      ],
    );
    if (!mounted || _cancelled) return;
    ref
        .read(pendingProviderApplicationsProvider.notifier)
        .record(widget.serverId, result);
    await widget.onDone();
    if (mounted) {
      _message(
        result.applied
            ? 'Đã đăng nhập ${widget.providerName}.'
            : result.message,
      );
      Navigator.pop(context, result.applied);
    }
  }

  void _savedLoginError(ProviderApplyException error) {
    if (!mounted) return;
    ref
        .read(pendingProviderApplicationsProvider.notifier)
        .failed(widget.serverId, error);
    setState(() => _error = error.message);
  }

  void _cancelCallback() {
    final cancellation = _callbackCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  void _cancelLogin() {
    _cancelled = true;
    _cancelCallback();
    setState(() {
      _waiting = false;
      _authorization = null;
      _error = 'Đã huỷ chờ đăng nhập trên ứng dụng.';
    });
  }

  Future<void> _openOAuthWebView(String url) async {
    final ssh = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(widget.serverId);
    if (ssh == null) {
      setState(() => _error = 'SSH chưa sẵn sàng để mở trang đăng nhập.');
      return;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => OAuthWebViewScreen(url: url, ssh: ssh),
      ),
    );
  }

  void _message(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }
}

class OAuthWebViewScreen extends StatefulWidget {
  const OAuthWebViewScreen({super.key, required this.url, required this.ssh});

  final String url;
  final SshConnection ssh;

  @override
  State<OAuthWebViewScreen> createState() => _OAuthWebViewScreenState();
}

class _OAuthWebViewScreenState extends State<OAuthWebViewScreen> {
  late final WebViewController _controller;
  bool _loading = true;
  bool _handlingCallback = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) => setState(() => _loading = true),
          onPageFinished: (_) => setState(() => _loading = false),
          onNavigationRequest: _navigation,
        ),
      )
      ..loadRequest(Uri.parse(widget.url));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Đăng nhập provider')),
    body: SafeArea(
      child: Column(
        children: [
          if (_loading || _handlingCallback) const LinearProgressIndicator(),
          if (_error != null)
            Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
          Expanded(child: WebViewWidget(controller: _controller)),
        ],
      ),
    ),
  );

  NavigationDecision _navigation(NavigationRequest request) {
    final uri = Uri.tryParse(request.url);
    if (uri != null && {'localhost', '127.0.0.1', '::1'}.contains(uri.host)) {
      if (!_handlingCallback) unawaited(_forwardCallback(uri));
      return NavigationDecision.prevent;
    }
    return NavigationDecision.navigate;
  }

  Future<void> _forwardCallback(Uri callback) async {
    setState(() {
      _handlingCallback = true;
      _error = null;
    });
    final remotePort = callback.hasPort ? callback.port : 80;
    final forwarder = LocalForwarder(widget.ssh);
    HttpClient? http;
    try {
      final localPort = await forwarder.start(remotePort);
      http = HttpClient()..findProxy = (_) => 'DIRECT';
      final request = await http.getUrl(
        Uri(
          scheme: callback.scheme == 'https' ? 'https' : 'http',
          host: '127.0.0.1',
          port: localPort,
          path: callback.path,
          query: callback.hasQuery ? callback.query : null,
        ),
      );
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final body = await response.transform(utf8.decoder).join();
      if (!mounted) return;
      await _controller.loadHtmlString(
        body.isEmpty
            ? 'Đăng nhập đã gửi về server. Bạn có thể quay lại ứng dụng.'
            : body,
        baseUrl: callback.toString(),
      );
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Không chuyển tiếp được callback đăng nhập qua SSH.',
        );
      }
    } finally {
      http?.close(force: true);
      await forwarder.close();
      if (mounted) setState(() => _handlingCallback = false);
    }
  }
}

class ProviderAssistantScreen extends ConsumerStatefulWidget {
  const ProviderAssistantScreen({super.key, required this.serverId});

  final String serverId;

  @override
  ConsumerState<ProviderAssistantScreen> createState() =>
      _ProviderAssistantScreenState();
}

class _ProviderAssistantScreenState
    extends ConsumerState<ProviderAssistantScreen> {
  final _source = TextEditingController();
  MaskedInput? _masked;
  AssistantProviderDraft? _draft;
  ProviderProfile? _reviewedProfile;
  String? _reviewedApiKeyPlaceholder;
  String? _error;
  bool _quotaLimited = false;
  bool _busy = false;
  ProviderCatalog? _catalog;
  String? _selectedModel;
  Completer<void>? _promptCancellation;
  final _conversation = <({String role, String text})>[];

  OpencodeClient? get _client =>
      ref.read(connectionManagerProvider.notifier).clientFor(widget.serverId);

  @override
  void initState() {
    super.initState();
    unawaited(_loadFreeModels());
  }

  Future<void> _loadFreeModels() async {
    try {
      final catalog = await _client?.providerCatalog();
      if (mounted && catalog != null) {
        setState(() {
          _catalog = catalog;
          _selectedModel = chooseFreeZenModel(catalog.freeModels)?.model.id;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Không tải được model miễn phí. Hãy thử lại.');
      }
    }
  }

  @override
  void dispose() {
    final cancellation = _promptCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    _source.dispose();
    _masked = null;
    _reviewedProfile = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Trợ lý provider custom')),
    body: SafeArea(
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              const Text(
                'Dán config Codex, Claude Code, lệnh curl, tài liệu hoặc base URL. Bí mật được che trên thiết bị trước khi gửi.',
              ),
              ProviderApplyNotice(serverId: widget.serverId, enabled: !_busy),
              const SizedBox(height: 12),
              if (_catalog case final catalog?)
                DropdownButtonFormField<String>(
                  key: ValueKey('assistant-model-$_selectedModel'),
                  initialValue: _selectedModel,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Model miễn phí cho trợ lý',
                  ),
                  items: [
                    for (final candidate in catalog.freeModels)
                      DropdownMenuItem(
                        value: candidate.model.id,
                        child: Text(
                          candidate.model.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _selectedModel = value),
                ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('assistant-source-input'),
                controller: _source,
                enabled: !_busy,
                minLines: 8,
                maxLines: 16,
                autocorrect: false,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  hintText: 'Dán thông tin provider tại đây…',
                ),
              ),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: _busy || _source.text.trim().isEmpty
                    ? null
                    : _askAssistant,
                icon: _busy
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.auto_awesome),
                label: Text(
                  _busy
                      ? 'Đang phân tích bằng model miễn phí…'
                      : 'Tạo cấu hình',
                ),
              ),
              if (_quotaLimited)
                Card(
                  key: const ValueKey('free-zen-quota-notice'),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(freeZenQuotaMessage),
                        TextButton.icon(
                          onPressed: _busy
                              ? null
                              : () => Navigator.pop(
                                  context,
                                  _ProviderSetupAction.oauth,
                                ),
                          icon: const Icon(Icons.account_circle_outlined),
                          label: const Text('Đăng nhập ChatGPT/Copilot'),
                        ),
                        TextButton.icon(
                          onPressed: _busy
                              ? null
                              : () => Navigator.pop(
                                  context,
                                  _ProviderSetupAction.apiKey,
                                ),
                          icon: const Icon(Icons.key_outlined),
                          label: const Text('Nhập API key'),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_masked case final masked?) ...[
                const SizedBox(height: 16),
                Text(
                  'Nội dung đã che trước khi gửi',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: SelectableText(
                      masked.text,
                      key: const ValueKey('assistant-masked-preview'),
                    ),
                  ),
                ),
                Text(
                  masked.secrets.isEmpty
                      ? 'Không phát hiện secret.'
                      : 'Đã che ${masked.secrets.length} giá trị secret: ${masked.secrets.keys.join(', ')}',
                ),
              ],
              if (_draft case final draft?) ...[
                const SizedBox(height: 16),
                Text(
                  'Cấu hình đề xuất',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                if (draft.explanation.isNotEmpty) Text(draft.explanation),
                ListTile(
                  title: const Text('Provider'),
                  subtitle: Text(
                    '${draft.profile.name} · ${draft.profile.providerKey}',
                  ),
                ),
                ListTile(
                  title: const Text('Base URL'),
                  subtitle: Text(draft.profile.baseURL),
                ),
                ListTile(
                  title: const Text('Model'),
                  subtitle: Text(draft.profile.models.join(', ')),
                ),
                Text(
                  draft.apiKeyPlaceholder == null
                      ? 'API key cần nhập trong bước tiếp theo.'
                      : 'Đã nhận diện API key đã che; giá trị thật chỉ được dùng trong bộ nhớ ứng dụng.',
                ),
                FilledButton.icon(
                  key: const ValueKey('assistant-review-apply'),
                  onPressed: _busy ? null : _reviewAndApply,
                  icon: const Icon(Icons.tune),
                  label: const Text('Xem, sửa và kiểm tra cấu hình'),
                ),
              ],
              for (final message in _conversation)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: SelectableText('${message.role}\n${message.text}'),
                  ),
                ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );

  Future<void> _askAssistant({String? repairError}) async {
    final client = _client;
    if (client == null) {
      setState(() => _error = 'Server chưa sẵn sàng.');
      return;
    }
    final previous = _reviewedProfile ?? _draft?.profile;
    final previousConfig = previous == null
        ? null
        : {
            ...previous.toJson(),
            'apiKeyPlaceholder':
                _reviewedApiKeyPlaceholder ?? _draft?.apiKeyPlaceholder,
          };
    final masked = SecretMasker.mask(
      repairError == null
          ? _source.text
          : '${_source.text}\nCấu hình trước:\n${jsonEncode(previousConfig)}\nLỗi đã che: $repairError\nHãy sửa cấu hình và trả lại JSON đầy đủ.',
      secrets: _masked?.secrets ?? const {},
      knownSecrets: previous == null
          ? const []
          : SecretMasker.sensitiveHeaderValues(previous.headers),
    );
    final prompt = masked.text;
    setState(() {
      _busy = true;
      _error = null;
      _quotaLimited = false;
      _masked = masked;
      if (repairError == null) {
        _draft = null;
        _reviewedProfile = null;
        _reviewedApiKeyPlaceholder = null;
        _conversation.clear();
      }
      _conversation.add((role: 'Bạn · nội dung đã che', text: prompt));
    });
    final cancellation = Completer<void>();
    _promptCancellation = cancellation;
    try {
      final catalog = _catalog ?? await client.providerCatalog();
      final response = await const TemporaryPromptRunner().runFree(
        client: client,
        registry: ref.read(ephemeralSessionRegistryProvider(widget.serverId)),
        catalog: catalog,
        preferredModelId: _selectedModel,
        prompt: prompt,
        system: assistantSystemPrompt,
        titlePrefix: 'setup-assistant',
        cancelWhen: cancellation.future,
        onAttempt: (modelId) {
          if (mounted) setState(() => _selectedModel = modelId);
        },
      );
      final safeResponse = _redactError(response);
      final draft = AssistantProviderParser.parse(safeResponse);
      draft.restoreProfile(_masked!);
      if (!mounted) return;
      setState(() {
        _draft = draft;
        _reviewedProfile = null;
        _reviewedApiKeyPlaceholder = null;
        _conversation.add((role: 'Trợ lý', text: safeResponse));
      });
    } on FreeZenQuotaExceeded {
      if (mounted) setState(() => _quotaLimited = true);
    } catch (error) {
      if (mounted) setState(() => _error = _safeAssistantError(error));
    } finally {
      if (!cancellation.isCompleted) cancellation.complete();
      _promptCancellation = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reviewAndApply() async {
    final draft = _draft;
    final masked = _masked;
    if (draft == null || masked == null) return;
    final actualKey = draft.apiKeyPlaceholder == null
        ? null
        : masked.reveal(draft.apiKeyPlaceholder!);
    ProviderProfile reviewProfile;
    try {
      reviewProfile = draft.restoreProfile(masked);
    } on FormatException catch (error) {
      setState(() => _error = _safeAssistantError(error));
      return;
    }
    final saved = await showProviderProfileForm(
      context,
      profile: reviewProfile,
      serverId: widget.serverId,
      initialSecret: actualKey,
      requireSecret: true,
      allowSetDefault: false,
    );
    if (!saved || !mounted) return;
    final profiles = await ref.read(providerRepositoryProvider.future);
    if (!mounted) return;
    final profile = profiles
        .where((item) => item.id == draft.profile.id)
        .firstOrNull;
    final client = _client;
    final ssh = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(widget.serverId);
    if (profile == null || client == null || ssh == null) {
      setState(() => _error = 'Không lấy được hồ sơ đã lưu hoặc kết nối SSH.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final secret = await ref
          .read(providerRepositoryProvider.notifier)
          .readSecret(profile.id);
      if (secret == null || secret.isEmpty) {
        throw StateError('Hãy nhập API key trong hồ sơ provider.');
      }
      _reviewedProfile = profile;
      final protectedProfile = SecretMasker.mask(
        jsonEncode(profile.toJson()),
        secrets: _masked!.secrets,
        knownSecrets: [
          secret,
          ...SecretMasker.sensitiveHeaderValues(profile.headers),
        ],
      );
      _masked = MaskedInput(
        text: _masked!.text,
        secrets: protectedProfile.secrets,
      );
      _reviewedApiKeyPlaceholder = protectedProfile.secrets.entries
          .firstWhere((entry) => entry.value == secret)
          .key;
      final discovered = await ProviderInstaller().fetchModels(
        ssh,
        profile,
        secret,
      );
      final checkedProfile = ProviderProfile(
        id: profile.id,
        name: profile.name,
        providerKey: profile.providerKey,
        npm: profile.npm,
        baseURL: profile.baseURL,
        headers: profile.headers,
        models: discovered,
        defaultModel: discovered.contains(profile.defaultModel)
            ? profile.defaultModel
            : discovered.first,
        maxTurns: profile.maxTurns,
        contextLimit: profile.contextLimit,
        outputLimit: profile.outputLimit,
      );
      final preview = await ProviderInstaller().preview(ssh, checkedProfile);
      if (!mounted) return;
      final installed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Áp dụng provider?'),
          content: SelectableText(preview),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Huỷ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Áp dụng'),
            ),
          ],
        ),
      );
      if (installed != true) return;
      final installation = await ProviderInstaller().install(
        ssh: ssh,
        client: client,
        profile: checkedProfile,
        secret: secret,
      );
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .record(widget.serverId, installation.application);
      if (!installation.application.applied) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(installation.application.message)),
          );
        }
        return;
      }
      final result = await const TemporaryPromptRunner().run(
        client: client,
        registry: ref.read(ephemeralSessionRegistryProvider(widget.serverId)),
        model: ChatModel(
          providerId: checkedProfile.providerKey,
          modelId: checkedProfile.defaultModel ?? discovered.first,
        ),
        prompt: 'Chỉ trả lời: ok',
        titlePrefix: 'custom-provider-test',
      );
      if (mounted) {
        setState(() => _error = null);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Provider đã áp dụng và phản hồi: ${result.trim()}'),
          ),
        );
        await _suggestDefault(
          '${checkedProfile.providerKey}/${checkedProfile.defaultModel ?? discovered.first}',
        );
      }
    } on ProviderApplyException catch (error) {
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .failed(widget.serverId, error);
      if (mounted) setState(() => _error = error.message);
    } catch (error) {
      final safeError = _redactError(error.toString());
      if (mounted) {
        setState(() => _error = 'Kiểm tra/áp dụng thất bại: $safeError');
      }
      if (mounted) {
        final repair = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Nhờ trợ lý sửa cấu hình?'),
            content: Text(safeError),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Để sau'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Nhờ trợ lý sửa'),
              ),
            ],
          ),
        );
        if (repair == true && mounted) {
          await _askAssistant(repairError: safeError);
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _suggestDefault(String model) async {
    final choose = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Đặt làm model mặc định?'),
        content: Text('Sử dụng $model cho các lane mới?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Để sau'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Đặt mặc định'),
          ),
        ],
      ),
    );
    if (choose == true) await _client?.setDefaultModel(model);
  }

  String _safeAssistantError(Object error) {
    final message = _redactError(error.toString());
    return message.length > 500 ? '${message.substring(0, 500)}…' : message;
  }

  String _redactError(String value) {
    final masked = SecretMasker.mask(
      value,
      secrets: _masked?.secrets ?? const {},
    );
    _masked = MaskedInput(text: _masked?.text ?? '', secrets: masked.secrets);
    return masked.text;
  }
}
