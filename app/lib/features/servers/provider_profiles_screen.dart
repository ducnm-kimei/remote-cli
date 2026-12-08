import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/ssh/host_key_policy.dart';
import 'provider_config.dart';
import 'provider_apply_notice.dart';
import 'provider_profile.dart';
import 'provider_profile_form.dart';
import 'provider_repository.dart';
import 'server_repository.dart';

class ProviderProfilesScreen extends ConsumerStatefulWidget {
  const ProviderProfilesScreen({super.key, this.serverId, this.action});

  final String? serverId;
  final String? action;

  @override
  ConsumerState<ProviderProfilesScreen> createState() =>
      _ProviderProfilesScreenState();
}

class _ProviderProfilesScreenState
    extends ConsumerState<ProviderProfilesScreen> {
  String? _selectedServerId;
  HostKeyInfo? _shownKey;
  bool _busy = false;
  bool _didRunInitialAction = false;

  @override
  Widget build(BuildContext context) {
    final providers = ref.watch(providerRepositoryProvider);
    final servers = ref.watch(serverRepositoryProvider);
    final connections = ref.watch(connectionManagerProvider);
    final serverList = servers.asData?.value ?? const [];
    _selectedServerId ??= widget.serverId ?? serverList.firstOrNull?.id;
    final cliOnly =
        _selectedServerId != null &&
        !(ref
                .read(connectionManagerProvider.notifier)
                .clientFor(_selectedServerId!)
                ?.supportsProviderLogin ??
            true);
    final currentKey = _selectedServerId == null
        ? null
        : connections[_selectedServerId!]?.hostKey;
    if (currentKey != null && !identical(_shownKey, currentKey)) {
      _shownKey = currentKey;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _confirmHostKey(currentKey);
      });
    }
    if (!_didRunInitialAction &&
        widget.action != null &&
        providers.hasValue &&
        serverList.isNotEmpty) {
      _didRunInitialAction = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !cliOnly) _runAction(widget.action!);
      });
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hồ sơ provider'),
        leading: IconButton(
          tooltip: 'Quay lại',
          onPressed: () => context.pop(),
          icon: const Icon(Icons.arrow_back),
        ),
        actions: [
          if (!cliOnly)
            PopupMenuButton<String>(
              tooltip: 'Thao tác provider trên server',
              onSelected: _runAction,
              itemBuilder: (context) => const [
                PopupMenuItem(value: 'install', child: Text('Cài provider…')),
                PopupMenuItem(value: 'remove', child: Text('Gỡ provider…')),
              ],
            ),
          IconButton(
            tooltip: 'Thêm hồ sơ provider',
            onPressed: _busy ? null : () => _editProfile(),
            icon: const Icon(Icons.add),
          ),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              children: [
                if (cliOnly)
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text(
                      'Cấu hình provider bằng CLI trên server: `opencode auth`',
                    ),
                  ),
                if (serverList.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                    child: DropdownButtonFormField<String>(
                      key: const ValueKey('provider-server'),
                      initialValue: _selectedServerId,
                      decoration: const InputDecoration(
                        labelText:
                            'Server dùng SSH để lấy model / cài provider',
                      ),
                      items: [
                        for (final server in serverList)
                          DropdownMenuItem(
                            value: server.id,
                            child: Text(server.name),
                          ),
                      ],
                      onChanged: _busy
                          ? null
                          : (value) =>
                                setState(() => _selectedServerId = value),
                    ),
                  ),
                if (_busy) const LinearProgressIndicator(),
                if (_selectedServerId != null)
                  ProviderApplyNotice(
                    serverId: _selectedServerId!,
                    enabled: !_busy,
                  ),
                if (serverList.isEmpty)
                  const Expanded(
                    child: Center(
                      child: Text('Thêm server trước khi quản lý provider.'),
                    ),
                  )
                else
                  Expanded(
                    child: providers.when(
                      loading: () =>
                          const Center(child: CircularProgressIndicator()),
                      error: (_, _) => const Center(
                        child: Text('Không tải được hồ sơ provider.'),
                      ),
                      data: (profiles) => profiles.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.hub_outlined, size: 48),
                                    const SizedBox(height: 12),
                                    const Text('Chưa có hồ sơ provider.'),
                                    const SizedBox(height: 12),
                                    FilledButton.icon(
                                      onPressed: _busy ? null : _editProfile,
                                      icon: const Icon(Icons.add),
                                      label: const Text('Thêm hồ sơ'),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          : ListView.separated(
                              itemCount: profiles.length,
                              separatorBuilder: (_, _) =>
                                  const Divider(height: 1),
                              itemBuilder: (context, index) {
                                final profile = profiles[index];
                                return ListTile(
                                  title: Text(profile.name),
                                  subtitle: Text(
                                    '${profile.displayProviderKey} · ${profile.models.join(', ')}',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: PopupMenuButton<String>(
                                    tooltip: 'Thao tác ${profile.name}',
                                    onSelected: (action) {
                                      switch (action) {
                                        case 'edit':
                                          _editProfile(profile);
                                        case 'install':
                                          _installProfile(profile);
                                        case 'delete':
                                          _deleteProfile(profile);
                                      }
                                    },
                                    itemBuilder: (context) => [
                                      PopupMenuItem(
                                        value: 'edit',
                                        child: Text('Sửa'),
                                      ),
                                      if (!cliOnly)
                                        const PopupMenuItem(
                                          value: 'install',
                                          child: Text('Cài provider…'),
                                        ),
                                      PopupMenuItem(
                                        value: 'delete',
                                        child: Text('Xoá hồ sơ'),
                                      ),
                                    ],
                                  ),
                                  onTap: _busy
                                      ? null
                                      : () => _editProfile(profile),
                                );
                              },
                            ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _editProfile([ProviderProfile? profile]) async {
    final saved = await showProviderProfileForm(
      context,
      profile: profile,
      serverId: _selectedServerId,
    );
    if (saved && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Đã lưu hồ sơ provider.')));
    }
  }

  Future<bool> _ensureSsh(String serverId) async {
    final manager = ref.read(connectionManagerProvider.notifier);
    if (manager.sshFor(serverId) != null) return true;
    await manager.connect(serverId);
    return mounted && manager.sshFor(serverId) != null;
  }

  Future<void> _confirmHostKey(HostKeyInfo key) async {
    final serverId = _selectedServerId;
    if (serverId == null ||
        !identical(
          ref.read(connectionManagerProvider)[serverId]?.hostKey,
          key,
        )) {
      return;
    }
    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => Consumer(
        builder: (context, ref, child) {
          ref.listen(
            connectionManagerProvider.select(
              (connections) => connections[serverId]?.hostKey,
            ),
            (_, next) {
              if (!identical(next, key) &&
                  context.mounted &&
                  ModalRoute.of(context)?.isCurrent == true) {
                Navigator.pop(context, false);
              }
            },
          );
          return AlertDialog(
            title: const Text('Tin cậy host key?'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Host: ${key.host}:${key.port}'),
                  Text('Loại key: ${key.keyType}'),
                  const SizedBox(height: 12),
                  SelectableText(key.fingerprint),
                  const SizedBox(height: 12),
                  const Text(
                    'Chỉ tiếp tục nếu fingerprint này đúng với server của bạn.',
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Huỷ'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Tin cậy & kết nối'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted) return;
    _shownKey = null;
    ref
        .read(connectionManagerProvider.notifier)
        .answerHostKey(serverId, key, accepted == true);
  }

  Future<void> _deleteProfile(ProviderProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Xoá hồ sơ provider?'),
        content: Text('Xoá “${profile.name}” cùng API key đã lưu trong app?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xoá'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await ref.read(providerRepositoryProvider.notifier).delete(profile.id);
  }

  Future<void> _runAction(String action) async {
    if (action == 'install') {
      final profiles = await ref.read(providerRepositoryProvider.future);
      if (!mounted) return;
      if (profiles.isEmpty) {
        _message('Hãy tạo hồ sơ provider trước.');
        return;
      }
      final profile = await showDialog<ProviderProfile>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Chọn hồ sơ provider'),
          children: [
            for (final item in profiles)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, item),
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(item.name),
                  subtitle: Text(item.displayProviderKey),
                ),
              ),
          ],
        ),
      );
      if (profile != null) await _installProfile(profile);
      return;
    }
    if (action == 'remove') await _removeProvider();
  }

  Future<void> _installProfile(ProviderProfile profile) async {
    final serverId = _selectedServerId;
    if (serverId == null) {
      _message('Chọn server trước khi cài provider.');
      return;
    }
    final manager = ref.read(connectionManagerProvider.notifier);
    if (!await _ensureSsh(serverId)) {
      if (!mounted) return;
      _message(
        'Không kết nối được server để cài provider. Kiểm tra log kết nối.',
      );
      return;
    }
    final ssh = manager.sshFor(serverId)!;
    final client = manager.clientFor(serverId);
    if (client == null) {
      _message('opencode chưa sẵn sàng. Cài hoặc khởi động server trước.');
      return;
    }
    if (!client.supportsProviderLogin) {
      _message('Cấu hình provider bằng CLI trên server: `opencode auth`');
      return;
    }
    String preview;
    try {
      preview = await ProviderInstaller().preview(ssh, profile);
    } catch (error) {
      _message(_providerError(error));
      return;
    }
    if (!mounted) return;
    final confirmation = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Cài ${profile.name} lên server?'),
        content: SingleChildScrollView(child: SelectableText(preview)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xác nhận'),
          ),
        ],
      ),
    );
    if (confirmation != true) return;
    setState(() => _busy = true);
    try {
      final secret = await ref
          .read(providerRepositoryProvider.notifier)
          .readSecret(profile.id);
      if (secret == null || secret.isEmpty) {
        throw StateError('Hồ sơ provider chưa có API key.');
      }
      final result = await ProviderInstaller().install(
        ssh: ssh,
        client: client,
        profile: profile,
        secret: secret,
      );
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .record(serverId, result.application);
      _message(
        result.application.applied
            ? 'Đã cài provider ${profile.displayProviderKey}.'
            : result.application.message,
      );
    } on ProviderApplyException catch (error) {
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .failed(serverId, error);
      _message(error.message);
    } catch (error) {
      _message(_providerError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeProvider() async {
    final serverId = _selectedServerId;
    if (serverId == null) {
      _message('Chọn server trước khi gỡ provider.');
      return;
    }
    final manager = ref.read(connectionManagerProvider.notifier);
    if (!await _ensureSsh(serverId)) {
      _message(
        'Không kết nối được server để gỡ provider. Kiểm tra log kết nối.',
      );
      return;
    }
    final ssh = manager.sshFor(serverId)!;
    final client = manager.clientFor(serverId);
    if (client == null) {
      _message('opencode chưa sẵn sàng. Cài hoặc khởi động server trước.');
      return;
    }
    if (!client.supportsProviderLogin) {
      _message('Cấu hình provider bằng CLI trên server: `opencode auth`');
      return;
    }
    try {
      final installed = await client.configuredProviders();
      if (!mounted) return;
      if (installed.isEmpty) {
        _message('Server chưa có provider nào để gỡ.');
        return;
      }
      final providerKey = await showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Chọn provider cần gỡ'),
          children: [
            for (final entry in installed.entries)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, entry.key),
                child: Text(
                  '${ProviderProfile.displayKey(entry.key)} · ${entry.value.join(', ')}',
                ),
              ),
          ],
        ),
      );
      if (providerKey == null || !mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(
            'Gỡ ${ProviderProfile.displayKey(providerKey)} khỏi server?',
          ),
          content: const Text('Cấu hình sẽ được sao lưu trước khi thay đổi.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Huỷ'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Gỡ provider'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      setState(() => _busy = true);
      final result = await ProviderInstaller().remove(
        ssh: ssh,
        client: client,
        providerKey: providerKey,
      );
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .record(serverId, result.application);
      _message(
        result.application.applied
            ? 'Đã gỡ provider.'
            : result.application.message,
      );
    } on ProviderApplyException catch (error) {
      ref
          .read(pendingProviderApplicationsProvider.notifier)
          .failed(serverId, error);
      _message(error.message);
    } catch (error) {
      _message(_providerError(error));
    } finally {
      if (mounted && _busy) setState(() => _busy = false);
    }
  }

  String _providerError(Object error) => switch (error) {
    FormatException() =>
      'opencode.json không phải JSON hợp lệ. Không có thay đổi nào được ghi.',
    StateError() => error.message,
    _ =>
      'Không thể cập nhật provider trên server. Kiểm tra kết nối và thử lại.',
  };

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}
