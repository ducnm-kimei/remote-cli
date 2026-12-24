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
            accounts.isNotEmpty)
          ClaudeAccountsLogin(serverId: serverId, accounts: accounts),
      ],
    );
  }
}

class ClaudeAccountsLogin extends ConsumerWidget {
  const ClaudeAccountsLogin({
    super.key,
    required this.serverId,
    required this.accounts,
  });
  final String serverId;
  final List<BridgeAccount> accounts;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(claudeAccountInfoProvider(serverId));
    final generic = ref
        .read(cliAuthProvider(serverId).notifier)
        .flowFor(AgentBackendId.claude);
    if (info.asData?.value.any((a) => a.loggedIn == true) == true &&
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
        if (info.isLoading) const LinearProgressIndicator(),
        if (info.hasError)
          const Text('Không kiểm tra được tài khoản Claude. Hãy thử lại.'),
        for (final account in info.asData?.value ?? accounts)
          if (binary != null)
            _ClaudeAccountLogin(
              key: ValueKey('claude-account-${account.id}'),
              serverId: serverId,
              account: account,
              binary: binary,
            ),
        TextButton(
          onPressed: () => ref.invalidate(claudeAccountInfoProvider(serverId)),
          child: const Text('Kiểm tra lại tài khoản Claude'),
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
  });
  final String serverId;
  final BridgeAccount account;
  final String binary;
  @override
  ConsumerState<_ClaudeAccountLogin> createState() =>
      _ClaudeAccountLoginState();
}

class _ClaudeAccountLoginState extends ConsumerState<_ClaudeAccountLogin> {
  CliLoginFlow? _flow;
  CliLoginPhase? _lastPhase;

  void _onFlowChanged() {
    final phase = _flow?.state.phase;
    if (phase == CliLoginPhase.loggedIn && phase != _lastPhase) {
      ref.invalidate(claudeAccountInfoProvider(widget.serverId));
    }
    _lastPhase = phase;
  }

  @override
  void didUpdateWidget(covariant _ClaudeAccountLogin oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverId != widget.serverId ||
        oldWidget.binary != widget.binary ||
        oldWidget.account.configDir != widget.account.configDir ||
        (oldWidget.account.loggedIn != widget.account.loggedIn &&
            _flow?.state.busy != true)) {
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
    if (ssh == null) return const SizedBox.shrink();
    final account = widget.account;
    final flow = _flow ??=
        CliLoginFlow(
            AgentBackendId.claude,
            widget.binary,
            ref
                .read(cliLoginServiceProvider)(ssh)
                .forConfigDir(account.configDir),
          )
          ..state = CliLoginState(
            phase: account.loggedIn == true
                ? CliLoginPhase.loggedIn
                : account.loggedIn == false
                ? CliLoginPhase.choosing
                : CliLoginPhase.unknown,
          )
          ..addListener(_onFlowChanged);
    _lastPhase ??= flow.state.phase;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '${account.label}${account.email == null ? '' : ' · ${account.email}'}${account.plan == null ? '' : ' · ${account.plan}'}',
        ),
        Text(account.configDir, style: Theme.of(context).textTheme.bodySmall),
        CliLoginCard(
          flow: flow,
          openBrowser: ref.watch(cliBrowserOpenerProvider),
        ),
        ListenableBuilder(
          listenable: flow,
          builder: (context, _) => flow.state.phase == CliLoginPhase.loggedIn
              ? TextButton(
                  key: ValueKey('switch-claude-account-${account.id}'),
                  onPressed: flow.chooseLogin,
                  child: const Text('Đổi tài khoản'),
                )
              : const SizedBox.shrink(),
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
                FilledButton(onPressed: _sendCode, child: const Text('Gửi mã')),
                Wrap(
                  spacing: 8,
                  children: [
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
                    TextButton(
                      onPressed: flow.verify,
                      child: const Text('Tôi đã đăng nhập'),
                    ),
                  ],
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
                    state.canContinue
                        ? 'Đăng nhập lại bằng tài khoản'
                        : 'Tài khoản (khuyến nghị)',
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() => _apiKey = !_apiKey),
                  child: const Text('Dùng API key'),
                ),
                if (_apiKey) ...[
                  TextField(
                    key: ValueKey('login-key-${id.name}'),
                    controller: _key,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: id == AgentBackendId.claude
                          ? 'ANTHROPIC_API_KEY'
                          : 'GEMINI_API_KEY',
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
