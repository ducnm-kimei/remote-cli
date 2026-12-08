import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/agents/cli_login.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_failure.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_section.dart';
import '../servers/cli_login_steps.dart';
import '../servers/server_repository.dart';
import 'bridge_connection_provider.dart';
import 'claude_accounts.dart';

final sessionSshConnectedProvider = Provider.family<bool, String>((
  ref,
  serverId,
) {
  final connection = ref.watch(connectionManagerProvider)[serverId];
  if (connection == null ||
      connection.status == ConnectionStatus.idle ||
      connection.status == ConnectionStatus.reconnecting) {
    return false;
  }
  if (connection.status == ConnectionStatus.failed &&
      connection.error?.code != ConnectionErrorCode.opencodeMissing) {
    return false;
  }
  return connection.status == ConnectionStatus.ready ||
      ref.read(connectionManagerProvider.notifier).sshFor(serverId) != null;
});

final sessionReadyBackendsProvider =
    Provider.family<Set<AgentBackendId>, String>((ref, serverId) {
      final connection = ref.watch(connectionManagerProvider)[serverId];
      final profile = ref
          .watch(serverRepositoryProvider)
          .asData
          ?.value
          .where((item) => item.id == serverId)
          .firstOrNull;
      final auth = ref.watch(cliAuthProvider(serverId));
      final accounts =
          ref.watch(claudeAccountInfoProvider(serverId)).asData?.value ??
          ref.watch(claudeAccountsProvider(serverId)) ??
          const [];
      return ref
          .watch(controllableBackendsProvider(serverId))
          .where(
            (id) =>
                (profile?.enabledBackends.contains(id) ?? false) &&
                (id == AgentBackendId.opencode ||
                    (id == AgentBackendId.claude &&
                        accounts.any(
                          (account) =>
                              !account.hidden && account.loggedIn == true,
                        )) ||
                    auth[id]?.phase == CliLoginPhase.loggedIn ||
                    connection?.backends[id]?.login ==
                        AgentLoginStatus.loggedIn ||
                    connection?.backends[id]?.login ==
                        AgentLoginStatus.notRequired),
          )
          .toSet();
    });

class SessionCliPicker extends ConsumerStatefulWidget {
  const SessionCliPicker({
    super.key,
    required this.serverId,
    required this.selected,
    required this.onSelected,
    this.enabled = true,
  });

  final String serverId;
  final AgentBackendId selected;
  final ValueChanged<AgentBackendId> onSelected;
  final bool enabled;

  @override
  ConsumerState<SessionCliPicker> createState() => _SessionCliPickerState();
}

class _SessionCliPickerState extends ConsumerState<SessionCliPicker> {
  AgentBackendId? _preparing;
  AgentBackendId? _login;
  bool _answeringSelection = false;
  final _errors = <AgentBackendId, String>{};

  Set<AgentBackendId> _enabledBackends() {
    final profile = ref
        .read(serverRepositoryProvider)
        .asData
        ?.value
        .where((item) => item.id == widget.serverId)
        .firstOrNull;
    return {
      ...?profile?.enabledBackends,
      ...?ref.read(connectionManagerProvider)[widget.serverId]?.enabledBackends,
    };
  }

  Future<void> _prepare(AgentBackendId id) async {
    if (_preparing != null) return;
    widget.onSelected(id);
    if (ref.read(sessionReadyBackendsProvider(widget.serverId)).contains(id)) {
      setState(() => _login = null);
      return;
    }
    setState(() {
      _preparing = id;
      _login = id;
      _errors.remove(id);
    });
    try {
      final manager = ref.read(connectionManagerProvider.notifier);
      if (!ref.read(sessionSshConnectedProvider(widget.serverId))) {
        await manager.connect(widget.serverId);
        if (!mounted) return;
        if (!ref.read(sessionSshConnectedProvider(widget.serverId))) {
          throw StateError('Server chưa kết nối.');
        }
      }
      final connection = ref.read(connectionManagerProvider)[widget.serverId]!;
      if (!connection.enabledBackends.contains(id) ||
          connection.backends[id]?.installed != true ||
          connection.backends[id]?.availability == AgentAvailability.failed ||
          id == AgentBackendId.opencode) {
        await manager.selectBackends(widget.serverId, {
          ..._enabledBackends(),
          id,
        });
      }
      if (!mounted) return;
      final flow = ref
          .read(cliAuthProvider(widget.serverId).notifier)
          .flowFor(id);
      if (flow != null && flow.state.phase == CliLoginPhase.failed) {
        await flow.check();
      }
      if (!mounted) return;
      // Re-read /info after installation; an existing bridge must stay open.
      if (id != AgentBackendId.opencode) {
        if (ref.read(bridgeTransportProvider(widget.serverId)).hasError) {
          ref.invalidate(bridgeTransportProvider(widget.serverId));
        }
        ref.read(retryBridgeDiscoveryProvider(widget.serverId))();
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => _errors[id] = 'Chưa chuẩn bị được ${id.label}. Hãy thử lại.',
        );
      }
    } finally {
      if (mounted) setState(() => _preparing = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connection =
        ref.watch(connectionManagerProvider)[widget.serverId] ??
        const ServerConnection();
    final ready = ref.watch(sessionReadyBackendsProvider(widget.serverId));
    final auth = ref.watch(cliAuthProvider(widget.serverId));
    ref.listen(cliAuthProvider(widget.serverId), (previous, next) {
      if (next[AgentBackendId.claude]?.phase == CliLoginPhase.loggedIn &&
          previous?[AgentBackendId.claude]?.phase != CliLoginPhase.loggedIn) {
        scheduleMicrotask(() {
          if (mounted) {
            ref.invalidate(claudeAccountInfoProvider(widget.serverId));
          }
        });
      }
    });
    final bridge = ref.watch(bridgeBackendsProvider(widget.serverId));
    final enabled = _enabledBackends();
    // First-time SSH connections pause for CLI selection. Complete that existing
    // handshake with the CLI chosen here, without replacing the session sheet.
    ref.listen(connectionManagerProvider, (_, states) {
      final id = _preparing;
      if (id == null ||
          _answeringSelection ||
          states[widget.serverId]?.cliSetup != CliSetupPhase.choosing) {
        return;
      }
      _answeringSelection = true;
      scheduleMicrotask(() async {
        if (!mounted) return;
        try {
          await ref.read(connectionManagerProvider.notifier).selectBackends(
            widget.serverId,
            {..._enabledBackends(), id},
          );
        } catch (_) {
          if (mounted) {
            setState(
              () => _errors[id] = 'Không lưu được lựa chọn CLI. Hãy thử lại.',
            );
          }
        } finally {
          _answeringSelection = false;
        }
      });
    });
    final connected = ref.watch(sessionSshConnectedProvider(widget.serverId));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GroupedSection(
          children: [
            for (final id in AgentBackendId.values)
              Builder(
                builder: (context) {
                  final backend = connection.backends[id];
                  final setupOnly =
                      id == AgentBackendId.codex &&
                      !BackendCapabilities.bridge(id, null).sessions;
                  final login = auth[id];
                  final isReady = ready.contains(id);
                  final adding = _preparing == id;
                  final installing =
                      backend?.availability == AgentAvailability.installing;
                  final discovery = bridge.asData?.value;
                  final discoveryPending =
                      discovery?.pendingBackends.contains(id) == true;
                  final discoveryTimedOut =
                      discoveryPending && discovery?.discoveryTimedOut == true;
                  final connecting =
                      enabled.contains(id) &&
                      id != AgentBackendId.opencode &&
                      login?.phase == CliLoginPhase.loggedIn &&
                      (bridge.isLoading ||
                          discoveryPending && !discoveryTimedOut);
                  final busy =
                      adding || installing || login?.busy == true || connecting;
                  final error =
                      _errors[id] ??
                      backend?.error ??
                      login?.error ??
                      (discoveryTimedOut
                          ? 'Chưa xác minh được khả năng CLI. Hãy thử lại.'
                          : null) ??
                      (enabled.contains(id) &&
                              id != AgentBackendId.opencode &&
                              bridge.hasError
                          ? 'Không mở được kết nối CLI.'
                          : null);
                  final needsLogin =
                      enabled.contains(id) &&
                      backend?.installed == true &&
                      id != AgentBackendId.opencode &&
                      !isReady;
                  final unavailable =
                      needsLogin &&
                      login?.phase == CliLoginPhase.loggedIn &&
                      !bridge.isLoading &&
                      !isReady;
                  final status = setupOnly
                      ? 'Chưa hỗ trợ phiên Codex. Cài và đăng nhập trong cài đặt CLI.'
                      : !connected
                      ? [
                          'Cần kết nối server',
                          ?connection.error?.message,
                        ].join('\n')
                      : error ??
                            (installing
                                ? 'Đang cài…'
                                : adding
                                ? 'Đang chuẩn bị…'
                                : login?.busy == true
                                ? switch (login!.phase) {
                                    CliLoginPhase.running => 'Đang đăng nhập…',
                                    CliLoginPhase.verifying =>
                                      'Đang xác minh đăng nhập…',
                                    _ => login.label,
                                  }
                                : connecting
                                ? 'Đang kết nối CLI…'
                                : isReady
                                ? 'Sẵn sàng'
                                : unavailable
                                ? 'CLI chưa hỗ trợ tạo session trên server.'
                                : needsLogin
                                ? 'Chưa đăng nhập'
                                : enabled.contains(id)
                                ? 'Chưa cài'
                                : 'Chưa bật');
                  final action = !connected
                      ? 'Kết nối'
                      : error != null || unavailable
                      ? 'Thử lại'
                      : needsLogin
                      ? 'Đăng nhập'
                      : 'Thêm';
                  return CupertinoButton(
                    key: ValueKey('session-cli-${id.name}'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    onPressed:
                        setupOnly ||
                            !widget.enabled ||
                            _preparing != null ||
                            (connection.isBusy &&
                                connection.cliSetup !=
                                    CliSetupPhase.choosing) ||
                            connection.operationBusy ||
                            login?.busy == true ||
                            installing
                        ? null
                        : () => unawaited(_prepare(id)),
                    child: Row(
                      children: [
                        CliLogo(id),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                id.label,
                                style: TextStyle(
                                  color: IosColors.resolve(
                                    IosColors.label,
                                    context,
                                  ),
                                ),
                              ),
                              Text(
                                status,
                                style: IosTypography.caption.copyWith(
                                  color: IosColors.resolve(
                                    error == null
                                        ? IosColors.secondaryLabel
                                        : IosColors.destructive,
                                    context,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (busy || (!connected && connection.isBusy))
                          const CupertinoActivityIndicator()
                        else if (isReady && widget.selected == id)
                          const Icon(
                            CupertinoIcons.check_mark,
                            color: IosColors.accent,
                          )
                        else if (!isReady && !setupOnly)
                          Text(action),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
        if (_login != null && connected && !ready.contains(_login))
          CliLoginSteps(serverId: widget.serverId, backendId: _login),
        if (_login != null && connection.operationLog.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
            child: Text(
              connection.operationLog
                  .split('\n')
                  .reversed
                  .take(6)
                  .toList()
                  .reversed
                  .join('\n'),
              key: const ValueKey('session-cli-install-log'),
              style: IosTypography.caption,
            ),
          ),
      ],
    );
  }
}
