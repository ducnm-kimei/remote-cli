import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/notify/notification_deduplicator.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/stale_lane_monitor.dart';
import 'package:remote_cli/features/settings/settings_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class ManualTimer implements Timer {
  ManualTimer(this.callback);

  final void Function() callback;
  bool active = true;
  int ticks = 0;

  void fire() {
    if (!active) return;
    ticks++;
    callback();
  }

  @override
  void cancel() => active = false;

  @override
  bool get isActive => active;

  @override
  int get tick => ticks;
}

Future<void> flushAsync() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test(
    'connected stale lane aborts once and emits one stop transition',
    () async {
      final started = DateTime.utc(2026, 12, 5);
      var now = started;
      ManualTimer? timer;
      final client = FakeChatClient()
        ..projectList = [OpencodeProject(id: 'p', worktree: '/repo')]
        ..sessionLists = {
          '/repo': [
            OpencodeSession(
              id: 'ses_chat',
              projectId: 'p',
              directory: '/repo',
              updatedAt: started,
            ),
          ],
        }
        ..statuses = {'ses_chat': const OpencodeSessionStatus(type: 'busy')}
        ..history = [
          textMessage(
            'message',
            'working',
            created: started.millisecondsSinceEpoch,
          ),
        ];
      final manager = FakeConnectionManager()..clients['server'] = client;
      final streams = <FakeSseClient>[];
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          connectionManagerProvider.overrideWith(() => manager),
          sseClientFactoryProvider.overrideWithValue((uri) {
            final stream = FakeSseClient(uri);
            streams.add(stream);
            return stream;
          }),
          staleLaneClockProvider.overrideWithValue(() => now),
          staleLaneTimerFactoryProvider.overrideWithValue(
            (_, callback) => timer = ManualTimer(callback),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(settingsControllerProvider.future);
      final controller = container.read(
        lanesControllerProvider('server').notifier,
      );
      final transitions = <String>[];
      final notifications = <NotificationIntent>[];
      final deduplicator = NotificationDeduplicator();
      final subscription = controller.transitions.listen((transition) {
        transitions.add(transition.event.type);
        final intent = const NotificationPolicy().evaluate(
          event: transition.event,
          before: transition.before,
          after: transition.after,
          context: NotificationContext(
            serverId: 'server',
            foreground: false,
            now: now,
          ),
        );
        if (intent != null && deduplicator.accept(intent, transition)) {
          notifications.add(intent);
        }
      });
      addTearDown(subscription.cancel);
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await flushAsync();

      final chat = container.listen(chatControllerProvider(chatKey), (_, _) {});
      addTearDown(chat.close);
      await flushAsync();

      expect(streams, hasLength(1));
      expect(timer, isNotNull);
      expect(
        container
            .read(lanesControllerProvider('server'))
            .lanes['ses_chat']!
            .lastActivityAt,
        started,
      );
      now = started.add(const Duration(minutes: 59));
      timer!.fire();
      await flushAsync();
      expect(client.aborts, 0);
      expect(chat.read().progressEntries, isEmpty);
      expect(notifications, isEmpty);

      // A stop arriving during a chat refresh must survive its buffered replay.
      final history = Completer<List<ChatMessage>>();
      client.historyGate = history;
      final refreshing = container
          .read(chatControllerProvider(chatKey).notifier)
          .refresh();
      now = started.add(const Duration(minutes: 61));
      timer!.fire();
      await flushAsync();
      history.complete(client.history);
      await refreshing;
      timer!.fire();
      await flushAsync();

      final lane = container
          .read(lanesControllerProvider('server'))
          .lanes['ses_chat']!;
      expect(client.aborts, 1);
      expect(
        transitions.where((event) => event == 'session.stale'),
        hasLength(1),
      );
      expect(lane.staleNotices, hasLength(1));
      expect(chat.read().progressEntries, hasLength(1));
      expect(chat.read().progressEntries.single.at, now);
      expect(
        notifications.where((intent) => intent.kind == NotificationKind.stale),
        hasLength(1),
      );
      expect(
        lane.staleNotices.single.text,
        '⏹ Đã tự dừng vì không phản hồi 60 phút.',
      );
      container.invalidate(chatControllerProvider(chatKey));
      await flushAsync();
      expect(chat.read().progressEntries, hasLength(1));
    },
  );
}
