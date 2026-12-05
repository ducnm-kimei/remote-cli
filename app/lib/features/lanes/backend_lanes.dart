import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../servers/server_repository.dart';
import 'lane_state.dart';
import 'lanes_controller.dart';
import 'bridge_connection_provider.dart';
import '../../core/bridge/models.dart';

// Bridge adapters supply one normalized snapshot per backend here. Keeping the
// source separate preserves opencode's single SSE stream, reducer and outbox.
final additionalBackendLanesProvider =
    Provider.family<Map<AgentBackendId, LaneState>, String>(
      (ref, serverId) => const {},
    );

final allBackendLanesProvider = Provider.family<LaneState, String>((
  ref,
  serverId,
) {
  final opencode = ref.watch(visibleLanesProvider(serverId));
  final additional = ref.watch(additionalBackendLanesProvider(serverId));
  final bridgeError = ref
      .watch(bridgeBackendsProvider(serverId))
      .asError
      ?.error;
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
  return opencode.copyWith(
    error: bridgeError == null
        ? null
        : bridgeError is RcBridgeException
        ? bridgeError.message
        : 'Không kết nối được rc-bridge. Hãy kết nối lại server.',
    projects: {
      for (final source in sources)
        for (final project in source.projects) project.id: project,
    }.values.toList(),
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
