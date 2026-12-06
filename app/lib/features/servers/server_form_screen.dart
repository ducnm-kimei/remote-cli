import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/agents/agent_backend_id.dart';
import 'server_cli_settings.dart';
import 'server_profile.dart';
import 'server_repository.dart';
import '../lanes/cleanup_screen.dart';

class ServerFormScreen extends ConsumerStatefulWidget {
  const ServerFormScreen({super.key, this.serverId});

  final String? serverId;

  @override
  ConsumerState<ServerFormScreen> createState() => _ServerFormScreenState();
}

class _ServerFormScreenState extends ConsumerState<ServerFormScreen> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _host = TextEditingController();
  final _port = TextEditingController(text: '22');
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _privateKey = TextEditingController();
  final _passphrase = TextEditingController();

  ServerAuthType _authType = ServerAuthType.password;
  ServerProfile? _original;
  String? _loadError;
  bool _isLoading = false;
  bool _isSaving = false;
  bool _showPassword = false;
  bool _showPassphrase = false;

  bool get _isEditing => widget.serverId != null;
  bool get _needsSecret => !_isEditing || _original?.authType != _authType;

  @override
  void initState() {
    super.initState();
    if (_isEditing) unawaited(_loadProfile());
  }

  Future<void> _loadProfile() async {
    setState(() {
      _isLoading = true;
      _loadError = null;
    });
    try {
      final profile = await ref
          .read(serverRepositoryProvider.notifier)
          .get(widget.serverId!);
      if (!mounted) return;
      setState(() {
        _original = profile;
        if (profile == null) {
          _loadError = 'Không tìm thấy server.';
        } else {
          _name.text = profile.name;
          _host.text = profile.host;
          _port.text = profile.port.toString();
          _username.text = profile.username;
          _authType = profile.authType;
        }
      });
    } catch (_) {
      if (mounted) {
        setState(() => _loadError = 'Không thể tải thông tin server.');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  void dispose() {
    for (final controller in [
      _name,
      _host,
      _port,
      _username,
      _password,
      _privateKey,
      _passphrase,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_isSaving,
    child: Scaffold(
      appBar: AppBar(
        title: Text(_isEditing ? 'Sửa server' : 'Thêm server'),
        actions: [
          if (_original != null)
            TextButton(
              onPressed: _isSaving
                  ? null
                  : () => openCleanup(context, serverId: _original!.id),
              child: const Text('Dọn dẹp'),
            ),
          if (_original != null)
            TextButton(
              key: const ValueKey('server-cli-settings'),
              onPressed: _isSaving
                  ? null
                  : () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            ServerCliSettings(serverId: _original!.id),
                      ),
                    ),
              child: const Text('CLI'),
            ),
        ],
        leading: IconButton(
          tooltip: 'Về danh sách server',
          onPressed: _isSaving ? null : () => context.go('/'),
          icon: const Icon(Icons.arrow_back),
        ),
      ),
      body: SafeArea(
        child: _isLoading
            ? const Center(child: CircularProgressIndicator())
            : _loadError != null
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_loadError!),
                    const SizedBox(height: 12),
                    OutlinedButton(
                      onPressed: () {
                        ref.invalidate(serverRepositoryProvider);
                        unawaited(_loadProfile());
                      },
                      child: const Text('Thử lại'),
                    ),
                  ],
                ),
              )
            : SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: AbsorbPointer(
                      absorbing: _isSaving,
                      child: Form(
                        key: _formKey,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TextFormField(
                              key: const ValueKey('server-name'),
                              controller: _name,
                              decoration: const InputDecoration(
                                labelText: 'Tên server',
                              ),
                              textInputAction: TextInputAction.next,
                              textCapitalization: TextCapitalization.sentences,
                              validator: (value) =>
                                  _required(value, 'Nhập tên server.'),
                            ),
                            const SizedBox(height: 16),
                            TextFormField(
                              key: const ValueKey('server-host'),
                              controller: _host,
                              decoration: const InputDecoration(
                                labelText: 'Host',
                                hintText: 'server.example.com',
                              ),
                              keyboardType: TextInputType.url,
                              textInputAction: TextInputAction.next,
                              autocorrect: false,
                              enableSuggestions: false,
                              validator: (value) =>
                                  _required(value, 'Nhập host.'),
                            ),
                            const SizedBox(height: 16),
                            TextFormField(
                              key: const ValueKey('server-port'),
                              controller: _port,
                              decoration: const InputDecoration(
                                labelText: 'Cổng SSH',
                              ),
                              keyboardType: TextInputType.number,
                              textInputAction: TextInputAction.next,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                              ],
                              validator: (value) {
                                final port = int.tryParse(value ?? '');
                                return port == null || port < 1 || port > 65535
                                    ? 'Cổng phải từ 1 đến 65535.'
                                    : null;
                              },
                            ),
                            const SizedBox(height: 16),
                            TextFormField(
                              key: const ValueKey('server-username'),
                              controller: _username,
                              decoration: const InputDecoration(
                                labelText: 'Tên người dùng',
                              ),
                              textInputAction: TextInputAction.next,
                              autocorrect: false,
                              enableSuggestions: false,
                              validator: (value) =>
                                  _required(value, 'Nhập tên người dùng.'),
                            ),
                            const SizedBox(height: 24),
                            const Text('Kiểu xác thực'),
                            const SizedBox(height: 8),
                            SegmentedButton<ServerAuthType>(
                              segments: const [
                                ButtonSegment(
                                  value: ServerAuthType.password,
                                  label: Text('Mật khẩu'),
                                ),
                                ButtonSegment(
                                  value: ServerAuthType.privateKey,
                                  label: Text('Private key'),
                                ),
                              ],
                              selected: {_authType},
                              onSelectionChanged: (selection) {
                                setState(() => _authType = selection.single);
                              },
                            ),
                            if (_isEditing) ...[
                              const SizedBox(height: 8),
                              Text(
                                _needsSecret
                                    ? 'Nhập thông tin xác thực cho kiểu mới.'
                                    : 'Để trống mật khẩu hoặc private key để giữ thông tin xác thực đã lưu.',
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                            const SizedBox(height: 16),
                            if (_authType == ServerAuthType.password)
                              TextFormField(
                                key: const ValueKey('server-password'),
                                controller: _password,
                                decoration: InputDecoration(
                                  labelText: 'Mật khẩu',
                                  suffixIcon: IconButton(
                                    tooltip: _showPassword
                                        ? 'Ẩn mật khẩu'
                                        : 'Hiện mật khẩu',
                                    onPressed: () => setState(
                                      () => _showPassword = !_showPassword,
                                    ),
                                    icon: Icon(
                                      _showPassword
                                          ? Icons.visibility_off_outlined
                                          : Icons.visibility_outlined,
                                    ),
                                  ),
                                ),
                                obscureText: !_showPassword,
                                autocorrect: false,
                                enableSuggestions: false,
                                smartDashesType: SmartDashesType.disabled,
                                smartQuotesType: SmartQuotesType.disabled,
                                validator: (value) =>
                                    _needsSecret &&
                                        (value == null || value.isEmpty)
                                    ? 'Nhập mật khẩu.'
                                    : null,
                                onFieldSubmitted: (_) => _save(),
                              )
                            else ...[
                              TextFormField(
                                key: const ValueKey('server-private-key'),
                                controller: _privateKey,
                                decoration: const InputDecoration(
                                  labelText: 'Private key (PEM)',
                                  alignLabelWithHint: true,
                                ),
                                minLines: 5,
                                maxLines: 8,
                                keyboardType: TextInputType.multiline,
                                autocorrect: false,
                                enableSuggestions: false,
                                smartDashesType: SmartDashesType.disabled,
                                smartQuotesType: SmartQuotesType.disabled,
                                validator: (value) {
                                  final key = value?.trim() ?? '';
                                  if (key.isEmpty) {
                                    if (_needsSecret) {
                                      return 'Dán private key PEM.';
                                    }
                                    if (_passphrase.text.isNotEmpty) {
                                      return 'Dán lại private key để đổi cụm mật khẩu.';
                                    }
                                    return null;
                                  }
                                  return key.startsWith('-----BEGIN')
                                      ? null
                                      : 'Private key phải bắt đầu bằng -----BEGIN.';
                                },
                              ),
                              const SizedBox(height: 16),
                              TextFormField(
                                key: const ValueKey('server-passphrase'),
                                controller: _passphrase,
                                decoration: InputDecoration(
                                  labelText: 'Cụm mật khẩu (tuỳ chọn)',
                                  suffixIcon: IconButton(
                                    tooltip: _showPassphrase
                                        ? 'Ẩn cụm mật khẩu'
                                        : 'Hiện cụm mật khẩu',
                                    onPressed: () => setState(
                                      () => _showPassphrase = !_showPassphrase,
                                    ),
                                    icon: Icon(
                                      _showPassphrase
                                          ? Icons.visibility_off_outlined
                                          : Icons.visibility_outlined,
                                    ),
                                  ),
                                ),
                                obscureText: !_showPassphrase,
                                autocorrect: false,
                                enableSuggestions: false,
                                smartDashesType: SmartDashesType.disabled,
                                smartQuotesType: SmartQuotesType.disabled,
                                onFieldSubmitted: (_) => _save(),
                              ),
                            ],
                            if (_original?.hostKeyFingerprint != null) ...[
                              const SizedBox(height: 24),
                              const Text('Host key đã tin cậy'),
                              const SizedBox(height: 8),
                              SelectableText(_original!.hostKeyFingerprint!),
                              TextButton.icon(
                                onPressed: _isSaving ? null : _forgetHostKey,
                                icon: const Icon(Icons.key_off_outlined),
                                label: const Text('Quên host key'),
                              ),
                            ],
                            const SizedBox(height: 24),
                            FilledButton.icon(
                              onPressed: _isSaving ? null : _save,
                              icon: _isSaving
                                  ? const SizedBox.square(
                                      dimension: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.save_outlined),
                              label: Text(_isSaving ? 'Đang lưu…' : 'Lưu'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
      ),
    ),
  );

  String? _required(String? value, String message) =>
      value == null || value.trim().isEmpty ? message : null;

  Future<void> _forgetHostKey() async {
    final original = _original;
    if (original == null || _isSaving) return;
    setState(() => _isSaving = true);
    try {
      final repository = ref.read(serverRepositoryProvider.notifier);
      final latest = await repository.get(original.id);
      if (latest == null) throw StateError('Server missing');
      await ref
          .read(connectionManagerProvider.notifier)
          .disconnect(original.id);
      final updated = latest.withHostKeyFingerprint(null);
      await repository.save(updated);
      if (mounted) {
        setState(() => _original = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Đã quên host key. Lần kết nối tới sẽ yêu cầu xác minh lại.',
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Không thể quên host key. Vui lòng thử lại.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _save() async {
    if (_isSaving || !_formKey.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    setState(() => _isSaving = true);

    final latest =
        ref
            .read(serverRepositoryProvider)
            .asData
            ?.value
            .where((profile) => profile.id == _original?.id)
            .firstOrNull ??
        _original;
    final profile = ServerProfile(
      id: _original?.id ?? const Uuid().v4(),
      name: _name.text.trim(),
      host: _host.text.trim(),
      port: int.parse(_port.text),
      username: _username.text.trim(),
      authType: _authType,
      hostKeyFingerprint: _original?.hostKeyFingerprint,
      createdAt: _original?.createdAt ?? DateTime.now().toUtc(),
      enabledBackends:
          latest?.enabledBackends ?? const {AgentBackendId.opencode},
      hasSelectedBackends: latest?.hasSelectedBackends ?? false,
      cliChoiceVersion: latest?.cliChoiceVersion ?? 0,
    );
    final ServerSecret? secret;
    if (_authType == ServerAuthType.password) {
      secret = _password.text.isEmpty
          ? null
          : ServerSecret(password: _password.text);
    } else {
      secret = _privateKey.text.trim().isEmpty
          ? null
          : ServerSecret(
              privateKey: _privateKey.text.trim(),
              passphrase: _passphrase.text.isEmpty ? null : _passphrase.text,
            );
    }

    try {
      await ref
          .read(serverRepositoryProvider.notifier)
          .save(profile, secret: secret);
      if (_isEditing) {
        await ref
            .read(connectionManagerProvider.notifier)
            .disconnect(profile.id);
      }
      if (mounted) context.go('/');
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Không thể lưu server. Vui lòng thử lại.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }
}
