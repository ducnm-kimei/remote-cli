import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/lanes/bridge_connection_provider.dart';
import '../../features/lanes/lane_transition.dart';
import '../../features/lanes/lanes_controller.dart';
import '../../features/chat/chat_state.dart';
import '../../features/chat/session_automation.dart';
import '../../features/settings/app_settings.dart';
import '../../features/settings/settings_controller.dart';
import '../../features/progress/progress_state.dart';
import '../../router.dart';
import '../agents/backend_capabilities.dart';
import '../agents/multi_agent_client.dart';
import '../background/background_keeper.dart';
import '../connection/connection_manager.dart';
import '../opencode/ephemeral_session_provider.dart';
import '../opencode/opencode_client.dart';
import '../storage/secure_store.dart';
import 'apns_service.dart';
import 'local_notifier.dart';
import 'notification_action_dispatcher.dart';
import 'notification_banner.dart';
import 'notification_intent.dart';
import 'notification_policy.dart';
import 'notification_permission.dart';
import 'notification_deduplicator.dart';
import 'pending_action_queue.dart';
import 'progress_notifications.dart';

// iOS delivers events buffered during suspension just before it reports the app
// as resumed. Hold system notifications long enough to see that happen.
final notificationSettleDelayProvider = Provider<Duration>(
  (ref) => const Duration(seconds: 1),
);

final notificationCoordinatorProvider = Provider<NotificationCoordinator>((
  ref,
) {
  final coordinator = NotificationCoordinator(ref);
  ref.read(sessionAutomationHubProvider).start();
  ref.onDispose(coordinator.dispose);
  return coordinator;
});

class NotificationCoordinator {
  NotificationCoordinator(this.ref);
  final Ref ref;
  final _subscriptions = <String, StreamSubscription<LaneTransition>>{};
  final _clientSubscriptions =
      <String, ProviderSubscription<OpencodeClient?>>{};
  final _pendingCreated = <String, Timer>{};
  final _progressTimers = <String, Timer>{};
  final _progressTargets = <String, NotificationPayload>{};
  final _progress = ProgressNotifications();
  final _deduplicator = NotificationDeduplicator();
  final _permissionDecisions = <ChatKey, Future<void>>{};
  final _settleTimers = <Timer>{};
  final _resolvedRequests = <(String, String)>{};
  int _resumes = 0;
  bool _wasPaused = false;
  bool _returning = false;
  StreamSubscription<AutoPermissionResolution>? _autoApprovals;
  StreamSubscription<String>? _apnsTokens;
  StreamSubscription<NotificationPayload>? _apnsTaps;
  Set<String> _readyServers = {};
  ProviderSubscription<Map<String, ServerConnection>>? _connections;
  ProviderSubscription<AsyncValue<AppSettings>>? _settingsSubscription;
  ReceivePort? _actionPort;
  NotificationActionDispatcher? _dispatcher;
  AppSettings _settings = const AppSettings();
  bool _started = false;
  bool _disposed = false;
  bool _foreground = true;
  bool _keeperPermissionPending = false;
  bool get foreground => _foreground;
  set foreground(bool value) {
    _foreground = value;
    ref.read(automationForegroundProvider.notifier).set(value);
    ref.read(notificationPermissionProvider.notifier).setForeground(value);
  }

  void setLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _wasPaused = true;
    if (state == AppLifecycleState.resumed) {
      if (_wasPaused) _resumes++;
      _wasPaused = false;
    }
    // Only the way back from the background, not leaving or a system overlay.
    _returning =
        defaultTargetPlatform == TargetPlatform.iOS &&
        _wasPaused &&
        (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.inactive);
    setForeground(state == AppLifecycleState.resumed);
  }

  NotificationGateway get _gateway => ref.read(notificationGatewayProvider);
  ConnectionManager get _manager =>
      ref.read(connectionManagerProvider.notifier);

  Future<void> start() async {
    if (_started || !_gateway.supported) return;
    _started = true;
    try {
      _autoApprovals = ref.read(sessionAutomationHubProvider).approvals.listen((
        resolution,
      ) {
        unawaited(_clearAutomaticPermissionNotice(resolution));
      });
      final queue = PendingActionQueue(ref.read(secureStoreProvider));
      _dispatcher = NotificationActionDispatcher(
        queue: queue,
        clientFor: (target) => sessionClient(
          ref.read(laneClientProvider(target.serverId)),
          target.laneId,
        ),
        onSent: (action) => _gateway.cancelAction(action),
        onExpired: (action) async {
          await _gateway.cancelAction(action);
          _notice('Yêu cầu này đã hết hạn.', target: action.target);
        },
        onFailure: (action) async {
          if (!_disposed && !foreground) await _gateway.actionFailed(action);
          _notice('Không gửi được — mở app để trả lời', target: action.target);
        },
      );
      final port = ReceivePort();
      _actionPort = port;
      IsolateNameServer.removePortNameMapping(notificationActionPortName);
      IsolateNameServer.registerPortWithName(
        port.sendPort,
        notificationActionPortName,
      );
      port.listen((message) {
        if (message == 'drain') {
          unawaited(_restoreActions());
          return;
        }
        final action = message is String
            ? PendingNotificationAction.decode(message)
            : null;
        if (action != null) unawaited(_handleAction(action));
      });
      final launch = await _gateway.initialize(
        onOpen: openLane,
        onAction: (action) => unawaited(_handleAction(action)),
      );
      if (_disposed) return;
      _settings = await ref.read(settingsControllerProvider.future);
      if (_disposed) return;
      ref.read(backgroundKeeperProvider).onIssue = (issue) => _notice(issue);
      _settingsSubscription = ref.container.listen(settingsControllerProvider, (
        _,
        next,
      ) {
        final value = next.asData?.value;
        if (_disposed || value == null) return;
        final enabledNow =
            value.keepBackgroundConnection &&
            !_settings.keepBackgroundConnection;
        final relayChanged = value.pushRelayUrl != _settings.pushRelayUrl;
        _settings = value;
        for (final target in _progressTargets.values.toList()) {
          if (_settings
              .disabledFor(target.serverId)
              .contains(NotificationKind.progress)) {
            _clearProgress(target);
          }
        }
        unawaited(_updateKeeper(requestPermission: enabledNow));
        if (relayChanged) unawaited(_syncApnsRegistrations());
      });
      final apns = ref.read(apnsServiceProvider);
      _apnsTokens = apns.onToken.listen((_) {
        unawaited(_syncApnsRegistrations());
      });
      _apnsTaps = apns.onTap.listen(openLane);
      final initialApnsTap = await apns.takeInitialTap();
      if (_disposed) return;
      _connections = ref.container.listen(connectionManagerProvider, (_, next) {
        if (!_disposed) _syncConnections(next);
      });
      _syncConnections(ref.read(connectionManagerProvider));
      if (launch != null) openLane(launch);
      if (initialApnsTap != null) openLane(initialApnsTap);
      await _restoreActions();
    } catch (_) {
      if (!_disposed) {
        _notice('Không khởi tạo được thông báo. Mở lại app để thử lại.');
      }
    }
  }

  void _syncConnections(Map<String, ServerConnection> connections) {
    final ready = connections.entries
        .where((entry) => entry.value.status == ConnectionStatus.ready)
        .map((entry) => entry.key)
        .toSet();
    final active = connections.entries
        .where(
          (entry) =>
              entry.value.status == ConnectionStatus.ready ||
              entry.value.status == ConnectionStatus.reconnecting,
        )
        .map((entry) => entry.key)
        .toSet();
    final becameReady = ready.difference(_readyServers).isNotEmpty;
    _readyServers = ready;
    for (final id in _subscriptions.keys.toList()) {
      if (!active.contains(id)) {
        unawaited(_subscriptions.remove(id)!.cancel());
        _clientSubscriptions.remove(id)?.close();
      }
    }
    var added = false;
    for (final id in active) {
      if (_subscriptions.containsKey(id)) continue;
      added = true;
      // A bridge can finish bootstrapping after SSH/opencode becomes ready.
      // Retry queued actions when its session client becomes available too.
      _clientSubscriptions[id] = ref.container.listen(laneClientProvider(id), (
        _,
        client,
      ) {
        if (!_disposed && client != null) unawaited(_onServerReady());
      });
      // Retain every ready server, even if its lane list has never been visited.
      _subscriptions[id] = ref
          .read(lanesControllerProvider(id).notifier)
          .transitions
          .listen((transition) => _onTransition(id, transition));
    }
    if (added || becameReady) {
      unawaited(_onServerReady(requestKeeperPermission: true));
    } else {
      unawaited(_updateKeeper());
    }
  }

  Future<void> _onServerReady({bool requestKeeperPermission = false}) async {
    await _requestNotificationPermission();
    try {
      await _dispatcher?.drain();
      if (!_disposed) {
        await _updateKeeper(
          requestPermission: requestKeeperPermission,
          notificationChecked: true,
        );
        unawaited(ref.read(apnsServiceProvider).register());
        unawaited(_syncApnsRegistrations());
      }
    } catch (_) {
      if (!_disposed) {
        _notice('Không xử lý được hành động đang chờ. Hãy kết nối lại server.');
      }
    }
  }

  Future<void> _requestNotificationPermission() async {
    if (_disposed) return;
    try {
      final actual = await ref
          .read(notificationPermissionProvider.notifier)
          .requestAutomatically(
            canRequest: () =>
                !_disposed && foreground && _readyServers.isNotEmpty,
          );
      if (actual == NotificationPermissionState.denied) {
        _notice(
          'Thông báo chưa được cấp quyền. Bạn có thể bật trong Cài đặt của điện thoại.',
        );
      }
    } catch (_) {
      if (!_disposed) {
        _notice('Không xin được quyền thông báo. Hãy thử lại trong Cài đặt.');
      }
    }
  }

  Future<void> _restoreActions() async {
    try {
      final pending = await PendingActionQueue(ref.read(secureStoreProvider))
          .read();
      if (_disposed) return;
      for (final id
          in pending.map((action) => action.target.serverId).toSet()) {
        final connection = ref.read(connectionManagerProvider)[id];
        if (!_manager.wasManuallyDisconnected(id) &&
            connection?.status != ConnectionStatus.ready &&
            connection?.isBusy != true) {
          unawaited(_manager.connect(id));
        }
      }
      await _dispatcher?.drain();
    } catch (_) {
      if (!_disposed) {
        _notice('Không đọc được hành động đã lưu. Hãy mở lane để trả lời.');
      }
    }
  }

  Future<void> _handleAction(PendingNotificationAction action) async {
    if (_disposed) return;
    await _dispatcher?.handle(action);
  }

  void _onTransition(String serverId, LaneTransition transition) {
    if (_disposed) return;
    final event = transition.event;
    final ChatKey key = (serverId: serverId, sessionId: event.sessionID ?? '');
    if (event.type == 'question.replied' || event.type == 'question.rejected') {
      final requestId =
          jsonString(event.properties['requestID']) ??
          jsonString(event.properties['id']);
      if (requestId != null) _resolvedRequests.add((serverId, requestId));
    }
    if (event.type == 'permission.replied') {
      unawaited(_clearResolvedPermission(serverId, transition));
      return;
    }
    if (event.type == 'permission.asked') {
      final previous = _permissionDecisions[key] ?? Future<void>.value();
      final decision = previous.then((_) async {
        if (!_disposed) await _permissionTransition(serverId, transition);
      });
      _permissionDecisions[key] = decision;
      unawaited(
        decision.whenComplete(() {
          if (identical(_permissionDecisions[key], decision)) {
            _permissionDecisions.remove(key);
          }
        }),
      );
      return;
    }
    if (_permissionDecisions[key] case final pending?) {
      // Preserve this lane's notification order while a permission decision is
      // loading or being submitted. Other lanes keep delivering independently.
      unawaited(
        pending.then((_) {
          if (!_disposed) _onTransition(serverId, transition);
        }),
      );
      return;
    }
    final id = event.sessionID;
    final registry = ref.read(ephemeralSessionRegistryProvider(serverId));
    final lane = transition.after.lanes[id] ?? transition.before.lanes[id];
    if (event.type == 'session.created' &&
        id != null &&
        registry.shouldDeferCreated(id, lane?.title)) {
      final key = NotificationPayload(
        serverId: serverId,
        sessionId: id,
        backend: backendForSession(id),
      ).threadIdentifier;
      // SSE can beat POST /session. Give the creator time to register the ID,
      // while ordinary sessions with the same title still notify within 2s.
      _pendingCreated.putIfAbsent(
        key,
        () => Timer(const Duration(seconds: 2), () {
          _pendingCreated.remove(key);
          if (!_disposed) _evaluateTransition(serverId, transition);
        }),
      );
      return;
    }
    _evaluateTransition(serverId, transition);
  }

  Future<void> _clearResolvedPermission(
    String serverId,
    LaneTransition transition,
  ) async {
    final event = transition.event;
    final requestId =
        jsonString(event.properties['requestID']) ??
        jsonString(event.properties['id']);
    final sessionId = event.sessionID;
    if (requestId == null ||
        requestId.isEmpty ||
        sessionId == null ||
        sessionId.isEmpty) {
      return;
    }
    final target = NotificationPayload(
      serverId: serverId,
      sessionId: sessionId,
      backend: backendForSession(sessionId),
    );
    _resolvedRequests.add((serverId, requestId));
    final banner = ref.read(notificationBannerProvider);
    if (banner?.kind == NotificationKind.permission &&
        banner?.requestId == requestId &&
        banner?.target?.serverId == serverId &&
        banner?.target?.laneId == sessionId) {
      ref.read(notificationBannerProvider.notifier).dismiss();
    }
    try {
      await _gateway.cancelAction(
        PendingNotificationAction(
          target: target,
          kind: NotificationKind.permission,
          requestId: requestId,
          directory:
              transition.after.lanes[sessionId]?.directory ??
              event.directory ??
              '-',
          value: 'once',
        ),
      );
    } catch (_) {
      // A resolved request needs no replacement alert.
    }
  }

  Future<void> _clearAutomaticPermissionNotice(
    AutoPermissionResolution resolution,
  ) async {
    if (_disposed) return;
    _resolvedRequests.add((resolution.key.serverId, resolution.requestId));
    final banner = ref.read(notificationBannerProvider);
    if (banner?.kind == NotificationKind.permission &&
        banner?.requestId == resolution.requestId &&
        banner?.target?.serverId == resolution.key.serverId &&
        banner?.target?.laneId == resolution.key.sessionId) {
      ref.read(notificationBannerProvider.notifier).dismiss();
    }
    try {
      await _gateway.cancelAction(
        PendingNotificationAction(
          target: NotificationPayload(
            serverId: resolution.key.serverId,
            sessionId: resolution.key.sessionId,
            backend: backendForSession(resolution.key.sessionId),
          ),
          kind: NotificationKind.permission,
          requestId: resolution.requestId,
          directory: resolution.directory,
          value: 'once',
        ),
      );
    } catch (_) {
      // Cleanup must not create another alert for an already approved request.
    }
  }

  Future<void> _permissionTransition(
    String serverId,
    LaneTransition transition,
  ) async {
    final request = PermissionRequest.fromJson(transition.event.properties);
    final ChatKey key = (serverId: serverId, sessionId: request.sessionId);
    final automation = ref.read(sessionAutomationProvider(key).notifier);
    automation.observe(
      request,
      transition.after.lanes[request.sessionId]?.directory ??
          transition.event.directory ??
          '',
    );
    await automation.settled(request.id);
    if (_disposed) return;
    final result = ref.read(sessionAutomationProvider(key));
    if (result.attempts.containsKey(request.id) && result.hides(request.id)) {
      return;
    }
    _evaluateTransition(serverId, transition);
  }

  void _evaluateTransition(String serverId, LaneTransition transition) {
    final registry = ref.read(ephemeralSessionRegistryProvider(serverId));
    final target = NotificationPayload(
      serverId: serverId,
      sessionId: transition.event.sessionID ?? '',
      backend: backendForSession(transition.event.sessionID ?? ''),
    );
    final now = transition.event.receivedAt ?? DateTime.now().toUtc();
    final key = target.threadIdentifier;
    final event = transition.event;
    final todos = event.todos;
    final progress = todos == null ? null : ProgressSnapshot(todos);
    if (progress?.isComplete == true ||
        progress?.total == 0 ||
        event.type == 'session.idle' ||
        event.type == 'session.deleted' ||
        event.type == 'session.error' ||
        event.type == 'session.stale' ||
        (event.type == 'session.status' &&
            event.properties['status'] is Map &&
            (event.properties['status'] as Map)['type'] == 'idle')) {
      _clearProgress(target);
    }
    final intent = const NotificationPolicy().evaluate(
      event: transition.event,
      before: transition.before,
      after: transition.after,
      context: NotificationContext(
        serverId: serverId,
        foreground: foreground,
        now: now,
        openLane: _openLane,
        disabledKinds: _settings.disabledFor(serverId),
        ephemeralSessionIds: registry.sessionIds,
        temporaryTitlePrefixes: registry.titlePrefixes,
        handoffTargetIds: registry.handoffTargetIds,
      ),
    );
    if (intent == null) return;
    if (intent.kind == NotificationKind.progress) {
      _progressTargets[key] = target;
      if (_progress.add(intent)) {
        _progressTimers[key] = Timer(ProgressNotifications.window, () {
          _progressTimers.remove(key);
          final pending = _progress.take(key);
          if (!_disposed && pending != null) {
            unawaited(_deliver(pending, transition));
          }
        });
      }
      return;
    }
    if (!_deduplicator.accept(intent, transition)) return;
    unawaited(_deliver(intent, transition));
  }

  void _clearProgress(NotificationPayload target) {
    final key = target.threadIdentifier;
    _progressTimers.remove(key)?.cancel();
    _progress.take(key);
    if (_progressTargets.remove(key) != null) {
      unawaited(_cancelProgress(target));
    }
  }

  Future<void> _cancelProgress(NotificationPayload target) async {
    try {
      final Object gateway = _gateway;
      if (gateway is ProgressNotificationGateway) {
        await gateway.cancelProgress(target);
      }
    } catch (_) {
      // Cleanup must not create another alert for the same completed run.
    }
  }

  Future<void> _deliver(
    NotificationIntent intent,
    LaneTransition transition,
  ) async {
    final resumesBefore = _resumes;
    try {
      if (intent.kind == NotificationKind.idle) {
        final lane = transition.after.lanes[intent.target.laneId];
        final client = sessionClient(
          ref.read(laneClientProvider(intent.serverId)),
          intent.target.laneId,
        );
        if (lane != null && client != null) {
          try {
            final messages = await client
                .messages(intent.target.laneId, directory: lane.directory)
                .timeout(const Duration(seconds: 5));
            final text = messages
                .where(
                  (message) =>
                      message.info.role == 'assistant' &&
                      message.text.trim().isNotEmpty,
                )
                .lastOrNull
                ?.text;
            if (text != null) intent = intent.withBody(assistantPreview(text));
          } catch (_) {
            // Still report completion if history could not be fetched over SSH.
          }
        }
      }
      // Progress is silent and must not be shown after its run was cleared.
      var held = false;
      if (!foreground &&
          !_returning &&
          intent.kind != NotificationKind.progress) {
        held = ref.read(notificationSettleDelayProvider) > Duration.zero;
        await _settle();
      }
      if (_disposed ||
          _settings.disabledFor(intent.serverId).contains(intent.kind)) {
        return;
      }
      // Also true when the app finished resuming while this was being held.
      final returning =
          _returning ||
          (defaultTargetPlatform == TargetPlatform.iOS &&
              _resumes != resumesBefore);
      if ((held || returning) &&
          (intent.kind == NotificationKind.permission ||
              intent.kind == NotificationKind.question) &&
          _resolvedRequests.contains((intent.serverId, intent.requestId))) {
        return;
      }
      // Reopening the app: the lane list already shows what finished meanwhile.
      // Only requests still waiting for an answer deserve a banner.
      if (returning &&
          intent.kind != NotificationKind.permission &&
          intent.kind != NotificationKind.question) {
        return;
      }
      if (foreground || returning) {
        if (!intent.allowsBanner) return;
        final open = _openLane;
        if (open?.serverId == intent.serverId &&
            open?.sessionId == intent.sessionId) {
          return;
        }
        ref
            .read(notificationBannerProvider.notifier)
            .show(InAppNotice.fromIntent(intent));
      } else {
        await _gateway.show(intent);
      }
    } catch (_) {
      if (!_disposed) {
        _notice('Không hiển thị được thông báo.', target: intent.target);
      }
    }
  }

  Future<void> _settle() {
    final delay = ref.read(notificationSettleDelayProvider);
    if (delay == Duration.zero) return Future.value();
    final done = Completer<void>();
    late final Timer timer;
    timer = Timer(delay, () {
      _settleTimers.remove(timer);
      done.complete();
    });
    _settleTimers.add(timer);
    return done.future;
  }

  NotificationPayload? get _openLane {
    final segments = ref
        .read(routerProvider)
        .routeInformationProvider
        .value
        .uri
        .pathSegments;
    if (segments.length != 4 ||
        segments[0] != 'servers' ||
        segments[2] != 'lanes') {
      return null;
    }
    return NotificationPayload(
      serverId: segments[1],
      sessionId: segments[3],
      backend: backendForSession(segments[3]),
    );
  }

  void openLane(NotificationPayload target) {
    if (_disposed) return;
    final connection = ref.read(connectionManagerProvider)[target.serverId];
    if (connection?.status != ConnectionStatus.ready &&
        connection?.isBusy != true) {
      unawaited(_manager.connect(target.serverId));
    }
    // The route displays connection progress/TOFU while connect completes.
    ref.read(routerProvider).go(target.route);
    ref.read(notificationBannerProvider.notifier).dismiss();
  }

  void setForeground(bool value) {
    foreground = value;
    if (value) {
      for (final target in _progressTargets.values.toList()) {
        _clearProgress(target);
      }
    }
    if (_started && !_disposed && value) {
      unawaited(_onServerReady());
      unawaited(_restoreActions());
    }
  }

  Future<void> _updateKeeper({
    bool requestPermission = false,
    bool notificationChecked = false,
  }) async {
    if (_disposed) return;
    if (requestPermission) _keeperPermissionPending = true;
    // Settings can enable the keeper while a server is becoming ready. Always
    // finish notification authorization before starting a location prompt.
    if (_keeperPermissionPending && !notificationChecked) {
      await _requestNotificationPermission();
    }
    if (_disposed) return;
    await ref.read(notificationPermissionProvider.notifier).serialize(() async {
      if (_disposed) return;
      final notificationPermission = ref
          .read(notificationPermissionProvider)
          .asData
          ?.value;
      final notificationSettled =
          notificationPermission == NotificationPermissionState.granted ||
          notificationPermission == NotificationPermissionState.denied;
      final request =
          _keeperPermissionPending &&
          foreground &&
          _readyServers.isNotEmpty &&
          notificationSettled &&
          _settings.keepBackgroundConnection;
      if (request) _keeperPermissionPending = false;
      await ref
          .read(backgroundKeeperProvider)
          .update(
            enabled: _settings.keepBackgroundConnection,
            readyServers: _subscriptions.length,
            requestPermission: request,
          );
    });
  }

  Future<void> _syncApnsRegistrations() async {
    if (_disposed) return;
    final apns = ref.read(apnsServiceProvider);
    final token = apns.token;
    if (!apns.supported || token == null || token.isEmpty) return;
    final relayUrl = _settings.pushRelayUrl.isNotEmpty
        ? _settings.pushRelayUrl
        : kDefaultPushRelayUrl;
    for (final serverId in _readyServers.toList()) {
      if (_disposed) return;
      final client = ref
          .read(bridgeTransportProvider(serverId))
          .asData
          ?.value
          ?.client;
      if (client == null) continue;
      try {
        if (relayUrl.isEmpty) {
          await client.unregisterPush(deviceToken: token);
        } else {
          await client.registerPush(
            deviceToken: token,
            relayUrl: relayUrl,
            serverId: serverId,
            sandbox: kDebugMode,
          );
        }
      } catch (_) {
        // Older bridges or offline relays must never disrupt active chat.
      }
    }
  }

  void _notice(String title, {NotificationPayload? target}) {
    if (!_disposed && foreground) {
      ref
          .read(notificationBannerProvider.notifier)
          .show(InAppNotice(title: title, target: target));
    }
  }

  void dispose() {
    _disposed = true;
    unawaited(_autoApprovals?.cancel());
    unawaited(_apnsTokens?.cancel());
    unawaited(_apnsTaps?.cancel());
    _permissionDecisions.clear();
    for (final timer in _settleTimers) {
      timer.cancel();
    }
    _settleTimers.clear();
    _connections?.close();
    _settingsSubscription?.close();
    for (final timer in _pendingCreated.values) {
      timer.cancel();
    }
    _pendingCreated.clear();
    for (final timer in _progressTimers.values) {
      timer.cancel();
    }
    _progressTimers.clear();
    _progressTargets.clear();
    _progress.clear();
    for (final subscription in _subscriptions.values) {
      unawaited(subscription.cancel());
    }
    for (final subscription in _clientSubscriptions.values) {
      subscription.close();
    }
    if (IsolateNameServer.lookupPortByName(notificationActionPortName) ==
        _actionPort?.sendPort) {
      IsolateNameServer.removePortNameMapping(notificationActionPortName);
    }
    _actionPort?.close();
  }
}
