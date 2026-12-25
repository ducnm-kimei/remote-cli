import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../servers/server_repository.dart';
import 'lane_state.dart';
import 'lanes_controller.dart';
import 'bridge_connection_provider.dart';
import '../../core/bridge/models.dart';
import '../../core/connection/recovery_notice.dart';
import 'project_directories.dart';

// Bridge adapters supply one normalized snapshot per backend here. Keeping the
// source separate preserves opencode's single SSE stream, reducer and outbox.
final additionalBackendLanesProvider =
    Provider.family<Map<AgentBackendId, LaneState>, String>(
      (ref, serverId) => const {},
    );

final laneRecoveryNoticeProvider = Provider.autoDispose.family<bool, String>((
  ref,
  serverId,
) {
  final recovering = ref.watch(recoveryNoticeProvider(serverId));
  if (!recovering) return false;
  final bridgeError = ref.watch(bridgeBackendsProvider(serverId)).error;
  if (bridgeError != null && !isTemporaryBridgeFailure(bridgeError)) {
    return false;
  }
  final error = ref.watch(allBackendLanesProvider(serverId)).error;
  return error == null || hideRecoveryError(error, true);
});

final allBackendLanesProvider = Provider.family<LaneState, String>((
  ref,
  serverId,
) {
  final opencode = ref.watch(visibleLanesProvider(serverId));
  final additional = ref.watch(additionalBackendLanesProvider(serverId));
  final bridge = ref.watch(bridgeBackendsProvider(serverId));
  final bridgeError = bridge.error;
  final profile = ref
      .watch(serverRepositoryProvider)
      .asData
      ?.value
      .where((profile) => profile.id == serverId)
      .firstOrNull;
  final enabled = profile?.enabledBackends ?? const {AgentBackendId.opencode};
  final sources = [
    opencode,
    for (final entry in additional.entries)
      if (enabled.contains(entry.key)) entry.value,
  ];
  final errors = [
    ?opencode.error,
    if (bridgeError != null)
      switch (bridgeError) {
        RcBridgeException(:final message) => 'rc-bridge: $message',
        BridgeOpenException(stage: BridgeOpenStage.ssh) =>
          'rc-bridge: chưa chuẩn bị được bridge qua SSH.',
        BridgeOpenException(:final message) => 'rc-bridge: $message',
        _ => 'rc-bridge: không tải được danh sách phiên.',
      },
  ];
  return opencode.copyWith(
    isLoading: opencode.isLoading || (bridge.isLoading && !bridge.hasValue),
    error: errors.isEmpty ? null : errors.join(' '),
    projects: mergeProjectDirectories([
      for (final source in sources) ...source.projects,
    ]),
    lanes: {
      for (final source in sources)
        for (final lane in source.lanes.values)
          if (enabled.contains(lane.backend)) lane.key: lane,
    },
    childSessionIds: {
      if (enabled.contains(AgentBackendId.opencode))
        ...opencode.childSessionIds,
      for (final entry in additional.entries)
        if (enabled.contains(entry.key))
          for (final id in entry.value.childSessionIds) '${entry.key.name}:$id',
    },
  );
});
