import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/connection/connection_status_widgets.dart';
import '../../core/connection/connection_failure.dart';
import '../../core/connection/reconnect_history.dart';
import '../../core/agents/agent_backend.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/bridge/rcc_installer.dart';
import '../lanes/bridge_connection_provider.dart';
import '../lanes/opencode_update_banner.dart';
import 'cli_login_steps.dart';
import 'cli_selection.dart';
import 'server_repository.dart';

String _reconnectReason(String reason) => switch (reason) {
  'silent_30s' => 'Im lặng 30 giây',
  'probe_ok' => 'Đường cũ vẫn sống, giữ nguyên',
  'socket_closed' => 'Socket đóng',
  'network_changed' => 'Thiết bị đổi mạng',
  'old_recovered' => 'Giữ đường cũ đã hồi phục',
  'replacement_ready' => 'Chuyển sang kết nối mới',
  'replacement_timeout' => 'Mất kết nối sau hạn phục hồi',
  'manual_retry' => 'Thử lại thủ công',
  'app_resumed' => 'Mở lại ứng dụng',
  'server_reconnect' => 'Nối lại toàn bộ server',
  'transport_lost' => 'Gián đoạn kết nối SSH',
  'http_path_failed' => 'Đường HTTP không hoạt động',
  'opencode_lost' => 'Luồng OpenCode đứt',
  'opencode_back' => 'Luồng OpenCode đã nối lại',
  'bridge_lost' => 'Luồng rc-bridge đứt',
  'bridge_back' => 'Luồng rc-bridge đã nối lại',
  'stream_closed' => 'Luồng bị đóng',
  'stream_stalled' => 'Không phản hồi',
  _ => 'Kết nối lại',
};

// Entries that are not about one of the two SSH paths.
const _pathlessReasons = {
  'app_resumed',
  'server_reconnect',
  'opencode_lost',
  'opencode_back',
  'bridge_lost',
  'bridge_back',
};

class ConnectionScreen extends ConsumerStatefulWidget {
  const ConnectionScreen({
    super.key,
    required this.serverId,
    this.selectedSessionId,
    this.autoLeaveOnReady = true,
    this.autoFocusInput = false,
    this.manageCli = false,
  });

  final String serverId;
  final String? selectedSessionId;
  final bool autoLeaveOnReady;
  final bool autoFocusInput;
  final bool manageCli;

  @override
  ConsumerState<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends ConsumerState<ConnectionScreen> {
  bool _leaving = false;
  bool _manageCli = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final connection = ref.read(connectionManagerProvider)[widget.serverId];
      if (connection == null || connection.status == ConnectionStatus.idle) {
        unawaited(
          ref.read(connectionManagerProvider.notifier).connect(widget.serverId),
        );
      } else if (_shouldLeave(connection)) {
        _leaveForChat();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // Auth changes must rebuild this route even after SSH is already ready.
    ref.watch(cliAuthProvider(widget.serverId));
    ref.listen(
      connectionManagerProvider.select(
        (connections) => connections[widget.serverId]?.status,
      ),
      (_, status) {
        if (status == ConnectionStatus.ready &&
            _shouldLeave(
              ref.read(connectionManagerProvider)[widget.serverId]!,
            )) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _leaveForChat();
          });
        }
      },
    );
    final connection = ref.watch(
      connectionManagerProvider.select(
        (connections) =>
            connections[widget.serverId] ?? const ServerConnection(),
      ),
    );
    final rcc = ref
        .watch(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value
        ?.rcc;
    final profiles = ref.watch(serverRepositoryProvider).asData?.value;
    final profile = profiles
        ?.where((profile) => profile.id == widget.serverId)
        .firstOrNull;
    final manageCli = widget.manageCli || _manageCli;
    final reconnectHistory = ref.watch(
      reconnectHistoryProvider(widget.serverId),
    );
    if (_shouldLeave(connection)) {
      // A root host-key dialog can pause this route's provider listener. A fast
      // handshake may reach ready before that dialog finishes closing.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _leaveForChat();
      });
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(profile?.name ?? 'Kết nối server'),
        leading: IconButton(
          tooltip: 'Về danh sách server',
          onPressed: () => context.go('/'),
          icon: const Icon(Icons.arrow_back),
        ),
        actions: [
          IconButton(
            tooltip: 'Sửa server',
            onPressed: () => context.push(
              '/servers/${Uri.encodeComponent(widget.serverId)}/edit',
            ),
            icon: const Icon(Icons.edit_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                if (profile != null) ...[
                  Text('${profile.username}@${profile.host}:${profile.port}'),
                  const SizedBox(height: 16),
                ],
                if (connection.version != null)
                  ExpansionTile(
                    key: const ValueKey('server-details'),
                    tilePadding: EdgeInsets.zero,
                    title: const Text('Chi tiết server'),
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: SelectableText(
                          'opencode ${connection.version}\n'
                          'Giao thức API ${connection.protocol.name}',
                          key: const ValueKey('server-version-details'),
                        ),
                      ),
                    ],
                  ),
                SlowNetworkNotice(connection: connection),
                OpencodeUpdateBanner(serverId: widget.serverId),
                if (rcc != null && connection.status == ConnectionStatus.ready)
                  _RccAliasRow(serverId: widget.serverId, rcc: rcc),
                for (final step in _steps.entries.where(
                  (step) =>
                      step.key.index <
                          ConnectionStatus.locatingOpencode.index ||
                      ((connection.cliSetup == CliSetupPhase.none ||
                              connection.cliSetup == CliSetupPhase.complete) &&
                          connection.enabledBackends.contains(
                            AgentBackendId.opencode,
                          )),
                ))
                  _ConnectionStep(
                    status: step.key,
                    label: step.value,
                    connection: connection,
                  ),
                if (connection.cliSetup == CliSetupPhase.detecting ||
                    connection.cliSetup == CliSetupPhase.choosing ||
                    (manageCli &&
                        !connection.isBusy &&
                        ref
                                .read(connectionManagerProvider.notifier)
                                .sshFor(widget.serverId) !=
                            null))
                  CliSelection(serverId: widget.serverId, settings: manageCli),
                if (connection.cliSetup == CliSetupPhase.preparing)
                  const ListTile(
                    leading: CircularProgressIndicator(),
                    title: Text('Đang chuẩn bị CLI…'),
                  ),
                if (connection.status == ConnectionStatus.ready)
                  CliLoginSteps(serverId: widget.serverId),
                if (!manageCli &&
                    (connection.status == ConnectionStatus.ready ||
                        connection.cliSetup == CliSetupPhase.complete ||
                        (connection.cliSetup == CliSetupPhase.none &&
                            connection.backends.keys.any(
                              (id) => id != AgentBackendId.opencode,
                            ))))
                  CliConnectionSummary(
                    connection: connection,
                    serverId: widget.serverId,
                  ),
                if (!manageCli && connection.status == ConnectionStatus.ready)
                  TextButton.icon(
                    key: const ValueKey('manage-cli'),
                    onPressed: () => setState(() => _manageCli = true),
                    icon: const Icon(Icons.tune),
                    label: const Text('Thêm/đổi CLI'),
                  ),
                if (_manageCli && !widget.manageCli)
                  TextButton(
                    onPressed: () => setState(() => _manageCli = false),
                    child: const Text('Xong'),
                  ),
                if (!manageCli &&
                    connection.status == ConnectionStatus.ready &&
                    connection.backends.values.any(
                      (backend) =>
                          backend.availability == AgentAvailability.failed,
                    ))
                  TextButton(
                    onPressed: connection.operationBusy
                        ? null
                        : () => ref
                              .read(connectionManagerProvider.notifier)
                              .selectBackends(
                                widget.serverId,
                                connection.enabledBackends,
                              ),
                    child: const Text('Thử lại CLI'),
                  ),
                if (connection.status == ConnectionStatus.ready &&
                    connection.readyBackends.isNotEmpty &&
                    !manageCli)
                  FilledButton(
                    onPressed: _leaveForChat,
                    child: const Text('Mở Chat'),
                  ),
                if (connection.restartStatus != OpencodeRestartStatus.none)
                  ListTile(
                    key: const ValueKey('restart-opencode-step'),
                    contentPadding: const EdgeInsets.only(left: 32),
                    leading:
                        connection.restartStatus ==
                            OpencodeRestartStatus.running
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            connection.restartStatus ==
                                    OpencodeRestartStatus.succeeded
                                ? Icons.check_circle
                                : Icons.error_outline,
                          ),
                    title: Text(
                      connection.restartStatus == OpencodeRestartStatus.running
                          ? 'opencode không phản hồi — đang khởi động lại…'
                          : connection.restartStatus ==
                                OpencodeRestartStatus.succeeded
                          ? 'Đã khởi động lại opencode'
                          : 'Khởi động lại opencode chưa thành công',
                    ),
                  ),
                const SizedBox(height: 16),
                if (connection.status == ConnectionStatus.idle)
                  const Text('Chưa kết nối server.'),
                if (connection.status == ConnectionStatus.reconnecting) ...[
                  ReconnectingBanner(
                    connection: connection,
                    onRetry: () => ref
                        .read(connectionManagerProvider.notifier)
                        .retryNow(widget.serverId),
                  ),
                  const SizedBox(height: 12),
                ],
                if (connection.error?.code ==
                    ConnectionErrorCode.opencodeProtocolMismatch) ...[
                  Card(
                    key: const ValueKey('protocol-mismatch-notice'),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            connection.error!.message,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(connection.error!.detail ?? ''),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            key: const ValueKey('restart-opencode-mismatch'),
                            onPressed: connection.isBusy
                                ? null
                                : () => ref
                                      .read(connectionManagerProvider.notifier)
                                      .restartOpencode(widget.serverId),
                            icon: const Icon(Icons.restart_alt),
                            label: const Text('Khởi động lại opencode'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (connection.error case final error?
                    when error.code !=
                        ConnectionErrorCode.opencodeProtocolMismatch) ...[
                  Text(
                    error.message,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ExpansionTile(
                    key: const ValueKey('connection-error-details'),
                    tilePadding: EdgeInsets.zero,
                    title: const Text('Chi tiết'),
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: SelectableText(
                          error.detail?.isNotEmpty == true
                              ? error.detail!
                              : '${error.code.name}: ${error.message}',
                          key: const ValueKey('connection-error-detail-text'),
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(fontFamily: 'monospace'),
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          key: const ValueKey('copy-connection-error-detail'),
                          onPressed: () => Clipboard.setData(
                            ClipboardData(
                              text: error.detail?.isNotEmpty == true
                                  ? error.detail!
                                  : '${error.code.name}: ${error.message}',
                            ),
                          ),
                          icon: const Icon(Icons.copy),
                          label: const Text('Sao chép'),
                        ),
                      ),
                    ],
                  ),
                ],
                if (connection.status == ConnectionStatus.failed &&
                    (connection.error?.code ==
                            ConnectionErrorCode.opencodeUnresponsive ||
                        connection.error?.code ==
                            ConnectionErrorCode.opencodePortOccupied ||
                        connection.error?.code ==
                            ConnectionErrorCode.opencodeUnhealthy ||
                        connection.error?.code ==
                            ConnectionErrorCode.serverStartFailed))
                  FilledButton.icon(
                    key: const ValueKey('restart-opencode'),
                    onPressed: () => ref
                        .read(connectionManagerProvider.notifier)
                        .restartOpencode(widget.serverId),
                    icon: const Icon(Icons.restart_alt),
                    label: const Text('Khởi động lại opencode'),
                  ),
                if (connection.error?.code ==
                        ConnectionErrorCode.opencodeMissing ||
                    connection.error?.code ==
                        ConnectionErrorCode.opencodeInstallFailed) ...[
                  const SizedBox(height: 16),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            connection.error?.code ==
                                    ConnectionErrorCode.opencodeMissing
                                ? 'Server chưa cài opencode'
                                : 'Cài opencode chưa thành công',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            'Ứng dụng sẽ tải bộ cài chính thức qua SSH và hiển thị log tại đây.',
                          ),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            key: const ValueKey('install-opencode'),
                            onPressed: connection.operationBusy
                                ? null
                                : _installOpencode,
                            icon: connection.operationBusy
                                ? const SizedBox.square(
                                    dimension: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.download),
                            label: Text(
                              connection.operationBusy
                                  ? 'Đang cài opencode…'
                                  : 'Cài opencode',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                if (connection.operationLog.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  ExpansionTile(
                    key: const ValueKey('opencode-install-log'),
                    title: const Text('Log cài đặt'),
                    children: [
                      Container(
                        width: double.infinity,
                        constraints: const BoxConstraints(maxHeight: 300),
                        padding: const EdgeInsets.all(12),
                        color: Theme.of(context)
                            .colorScheme
                            .surfaceContainerHighest,
                        child: SingleChildScrollView(
                          child: SelectableText(
                            connection.operationLog,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(fontFamily: 'monospace'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 24),
                if (!connection.isBusy &&
                    connection.status != ConnectionStatus.ready)
                  FilledButton.icon(
                    onPressed: () => ref
                        .read(connectionManagerProvider.notifier)
                        .connect(widget.serverId),
                    icon: const Icon(Icons.refresh),
                    label: const Text('Thử lại'),
                  ),
                if (connection.status != ConnectionStatus.idle) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () => ref
                        .read(connectionManagerProvider.notifier)
                        .disconnect(widget.serverId),
                    icon: const Icon(Icons.link_off),
                    label: const Text('Ngắt kết nối'),
                  ),
                ],
                if (manageCli || reconnectHistory.isNotEmpty)
                  ExpansionTile(
                    key: const ValueKey('reconnect-history'),
                    tilePadding: EdgeInsets.zero,
                    title: const Text('Lịch sử kết nối lại'),
                    children: [
                      if (reconnectHistory.isEmpty)
                        const ListTile(title: Text('Chưa có lần kết nối lại.')),
                      for (final event in reconnectHistory.reversed)
                        ListTile(
                          dense: true,
                          title: Text(
                            '${_pathlessReasons.contains(event.reason) ? '' : 'Đường ${event.path.name == 'urgent' ? 'gấp' : 'tải'} · '}${_reconnectReason(event.reason)}'
                            '${event.trigger == null ? '' : ' · ${_reconnectReason(event.trigger!)}'}',
                          ),
                          subtitle: Text(
                            '${event.at.toLocal().toIso8601String()} · '
                            '${event.inForeground == null
                                ? 'Không rõ trạng thái app (bản cũ)'
                                : event.inForeground!
                                ? 'App ở trước'
                                : 'App ở nền'}'
                            '${event.backgroundMilliseconds == null ? '' : ' · Đã ở nền ${(event.backgroundMilliseconds! / 1000).toStringAsFixed(1)} giây'}',
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _leaveForChat() {
    if (!mounted || _leaving) return;
    _leaving = true;
    final server = Uri.encodeComponent(widget.serverId);
    final selected = widget.selectedSessionId;
    if (selected == null) {
      context.go('/chat?serverId=$server');
    } else {
      context.go(
        '/chat/session/$server/${Uri.encodeComponent(selected)}'
        '${widget.autoFocusInput ? '?focus=1' : ''}',
      );
    }
  }

  bool _shouldLeave(ServerConnection connection) =>
      widget.autoLeaveOnReady &&
      !widget.manageCli &&
      !_manageCli &&
      connection.status == ConnectionStatus.ready &&
      connection.readyBackends.isNotEmpty &&
      connection.enabledBackends.every(
        (id) =>
            id == AgentBackendId.opencode ||
            connection.backends[id]?.installed != true ||
            ref.read(cliAuthProvider(widget.serverId))[id]?.canContinue == true,
      ) &&
      !(connection.cliSetup == CliSetupPhase.complete &&
          connection.enabledBackends.any(
            (id) =>
                connection.backends[id]?.availability ==
                AgentAvailability.failed,
          ));

  Future<void> _installOpencode() async {
    try {
      await ref
          .read(connectionManagerProvider.notifier)
          .installOpencode(widget.serverId);
    } catch (_) {
      // The connection state displays the failure message and the last log lines.
    }
  }
}

const _steps = {
  ConnectionStatus.connecting: 'Kết nối SSH',
  ConnectionStatus.verifyingHostKey: 'Xác minh host key',
  ConnectionStatus.locatingOpencode: 'Tìm opencode',
  ConnectionStatus.startingServer: 'Chuẩn bị server opencode',
  ConnectionStatus.openingTunnel: 'Mở tunnel và kiểm tra health',
};

class _ConnectionStep extends StatelessWidget {
  const _ConnectionStep({
    required this.status,
    required this.label,
    required this.connection,
  });

  final ConnectionStatus status;
  final String label;
  final ServerConnection connection;

  @override
  Widget build(BuildContext context) {
    var active = connection.status == ConnectionStatus.reconnecting
        ? ConnectionStatus.openingTunnel
        : connection.status == ConnectionStatus.failed
        ? connection.failedAt ?? ConnectionStatus.connecting
        : connection.status;
    if (connection.status == ConnectionStatus.failed &&
        active == ConnectionStatus.ready) {
      active = ConnectionStatus.openingTunnel;
    }
    final failed =
        connection.status == ConnectionStatus.failed && active == status;
    final complete = active.index > status.index;
    final running = connection.isBusy && active == status;
    return ListTile(
      key: ValueKey('step-${status.name}'),
      contentPadding: EdgeInsets.zero,
      leading: running
          ? const SizedBox.square(
              dimension: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(
              failed
                  ? Icons.error_outline
                  : complete
                  ? Icons.check_circle
                  : Icons.radio_button_unchecked,
              color: failed
                  ? Theme.of(context).colorScheme.error
                  : complete
                  ? Colors.green
                  : Colors.grey,
            ),
      title: Text(label),
      subtitle: Text(
        failed
            ? 'Lỗi'
            : running
            ? 'Đang chạy…'
            : complete
            ? 'Xong'
            : 'Đang chờ',
      ),
    );
  }
}

/// Shell aliases are enabled by setup; the switch turns them off or on again.
class _RccAliasRow extends ConsumerStatefulWidget {
  const _RccAliasRow({required this.serverId, required this.rcc});

  final String serverId;
  final RccStatus rcc;

  @override
  ConsumerState<_RccAliasRow> createState() => _RccAliasRowState();
}

class _RccAliasRowState extends ConsumerState<_RccAliasRow> {
  late bool _enabled = widget.rcc.aliases.values.contains('on');
  bool _busy = false;

  Future<void> _toggle(bool value) async {
    final ssh = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(widget.serverId);
    if (ssh == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Server chưa kết nối nên chưa đổi alias.'),
        ),
      );
      return;
    }
    setState(() => _busy = true);
    final status = await RccInstaller(ssh).setAliases(value);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (status.error == null) {
        _enabled = status.aliases.values.contains('on');
      }
    });
    final problem = status.problem;
    if (problem != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problem)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final problem = widget.rcc.problem;
    return ListTile(
      key: const ValueKey('rcc-alias'),
      contentPadding: EdgeInsets.zero,
      title: const Text('Alias rcc trong shell'),
      subtitle: Text(
        'Gõ "claude"/"opencode" là mở qua rcc, dùng được hàng đợi tin nhắn khi terminal bận. '
        'Alias chỉ có hiệu lực với terminal mở sau đó.'
        '${problem == null ? '' : '\n$problem'}',
      ),
      trailing: _busy
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Switch(
              value: _enabled,
              onChanged: widget.rcc.error == null ? _toggle : null,
            ),
    );
  }
}
