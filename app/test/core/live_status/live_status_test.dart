import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/models.dart' show BackgroundWork;
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/live_status/live_status_channel.dart';
import 'package:remote_cli/core/live_status/live_status_controller.dart';
import 'package:remote_cli/core/live_status/live_status_summary.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';

class _FakeLiveActivityChannel implements LiveActivityChannel {
  String? existingId;
  bool supported = true;
  bool updateReturnsTrue = true;
  int _seq = 0;

  final startedPayloads = <Map<String, dynamic>>[];
  final updatedPayloads = <(String, Map<String, dynamic>)>[];
  final endedPayloads = <(String, Map<String, dynamic>)>[];

  @override
  Future<String?> current() async => supported ? existingId : null;

  @override
  Future<String?> start(Map<String, dynamic> payload) async {
    if (!supported) return null;
    startedPayloads.add(payload);
    final id = 'act-${++_seq}';
    existingId = id;
    return id;
  }

  @override
  Future<bool> update(String activityId, Map<String, dynamic> payload) async {
    if (!supported) return false;
    updatedPayloads.add((activityId, payload));
    if (!updateReturnsTrue) {
      existingId = null;
      return false;
    }
    return true;
  }

  @override
  Future<void> end(String activityId, Map<String, dynamic> payload) async {
    endedPayloads.add((activityId, payload));
    existingId = null;
  }
}

Lane _lane({
  required String id,
  required String title,
  required DateTime updatedAt,
  String directory = '/home/user/my-app',
  LaneStatus status = LaneStatus.idle,
  int pendingPermission = 0,
  String? lastError,
  DateTime? busySince,
  DateTime? lastReplyAt,
  AgentBackendId backend = AgentBackendId.claude,
  String? activity,
  BackgroundWork backgroundWork = BackgroundWork.none,
}) => Lane(
  id: id,
  title: title,
  directory: directory,
  projectId: 'p1',
  updatedAt: updatedAt,
  status: status,
  pendingPermission: pendingPermission,
  lastError: lastError,
  busySince: busySince,
  lastAssistantResponse: lastReplyAt == null
      ? null
      : AssistantResponse(at: lastReplyAt, id: 'm1'),
  backend: backend,
  activity: activity,
  backgroundWork: backgroundWork,
);

void main() {
  group('LiveStatusSummary', () {
    test('merges lanes across 2 servers, ranks waiting > errored > running > doneRecently, caps at 3', () {
      final now = DateTime(2026, 12, 18, 12, 0, 0);
      final summary = LiveStatusSummary.from(
        now: now,
        completedRecently: {
          'srv-a:s-done': now.subtract(const Duration(minutes: 1)),
        },
        connections: const {
          'srv-a': ConnectionStatus.ready,
          'srv-b': ConnectionStatus.ready,
        },
        serverLanes: {
          'srv-a': [
            _lane(
              id: 's-done',
              title: 'Finished task',
              updatedAt: now.subtract(const Duration(minutes: 2)),
              lastReplyAt: now.subtract(const Duration(minutes: 2)),
            ),
            _lane(
              id: 's-run',
              title: 'Running task',
              updatedAt: now.subtract(const Duration(seconds: 30)),
              status: LaneStatus.busy,
              busySince: now.subtract(const Duration(minutes: 3)),
              activity: 'Running unit tests',
            ),
          ],
          'srv-b': [
            _lane(
              id: 's-err',
              title: 'Errored task',
              updatedAt: now.subtract(const Duration(seconds: 20)),
              status: LaneStatus.error,
              lastError: 'Build failed',
            ),
            _lane(
              id: 's-wait',
              title: 'A very long session title that definitely exceeds forty characters limit',
              updatedAt: now.subtract(const Duration(seconds: 10)),
              pendingPermission: 1,
            ),
          ],
        },
      );

      expect(summary.running, 1);
      expect(summary.waiting, 1);
      expect(summary.errored, 1);
      expect(summary.doneRecently, 1);
      expect(summary.connectionState, LiveConnectionState.ok);
      expect(summary.lanes.length, 3);
      expect(summary.lanes.map((l) => l.sessionId).toList(), [
        's-wait',
        's-err',
        's-run',
      ]);
      expect(summary.lanes.first.title.length, lessThanOrEqualTo(40));
      expect(summary.lanes.first.title.endsWith('…'), isTrue);
      expect(
        summary.lanes.first.deepLink,
        'remotecli://server/srv-b/session/s-wait',
      );
    });

    test('hides titles on lock screen and reports reconnecting state', () {
      final now = DateTime(2026, 12, 18, 12, 0, 0);
      final summary = LiveStatusSummary.from(
        now: now,
        hideTitlesOnLockScreen: true,
        connections: const {
          'srv-a': ConnectionStatus.ready,
          'srv-b': ConnectionStatus.reconnecting,
        },
        serverLanes: {
          'srv-a': [
            _lane(
              id: 's1',
              title: 'Secret feature name',
              directory: '/workspace/billing-api',
              updatedAt: now,
              status: LaneStatus.busy,
            ),
          ],
        },
      );

      expect(summary.connectionState, LiveConnectionState.reconnecting);
      expect(summary.headline, 'Đang kết nối lại…');
      expect(summary.lanes.first.title, 'billing-api');
    });

    test('subagents count as running, shells do not block completion, and stale idle lanes are ignored', () {
      final now = DateTime(2026, 12, 18, 12, 0, 0);
      final summary = LiveStatusSummary.from(
        now: now,
        completedRecently: {
          'srv-a:s-shell-done': now.subtract(const Duration(seconds: 30)),
        },
        connections: const {'srv-a': ConnectionStatus.ready},
        serverLanes: {
          'srv-a': [
            _lane(
              id: 's-subagent',
              title: 'Has background subagent',
              updatedAt: now.subtract(const Duration(seconds: 10)),
              backgroundWork: const BackgroundWork(count: 2, subagents: 2),
            ),
            _lane(
              id: 's-shell-done',
              title: 'Finished with shell running',
              updatedAt: now.subtract(const Duration(seconds: 30)),
              backgroundWork: const BackgroundWork(count: 1, shells: 1),
            ),
            _lane(
              id: 's-idle-old',
              title: 'Old idle lane',
              updatedAt: now.subtract(const Duration(seconds: 5)),
              lastReplyAt: now.subtract(const Duration(seconds: 5)),
            ),
          ],
        },
      );

      expect(summary.running, 1);
      expect(summary.doneRecently, 1);
      expect(summary.lanes.map((l) => l.sessionId).toList(), [
        's-subagent',
        's-shell-done',
      ]);
      expect(summary.lanes.first.detail, '2 subagent');
      expect(summary.lanes.last.detail, '1 shell');
      expect(summary.lanes.first.startedAt, isNull);
    });
  });

  group('LiveStatusController throttling and lifecycle', () {
    test('throttles 10 rapid updates into 1, sends waiting immediately with alert, ignores time-only no-ops', () async {
      final channel = _FakeLiveActivityChannel();
      var currentTime = DateTime(2026, 12, 18, 12, 0, 0);
      final controller = LiveStatusController(
        channel: channel,
        clock: () => currentTime,
        minUpdateInterval: const Duration(seconds: 5),
        idleEndDelay: const Duration(minutes: 5),
      );
      addTearDown(controller.dispose);

      LiveStatusSummary runningSummary(int count, {String detail = 'Step'}) =>
          LiveStatusSummary(
            running: count,
            waiting: 0,
            errored: 0,
            doneRecently: 0,
            connectionState: LiveConnectionState.ok,
            lanes: [
              LiveLaneItem(
                serverId: 's1',
                sessionId: 'l1',
                title: 'Task',
                project: 'app',
                cli: 'Claude',
                phase: LiveLanePhase.running,
                startedAt: DateTime(2026, 12, 18, 11, 59, 0),
                detail: detail,
                deepLink: 'remotecli://server/s1/session/l1',
              ),
            ],
          );

      // Start on background entry with active work.
      await controller.onSummaryChanged(runningSummary(1, detail: 'Step 0'));
      await controller.onAppLifecycleChanged(inBackground: true);
      expect(channel.startedPayloads.length, 1);
      expect(channel.updatedPayloads, isEmpty);

      // Same summary with only wall clock advancing -> ignored.
      currentTime = currentTime.add(const Duration(seconds: 10));
      await controller.onSummaryChanged(runningSummary(1, detail: 'Step 0'));
      expect(channel.updatedPayloads, isEmpty);

      // 10 rapid changes within 2 seconds -> only 1 immediate update (since >5s elapsed since start),
      // remaining 9 are throttled (not sent within the 2s window).
      for (var i = 1; i <= 10; i++) {
        currentTime = currentTime.add(const Duration(milliseconds: 200));
        await controller.onSummaryChanged(runningSummary(1, detail: 'Step $i'));
      }
      expect(channel.updatedPayloads.length, 1);
      expect(channel.updatedPayloads.first.$2['alert'], isFalse);

      // Transition into waiting -> sent immediately with alert: true, bypassing 5s throttle.
      const waitingSummary = LiveStatusSummary(
        running: 0,
        waiting: 1,
        errored: 0,
        doneRecently: 0,
        connectionState: LiveConnectionState.ok,
        lanes: [
          LiveLaneItem(
            serverId: 's1',
            sessionId: 'l1',
            title: 'Task',
            project: 'app',
            cli: 'Claude',
            phase: LiveLanePhase.waiting,
            deepLink: 'remotecli://server/s1/session/l1',
          ),
        ],
      );
      await controller.onSummaryChanged(waitingSummary);
      expect(channel.updatedPayloads.length, 2);
      expect(channel.updatedPayloads.last.$2['alert'], isTrue);
    });

    test('lifecycle: auto-starts in background, never duplicates, reuses on restart, ends after idle, silent when unsupported', () async {
      // 1. Unsupported platform stays silent.
      final unsupportedChannel = _FakeLiveActivityChannel()..supported = false;
      final unsupportedCtrl = LiveStatusController(channel: unsupportedChannel);
      addTearDown(unsupportedCtrl.dispose);
      await unsupportedCtrl.reconcileOnLaunch();
      await unsupportedCtrl.onAppLifecycleChanged(inBackground: true);
      expect(unsupportedCtrl.activeActivityId, isNull);

      // 2. Reuses existing Activity on app restart (never creates a 2nd Activity).
      final channel = _FakeLiveActivityChannel()..existingId = 'existing-1';
      final controller = LiveStatusController(
        channel: channel,
        minUpdateInterval: Duration.zero,
        idleEndDelay: const Duration(milliseconds: 50),
      );
      addTearDown(controller.dispose);

      await controller.reconcileOnLaunch();
      expect(controller.activeActivityId, 'existing-1');

      const activeSummary = LiveStatusSummary(
        running: 1,
        waiting: 0,
        errored: 0,
        doneRecently: 0,
        connectionState: LiveConnectionState.ok,
        lanes: [],
      );
      await controller.onAppLifecycleChanged(inBackground: true);
      await controller.onSummaryChanged(activeSummary);
      expect(channel.startedPayloads, isEmpty);
      expect(channel.updatedPayloads.length, 1);
      expect(channel.updatedPayloads.first.$1, 'existing-1');

      // 3. Becomes idle -> ends after idleEndDelay with "Hoàn thành" & 2 min dismissal.
      const idleSummary = LiveStatusSummary(
        running: 0,
        waiting: 0,
        errored: 0,
        doneRecently: 1,
        connectionState: LiveConnectionState.ok,
        lanes: [],
      );
      await controller.onSummaryChanged(idleSummary);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(channel.endedPayloads.length, 1);
      expect(channel.endedPayloads.first.$2['headline'], 'Hoàn thành');
      expect(channel.endedPayloads.first.$2['dismissAfterSeconds'], 120);
      expect(controller.activeActivityId, isNull);
    });
  });
}
