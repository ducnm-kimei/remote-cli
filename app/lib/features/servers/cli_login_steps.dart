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
import '../../core/bridge/rc_bridge_client.dart';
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
    final bridgeAuth =
        ref.watch(bridgeAuthStatusProvider(serverId)).asData?.value ??
        const <AgentBackendId, bool>{};
    for (final entry in bridgeAuth.entries) {
      if (entry.value && !controller.needsLogin(entry.key)) {
        final flow = controller.flowFor(entry.key);
        if (flow != null &&
            flow.state.phase != CliLoginPhase.loggedIn &&
            flow.state.phase != CliLoginPhase.running &&
            flow.state.phase != CliLoginPhase.verifying) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (context.mounted) flow.markLoggedIn();
          });
        }
      }
    }
    final accounts = (backendId == null || backendId == AgentBackendId.claude)
        ? ref.watch(claudeAccountInfoProvider(serverId)).asData?.value ??
              const <BridgeAccount>[]
        : const <BridgeAccount>[];
    final agyAccounts =
        (backendId == null || backendId == AgentBackendId.antigravity)
        ? ref.watch(antigravityAccountsProvider(serverId)).asData?.value ??
              const <AntigravityAccount>[]
        : const <AntigravityAccount>[];
    return Column(
      children: [
        for (final id in states.keys)
          if ((backendId == null || backendId == id) &&
              (id != AgentBackendId.claude || accounts.isEmpty) &&
              (id != AgentBackendId.antigravity || agyAccounts.isEmpty) &&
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
        if ((backendId == null || backendId == AgentBackendId.antigravity) &&
            ref
                    .watch(connectionManagerProvider)[serverId]
                    ?.enabledBackends
                    .contains(AgentBackendId.antigravity) ==
                true &&
            ref
                    .watch(connectionManagerProvider)[serverId]
                    ?.backends[AgentBackendId.antigravity]
                    ?.binary !=
                null)
          AntigravityAccountsSection(serverId: serverId),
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
  String? _notice;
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

  Future<bool> _confirm(String title, String content, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(content),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Huỷ'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  static const _closeWarning =
      'Các session đang chạy của tài khoản này sẽ bị dừng và lưu trữ, việc đang '
      'làm dở bị cắt. Lịch sử vẫn được giữ.';

  /// Runs one account mutation and reloads. Returns false when it failed.
  Future<bool> _run(
    BridgeAccount account,
    Future<void> Function(RcBridgeClient api) action,
  ) async {
    setState(() {
      _working.add(account.id);
      _error = null;
      _notice = null;
    });
    try {
      final api = await ref.read(
        claudeAccountApiProvider(widget.serverId).future,
      );
      if (api == null) throw StateError('Bridge chưa kết nối');
      await action(api);
      if (mounted) await _reload();
      return true;
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không cập nhật được tài khoản. Hãy thử lại.',
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _working.remove(account.id));
    }
  }

  void _report(AccountActionResult result, [List<String> lines = const []]) {
    final text = [...lines, ...result.problems].join('\n');
    if (mounted && text.isNotEmpty) setState(() => _notice = text);
  }

  Future<bool> _closeSessions(BridgeAccount account) async {
    final confirmed = await _confirm(
      'Đóng session của ${account.label}?',
      _closeWarning,
      'Đóng và đăng nhập',
    );
    if (!confirmed || !mounted) return false;
    return _run(account, (api) async {
      _report(await api.closeAccountSessions(account.id));
    });
  }

  Future<void> _manage(
    BridgeAccount account, {
    bool logout = false,
    bool restore = false,
    bool remove = false,
  }) async {
    if (restore) {
      await _run(account, (api) => api.restoreAccount(account.id));
      return;
    }
    final force = account.busy && account.forceClose;
    final (title, content, action) = remove
        ? (
            'Xoá ${account.label}?',
            'Xoá tài khoản khỏi app và xoá alias trong file cấu hình shell trên '
                'server (có sao lưu). Thư mục dữ liệu và lịch sử session được giữ '
                'nguyên.',
            'Xoá tài khoản',
          )
        : logout
        ? (
            'Đăng xuất ${account.label}?',
            'Đăng xuất Claude trên server. Bạn có thể đăng nhập lại; dữ liệu session vẫn được giữ.',
            'Đăng xuất',
          )
        : (
            'Ẩn ${account.label}?',
            'Ẩn tài khoản và các session khỏi app. Không xoá dữ liệu, không đổi alias trong shell. Bạn có thể khôi phục sau.',
            'Ẩn khỏi app',
          );
    final confirmed = await _confirm(
      title,
      force ? '$content\n\n$_closeWarning' : content,
      action,
    );
    if (!confirmed || !mounted) return;
    await _run(account, (api) async {
      if (logout) {
        _report(await api.logoutAccount(account.id, force: force));
        return;
      }
      if (remove) {
        final result = await api.removeAccount(account.id, force: force);
        _report(result, [
          if (result.removedAliases.isNotEmpty)
            'Đã xoá alias: ${result.removedAliases.join(', ')}. Terminal đang mở '
                'vẫn còn alias đến khi mở lại.'
          else
            'Đã xoá tài khoản khỏi app.',
          if (result.aliasRemaining)
            'Alias còn được định nghĩa ở file khác, hãy tự xoá trên server.',
        ]);
      } else {
        _report(await api.hideAccount(account.id, force: force));
      }
      if (_added?.id == account.id) _added = null;
    });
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
        if (_notice case final notice?)
          Card(
            child: ListTile(
              title: Text(notice),
              trailing: IconButton(
                tooltip: 'Đóng thông báo',
                icon: const Icon(Icons.close),
                onPressed: () => setState(() => _notice = null),
              ),
            ),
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
              onRemove: () => _manage(account, remove: true),
              onCloseSessions: () => _closeSessions(account),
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
    required this.onRemove,
    required this.onCloseSessions,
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
  final VoidCallback onRemove;
  final Future<bool> Function() onCloseSessions;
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

  Future<void> _startLogin() async {
    if (widget.working) return;
    if (widget.account.busy) {
      if (!widget.account.forceClose) return;
      if (!await widget.onCloseSessions() || !mounted) return;
    }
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
      onViewLimit: () => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) =>
            _ClaudeQuotaSheet(serverId: widget.serverId, account: account),
      ),
      onLogin: ssh == null ? null : _startLogin,
      onLogout: widget.onLogout,
      onHide: widget.onHide,
      onRemove: widget.onRemove,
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
                if (id == AgentBackendId.antigravity)
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      'Mở liên kết Google bên dưới để đăng nhập, sau đó sao chép mã xác nhận (hoặc URL callback) dán vào ô bên dưới.',
                    ),
                  ),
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
                    if (!deviceAuth && id != AgentBackendId.antigravity) ...[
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

final antigravityAccountsProvider = FutureProvider.autoDispose
    .family<List<AntigravityAccount>, String>((ref, serverId) async {
      final connection = await ref.watch(
        bridgeTransportProvider(serverId).future,
      );
      if (connection == null) return const [];
      try {
        final accounts = await connection.client.antigravityAccounts();
        if (accounts.any((a) => a.active && a.loggedIn == true)) {
          ref
              .read(cliAuthProvider(serverId).notifier)
              .markLoggedIn(AgentBackendId.antigravity);
        }
        return accounts;
      } on RcBridgeException {
        return const [];
      }
    }, retry: (count, error) => null);

class AntigravityAccountsSection extends ConsumerStatefulWidget {
  const AntigravityAccountsSection({super.key, required this.serverId});
  final String serverId;

  @override
  ConsumerState<AntigravityAccountsSection> createState() =>
      _AntigravityAccountsSectionState();
}

class _AntigravityAccountsSectionState
    extends ConsumerState<AntigravityAccountsSection> {
  final _working = <String>{};
  String? _autoLoginId;
  String? _error;
  bool _adding = false;

  Future<void> _reload() async {
    ref.invalidate(antigravityAccountsProvider(widget.serverId));
    await ref.read(antigravityAccountsProvider(widget.serverId).future);
    if (mounted) {
      ref.invalidate(bridgeBackendsProvider(widget.serverId));
      unawaited(
        ref
            .read(cliAuthProvider(widget.serverId).notifier)
            .flowFor(AgentBackendId.antigravity)
            ?.check(),
      );
    }
  }

  Future<void> _add() async {
    final controller = TextEditingController();
    final label = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Thêm tài khoản Antigravity'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Tên gợi nhớ',
            hintText: 'Ví dụ: Work, Cá nhân…',
          ),
          onSubmitted: (v) => Navigator.pop(context, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Thêm'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (label == null || label.isEmpty || !mounted) return;
    setState(() {
      _adding = true;
      _error = null;
    });
    try {
      final connection = await ref.read(
        bridgeTransportProvider(widget.serverId).future,
      );
      if (connection == null) throw StateError('Bridge chưa kết nối');
      final created = await connection.client.addAntigravityAccount(label);
      if (!mounted) return;
      setState(() => _autoLoginId = created.id);
      await _reload();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không thêm được tài khoản Antigravity.',
        );
      }
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _activate(AntigravityAccount account) async {
    setState(() {
      _working.add(account.id);
      _error = null;
    });
    try {
      final connection = await ref.read(
        bridgeTransportProvider(widget.serverId).future,
      );
      if (connection == null) throw StateError('Bridge chưa kết nối');
      await connection.client.activateAntigravityAccount(account.id);
      if (mounted) await _reload();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không chuyển được tài khoản.',
        );
      }
    } finally {
      if (mounted) setState(() => _working.remove(account.id));
    }
  }

  Future<void> _logout(AntigravityAccount account) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Đăng xuất ${account.label}?'),
        content: const Text(
          'Xoá phiên đăng nhập Antigravity của tài khoản này trên server. Dữ liệu hội thoại vẫn được giữ.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Đăng xuất'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _working.add(account.id);
      _error = null;
    });
    try {
      final connection = await ref.read(
        bridgeTransportProvider(widget.serverId).future,
      );
      if (connection == null) throw StateError('Bridge chưa kết nối');
      await connection.client.logoutAntigravityAccount(account.id);
      if (mounted) await _reload();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không đăng xuất được tài khoản.',
        );
      }
    } finally {
      if (mounted) setState(() => _working.remove(account.id));
    }
  }

  Future<void> _delete(AntigravityAccount account) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Xoá tài khoản ${account.label}?'),
        content: const Text(
          'Xoá cấu hình tài khoản này khỏi danh sách. Lịch sử hội thoại chung vẫn được giữ nguyên.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Xoá'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _working.add(account.id);
      _error = null;
    });
    try {
      final connection = await ref.read(
        bridgeTransportProvider(widget.serverId).future,
      );
      if (connection == null) throw StateError('Bridge chưa kết nối');
      await connection.client.deleteAntigravityAccount(account.id);
      if (mounted) await _reload();
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = error is RcBridgeException
              ? error.message
              : 'Không xoá được tài khoản.',
        );
      }
    } finally {
      if (mounted) setState(() => _working.remove(account.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final asyncAccounts = ref.watch(
      antigravityAccountsProvider(widget.serverId),
    );
    final binary = ref
        .watch(connectionManagerProvider)[widget.serverId]
        ?.backends[AgentBackendId.antigravity]
        ?.binary;
    final accounts =
        asyncAccounts.asData?.value ?? const <AntigravityAccount>[];
    if (binary == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Tài khoản Antigravity',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              IconButton(
                tooltip: 'Làm mới danh sách tài khoản',
                onPressed: asyncAccounts.isLoading
                    ? null
                    : () => unawaited(_reload().catchError((Object _) {})),
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ],
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (asyncAccounts.isLoading && accounts.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(),
          ),
        for (final account in accounts)
          _AntigravityAccountTile(
            key: ValueKey('agy-account-${account.id}'),
            serverId: widget.serverId,
            account: account,
            binary: binary,
            working: _working.contains(account.id),
            autoLogin: _autoLoginId == account.id,
            onLoginStarted: () => _autoLoginId = null,
            onLoggedIn: _reload,
            onActivate: () => _activate(account),
            onLogout: () => _logout(account),
            onDelete: account.isDefault ? null : () => _delete(account),
          ),
        OutlinedButton.icon(
          key: const ValueKey('add-antigravity-account'),
          onPressed: _adding ? null : _add,
          icon: _adding
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.person_add_alt_1),
          label: Text(
            _adding ? 'Đang thêm tài khoản…' : 'Thêm tài khoản Antigravity',
          ),
        ),
      ],
    );
  }
}

class _AntigravityAccountTile extends ConsumerStatefulWidget {
  const _AntigravityAccountTile({
    super.key,
    required this.serverId,
    required this.account,
    required this.binary,
    required this.working,
    required this.autoLogin,
    required this.onLoginStarted,
    required this.onLoggedIn,
    required this.onActivate,
    required this.onLogout,
    this.onDelete,
  });

  final String serverId;
  final AntigravityAccount account;
  final String binary;
  final bool working;
  final bool autoLogin;
  final VoidCallback onLoginStarted;
  final Future<void> Function() onLoggedIn;
  final VoidCallback onActivate;
  final VoidCallback onLogout;
  final VoidCallback? onDelete;

  @override
  ConsumerState<_AntigravityAccountTile> createState() =>
      _AntigravityAccountTileState();
}

class _AntigravityAccountTileState
    extends ConsumerState<_AntigravityAccountTile> {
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
    if (widget.working) return;
    final ssh = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(widget.serverId);
    if (ssh == null) return;
    final baseService = ref.read(cliLoginServiceProvider)(ssh);
    final service = widget.account.homeDir == null
        ? baseService
        : baseService.forConfigDir(widget.account.homeDir!);
    _flow ??= CliLoginFlow(AgentBackendId.antigravity, widget.binary, service)
      ..addListener(_onFlowChanged);
    setState(() => _showLogin = true);
    _flow!.chooseLogin();
    unawaited(_flow!.start());
  }

  void _onFlowChanged() {
    final phase = _flow?.state.phase;
    if (phase == CliLoginPhase.loggedIn && phase != _lastPhase) {
      unawaited(widget.onLoggedIn().catchError((Object _) {}));
    }
    if (mounted) {
      setState(() {
        if (phase == CliLoginPhase.loggedIn || phase == CliLoginPhase.skipped) {
          _showLogin = false;
        }
      });
    }
    _lastPhase = phase;
  }

  @override
  void dispose() {
    _flow?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final account = widget.account;
    final theme = Theme.of(context);
    final statusText = account.loggedIn == true
        ? (account.email ?? 'Đã đăng nhập')
        : account.loggedIn == false
        ? 'Chưa đăng nhập'
        : 'Chưa xác định';
    final statusColor = account.loggedIn == true
        ? Colors.green.shade700
        : account.loggedIn == false
        ? Colors.orange.shade800
        : theme.colorScheme.onSurfaceVariant;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  account.active
                      ? Icons.check_circle
                      : Icons.account_circle_outlined,
                  color: account.active ? Colors.green : null,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              account.label,
                              style: theme.textTheme.titleSmall,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (account.active) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.green.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                'Đang dùng',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: Colors.green.shade800,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        statusText,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: statusColor,
                        ),
                      ),
                    ],
                  ),
                ),
                if (widget.working)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  PopupMenuButton<String>(
                    key: ValueKey('agy-account-menu-${account.id}'),
                    tooltip: 'Tuỳ chọn tài khoản ${account.label}',
                    icon: const Icon(Icons.more_vert),
                    onSelected: (value) {
                      if (value == 'limit') {
                        showModalBottomSheet<void>(
                          context: context,
                          isScrollControlled: true,
                          showDragHandle: true,
                          builder: (_) => _AntigravityQuotaSheet(
                            serverId: widget.serverId,
                            account: account,
                          ),
                        );
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem<String>(
                        value: 'limit',
                        child: Text('Xem giới hạn (Limit)'),
                      ),
                    ],
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                if (!account.active)
                  FilledButton.tonal(
                    onPressed: widget.working ? null : widget.onActivate,
                    child: const Text('Dùng tài khoản này'),
                  ),
                OutlinedButton(
                  onPressed: widget.working ? null : _startLogin,
                  child: Text(
                    account.loggedIn == true ? 'Đăng nhập lại' : 'Đăng nhập',
                  ),
                ),
                if (account.loggedIn == true)
                  TextButton(
                    onPressed: widget.working ? null : widget.onLogout,
                    child: const Text('Đăng xuất'),
                  ),
                if (widget.onDelete != null)
                  TextButton(
                    onPressed: widget.working ? null : widget.onDelete,
                    child: const Text('Xoá'),
                  ),
              ],
            ),
            if (_showLogin && _flow != null) ...[
              const SizedBox(height: 8),
              CliLoginCard(
                flow: _flow!,
                openBrowser: ref.watch(cliBrowserOpenerProvider),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ClaudeQuotaSheet extends ConsumerStatefulWidget {
  const _ClaudeQuotaSheet({required this.serverId, required this.account});

  final String serverId;
  final BridgeAccount account;

  @override
  ConsumerState<_ClaudeQuotaSheet> createState() => _ClaudeQuotaSheetState();
}

class _ClaudeQuotaSheetState extends ConsumerState<_ClaudeQuotaSheet> {
  ClaudeAccountQuota? _quota;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final connection = await ref.read(
        bridgeTransportProvider(widget.serverId).future,
      );
      if (connection == null) {
        throw StateError('Bridge chưa kết nối.');
      }
      final quota = await connection.client.claudeAccountUsage(
        widget.account.id,
      );
      if (!mounted) return;
      setState(() {
        _quota = quota;
        _loading = false;
      });
    } on RcBridgeException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.message;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'Không tải được giới hạn của tài khoản Claude này.';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final account = widget.account;
    final quota = _quota;
    final plan = quota?.plan ?? account.plan;
    final planLabel = plan == null || plan.isEmpty
        ? null
        : '${plan[0].toUpperCase()}${plan.substring(1)}';
    final localLimit = quota?.localLimit ?? account.limit;
    final localReset = localLimit?.resetsAt?.toLocal();
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                'Giới hạn · ${account.label}',
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                            if (planLabel != null) ...[
                              const SizedBox(width: 8),
                              Chip(
                                label: Text(planLabel),
                                visualDensity: VisualDensity.compact,
                                side: BorderSide.none,
                              ),
                            ],
                          ],
                        ),
                        if (account.email != null)
                          Text(
                            account.email!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Tải lại',
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_error != null)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _error!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.tonal(
                      onPressed: _load,
                      child: const Text('Thử lại'),
                    ),
                  ],
                )
              else if (quota != null) ...[
                if (quota.windows.isEmpty)
                  Text(
                    quota.note ?? 'Chưa có dữ liệu giới hạn cho tài khoản này.',
                  )
                else
                  for (final w in quota.windows) ...[
                    Builder(
                      builder: (context) {
                        final used = w.utilization.clamp(0.0, 100.0);
                        final usedPct = used.round();
                        final remainPct = (100 - usedPct).clamp(0, 100);
                        final barColor = usedPct >= 90
                            ? theme.colorScheme.error
                            : usedPct >= 70
                            ? Colors.orange.shade700
                            : Colors.green.shade600;
                        final reset = w.resetsAt?.toLocal();
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      w.name,
                                      style: theme.textTheme.bodyMedium,
                                    ),
                                  ),
                                  Text(
                                    'Đã dùng $usedPct% · Còn $remainPct%',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: barColor,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: LinearProgressIndicator(
                                  value: used / 100.0,
                                  minHeight: 6,
                                  color: barColor,
                                ),
                              ),
                              if (reset != null) ...[
                                const SizedBox(height: 4),
                                Text(
                                  'Làm mới: ${_formatResetTime(reset)}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                              if (w.lockedReason != null &&
                                  w.lockedReason!.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  w.lockedReason!,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.error,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                if (quota.breakdown.isNotEmpty) ...[
                  const Divider(height: 16),
                  Text('Chi tiết 7 ngày', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 6),
                  for (final row in quota.breakdown)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              row.name,
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                          Text(
                            '${row.percentOfLimit.round()}% giới hạn',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
                if (quota.extraUsage != null) ...[
                  const Divider(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Extra usage',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      Text(
                        quota.extraUsage!.enabled
                            ? (quota.extraUsage!.utilization != null
                                  ? 'Bật (${quota.extraUsage!.utilization!.round()}%)'
                                  : 'Đang bật')
                            : 'Đang tắt',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ],
                if (localLimit?.blocked == true ||
                    localLimit?.warning == true) ...[
                  const Divider(height: 16),
                  Text(
                    localLimit!.blocked
                        ? 'Phiên gần nhất đã chạm giới hạn${localReset == null ? '' : ' (làm mới ${_formatResetTime(localReset)})'}.'
                        : 'Phiên gần nhất cảnh báo sắp chạm giới hạn.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: localLimit.blocked
                          ? theme.colorScheme.error
                          : Colors.orange.shade800,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

String _formatResetTime(DateTime local) {
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  final dd = local.day.toString().padLeft(2, '0');
  final mo = local.month.toString().padLeft(2, '0');
  final now = DateTime.now();
  if (local.year == now.year &&
      local.month == now.month &&
      local.day == now.day) {
    return 'Hôm nay $hh:$mm';
  }
  return '$dd/$mo $hh:$mm';
}

class _AntigravityQuotaSheet extends ConsumerStatefulWidget {
  const _AntigravityQuotaSheet({required this.serverId, required this.account});

  final String serverId;
  final AntigravityAccount account;

  @override
  ConsumerState<_AntigravityQuotaSheet> createState() =>
      _AntigravityQuotaSheetState();
}

class _AntigravityQuotaSheetState
    extends ConsumerState<_AntigravityQuotaSheet> {
  AntigravityAccountQuota? _quota;
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final connection = await ref.read(
        bridgeTransportProvider(widget.serverId).future,
      );
      if (connection == null) {
        throw StateError('Bridge chưa kết nối.');
      }
      final quota = await connection.client.antigravityAccountUsage(
        widget.account.id,
      );
      if (!mounted) return;
      setState(() {
        _quota = quota;
        _loading = false;
      });
    } on RcBridgeException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.message;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'Không tải được giới hạn của tài khoản này.';
        _loading = false;
      });
    }
  }

  String _bucketTitle(AntigravityQuotaBucket bucket) {
    if (bucket.window == '5h') return 'Giới hạn 5 giờ còn lại';
    if (bucket.window == 'weekly') return 'Giới hạn tuần còn lại';
    return bucket.name.isNotEmpty ? bucket.name : bucket.id;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final account = widget.account;
    final quota = _quota;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Giới hạn · ${account.label}',
                          style: theme.textTheme.titleMedium,
                        ),
                        if (account.email != null)
                          Text(
                            account.email!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Tải lại',
                    onPressed: _loading ? null : _load,
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_error != null)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _error!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.tonal(
                      onPressed: _load,
                      child: const Text('Thử lại'),
                    ),
                  ],
                )
              else if (quota == null || quota.groups.isEmpty)
                Text(
                  quota?.summary.isNotEmpty == true
                      ? quota!.summary
                      : 'Chưa có dữ liệu giới hạn cho tài khoản này.',
                )
              else
                for (final group in quota.groups) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 8, bottom: 6),
                    child: Text(group.name, style: theme.textTheme.titleSmall),
                  ),
                  for (final bucket in group.buckets) ...[
                    Builder(
                      builder: (context) {
                        final frac = (bucket.remainingFraction ?? 0.0).clamp(
                          0.0,
                          1.0,
                        );
                        final pct = (frac * 100).round();
                        final barColor = pct <= 15
                            ? theme.colorScheme.error
                            : pct <= 35
                            ? Colors.orange.shade700
                            : Colors.green.shade600;
                        final reset = bucket.resetTime?.toLocal();
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _bucketTitle(bucket),
                                      style: theme.textTheme.bodyMedium,
                                    ),
                                  ),
                                  Text(
                                    '$pct%',
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      fontWeight: FontWeight.w600,
                                      color: barColor,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: LinearProgressIndicator(
                                  value: frac,
                                  minHeight: 6,
                                  color: barColor,
                                ),
                              ),
                              if (reset != null) ...[
                                const SizedBox(height: 3),
                                Text(
                                  'Làm mới: ${_formatResetTime(reset)}',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                ],
            ],
          ),
        ),
      ),
    );
  }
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
