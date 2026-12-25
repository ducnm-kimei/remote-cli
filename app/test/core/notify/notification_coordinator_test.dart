import 'package:flutter/foundation.dart';

import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/background/background_keeper.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/local_notifier.dart';
import 'package:remote_cli/core/notify/notification_banner.dart';
import 'package:remote_cli/core/notify/notification_coordinator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_permission.dart';
import 'package:remote_cli/core/notify/pending_action_queue.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/onboarding/temporary_prompt.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';
import 'package:remote_cli/router.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_notification_gateway.dart';
import '../../support/fake_secure_store.dart';

class TestGateway extends FakeNotificationGateway
    implements ProgressNotificationGateway {
  NotificationPayload? launch;
  final shown = <NotificationIntent>[];
  final active = <int, NotificationIntent>{};
  final removedProgress = <int>[];
  final cancelled = <PendingNotificationAction>[];
  final failed = <PendingNotificationAction>[];
  late void Function(NotificationPayload) open;
  late void Function(PendingNotificationAction) action;

  @override
  Future<NotificationPayload?> initialize({
    required void Function(NotificationPayload) onOpen,
    required void Function(PendingNotificationAction) onAction,
  }) async {
    open = onOpen;
    action = onAction;
    return launch;
  }

  @override
  Future<void> show(NotificationIntent intent) async {
    shown.add(intent);
    active[intent.id] = intent;
  }

  @override
  Future<void> cancelProgress(NotificationPayload target) async {
    final id = progressNotificationId(target);
    removedProgress.add(id);
    active.remove(id);
  }

  @override
  Future<void> cancelAction(PendingNotificationAction action) async =>
      cancelled.add(action);
  @override
  Future<void> actionFailed(PendingNotificationAction action) async =>
      failed.add(action);
}

class TestKeeper extends BackgroundKeeper {
  final updates = <({bool enabled, int servers, bool request})>[];
  Completer<void>? pendingPermission;
  @override
  Future<void> update({
    required bool enabled,
    required int readyServers,
    bool requestPermission = false,
  }) async {
    updates.add((
      enabled: enabled,
      servers: readyServers,
      request: requestPermission,
    ));
    if (requestPermission) await pendingPermission?.future;
  }

  @override
  Future<void> dispose() async {}
}

class TestNotifyClient extends FakeLaneClient {
  TestNotifyClient(int port) : url = Uri.parse('http://127.0.0.1:$port') {
    projectList = [OpencodeProject(id: 'p', worktree: '/project')];
    sessionLists = {
      '/project': const [
        OpencodeSession(
          id: 'lane',
          title: 'Lane',
          projectId: 'p',
          directory: '/project',
        ),
      ],
    };
  }
  final Uri url;
  @override
  Uri get baseUrl => url;
  final replies = <String>[];
  bool failReply = false;
  List<ChatMessage>? history;
  Completer<List<ChatMessage>>? pendingHistory;
  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async {
    if (pendingHistory case final pending?) return pending.future;
    return history ??
        [
          ChatMessage(
            info: MessageInfo(
              id: 'msg',
              sessionId: sessionId,
              role: 'assistant',
            ),
            parts: [
              ChatPart({'type': 'text', 'text': 'Đã làm xong'}),
            ],
          ),
        ];
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    replies.add('$requestId:${reply.name}:$directory');
    if (failReply) throw StateError('Reply failed');
  }
}

class _PermissionAutomationWire extends RcBridgeClient {
  _PermissionAutomationWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: '');
  final verdict = Completer<Map<String, dynamic>>();
  int evaluations = 0;
  @override
  Stream<BridgeEvent> get events => const Stream.empty();
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (path == '/info?auth=false') {
      return {'opencodePermissionAutomation': true};
    }
    if (path == '/automation/evaluate') {
      evaluations++;
      return verdict.future;
    }
    return {
      'autoAccess': true,
      'autoMerge': false,
      'autoAccessSource': 'session',
    };
  }
}

class HandoffNotifyClient extends TestNotifyClient {
  HandoffNotifyClient({required this.createdBeforeResponse}) : super(11001);

  final bool createdBeforeResponse;
  late void Function(OpencodeEvent) emit;
  final _waitingCreated = <String, OpencodeEvent>{};
  final deleted = <String>[];
  final noReplyMarkers = <String>[];

  @override
  Future<ChatOptions> chatOptions({required String directory}) async =>
      const ChatOptions();

  @override
  Future<ProviderCatalog> providerCatalog() async =>
      ProviderCatalog(providers: [], connectedIds: {});

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final session = OpencodeSession(
      id: askToolPermission ? 'tmp' : 'next',
      createdAt: DateTime.now().toUtc(),
      title: title!,
      directory: directory,
      projectId: 'p',
    );
    sessionLists[directory] = [...sessionLists[directory]!, session];
    final event = OpencodeEvent(
      type: 'session.created',
      directory: directory,
      properties: {'info': session.toJson()},
    );
    if (createdBeforeResponse) {
      emit(event);
      // Allow the SSE consumer to decide while POST is still outstanding.
      await Future<void>.delayed(Duration.zero);
    } else {
      _waitingCreated[session.id] = event;
    }
    return session;
  }

  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) async {
    if (_waitingCreated.remove(sessionId) case final event?) emit(event);
    if (noReply) {
      noReplyMarkers.add(sessionId);
      emit(
        OpencodeEvent(
          type: 'message.updated',
          properties: {
            'info': {'id': 'marker', 'sessionID': sessionId, 'role': 'user'},
          },
        ),
      );
      emit(
        OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': sessionId},
        ),
      );
    } else if (sessionId == 'tmp') {
      emit(
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'tmp',
            'status': {'type': 'busy'},
          },
        ),
      );
      emit(
        const OpencodeEvent(
          type: 'permission.asked',
          properties: {
            'sessionID': 'tmp',
            'id': 'tmp_permission',
            'permission': 'bash',
          },
        ),
      );
      emit(
        const OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': 'tmp'},
        ),
      );
    }
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async => sessionId == 'next'
      ? []
      : [
          ChatMessage(
            info: MessageInfo(
              id: 'reply-$sessionId',
              sessionId: sessionId,
              role: 'assistant',
              completedAt: DateTime.utc(2026),
            ),
            parts: [
              ChatPart({'type': 'text', 'text': 'Summary or completed work'}),
            ],
          ),
        ];

  @override
  Future<void> deleteSession(String id, {required String directory}) async {
    deleted.add(id);
    sessionLists[directory] = sessionLists[directory]!
        .where((s) => s.id != id)
        .toList();
    emit(
      OpencodeEvent(
        type: 'session.deleted',
        properties: {
          'info': {'id': id},
        },
      ),
    );
  }
}

Future<void> flush() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late FakeConnectionManager manager;
  late TestGateway gateway;
  late TestKeeper keeper;
  late FakeSecureStore store;
  late Map<int, FakeSseClient> streams;
  late NotificationCoordinator coordinator;

  var settleDelay = Duration.zero;

  setUp(() {
    settleDelay = Duration.zero;
    manager = FakeConnectionManager()
      ..clients.addAll({
        'a': TestNotifyClient(11001),
        'b': TestNotifyClient(11002),
      });
    gateway = TestGateway();
    keeper = TestKeeper();
    store = FakeSecureStore();
    streams = {};
    container = ProviderContainer(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        secureStoreProvider.overrideWithValue(store),
        notificationGatewayProvider.overrideWithValue(gateway),
        notificationSettleDelayProvider.overrideWith((ref) => settleDelay),
        backgroundKeeperProvider.overrideWithValue(keeper),
        sseClientFactoryProvider.overrideWithValue(
          (uri) => streams[uri.port] = FakeSseClient(uri),
        ),
      ],
    );
    coordinator = container.read(notificationCoordinatorProvider);
    addTearDown(container.dispose);
  });

  void ready(String id) =>
      manager.emit(id, const ServerConnection(status: ConnectionStatus.ready));

  test(
    'legacy permission flag cannot suppress an OS permission request',
    () async {
      await container.read(settingsControllerProvider.future);
      await container
          .read(settingsControllerProvider.notifier)
          .markNotificationPermissionRequested();
      await coordinator.start();
      ready('a');
      await flush();
      expect(gateway.permissionRequests, 1);
    },
  );

  for (final status in [
    NotificationPermissionState.granted,
    NotificationPermissionState.denied,
  ]) {
    test('OS permission $status never triggers an automatic prompt', () async {
      gateway.permissionState = status;
      await coordinator.start();
      ready('a');
      ready('b');
      await flush();
      coordinator.setForeground(false);
      coordinator.setForeground(true);
      await flush();
      expect(gateway.permissionChecks, greaterThan(0));
      expect(gateway.permissionRequests, 0);
      expect(gateway.settingsOpened, 0);
    });
  }

  test('a real denial is not requested again on resume or reconnect', () async {
    gateway.onRequest = () async {
      gateway.permissionState = NotificationPermissionState.denied;
      return false;
    };
    await coordinator.start();
    ready('a');
    await flush();
    coordinator.setForeground(false);
    coordinator.setForeground(true);
    await manager.disconnect('a');
    ready('a');
    ready('b');
    await flush();
    expect(gateway.permissionRequests, 1);
    expect(
      container.read(notificationPermissionProvider).requireValue,
      NotificationPermissionState.denied,
    );
  });

  test(
    'request errors retry on the next foreground without using the legacy flag',
    () async {
      gateway.onRequest = () async => throw StateError('OS request failed');
      await coordinator.start();
      ready('a');
      ready('b');
      await flush();
      expect(gateway.permissionRequests, 1);
      gateway.onRequest = null;
      coordinator.setForeground(false);
      coordinator.setForeground(true);
      await flush();
      expect(gateway.permissionRequests, 2);
      expect(
        container.read(notificationPermissionProvider).requireValue,
        NotificationPermissionState.granted,
      );
    },
  );

  test(
    'OS status read errors remain retryable on the next foreground',
    () async {
      gateway.onCheck = () async => throw StateError('OS status unavailable');
      await coordinator.start();
      ready('a');
      await flush();
      expect(gateway.permissionRequests, 0);
      gateway.onCheck = null;
      coordinator.setForeground(false);
      coordinator.setForeground(true);
      await flush();
      expect(gateway.permissionRequests, 1);
    },
  );

  test(
    'an unchanged OS permission after a cancelled request retries on resume',
    () async {
      gateway.onRequest = () async => false;
      await coordinator.start();
      ready('a');
      await flush();
      expect(gateway.permissionRequests, 1);
      gateway.onRequest = null;
      coordinator.setForeground(false);
      coordinator.setForeground(true);
      await flush();
      expect(gateway.permissionRequests, 2);
    },
  );

  test('ready servers in the background wait until foreground and prompt only once', () async {
    coordinator.setForeground(false);
    await coordinator.start();
    ready('a');
    ready('b');
    await flush();
    expect(gateway.permissionRequests, 0);
    coordinator.setForeground(true);
    await flush();
    expect(gateway.permissionRequests, 1);
    coordinator.setForeground(false);
    coordinator.setForeground(true);
    await flush();
    expect(gateway.permissionRequests, 1);
  });

  test(
    'backgrounding during the OS status read defers the request until resume',
    () async {
      final checked = Completer<NotificationPermissionState>();
      gateway.onCheck = () => checked.future;
      await coordinator.start();
      ready('a');
      await flush();
      coordinator.setForeground(false);
      checked.complete(NotificationPermissionState.unknown);
      await flush();
      expect(gateway.permissionRequests, 0);
      gateway.onCheck = null;
      coordinator.setForeground(true);
      await flush();
      expect(gateway.permissionRequests, 1);
    },
  );

  test(
    'reconnecting servers cannot prompt until one is actually ready',
    () async {
      await coordinator.start();
      manager.emit(
        'a',
        const ServerConnection(status: ConnectionStatus.reconnecting),
      );
      await flush();
      expect(gateway.permissionRequests, 0);
      ready('a');
      await flush();
      expect(gateway.permissionRequests, 1);
    },
  );

  test(
    'a disconnect during the OS status read cancels the pending prompt',
    () async {
      final checked = Completer<NotificationPermissionState>();
      gateway.onCheck = () => checked.future;
      await coordinator.start();
      ready('a');
      await flush();
      await manager.disconnect('a');
      checked.complete(NotificationPermissionState.unknown);
      await flush();
      expect(gateway.permissionRequests, 0);
      gateway.onCheck = null;
      ready('a');
      await flush();
      expect(gateway.permissionRequests, 1);
    },
  );

  test(
    'simultaneous servers and resume coalesce while the OS request is pending',
    () async {
      final answer = Completer<bool>();
      gateway.onRequest = () => answer.future;
      await coordinator.start();
      ready('a');
      await flush();
      ready('b');
      coordinator.setForeground(false);
      coordinator.setForeground(true);
      await flush();
      expect(gateway.permissionRequests, 1);
      gateway.permissionState = NotificationPermissionState.granted;
      answer.complete(true);
      await flush();
      expect(gateway.permissionRequests, 1);
    },
  );

  test('enabling location during a notification prompt waits and retries after background', () async {
    final answer = Completer<bool>();
    gateway.onRequest = () => answer.future;
    await coordinator.start();
    ready('a');
    await flush();
    await container
        .read(settingsControllerProvider.notifier)
        .setKeepBackground(true);
    await flush();
    expect(keeper.updates.where((update) => update.request), isEmpty);
    coordinator.setForeground(false);
    gateway.permissionState = NotificationPermissionState.granted;
    answer.complete(true);
    await flush();
    expect(keeper.updates.where((update) => update.request), isEmpty);
    coordinator.setForeground(true);
    await flush();
    expect(keeper.updates.where((update) => update.request), hasLength(1));
    expect(gateway.permissionRequests, 1);
  });

  test('a notification request error defers location authorization until retry succeeds', () async {
    await container.read(settingsControllerProvider.future);
    await container
        .read(settingsControllerProvider.notifier)
        .setKeepBackground(true);
    gateway.onRequest = () async => throw StateError('OS request failed');
    await coordinator.start();
    ready('a');
    await flush();
    expect(gateway.permissionRequests, 1);
    expect(keeper.updates.where((update) => update.request), isEmpty);
    gateway.onRequest = null;
    coordinator.setForeground(false);
    coordinator.setForeground(true);
    await flush();
    expect(gateway.permissionRequests, 2);
    expect(keeper.updates.where((update) => update.request), hasLength(1));
  });

  test(
    'a settings permission request waits for an outstanding location request',
    () async {
      gateway.permissionState = NotificationPermissionState.granted;
      await coordinator.start();
      ready('a');
      await flush();
      final location = Completer<void>();
      keeper.pendingPermission = location;
      await container
          .read(settingsControllerProvider.notifier)
          .setKeepBackground(true);
      await flush();
      expect(keeper.updates.last.request, isTrue);
      gateway.permissionState = NotificationPermissionState.unknown;
      final enabling = container
          .read(notificationPermissionProvider.notifier)
          .enable();
      await flush();
      expect(gateway.permissionRequests, 0);
      location.complete();
      await enabling;
      expect(gateway.permissionRequests, 1);
    },
  );

  test(
    'legacy bridge keeps native permission manual without device auto approval',
    () async {
      await coordinator.start();
      ready('a');
      await flush();
      const key = (serverId: 'a', sessionId: 'lane');
      await container
          .read(sessionAutomationProvider(key).notifier)
          .setAutoAccess(true);
      streams[11001]!.emit(
        const OpencodeEvent(
          type: 'permission.asked',
          directory: '/project',
          properties: {
            'id': 'automatic',
            'sessionID': 'lane',
            'permission': 'read',
          },
        ),
      );
      await flush();
      expect((manager.clients['a'] as TestNotifyClient).replies, isEmpty);
      expect(container.read(notificationBannerProvider), isNotNull);
      expect(gateway.shown, isEmpty);
      expect(
        container
            .read(lanesControllerProvider('a'))
            .lanes['lane']!
            .pendingPermission,
        1,
      );
      streams[11001]!.emit(
        const OpencodeEvent(
          type: 'permission.asked',
          directory: '/project',
          properties: {
            'id': 'automatic',
            'sessionID': 'lane',
            'permission': 'read',
          },
        ),
      );
      await flush();
      expect((manager.clients['a'] as TestNotifyClient).replies, isEmpty);
      expect(
        container
            .read(lanesControllerProvider('a'))
            .lanes['lane']!
            .pendingPermission,
        1,
      );
    },
  );

  test(
    'legacy permissions keep a waiting notification with Auto access enabled',
    () async {
      await coordinator.start();
      ready('a');
      await flush();
      const key = (serverId: 'a', sessionId: 'lane');
      await container
          .read(sessionAutomationProvider(key).notifier)
          .setAutoAccess(true);
      (manager.clients['a'] as TestNotifyClient).failReply = true;
      streams[11001]!.emit(
        const OpencodeEvent(
          type: 'permission.asked',
          directory: '/project',
          properties: {
            'id': 'failed-automatic',
            'sessionID': 'lane',
            'permission': 'read',
          },
        ),
      );
      await flush();
      expect(container.read(notificationBannerProvider), isNotNull);
      expect(
        container
            .read(lanesControllerProvider('a'))
            .lanes['lane']!
            .pendingPermission,
        1,
      );
    },
  );

  test('legacy bridge cannot dismiss a pending permission by toggling a device flag', () async {
    await coordinator.start();
    ready('a');
    await flush();
    streams[11001]!.emit(
      const OpencodeEvent(
        type: 'permission.asked',
        directory: '/project',
        properties: {
          'id': 'already-waiting',
          'sessionID': 'lane',
          'permission': 'read',
        },
      ),
    );
    await flush();
    expect(
      container.read(notificationBannerProvider)?.requestId,
      'already-waiting',
    );
    await container
        .read(
          sessionAutomationProvider((serverId: 'a', sessionId: 'lane'))
              .notifier,
        )
        .setAutoAccess(true);
    await flush();
    expect(
      container.read(notificationBannerProvider)?.requestId,
      'already-waiting',
    );
    expect(gateway.cancelled, isEmpty);
  });
  for (final handled in [true, false]) {
    test(
      'native permission arriving before bridge verdict handled=$handled waits before notifying',
      () async {
        final native = manager.clients['a'] as TestNotifyClient;
        final bridge = _PermissionAutomationWire();
        addTearDown(bridge.close);
        manager.clients['a'] = MultiAgentClient(
          opencode: native,
          backends: {},
          bridge: bridge,
        );
        await coordinator.start();
        ready('a');
        await flush();
        const key = (serverId: 'a', sessionId: 'lane');
        await container
            .read(sessionAutomationProvider(key).notifier)
            .refreshFromBridge();
        streams[11001]!.emit(
          const OpencodeEvent(
            type: 'permission.asked',
            directory: '/project',
            properties: {
              'id': 'native-race',
              'sessionID': 'lane',
              'permission': 'read',
            },
          ),
        );
        await flush();
        expect(gateway.shown, isEmpty);
        expect(container.read(notificationBannerProvider), isNull);
        expect(bridge.evaluations, 1);
        bridge.verdict.complete({
          'handled': handled,
          'decision': handled ? 'once' : 'ask',
          'reason': handled ? null : 'lệnh merge — Auto merge đang tắt',
        });
        await flush();
        expect(native.replies, isEmpty);
        expect(
          container.read(notificationBannerProvider),
          handled ? isNull : isNotNull,
        );
        if (handled) expect(gateway.shown, isEmpty);
      },
    );
  }

  OpencodeEvent permission() => const OpencodeEvent(
    type: 'permission.asked',
    directory: '/project',
    properties: {
      'sessionID': 'lane',
      'id': 'per_1',
      'permission': 'bash',
      'patterns': ['pwd'],
    },
  );

  group('reopening the app', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
    tearDown(() => debugDefaultTargetPlatformOverride = null);

    Future<FakeSseClient> background() async {
      settleDelay = const Duration(milliseconds: 20);
      await coordinator.start();
      ready('a');
      await flush();
      coordinator.setLifecycle(AppLifecycleState.inactive);
      coordinator.setLifecycle(AppLifecycleState.hidden);
      coordinator.setLifecycle(AppLifecycleState.paused);
      return streams[11001]!;
    }

    Future<void> settle() async {
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await flush();
    }

    void finishRun(FakeSseClient stream) {
      for (final status in ['busy', 'idle']) {
        stream.emit(
          OpencodeEvent(
            type: 'session.status',
            properties: {
              'sessionID': 'lane',
              'status': {'type': status},
            },
          ),
        );
      }
    }

    test('still notifies while it stays in the background', () async {
      finishRun(await background());
      await flush();
      expect(gateway.shown, isEmpty);
      await settle();
      expect(gateway.shown.single.kind, NotificationKind.idle);
    });

    for (final beforeLifecycle in [true, false]) {
      test(
        'drops completions and keeps pending requests as a banner '
        '(events ${beforeLifecycle ? 'before' : 'after'} lifecycle)',
        () async {
          final stream = await background();
          void emit() {
            finishRun(stream);
            stream.emit(permission());
          }

          if (beforeLifecycle) emit();
          await flush();
          coordinator.setLifecycle(AppLifecycleState.hidden);
          coordinator.setLifecycle(AppLifecycleState.inactive);
          if (!beforeLifecycle) emit();
          await settle();
          coordinator.setLifecycle(AppLifecycleState.resumed);
          await settle();
          expect(gateway.shown, isEmpty);
          expect(
            container.read(notificationBannerProvider)?.kind,
            NotificationKind.permission,
          );
        },
      );
    }

    test('drops an old error when resume completes during the hold', () async {
      final stream = await background();
      stream.emit(
        const OpencodeEvent(
          type: 'session.error',
          properties: {'sessionID': 'lane'},
        ),
      );
      await flush();
      coordinator.setLifecycle(AppLifecycleState.hidden);
      coordinator.setLifecycle(AppLifecycleState.inactive);
      coordinator.setLifecycle(AppLifecycleState.resumed);
      await settle();
      expect(gateway.shown, isEmpty);
      expect(container.read(notificationBannerProvider), isNull);
    });

    test('skips a permission answered while it was held', () async {
      final stream = await background();
      stream.emit(permission());
      stream.emit(
        const OpencodeEvent(
          type: 'permission.replied',
          properties: {'sessionID': 'lane', 'requestID': 'per_1'},
        ),
      );
      await settle();
      expect(gateway.shown, isEmpty);
    });
  });

  test('all ready servers start SSE without visiting lanes and notification permission waits for first connection', () async {
    await coordinator.start();
    coordinator.setForeground(true);
    await flush();
    expect(gateway.permissionRequests, 0);
    ready('a');
    ready('b');
    await flush();
    expect(streams.keys.toSet(), {11001, 11002});
    expect(gateway.permissionRequests, 1);
    coordinator.setForeground(false);
    for (final stream in streams.values) {
      stream.emit(permission());
    }
    await flush();
    expect(gateway.shown.map((intent) => intent.serverId).toSet(), {'a', 'b'});
    expect(
      gateway.shown.every(
        (intent) => intent.kind == NotificationKind.permission,
      ),
      isTrue,
    );
    await manager.disconnect('a');
    await manager.disconnect('b');
    await flush();
    expect(keeper.updates.last.servers, 0);
    expect(streams.values.every((stream) => stream.closed), isTrue);
  });

  test(
    'loading the first page of old lanes through snapshot diff stays silent',
    () async {
      await coordinator.start();
      ready('a');
      await flush();
      coordinator.setForeground(false);
      final client = manager.clients['a']! as TestNotifyClient;
      expect(container.read(lanesControllerProvider('a')).hasSnapshot, isTrue);
      final now = DateTime.now().toUtc();
      client.sessionLists['/project'] = [
        ...client.sessionLists['/project']!,
        for (var i = 0; i < 100; i++)
          OpencodeSession.fromJson({
            'id': 'old-$i',
            'title': 'Old $i',
            'projectID': 'p',
            'directory': '/project',
            'time': {
              'created': now
                  .subtract(Duration(days: i + 2))
                  .millisecondsSinceEpoch,
              'updated': now.millisecondsSinceEpoch,
            },
          }),
      ];
      client.statuses = {
        for (var i = 1; i < 100; i += 2)
          'old-$i': const OpencodeSessionStatus(type: 'error'),
      };
      await container.read(lanesControllerProvider('a').notifier).refresh();
      await flush();
      final loadedLanes = container.read(lanesControllerProvider('a')).lanes;
      expect(loadedLanes, hasLength(50));
      expect(
        loadedLanes.keys.where((id) => id.startsWith('old-')),
        hasLength(50),
      );
      expect(gateway.shown, isEmpty);
    },
  );

  test('new lanes notify by default once per session across live replay, reconnect and catch-up', () async {
    await coordinator.start();
    ready('a');
    await flush();
    coordinator.setForeground(false);
    final stream = streams[11001]!;
    final registry = container.read(ephemeralSessionRegistryProvider('a'));
    registry.register('temporary');
    final root = OpencodeSession(
      id: 'new-lane',
      createdAt: DateTime.now().toUtc(),
      title: 'Lane mới',
      projectId: 'p',
      directory: '/project',
    );
    final missed = OpencodeSession(
      id: 'missed-lane',
      createdAt: DateTime.now().toUtc(),
      title: 'Lane mở khi mất kết nối',
      projectId: 'p',
      directory: '/project',
    );
    OpencodeEvent created(OpencodeSession session) => OpencodeEvent(
      type: 'session.created',
      directory: '/project',
      properties: {'info': session.toJson()},
    );
    for (final session in [
      root,
      root,
      const OpencodeSession(
        id: 'temporary',
        title: 'Renamed temporary session',
        projectId: 'p',
        directory: '/project',
      ),
      const OpencodeSession(
        id: 'temporary-title',
        title: 'setup-assistant-123',
        projectId: 'p',
        directory: '/project',
      ),
      const OpencodeSession(
        id: 'child',
        title: 'Child',
        parentId: 'new-lane',
        projectId: 'p',
        directory: '/project',
      ),
    ]) {
      stream.emit(created(session));
    }
    await flush();
    expect(gateway.shown.single.kind, NotificationKind.created);
    expect(gateway.shown.single.sessionId, root.id);

    final client = manager.clients['a']! as TestNotifyClient;
    client.sessionLists['/project'] = [
      ...client.sessionLists['/project']!,
      root,
      missed,
    ];
    manager.emit(
      'a',
      const ServerConnection(status: ConnectionStatus.reconnecting),
    );
    await flush();
    ready('a');
    await flush();
    expect(gateway.shown.map((intent) => intent.sessionId), [
      root.id,
      missed.id,
    ]);
    final reconnected = streams[11001]!;
    for (final session in [root, missed, root, missed]) {
      reconnected.emit(created(session));
    }
    await container.read(lanesControllerProvider('a').notifier).refresh();
    await flush();
    expect(gateway.shown.map((intent) => intent.sessionId), [
      root.id,
      missed.id,
    ]);
    expect(
      gateway.shown.every((intent) => intent.kind == NotificationKind.created),
      true,
    );
    expect(container.read(notificationBannerProvider), isNull);
  });

  testWidgets(
    'default five-step run only notifies once at idle with the final conclusion',
    (tester) async {
      await coordinator.start();
      ready('a');
      await tester.pump();
      coordinator.setForeground(false);
      final client = manager.clients['a']! as TestNotifyClient;
      final conclusion = List.filled(145, '🙂').join();
      client.history = [
        ChatMessage(
          info: MessageInfo(id: 'early', sessionId: 'lane', role: 'assistant'),
          parts: [
            ChatPart({'type': 'text', 'text': 'Đang thực hiện bước 1.'}),
          ],
        ),
        ChatMessage(
          info: MessageInfo(id: 'final', sessionId: 'lane', role: 'assistant'),
          parts: [
            ChatPart({
              'type': 'text',
              'text': 'Kết quả chi tiết.\n\n$conclusion',
            }),
          ],
        ),
      ];
      final stream = streams[11001]!;
      stream.emit(
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'lane',
            'status': {'type': 'busy'},
          },
        ),
      );
      for (var step = 0; step <= 5; step++) {
        stream.emit(
          OpencodeEvent(
            type: 'todo.updated',
            properties: {
              'sessionID': 'lane',
              'todos': [
                for (var i = 0; i < 5; i++)
                  {
                    'content': 'Bước ${i + 1}',
                    'status': i < step
                        ? 'completed'
                        : i == step
                        ? 'in_progress'
                        : 'pending',
                  },
              ],
            },
          ),
        );
        await tester.pump(const Duration(seconds: 31));
      }
      expect(gateway.shown, isEmpty);
      for (final type in ['session.idle', 'session.status', 'session.idle']) {
        stream.emit(
          OpencodeEvent(
            type: type,
            properties: {
              'sessionID': 'lane',
              'status': {'type': 'idle'},
            },
          ),
        );
      }
      await tester.pump();
      expect(gateway.shown.single.kind, NotificationKind.idle);
      expect(gateway.shown.single.title, startsWith('✅'));
      expect(gateway.shown.single.body, List.filled(140, '🙂').join());
      expect(gateway.removedProgress, isEmpty);
      container.dispose();
    },
  );

  testWidgets(
    'enabled progress updates one ID at most every 30s and is removed before one idle notification',
    (tester) async {
      await coordinator.start();
      await container
          .read(settingsControllerProvider.notifier)
          .setKind(NotificationKind.progress, true);
      ready('a');
      await tester.pump();
      coordinator.setForeground(false);
      final stream = streams[11001]!;
      stream.emit(
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'lane',
            'status': {'type': 'busy'},
          },
        ),
      );
      void todo(String first, String second) => stream.emit(
        OpencodeEvent(
          type: 'todo.updated',
          properties: {
            'sessionID': 'lane',
            'todos': [
              {'content': 'Viết model', 'status': first},
              {'content': 'Viết test', 'status': second},
            ],
          },
        ),
      );
      todo('in_progress', 'pending');
      await tester.pump(const Duration(seconds: 29));
      expect(gateway.shown, isEmpty);
      todo('completed', 'in_progress');
      await tester.pump(const Duration(seconds: 1));
      expect(gateway.shown.single.kind, NotificationKind.progress);
      expect(gateway.shown.single.title, contains('Bước 2/2: Viết test'));
      expect(gateway.shown.single.body, '✓ Xong: Viết model');
      expect(gateway.shown.single.silent, true);
      final identifier = gateway.shown.single.id;
      todo('completed', 'pending');
      todo('completed', 'in_progress');
      await tester.pump(const Duration(seconds: 29));
      expect(gateway.shown, hasLength(1));
      await tester.pump(const Duration(seconds: 1));
      expect(gateway.shown, hasLength(2));
      expect(gateway.shown.last.id, identifier);
      // Completion arrives within a pending batch, then both idle variants arrive.
      todo('completed', 'pending');
      todo('completed', 'in_progress');
      todo('completed', 'completed');
      await tester.pump();
      expect(gateway.shown, hasLength(2));
      expect(gateway.removedProgress, [identifier]);
      expect(gateway.active, isEmpty);
      stream.emit(
        const OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': 'lane'},
        ),
      );
      stream.emit(
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'lane',
            'status': {'type': 'idle'},
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 31));
      expect(gateway.shown, hasLength(3));
      final done = gateway.shown.last;
      expect(done.kind, NotificationKind.idle);
      expect(done.title, startsWith('✅'));
      expect(done.id, isNot(identifier));
      expect(gateway.active.keys, [done.id]);
      expect(
        gateway.shown
            .where((intent) => intent.kind == NotificationKind.progress)
            .map((intent) => intent.id)
            .toSet(),
        {identifier},
      );
      expect(done.silent, false);
      expect(
        gateway.shown.where((intent) => intent.kind == NotificationKind.idle),
        hasLength(1),
      );
      container.dispose();
    },
  );

  testWidgets(
    'unfinished progress is removed at idle even if completion notifications are off',
    (tester) async {
      await coordinator.start();
      final settings = container.read(settingsControllerProvider.notifier);
      await settings.setKind(NotificationKind.progress, true);
      await settings.setKind(NotificationKind.idle, false);
      ready('a');
      await tester.pump();
      coordinator.setForeground(false);
      final stream = streams[11001]!;
      stream.emit(
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'lane',
            'status': {'type': 'busy'},
          },
        ),
      );
      stream.emit(
        const OpencodeEvent(
          type: 'todo.updated',
          properties: {
            'sessionID': 'lane',
            'todos': [
              {'content': 'Kiểm tra', 'status': 'in_progress'},
            ],
          },
        ),
      );
      await tester.pump(const Duration(seconds: 30));
      final progress = gateway.shown.single;
      expect(gateway.active.keys, [progress.id]);
      stream.emit(
        const OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': 'lane'},
        ),
      );
      await tester.pump();
      expect(gateway.active, isEmpty);
      expect(gateway.removedProgress, [progress.id]);
      await tester.pump(const Duration(seconds: 31));
      expect(gateway.shown, hasLength(1));
      container.dispose();
    },
  );

  testWidgets(
    'queued progress respects open lane and settings at delivery; temporary/child sessions excluded',
    (tester) async {
      await coordinator.start();
      await container
          .read(settingsControllerProvider.notifier)
          .setKind(NotificationKind.progress, true);
      ready('a');
      await tester.pump();
      final stream = streams[11001]!;
      OpencodeEvent todo(String id) => OpencodeEvent(
        type: 'todo.updated',
        properties: {
          'sessionID': id,
          'todos': [
            {'content': 'Kiểm tra', 'status': 'in_progress'},
          ],
        },
      );
      stream.emit(todo('lane'));
      container.read(routerProvider).go('/servers/a/lanes/lane');
      await tester.pump(const Duration(seconds: 30));
      expect(container.read(notificationBannerProvider), isNull);
      coordinator.setForeground(false);
      stream.emit(
        OpencodeEvent(
          type: 'todo.updated',
          properties: {
            'sessionID': 'lane',
            'todos': [
              {'content': 'Bước mới', 'status': 'in_progress'},
            ],
          },
        ),
      );
      await container
          .read(settingsControllerProvider.notifier)
          .setKind(NotificationKind.progress, false, serverId: 'a');
      await tester.pump(const Duration(seconds: 30));
      expect(gateway.shown, isEmpty);
      await container
          .read(settingsControllerProvider.notifier)
          .setKind(NotificationKind.progress, true, serverId: 'a');
      container.read(ephemeralSessionRegistryProvider('a')).register('tmp');
      for (final id in ['tmp', 'child']) {
        stream.emit(
          OpencodeEvent(
            type: 'session.created',
            properties: {
              'info': {
                'id': id,
                'title': id,
                if (id == 'child') 'parentID': 'lane',
              },
            },
          ),
        );
        stream.emit(todo(id));
      }
      await tester.pump(const Duration(seconds: 31));
      expect(gateway.shown, isEmpty);
      container.dispose();
    },
  );

  test('foreground uses banner, suppresses open lane, background idle fetches assistant history', () async {
    await coordinator.start();
    ready('a');
    await flush();
    final stream = streams[11001]!;
    stream.emit(permission());
    await flush();
    expect(
      container.read(notificationBannerProvider)?.body,
      contains('Chạy lệnh'),
    );
    expect(gateway.shown, isEmpty);
    container.read(notificationBannerProvider.notifier).dismiss();
    container.read(routerProvider).go('/servers/a/lanes/lane');
    stream.emit(permission());
    await flush();
    expect(container.read(notificationBannerProvider), isNull);
    coordinator.setForeground(false);
    stream.emit(permission());
    await flush();
    expect(
      gateway.shown,
      isEmpty,
    ); // The earlier banner already reported this request.
    stream.emit(
      const OpencodeEvent(
        type: 'session.status',
        properties: {
          'sessionID': 'lane',
          'status': {'type': 'busy'},
        },
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'session.idle',
        properties: {'sessionID': 'lane'},
      ),
    );
    await flush();
    expect(gateway.shown.single.kind, NotificationKind.idle);
    expect(gateway.shown.single.body, 'Đã làm xong');
  });

  test('cold launch opens payload route, pending action connects then sends on ready', () async {
    gateway.launch = const NotificationPayload(
      serverId: 'b',
      sessionId: 'lane',
    );
    final pending = PendingNotificationAction(
      target: gateway.launch!,
      kind: NotificationKind.permission,
      requestId: 'p',
      directory: '/project',
      value: 'always',
    );
    await PendingActionQueue(store).enqueue(pending);
    await coordinator.start();
    expect(manager.connectCalls, contains('b'));
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/servers/b/lanes/lane',
    );
    expect((manager.clients['b']! as TestNotifyClient).replies, isEmpty);
    ready('b');
    await flush();
    expect((manager.clients['b']! as TestNotifyClient).replies, [
      'p:always:/project',
    ]);
    expect(await PendingActionQueue(store).read(), isEmpty);
    expect(gateway.cancelled.single.requestId, 'p');
  });

  test('background handoff notifies once, opens its successor and retains permission/idle notifications', () async {
    await coordinator.start();
    ready('a');
    await flush();
    coordinator.setForeground(false);
    final stream = streams[11001]!;
    stream.emit(
      const OpencodeEvent(
        type: 'session.updated',
        directory: '/project',
        properties: {
          'info': {
            'id': 'next',
            'title': 'Lane (tiếp 1)',
            'projectID': 'p',
            'directory': '/project',
          },
        },
      ),
    );
    await flush();
    expect(gateway.shown, isEmpty);
    const link = LaneLink(
      serverId: 'a',
      oldId: 'lane',
      newId: 'next',
      oldTitle: 'Lane',
      newTitle: 'Lane (tiếp 1)',
      directory: '/project',
      messageId: 'handoff',
      summary: 'summary',
      reason: 'budget',
    );
    final lanes = container.read(lanesControllerProvider('a').notifier);
    lanes.handoffCompleted(link);
    lanes.handoffCompleted(link);
    await flush();
    final handoff = gateway.shown.single;
    expect(handoff.kind, NotificationKind.handoff);
    expect(handoff.title, '🔁 Lane: đã tóm tắt và tiếp tục ở lane mới');
    expect(handoff.sessionId, 'next');
    coordinator.openLane(handoff.target);
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/servers/a/lanes/next',
    );

    stream.emit(
      const OpencodeEvent(
        type: 'permission.asked',
        directory: '/project',
        properties: {
          'sessionID': 'next',
          'id': 'per_next',
          'permission': 'bash',
          'patterns': ['dart analyze'],
        },
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'permission.replied',
        properties: {'sessionID': 'next', 'requestID': 'per_next'},
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'session.status',
        properties: {
          'sessionID': 'next',
          'status': {'type': 'busy'},
        },
      ),
    );
    stream.emit(
      const OpencodeEvent(
        type: 'session.idle',
        properties: {'sessionID': 'next'},
      ),
    );
    await flush();
    expect(gateway.shown.map((intent) => intent.kind), [
      NotificationKind.handoff,
      NotificationKind.permission,
      NotificationKind.idle,
    ]);
    expect(gateway.shown.every((intent) => intent.sessionId == 'next'), true);
  });

  for (final createdBeforeResponse in [false, true]) {
    test(
      'complete handoff has exactly handoff + successor idle; SSE before POST = $createdBeforeResponse',
      () async {
        final client = HandoffNotifyClient(
          createdBeforeResponse: createdBeforeResponse,
        );
        manager.clients['a'] = client;
        await coordinator.start();
        ready('a');
        await flush();
        coordinator.setForeground(false);
        final stream = streams[11001]!;
        client.emit = stream.emit;
        final link = await container
            .read(handoffControllerProvider('a').notifier)
            .transfer(
              'lane',
              model: const ChatModel(providerId: 'paid', modelId: 'configured'),
              manual: true,
            );
        expect(link?.newId, 'next');
        expect(client.deleted, ['tmp']);
        expect(client.noReplyMarkers, ['lane']);
        final registry = container.read(ephemeralSessionRegistryProvider('a'));
        expect(registry.sessionIds, {'tmp'});
        expect(registry.handoffTargetIds, {'next'});
        expect(
          container.read(visibleLanesProvider('a')).lanes.keys,
          contains('next'),
        );
        stream.emit(
          const OpencodeEvent(
            type: 'session.status',
            properties: {
              'sessionID': 'next',
              'status': {'type': 'busy'},
            },
          ),
        );
        stream.emit(
          const OpencodeEvent(
            type: 'session.idle',
            properties: {'sessionID': 'next'},
          ),
        );
        stream.emit(
          const OpencodeEvent(
            type: 'session.status',
            properties: {
              'sessionID': 'next',
              'status': {'type': 'idle'},
            },
          ),
        );
        // Delayed events after DELETE lack the original temporary title.
        stream.emit(
          const OpencodeEvent(
            type: 'session.created',
            properties: {
              'info': {
                'id': 'tmp',
                'title': 'Renamed summary',
                'directory': '/project',
              },
            },
          ),
        );
        stream.emit(
          const OpencodeEvent(
            type: 'session.error',
            properties: {'sessionID': 'tmp', 'error': 'late error'},
          ),
        );
        if (createdBeforeResponse) {
          await Future<void>.delayed(const Duration(milliseconds: 2100));
        }
        await flush();
        expect(gateway.shown.map((intent) => intent.kind), [
          NotificationKind.handoff,
          NotificationKind.idle,
        ]);
        expect(
          gateway.shown.every((intent) => intent.sessionId == 'next'),
          true,
        );
        expect(
          container.read(visibleLanesProvider('a')).lanes,
          isNot(contains('tmp')),
        );
      },
    );
  }

  test(
    'onboarding API key and assistant temporary sessions never notify',
    () async {
      final client = HandoffNotifyClient(createdBeforeResponse: true);
      manager.clients['a'] = client;
      await coordinator.start();
      ready('a');
      await flush();
      coordinator.setForeground(false);
      client.emit = streams[11001]!.emit;
      for (final prefix in [
        'api-key-test',
        'setup-assistant',
        'custom-provider-test',
        'another-temporary-prompt',
      ]) {
        await const TemporaryPromptRunner(
          pollInterval: Duration(milliseconds: 1),
        ).run(
          client: client,
          registry: container.read(ephemeralSessionRegistryProvider('a')),
          model: const ChatModel(providerId: 'paid', modelId: 'configured'),
          prompt: 'ok',
          titlePrefix: prefix,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      await flush();
      expect(gateway.shown, isEmpty);
      expect(client.deleted, hasLength(4));
    },
  );

  testWidgets(
    'unclaimed created event waits at most 2 seconds; unrelated lanes notify immediately',
    (tester) async {
      await coordinator.start();
      ready('a');
      await tester.pump();
      coordinator.setForeground(false);
      final stream = streams[11001]!;
      final registry = container.read(ephemeralSessionRegistryProvider('a'));
      registry.beginHandoffTarget('Lane (tiếp 1)');
      stream.emit(
        OpencodeEvent(
          type: 'session.created',
          properties: {
            'info': {
              'id': 'ordinary-same-title',
              'time': {'created': DateTime.now().millisecondsSinceEpoch},
              'title': 'Lane (tiếp 1)',
              'directory': '/project',
            },
          },
        ),
      );
      stream.emit(
        OpencodeEvent(
          type: 'session.created',
          properties: {
            'info': {
              'id': 'ordinary',
              'time': {'created': DateTime.now().millisecondsSinceEpoch},
              'title': 'Another lane',
              'directory': '/project',
            },
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 1999));
      expect(gateway.shown.map((i) => i.sessionId), ['ordinary']);
      await tester.pump(const Duration(milliseconds: 1));
      expect(gateway.shown.map((i) => i.sessionId), [
        'ordinary',
        'ordinary-same-title',
      ]);
      registry.endHandoffTarget('Lane (tiếp 1)');
      container.dispose();
    },
  );

  test(
    'question replay after reconnect and snapshot catch-up cannot notify again',
    () async {
      await coordinator.start();
      ready('a');
      await flush();
      coordinator.setForeground(false);
      const question = OpencodeEvent(
        type: 'question.asked',
        properties: {
          'sessionID': 'lane',
          'id': 'question-1',
          'questions': [
            {'question': 'Bạn muốn tiếp tục không?'},
          ],
        },
      );
      streams[11001]!.emit(question);
      await flush();
      expect(gateway.shown.single.kind, NotificationKind.question);
      streams[11001]!.emit(
        const OpencodeEvent(
          type: 'question.replied',
          properties: {'sessionID': 'lane', 'requestID': 'question-1'},
        ),
      );
      final client = manager.clients['a']! as TestNotifyClient;
      client.questions = [PendingRequest.fromJson(question.properties)];
      manager.emit(
        'a',
        const ServerConnection(status: ConnectionStatus.reconnecting),
      );
      await flush();
      ready('a');
      await flush();
      streams[11001]!.emit(question);
      await container.read(lanesControllerProvider('a').notifier).refresh();
      await flush();
      expect(gateway.shown, hasLength(1));
      coordinator.setForeground(true);
      streams[11001]!.emit(question);
      await flush();
      expect(container.read(notificationBannerProvider), isNull);
    },
  );

  testWidgets(
    'a stalled history request falls back after 5s and cannot duplicate completion',
    (tester) async {
      await coordinator.start();
      ready('a');
      await tester.pump();
      coordinator.setForeground(false);
      final pending = Completer<List<ChatMessage>>();
      (manager.clients['a']! as TestNotifyClient).pendingHistory = pending;
      final stream = streams[11001]!;
      stream.emit(
        const OpencodeEvent(
          type: 'session.status',
          properties: {
            'sessionID': 'lane',
            'status': {'type': 'busy'},
          },
        ),
      );
      stream.emit(
        const OpencodeEvent(
          type: 'session.idle',
          properties: {'sessionID': 'lane'},
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(gateway.shown.single.body, 'Agent đã hoàn tất.');
      pending.complete([]);
      await tester.pump();
      expect(gateway.shown, hasLength(1));
      container.dispose();
    },
  );

  test('background isolate port dispatches through the existing connection without navigation', () async {
    await coordinator.start();
    ready('a');
    await flush();
    coordinator.setForeground(false);
    final action = PendingNotificationAction(
      target: const NotificationPayload(serverId: 'a', sessionId: 'lane'),
      kind: NotificationKind.permission,
      requestId: 'p',
      directory: '/project',
      value: 'once',
    );
    IsolateNameServer.lookupPortByName(notificationActionPortName)!
        .send(action.encode());
    await flush();
    expect((manager.clients['a']! as TestNotifyClient).replies, [
      'p:once:/project',
    ]);
    expect(gateway.cancelled.single.requestId, 'p');
    expect(
      container.read(routerProvider).routeInformationProvider.value.uri.path,
      '/',
    );
  });

  test('keeper follows setting and all-server ready count; enabling requests permission', () async {
    await coordinator.start();
    ready('a');
    await flush();
    expect(keeper.updates.last.enabled, isFalse);
    await container
        .read(settingsControllerProvider.notifier)
        .setKeepBackground(true);
    await flush();
    expect(keeper.updates.last, (enabled: true, servers: 1, request: true));
    ready('b');
    await flush();
    expect(keeper.updates.last.servers, 2);
    await container
        .read(settingsControllerProvider.notifier)
        .setKeepBackground(false);
    await flush();
    expect(keeper.updates.last.enabled, isFalse);
  });
}
