import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/lanes/backend_lanes.dart';
import '../../features/lanes/lane_state.dart';
import '../../features/settings/settings_controller.dart';
import '../background/background_keeper.dart';
import '../connection/connection_manager.dart';
import 'live_status_channel.dart';
import 'live_status_controller.dart';
import 'live_status_summary.dart';

class _LiveStatusLifecycleObserver with WidgetsBindingObserver {
  _LiveStatusLifecycleObserver(this._onBackgroundChanged);

  final void Function(bool inBackground) _onBackgroundChanged;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _onBackgroundChanged(true);
    } else if (state == AppLifecycleState.resumed) {
      _onBackgroundChanged(false);
    }
  }
}

/// Keeps iOS Live Activity & Android foreground notification synchronized with
/// all connected servers' lanes and user settings.
final liveStatusRuntimeProvider = Provider<void>((ref) {
  final keeper = ref.read(backgroundKeeperProvider);
  final controller = LiveStatusController(
    channel: ref.read(liveActivityChannelProvider),
    androidUpdater: ({required title, required text, deepLink}) =>
        keeper.updateLiveStatusNotification(title: title, text: text),
  );

  final laneSubs = <String, ProviderSubscription<LaneState>>{};
  final activeLaneKeys = <String>{};
  final completedRecently = <String, DateTime>{};
  Timer? doneExpiryTimer;

  void recompute() {
    final now = DateTime.now();
    completedRecently.removeWhere(
      (_, completedAt) => now.difference(completedAt) > recentDoneWindow,
    );

    final settings = ref.read(settingsControllerProvider).asData?.value;
    final mode = settings?.liveActivityMode ?? LiveActivityMode.auto;
    final hideTitles = settings?.hideLiveActivityTitles ?? false;
    unawaited(controller.setMode(mode));

    final connections = ref.read(connectionManagerProvider);
    final statusMap = <String, ConnectionStatus>{
      for (final entry in connections.entries) entry.key: entry.value.status,
    };
    final serverLanes = <String, Iterable<Lane>>{};
    final seenKeys = <String>{};
    for (final serverId in connections.keys) {
      final lanes = ref.read(allBackendLanesProvider(serverId)).lanes.values;
      serverLanes[serverId] = lanes;
      for (final lane in lanes) {
        if (lane.archivedAt != null) continue;
        final key = '$serverId:${lane.id}';
        seenKeys.add(key);
        final isActive = lane.isWaiting || laneCountsAsLiveRunning(lane);
        final isErrored =
            lane.status == LaneStatus.error ||
            (lane.lastError != null && lane.lastError!.trim().isNotEmpty);
        if (isActive) {
          activeLaneKeys.add(key);
          completedRecently.remove(key);
        } else if (isErrored) {
          activeLaneKeys.remove(key);
          completedRecently.remove(key);
        } else if (activeLaneKeys.remove(key)) {
          completedRecently[key] = now;
        }
      }
    }
    activeLaneKeys.removeWhere((key) => !seenKeys.contains(key));

    doneExpiryTimer?.cancel();
    doneExpiryTimer = null;
    if (completedRecently.isNotEmpty) {
      final earliest = completedRecently.values.reduce(
        (a, b) => a.isBefore(b) ? a : b,
      );
      final remaining = recentDoneWindow - now.difference(earliest);
      doneExpiryTimer = Timer(
        remaining.isNegative
            ? const Duration(seconds: 1)
            : remaining + const Duration(seconds: 1),
        recompute,
      );
    }

    final summary = LiveStatusSummary.from(
      connections: statusMap,
      serverLanes: serverLanes,
      completedRecently: Map.unmodifiable(completedRecently),
      now: now,
      hideTitlesOnLockScreen: hideTitles,
    );
    unawaited(controller.onSummaryChanged(summary));
  }

  final observer = _LiveStatusLifecycleObserver((inBackground) {
    if (!inBackground && completedRecently.isNotEmpty) {
      completedRecently.clear();
      recompute();
    }
    unawaited(controller.onAppLifecycleChanged(inBackground: inBackground));
  });
  WidgetsBinding.instance.addObserver(observer);
  unawaited(controller.reconcileOnLaunch());

  void syncSubscriptions(Map<String, ServerConnection> connections) {
    for (final removed in laneSubs.keys.toList()) {
      if (!connections.containsKey(removed)) {
        laneSubs.remove(removed)?.close();
      }
    }
    for (final serverId in connections.keys) {
      laneSubs.putIfAbsent(
        serverId,
        () => ref.listen<LaneState>(
          allBackendLanesProvider(serverId),
          (_, _) => recompute(),
        ),
      );
    }
    recompute();
  }

  ref.listen<Map<String, ServerConnection>>(
    connectionManagerProvider,
    (_, next) => syncSubscriptions(next),
    fireImmediately: true,
  );
  ref.listen(
    settingsControllerProvider,
    (_, _) => recompute(),
  );

  ref.onDispose(() {
    doneExpiryTimer?.cancel();
    WidgetsBinding.instance.removeObserver(observer);
    for (final sub in laneSubs.values) {
      sub.close();
    }
    laneSubs.clear();
    unawaited(controller.dispose());
  });
});
