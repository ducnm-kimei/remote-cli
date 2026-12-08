import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend.dart';
import '../../core/agents/cli_logo.dart';
import '../../core/agents/cli_auth_controller.dart';
import '../../core/agents/codex_backend.dart';
import '../../core/connection/connection_manager.dart';
import 'server_repository.dart';

class CliSelection extends ConsumerStatefulWidget {
  const CliSelection({
    super.key,
    required this.serverId,
    this.settings = false,
  });
  final String serverId;
  final bool settings;

  @override
  ConsumerState<CliSelection> createState() => _CliSelectionState();
}

class _CliSelectionState extends ConsumerState<CliSelection> {
  Set<AgentBackendId>? _selected;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.settings) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ref
              .read(connectionManagerProvider.notifier)
              .detectBackends(widget.serverId);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final connection =
        ref.watch(connectionManagerProvider)[widget.serverId] ??
        const ServerConnection();
    final auth = ref.watch(cliAuthProvider(widget.serverId));
    final profile = ref
        .watch(serverRepositoryProvider)
        .asData
        ?.value
        .where((p) => p.id == widget.serverId)
        .firstOrNull;
    final selected = _selected ??= {...?profile?.enabledBackends};
    final busy =
        _saving ||
        connection.operationBusy ||
        connection.cliSetup == CliSetupPhase.detecting ||
        connection.cliSetup == CliSetupPhase.preparing;
    return Card(
      key: const ValueKey('cli-selection'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.settings ? 'CLI' : 'Chọn CLI',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            const Text(
              'Chọn một hoặc nhiều CLI. Ứng dụng sẽ cài các CLI còn thiếu qua SSH.',
            ),
            const SizedBox(height: 8),
            for (final id in AgentBackendId.values)
              CheckboxListTile(
                key: ValueKey('select-cli-${id.name}'),
                contentPadding: EdgeInsets.zero,
                secondary: CliLogo(id, size: 32),
                title: Text(id.label),
                subtitle: Text(
                  [
                    cliStatusLabel(id, connection.backends[id]),
                    if (auth[id] case final login?) login.label,
                  ].join('\n'),
                ),
                value: selected.contains(id),
                onChanged: busy
                    ? null
                    : (checked) => setState(() {
                        checked == true
                            ? selected.add(id)
                            : selected.remove(id);
                      }),
              ),
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 12),
            FilledButton(
              key: const ValueKey('continue-cli'),
              onPressed: busy || selected.isEmpty
                  ? null
                  : () async {
                      setState(() {
                        _saving = true;
                        _error = null;
                      });
                      try {
                        await ref
                            .read(connectionManagerProvider.notifier)
                            .selectBackends(widget.serverId, selected);
                      } catch (_) {
                        if (mounted) {
                          setState(
                            () => _error =
                                'Không lưu được lựa chọn CLI. Hãy thử lại.',
                          );
                        }
                      } finally {
                        if (mounted) setState(() => _saving = false);
                      }
                    },
              child: Text(
                busy
                    ? 'Đang chuẩn bị…'
                    : widget.settings
                    ? 'Lưu và chuẩn bị CLI'
                    : 'Tiếp tục',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String cliStatusLabel(AgentBackendId id, AgentBackendState? state) {
  if (state == null) return 'Đang phát hiện…';
  if (id == AgentBackendId.codex) {
    return state.error == null
        ? '${state.label}\n$codexSetupOnly'
        : state.label;
  }
  if (state.availability == AgentAvailability.installed &&
      id != AgentBackendId.opencode) {
    return 'Đã cài${state.version == null ? '' : '\nPhiên bản ${state.version}'}';
  }
  return state.label;
}

class CliConnectionSummary extends ConsumerWidget {
  const CliConnectionSummary({
    super.key,
    required this.connection,
    this.serverId,
  });
  final ServerConnection connection;
  final String? serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final auth = serverId == null
        ? null
        : ref.watch(cliAuthProvider(serverId!));
    return Column(
      children: [
        for (final id in connection.enabledBackends)
          if (connection.backends[id] case final state?)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CliLogo(id),
              title: Text(id.label),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(cliStatusLabel(id, state)),
                  if (auth?[id] case final login?) Text(login.label),
                  if (state.detail?.isNotEmpty == true)
                    ExpansionTile(
                      key: ValueKey('cli-details-${id.name}'),
                      tilePadding: EdgeInsets.zero,
                      title: const Text('Chi tiết'),
                      children: [SelectableText(state.detail!)],
                    ),
                ],
              ),
            ),
      ],
    );
  }
}
