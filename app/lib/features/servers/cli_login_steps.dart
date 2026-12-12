import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/agents/agent_backend.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/agents/cli_login.dart';
import '../../core/agents/ios_browser.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/connection_manager.dart';
import '../lanes/bridge_connection_provider.dart';
import '../lanes/claude_accounts.dart';
import '../lanes/bridge_keychain_warning.dart';
import 'claude_account_card.dart';

typedef CliBrowserOpener = Future<void> Function(BuildContext context, Uri uri);
final cliBrowserOpenerProvider = Provider<CliBrowserOpener>(
  (ref) => _openBrowser,
);

class CliLoginSteps extends ConsumerWidget {
  const CliLoginSteps({super.key, required this.serverId, this.backendId});
  final String serverId;
  final AgentBackendId? backendId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final states = ref.watch(cliAuthProvider(serverId));
    final controller = ref.read(cliAuthProvider(serverId).notifier);
    final accounts = (backendId == null || backendId == AgentBackendId.claude)
        ? ref.watch(claudeAccountInfoProvider(serverId)).asData?.value ??
              const <BridgeAccount>[]
        : const <BridgeAccount>[];
    return Column(
      children: [
        for (final id in states.keys)
          if ((backendId == null || backendId == id) &&
              (id != AgentBackendId.claude || accounts.isEmpty) &&
              controller.flowFor(id) != null)
            CliLoginCard(
              key: ValueKey('login-flow-${id.name}'),
              flow: controller.flowFor(id)!,
              openBrowser: ref.watch(cliBrowserOpenerProvider),
            ),
        if ((backendId == null || backendId == AgentBackendId.claude) &&
            ref
                    .watch(connectionManagerProvider)[serverId]
                    ?.enabledBackends
                    .contains(AgentBackendId.claude) ==
                true &&
            ref
                    .watch(connectionManagerProvider)[serverId]
                    ?.backends[AgentBackendId.claude]
                    ?.binary !=
                null)
          ClaudeAccountsLogin(serverId: serverId, accounts: accounts),
        if ((backendId == null || backendId == AgentBackendId.codex) &&
            ref
                    .watch(connectionManagerProvider)[serverId]
                    ?.enabledBackends
                    .contains(AgentBackendId.codex) ==
                true)
          _CodexRecoveryStatus(serverId),
      ],
    );
  }
}

final _codexRecoveryProvider = StreamProvider.autoDispose
    .family<BridgeBackendInfo?, String>((ref, serverId) async* {
      final connection = await ref.watch(
        bridgeTransportProvider(serverId).future,
      );
      if (connection == null || !ref.mounted) return;
      while (ref.mounted) {
        final info = await connection.client.info();
        final codex = info.backends
            .where((row) => row.id == 'codex')
            .firstOrNull;
        yield codex;
        if (codex?.discoveryPending != true) return;
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }, retry: (count, error) => null);

class _CodexRecoveryStatus extends ConsumerWidget {
  const _CodexRecoveryStatus(this.serverId);

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = _codexRecoveryProvider(serverId);
    ref.listen(provider, (previous, next) {
      if (previous?.value?.discoveryPending == true &&
          next.asData?.value?.discoveryPending == false) {
        ref.read(retryBridgeDiscoveryProvider(serverId))();
      }
    });
    final codex = ref.watch(provider).asData?.value;
    if (codex == null) return const SizedBox.shrink();
    final status = codex.recoveryStatus;
    final systemVersion = codex.systemVersion;
    if (systemVersion != null && codex.capabilities?.prompt == true) {
      return ListTile(
        title: Text('Remote CLI đang dùng Codex ${codex.version}'),
        subtitle: Text('Codex $systemVersion vẫn được dùng trên server.'),
      );
    }
    final reason = codex.controlReason;
    if (reason == null || !codex.installed) return const SizedBox.shrink();
    final schema = codex.schemaSha256;
    final migrate = status == 'legacy_bridge';
    final canRetry =
        schema != null &&
        (status == 'install_failed' || status == 'fallback_probe_failed');
    return ListTile(
      title: Text(codex.version == null ? 'Codex' : 'Codex ${codex.version}'),
      subtitle: Text(reason),
      trailing: canRetry || migrate
          ? TextButton(
              onPressed: () async {
                try {
                  if (migrate) {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: const Text('Khởi động lại bridge?'),
                        content: const Text(
                          'Bridge cũ có thể cắt lượt đang chạy. Hãy xác nhận sau khi các lượt trên server đã kết thúc.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: const Text('Huỷ'),
                          ),
                          TextButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: const Text('Cập nhật bridge'),
                          ),
                        ],
                      ),
                    );
                    if (confirmed != true || !context.mounted) return;
                  }
                  final connection = await ref.read(
                    bridgeTransportProvider(serverId).future,
                  );
                  if (migrate) {
                    await connection?.client.migrateLegacyBridge?.call();
                    if (context.mounted) {
                      ref.invalidate(bridgeTransportProvider(serverId));
                    }
                  } else {
                    await connection?.client.retryCodexRecovery(schema!);
                    if (context.mounted) ref.invalidate(provider);
                  }
                } on RcBridgeException catch (error) {
                  if (!context.mounted) return;
                  ref.invalidate(provider);
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text(error.message)));
                } on Exception {
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        migrate
                            ? 'Chưa cập nhật được bridge.'
                            : 'Chưa thử lại được cài Codex.',
                      ),
                    ),
                  );
                }
              },
              child: Text(migrate ? 'Cập nhật bridge' : 'Thử lại'),
            )
          : null,
    );
  }
}

class ClaudeAccountsLogin extends ConsumerStatefulWidget {
  const ClaudeAccountsLogin({
    super.key,
    required this.serverId,
    this.accounts = const [],
  });
  final String serverId;
  final List<BridgeAccount> accounts;

  @override
  ConsumerState<ClaudeAccountsLogin> createState() =>
      _ClaudeAccountsLoginState();
}

class _ClaudeAccountsLoginState extends ConsumerState<ClaudeAccountsLogin> {
  final _working = <String>{};
  BridgeAccount? _added;
  String? _autoLogin;
  String? _error;
  bool _adding = false;
  List<BridgeAccount> _lastAccounts = const [];

  @override
  void didUpdateWidget(covariant ClaudeAccountsLogin oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId) {
      _lastAccounts = const [];
      _added = null;
      _autoLogin = null;
      _error = null;
      _working.clear();
      _adding = false;
    }
  }

  Future<void> _reload() async {
    ref.invalidate(claudeAccountInfoProvider(widget.serverId));
    await ref.read(claudeAccountInfoProvider(widget.serverId).future);
    if (mounted) ref.invalidate(bridgeBackendsProvider(widget.serverId));
  }

  Future<void> _add(List<BridgeAccount> accounts) async {
    final label = await showDialog<String>(
      context: context,
      builder: (_) => _AddClaudeAccountDialog(accounts: accounts),
    );
    if (label == null || !mounted) return;
    setState(() {
      _adding = true;
      _error = null;
    });
    try {
      final api = await ref.read(
        claudeAccountApiProvider(widget.serverId).future,
      );
      if (api == null) throw StateError('Bridge chưa kết nối');
      final account = await api.addAccount(label);
      if (!mounted) return;
      setState(() {
        _added = account;
        _autoLogin = account.id;
      });
      await _reload();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không thêm được tài khoản. Hãy thử lại.',
        );
      }
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _manage(
    BridgeAccount account, {
    bool logout = false,
    bool restore = false,
  }) async {
    if (!restore) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('${logout ? 'Đăng xuất' : 'Ẩn'} ${account.label}?'),
          content: Text(
            logout
                ? 'Đăng xuất Claude trên server. Bạn có thể đăng nhập lại; dữ liệu session vẫn được giữ.'
                : 'Ẩn tài khoản và các session khỏi app. Không xoá dữ liệu, không đổi alias trong shell. Bạn có thể khôi phục sau.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Huỷ'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(logout ? 'Đăng xuất' : 'Ẩn khỏi app'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() {
      _working.add(account.id);
      _error = null;
    });
    try {
      final api = await ref.read(
        claudeAccountApiProvider(widget.serverId).future,
      );
      if (api == null) throw StateError('Bridge chưa kết nối');
      if (restore) {
        await api.restoreAccount(account.id);
      } else if (logout) {
        await api.logoutAccount(account.id);
      } else {
        await api.hideAccount(account.id);
        if (_added?.id == account.id) _added = null;
      }
      if (mounted) await _reload();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không cập nhật được tài khoản. Hãy thử lại.',
        );
      }
    } finally {
      if (mounted) setState(() => _working.remove(account.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final serverId = widget.serverId;
    final info = ref.watch(claudeAccountInfoProvider(serverId));
    if (info.asData?.value case final current?) _lastAccounts = current;
    final accounts = [
      ...(info.asData?.value ??
          (_lastAccounts.isEmpty ? widget.accounts : _lastAccounts)),
    ];
    if (_added != null && !accounts.any((a) => a.id == _added!.id)) {
      accounts.add(_added!);
    }
    final visible = accounts.where((a) => !a.hidden).toList();
    final hidden = accounts.where((a) => a.hidden).toList();
    final generic = ref
        .read(cliAuthProvider(serverId).notifier)
        .flowFor(AgentBackendId.claude);
    if (visible.any((a) => a.loggedIn == true) &&
        generic != null &&
        !generic.state.canContinue &&
        !generic.state.busy) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) generic.skip();
      });
    }
    final binary = ref
        .watch(connectionManagerProvider)[serverId]
        ?.backends[AgentBackendId.claude]
        ?.binary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (info.isLoading)
          Semantics(
            label: 'Đang kiểm tra đăng nhập tài khoản Claude',
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Đang kiểm tra đăng nhập…'),
                  if (accounts.isEmpty)
                    ExcludeSemantics(
                      child: Card(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Row(
                            children: [
                              CircleAvatar(
                                backgroundColor: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerHighest,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Container(
                                      height: 12,
                                      width: 120,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .surfaceContainerHighest,
                                    ),
                                    const SizedBox(height: 8),
                                    Container(
                                      height: 10,
                                      width: 180,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .surfaceContainerHighest,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                  const LinearProgressIndicator(minHeight: 2),
                ],
              ),
            ),
          ),
        if (info.hasError || _error != null)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _error ??
                        (info.error is BridgeAccountLoadException
                            ? (info.error as BridgeAccountLoadException).message
                            : 'Không tải được tài khoản từ bridge. Hãy kiểm tra kết nối rồi thử lại.'),
                  ),
                  TextButton(
                    onPressed: () {
                      setState(() => _error = null);
                      ref.invalidate(claudeAccountInfoProvider(serverId));
                    },
                    child: const Text('Thử lại'),
                  ),
                  if (info.error is BridgeAccountLoadException &&
                      (info.error as BridgeAccountLoadException).authRejected)
                    TextButton(
                      onPressed: () async {
                        await ref.read(restartBridgeProvider)(serverId);
                        if (mounted) {
                          ref.invalidate(claudeAccountInfoProvider(serverId));
                        }
                      },
                      child: const Text('Khởi động lại bridge'),
                    ),
                ],
              ),
            ),
          ),
        if (!info.isLoading &&
            !info.hasError &&
            visible.any((a) => a.loggedIn == null))
          TextButton(
            key: const ValueKey('recheck-claude-accounts'),
            onPressed: () => unawaited(_reload().catchError((Object _) {})),
            child: const Text('Kiểm tra lại tài khoản'),
          ),
        for (final account in visible)
          if (binary != null)
            _ClaudeAccountLogin(
              key: ValueKey('claude-account-${account.id}'),
              serverId: serverId,
              account: account,
              binary: binary,
              lastVisible: visible.length == 1,
              working: _working.contains(account.id),
              autoLogin: _autoLogin == account.id,
              onLoginStarted: () {
                _autoLogin = null;
              },
              onLoggedIn: _reload,
              onLogout: () => _manage(account, logout: true),
              onHide: () => _manage(account),
            ),
        OutlinedButton.icon(
          key: const ValueKey('add-claude-account'),
          onPressed: _adding || info.isLoading || info.hasError
              ? null
              : () => _add(accounts),
          icon: _adding
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.person_add_alt_1),
          label: Text(_adding ? 'Đang thêm tài khoản…' : 'Thêm tài khoản'),
        ),
        if (hidden.isNotEmpty)
          ExpansionTile(
            key: const ValueKey('hidden-claude-accounts'),
            title: Text('Tài khoản đã ẩn (${hidden.length})'),
            children: [
              for (final account in hidden)
                ListTile(
                  title: Text(account.label),
                  subtitle: account.email == null ? null : Text(account.email!),
                  trailing: TextButton(
                    onPressed: _working.contains(account.id)
                        ? null
                        : () => _manage(account, restore: true),
                    child: Text(
                      _working.contains(account.id)
                          ? 'Đang khôi phục…'
                          : 'Khôi phục',
                    ),
                  ),
                ),
            ],
          ),
        if (generic != null && !generic.state.canContinue)
          TextButton(onPressed: generic.skip, child: const Text('Để sau')),
      ],
    );
  }
}

class _ClaudeAccountLogin extends ConsumerStatefulWidget {
  const _ClaudeAccountLogin({
    super.key,
    required this.serverId,
    required this.account,
    required this.binary,
    required this.lastVisible,
    required this.working,
    required this.autoLogin,
    required this.onLoginStarted,
    required this.onLoggedIn,
    required this.onLogout,
    required this.onHide,
  });
  final String serverId;
  final BridgeAccount account;
  final String binary;
  final bool lastVisible;
  final bool working;
  final bool autoLogin;
  final VoidCallback onLoginStarted;
  final Future<void> Function() onLoggedIn;
  final VoidCallback onLogout;
  final VoidCallback onHide;
  @override
  ConsumerState<_ClaudeAccountLogin> createState() =>
      _ClaudeAccountLoginState();
}

class _ClaudeAccountLoginState extends ConsumerState<_ClaudeAccountLogin> {
  CliLoginFlow? _flow;
  CliLoginPhase? _lastPhase;
  bool _showLogin = false;

  @override
  void initState() {
    super.initState();
    if (widget.autoLogin) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.onLoginStarted();
          _startLogin();
        }
      });
    }
  }

  void _startLogin() {
    if (widget.account.busy || widget.working) return;
    final ssh = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(widget.serverId);
    if (ssh == null) return;
    _flow ??= CliLoginFlow(
      AgentBackendId.claude,
      widget.binary,
      ref
          .read(cliLoginServiceProvider)(ssh)
          .forConfigDir(widget.account.configDir),
    )..addListener(_onFlowChanged);
    setState(() => _showLogin = true);
    _flow!.chooseLogin();
    unawaited(_flow!.start());
  }

  void _onFlowChanged() {
    final phase = _flow?.state.phase;
    if (phase == CliLoginPhase.loggedIn && phase != _lastPhase) {
      unawaited(widget.onLoggedIn().catchError((Object _) {}));
    }
    setState(() {
      if (phase == CliLoginPhase.loggedIn || phase == CliLoginPhase.skipped) {
        _showLogin = false;
      }
    });
    _lastPhase = phase;
  }

  @override
  void didUpdateWidget(covariant _ClaudeAccountLogin oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId ||
        oldWidget.binary != widget.binary ||
        oldWidget.account.configDir != widget.account.configDir ||
        (oldWidget.account.loggedIn != widget.account.loggedIn &&
            !_showLogin)) {
      _flow?.dispose();
      _flow = null;
    }
  }

  @override
  void dispose() {
    _flow?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ssh = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(widget.serverId);
    final account = widget.account;
    final card = ClaudeAccountCard(
      account: account,
      lastVisible: widget.lastVisible,
      working: widget.working || (_showLogin && _flow?.state.busy == true),
      onLogin: ssh == null ? null : _startLogin,
      onLogout: widget.onLogout,
      onHide: widget.onHide,
      loginContent: _showLogin && _flow != null
          ? CliLoginCard(
              flow: _flow!,
              openBrowser: ref.watch(cliBrowserOpenerProvider),
            )
          : null,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        card,
        if (account.loggedIn == null) Text(account.authStatusMessage),
      ],
    );
  }
}

class _AddClaudeAccountDialog extends StatefulWidget {
  const _AddClaudeAccountDialog({required this.accounts});
  final List<BridgeAccount> accounts;
  @override
  State<_AddClaudeAccountDialog> createState() =>
      _AddClaudeAccountDialogState();
}

class _AddClaudeAccountDialogState extends State<_AddClaudeAccountDialog> {
  final _label = TextEditingController();
  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  String? _validate(String value) {
    final label = value.trim().replaceAll(RegExp(r' +'), ' ');
    if (label.isEmpty) return 'Nhập tên tài khoản';
    if (value.length > 64) return 'Tên tối đa 64 ký tự';
    if (!RegExp(r'^[\p{L}\p{Nd} _-]+$', unicode: true).hasMatch(value)) {
      return 'Chỉ dùng chữ, số, khoảng trắng, dấu - hoặc _';
    }
    if (widget.accounts.any(
      (a) => a.label.toLowerCase() == label.toLowerCase(),
    )) {
      return 'Tên tài khoản đã tồn tại';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final error = _validate(_label.text);
    return AlertDialog(
      title: const Text('Thêm tài khoản Claude'),
      content: TextField(
        key: const ValueKey('claude-account-label'),
        controller: _label,
        autofocus: true,
        maxLength: 64,
        decoration: InputDecoration(
          labelText: 'Tên tài khoản',
          hintText: 'Ví dụ: Công việc',
          errorText: _label.text.isEmpty ? null : error,
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) {
          if (error == null) Navigator.pop(context, _label.text.trim());
        },
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
        FilledButton(
          key: const ValueKey('confirm-add-claude-account'),
          onPressed: error == null
              ? () => Navigator.pop(context, _label.text.trim())
              : null,
          child: const Text('Thêm và đăng nhập'),
        ),
      ],
    );
  }
}

class CliLoginCard extends StatefulWidget {
  const CliLoginCard({
    super.key,
    required this.flow,
    required this.openBrowser,
  });
  final CliLoginFlow flow;
  final CliBrowserOpener openBrowser;
  @override
  State<CliLoginCard> createState() => _CliLoginCardState();
}

class _CliLoginCardState extends State<CliLoginCard> {
  final _code = TextEditingController();
  final _key = TextEditingController();
  bool _apiKey = false;
  String? _browserError;

  @override
  void didUpdateWidget(CliLoginCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.flow, widget.flow)) {
      _code.clear();
      _key.clear();
      _apiKey = false;
      _browserError = null;
    }
  }

  @override
  void dispose() {
    _code.clear();
    _key.clear();
    _code.dispose();
    _key.dispose();
    super.dispose();
  }

  void _sendCode() {
    final value = _code.text;
    _code.clear();
    unawaited(widget.flow.submitCode(value));
  }

  void _saveKey() {
    final value = _key.text;
    _key.clear();
    unawaited(widget.flow.saveKey(value));
  }

  void _startLogin() {
    _key.clear();
    _code.clear();
    setState(() {
      _apiKey = false;
      _browserError = null;
    });
    widget.flow.chooseLogin();
    unawaited(widget.flow.start());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.flow,
    builder: (context, _) {
      final flow = widget.flow;
      final state = flow.state;
      final error = state.error ?? state.urlError;
      final id = flow.id;
      final deviceAuth = id == AgentBackendId.codex;
      final running = state.phase == CliLoginPhase.running;
      if (state.phase == CliLoginPhase.loggedIn) {
        return ListTile(
          key: ValueKey('cli-login-ok-${id.name}'),
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.check_circle, color: Colors.green),
          title: Text('${id.label} · ${state.label}'),
        );
      }
      if (state.phase == CliLoginPhase.unknown ||
          state.phase == CliLoginPhase.checking) {
        return Padding(
          key: ValueKey('cli-login-status-${id.name}'),
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${id.label} · ${state.label}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (state.phase == CliLoginPhase.unknown)
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: flow.check,
                      child: const Text('Kiểm tra lại'),
                    ),
                    TextButton(
                      onPressed: flow.chooseLogin,
                      child: const Text('Đăng nhập'),
                    ),
                  ],
                ),
            ],
          ),
        );
      }
      return Card(
        key: ValueKey('cli-login-${id.name}'),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Đăng nhập ${id.label}',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(state.label),
              if (state.busy) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ],
              if (state.phase == CliLoginPhase.verifying)
                const Text('Đang kiểm tra lại đăng nhập trên server…'),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
                if (state.detail != null)
                  ExpansionTile(
                    title: const Text('Chi tiết lỗi'),
                    children: [Text(state.detail!)],
                  ),
              ],
              if (running) ...[
                if (deviceAuth) ...[
                  const Text(
                    'Đăng nhập tài khoản ChatGPT trên trang thiết bị, rồi nhập mã dưới đây.',
                  ),
                  if (state.deviceCode case final code?)
                    SelectableText(
                      code,
                      key: const ValueKey('login-device-code-codex'),
                    ),
                ],
                if (state.output.isNotEmpty)
                  Container(
                    constraints: const BoxConstraints(maxHeight: 180),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: SingleChildScrollView(
                      child: Text(
                        state.output,
                        key: ValueKey('login-output-${id.name}'),
                      ),
                    ),
                  ),
                if (state.url case final url?)
                  OutlinedButton.icon(
                    key: ValueKey('login-browser-${id.name}'),
                    onPressed: !state.canOpenUrl
                        ? null
                        : () async {
                            final current = flow.state;
                            if (!current.canOpenUrl) return;
                            setState(() => _browserError = null);
                            try {
                              await widget.openBrowser(context, current.url!);
                            } catch (_) {
                              if (mounted) {
                                setState(
                                  () => _browserError = 'Không mở được trình duyệt. Hãy sao chép liên kết để mở trong Safari.',
                                );
                              }
                            }
                          },
                    icon: const Icon(Icons.open_in_browser),
                    label: Text('Mở trình duyệt · ${url.host}'),
                  ),
                if (_browserError != null) Text(_browserError!),
                if (state.url != null)
                  TextButton(
                    key: ValueKey('login-copy-${id.name}'),
                    onPressed: () {
                      final url = flow.state.url;
                      if (url != null) {
                        unawaited(
                          Clipboard.setData(
                            ClipboardData(text: url.toString()),
                          ),
                        );
                      }
                    },
                    child: const Text('Sao chép liên kết đầy đủ'),
                  ),
                if (state.urlError != null)
                  TextButton(
                    key: ValueKey('login-retry-${id.name}'),
                    onPressed: _startLogin,
                    child: const Text('Thử lại'),
                  ),
                if (!deviceAuth) ...[
                  TextField(
                    key: ValueKey('login-code-${id.name}'),
                    controller: _code,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'Dán mã',
                      helperText: state.awaitingCode
                          ? 'CLI đang chờ mã xác nhận'
                          : 'Dán mã hoặc URL chuyển hướng khi CLI yêu cầu',
                    ),
                    onSubmitted: (_) => _sendCode(),
                  ),
                  FilledButton(
                    onPressed: _sendCode,
                    child: const Text('Gửi mã'),
                  ),
                ],
                Wrap(
                  spacing: 8,
                  children: [
                    if (!deviceAuth) ...[
                      IconButton(
                        tooltip: 'Lựa chọn trước',
                        onPressed: () => flow.sendControl('\x1b[A'),
                        icon: const Icon(Icons.arrow_upward),
                      ),
                      IconButton(
                        tooltip: 'Lựa chọn tiếp',
                        onPressed: () => flow.sendControl('\x1b[B'),
                        icon: const Icon(Icons.arrow_downward),
                      ),
                      TextButton(
                        onPressed: () => flow.sendControl('\r'),
                        child: const Text('Enter'),
                      ),
                    ],
                    TextButton(
                      onPressed: flow.verify,
                      child: const Text('Tôi đã đăng nhập'),
                    ),
                  ],
                ),
                if (deviceAuth)
                  TextButton(
                    key: const ValueKey('login-cancel-codex'),
                    onPressed: flow.chooseLogin,
                    child: const Text('Huỷ đăng nhập'),
                  ),
              ],
              if (!state.busy) ...[
                if (state.phase == CliLoginPhase.loggedIn)
                  const Text(
                    'Thông tin xác thực chỉ lưu trên server. API key chưa được kiểm tra bằng yêu cầu tính phí.',
                  ),
                TextButton.icon(
                  key: ValueKey('login-account-${id.name}'),
                  onPressed: _startLogin,
                  icon: const Icon(Icons.person_outline),
                  label: Text(
                    deviceAuth
                        ? 'Đăng nhập bằng ChatGPT'
                        : state.canContinue
                        ? 'Đăng nhập lại bằng tài khoản'
                        : 'Tài khoản (khuyến nghị)',
                  ),
                ),
                if (!deviceAuth)
                  TextButton(
                    onPressed: () => setState(() => _apiKey = !_apiKey),
                    child: const Text('Dùng API key'),
                  ),
                if (_apiKey && !deviceAuth) ...[
                  TextField(
                    key: ValueKey('login-key-${id.name}'),
                    controller: _key,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: switch (id) {
                        AgentBackendId.claude => 'ANTHROPIC_API_KEY',
                        AgentBackendId.antigravity => 'GEMINI_API_KEY',
                        AgentBackendId.opencode || AgentBackendId.codex => '',
                      },
                    ),
                    onSubmitted: (_) => _saveKey(),
                  ),
                  if (id == AgentBackendId.antigravity)
                    const Text('Cấu hình modelProvider = gemini trên server.'),
                  FilledButton(
                    onPressed: _saveKey,
                    child: const Text('Lưu key trên server'),
                  ),
                ],
                if (state.phase == CliLoginPhase.failed)
                  TextButton(
                    onPressed: flow.check,
                    child: const Text('Kiểm tra lại'),
                  ),
              ],
              if (state.phase != CliLoginPhase.loggedIn &&
                  state.phase != CliLoginPhase.skipped)
                TextButton(
                  key: ValueKey('login-skip-${id.name}'),
                  onPressed: () {
                    _code.clear();
                    _key.clear();
                    flow.skip();
                  },
                  child: const Text('Để sau'),
                ),
            ],
          ),
        ),
      );
    },
  );
}

Future<void> _openBrowser(BuildContext context, Uri uri) async {
  if (Platform.isIOS) {
    IosBrowser.open(uri);
    return;
  }
  final controller = WebViewController()
    ..setJavaScriptMode(JavaScriptMode.unrestricted)
    ..setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: (request) {
          final target = Uri.tryParse(request.url);
          return target?.scheme == 'https'
              ? NavigationDecision.navigate
              : NavigationDecision.prevent;
        },
      ),
    );
  await controller.loadRequest(uri);
  if (!context.mounted) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (context) => Scaffold(
        appBar: AppBar(
          title: const Text('Trình duyệt đăng nhập'),
          actions: [
            IconButton(
              tooltip: 'Sao chép liên kết cho Safari',
              onPressed: () =>
                  Clipboard.setData(ClipboardData(text: uri.toString())),
              icon: const Icon(Icons.copy),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  'Nếu nhà cung cấp yêu cầu Safari, sao chép liên kết ở trên và mở trong Safari. Quay lại app để dán mã.',
                ),
              ),
              Expanded(child: WebViewWidget(controller: controller)),
            ],
          ),
        ),
      ),
    ),
  );
}
