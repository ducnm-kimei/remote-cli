import '../../features/lanes/lane_state.dart';
import '../agents/project_label.dart';
import '../connection/connection_manager.dart';
import '../opencode/todo.dart';

enum LiveConnectionState { ok, reconnecting, offline }

enum LiveLanePhase { waiting, errored, running, doneRecently }

enum LiveActivityMode { auto, always, off }

const int maxLiveStatusLanes = 3;
const int maxLiveTitleLength = 40;
const int maxLiveDetailLength = 60;
const Duration recentDoneWindow = Duration(minutes: 2);

bool laneCountsAsLiveRunning(Lane lane) =>
    lane.countsAsRunning || lane.backgroundWork.subagents > 0;

String _truncate(String value, int maxLength) {
  final cleaned = value.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (cleaned.length <= maxLength) return cleaned;
  return '${cleaned.substring(0, maxLength - 1)}…';
}

String buildLaneDeepLink(String serverId, String sessionId) =>
    'remotecli://server/${Uri.encodeComponent(serverId)}/session/${Uri.encodeComponent(sessionId)}';

class LiveLaneItem {
  const LiveLaneItem({
    required this.serverId,
    required this.sessionId,
    required this.title,
    required this.project,
    required this.cli,
    required this.phase,
    required this.deepLink,
    this.startedAt,
    this.detail,
  });

  final String serverId;
  final String sessionId;
  final String title;
  final String project;
  final String cli;
  final LiveLanePhase phase;
  final DateTime? startedAt;
  final String? detail;
  final String deepLink;

  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'sessionId': sessionId,
    'title': title,
    'project': project,
    'cli': cli,
    'phase': phase.name,
    'deepLink': deepLink,
    if (startedAt != null)
      'startedAtEpochSeconds': startedAt!.millisecondsSinceEpoch / 1000.0,
    if (detail != null && detail!.isNotEmpty) 'detail': detail,
  };

  @override
  bool operator ==(Object other) =>
      other is LiveLaneItem &&
      other.serverId == serverId &&
      other.sessionId == sessionId &&
      other.title == title &&
      other.project == project &&
      other.cli == cli &&
      other.phase == phase &&
      other.startedAt == startedAt &&
      other.detail == detail &&
      other.deepLink == deepLink;

  @override
  int get hashCode => Object.hash(
    serverId,
    sessionId,
    title,
    project,
    cli,
    phase,
    startedAt,
    detail,
    deepLink,
  );
}

class LiveStatusSummary {
  const LiveStatusSummary({
    required this.running,
    required this.waiting,
    required this.errored,
    required this.doneRecently,
    required this.connectionState,
    required this.lanes,
  });

  static const empty = LiveStatusSummary(
    running: 0,
    waiting: 0,
    errored: 0,
    doneRecently: 0,
    connectionState: LiveConnectionState.offline,
    lanes: [],
  );

  final int running;
  final int waiting;
  final int errored;
  final int doneRecently;
  final LiveConnectionState connectionState;
  final List<LiveLaneItem> lanes;

  bool get hasActiveWork => running > 0 || waiting > 0;

  String get primaryDeepLink =>
      lanes.isNotEmpty ? lanes.first.deepLink : 'remotecli://';

  String get headline {
    if (connectionState == LiveConnectionState.offline) {
      return 'Mất kết nối';
    }
    if (connectionState == LiveConnectionState.reconnecting) {
      return 'Đang kết nối lại…';
    }
    final parts = <String>[
      if (running > 0) '⏳ $running đang chạy',
      if (waiting > 0) '⚠️ $waiting chờ duyệt',
      if (errored > 0) '❌ $errored lỗi',
      if (doneRecently > 0) '✅ $doneRecently hoàn thành',
    ];
    if (parts.isEmpty) return 'Hoàn thành';
    return parts.join(' · ');
  }

  /// Summarizes all non-archived lanes across every connected server.
  /// Never includes prompt text or assistant reply content.
  ///
  /// [completedRecently] maps `'$serverId:${lane.id}'` to the timestamp when
  /// that lane transitioned from active (running/waiting) to idle. Only lanes
  /// present in [completedRecently] within [recentDoneWindow] are marked as
  /// [LiveLanePhase.doneRecently].
  factory LiveStatusSummary.from({
    required Map<String, ConnectionStatus> connections,
    required Map<String, Iterable<Lane>> serverLanes,
    Map<String, DateTime> completedRecently = const {},
    DateTime? now,
    bool hideTitlesOnLockScreen = false,
  }) {
    final clock = now ?? DateTime.now();

    final hasReconnecting = connections.values.any(
      (s) =>
          s == ConnectionStatus.connecting ||
          s == ConnectionStatus.reconnecting,
    );
    final hasReady = connections.values.any((s) => s == ConnectionStatus.ready);
    final connectionState = hasReconnecting
        ? LiveConnectionState.reconnecting
        : hasReady
        ? LiveConnectionState.ok
        : LiveConnectionState.offline;

    var running = 0;
    var waiting = 0;
    var errored = 0;
    var doneRecently = 0;

    final ranked = <({LiveLaneItem item, int priority, DateTime sortTime})>[];

    for (final entry in serverLanes.entries) {
      final serverId = entry.key;
      final status = connections[serverId];
      if (status != null &&
          status != ConnectionStatus.ready &&
          status != ConnectionStatus.reconnecting &&
          status != ConnectionStatus.connecting) {
        continue;
      }
      for (final lane in entry.value) {
        if (lane.archivedAt != null) continue;

        final LiveLanePhase? phase;
        final int priority;
        final laneKey = '$serverId:${lane.id}';
        final completedAt = completedRecently[laneKey];
        if (lane.isWaiting) {
          phase = LiveLanePhase.waiting;
          priority = 0;
          waiting++;
        } else if (lane.status == LaneStatus.error ||
            (lane.lastError != null && lane.lastError!.trim().isNotEmpty)) {
          phase = LiveLanePhase.errored;
          priority = 1;
          errored++;
        } else if (laneCountsAsLiveRunning(lane)) {
          phase = LiveLanePhase.running;
          priority = 2;
          running++;
        } else if (completedAt != null &&
            clock.difference(completedAt) <= recentDoneWindow &&
            !completedAt.isAfter(clock.add(const Duration(minutes: 1)))) {
          phase = LiveLanePhase.doneRecently;
          priority = 3;
          doneRecently++;
        } else {
          phase = null;
          priority = 99;
        }

        if (phase == null) continue;

        final project = _truncate(
          sessionProjectLabel(
            lane.projectRoot?.trim().isNotEmpty == true
                ? lane.projectRoot!
                : lane.directory,
          ),
          maxLiveTitleLength,
        );
        final rawTitle = lane.title.trim().isEmpty ? project : lane.title;
        final title = hideTitlesOnLockScreen
            ? project
            : _truncate(rawTitle, maxLiveTitleLength);

        // Only safe status metadata (phase activity, active todo, or background
        // work counts), never message content.
        final detailParts = <String>[];
        if (lane.activity != null && lane.activity!.trim().isNotEmpty) {
          detailParts.add(lane.activity!.trim());
        } else {
          final activeTodo = lane.todos
              .where((t) => t.status == TodoStatus.inProgress)
              .firstOrNull;
          if (activeTodo != null && activeTodo.content.trim().isNotEmpty) {
            detailParts.add(activeTodo.content.trim());
          }
        }
        if (lane.backgroundWork.count > 0) {
          final bgLabel = lane.backgroundWork.summaryLabel;
          if (bgLabel.isNotEmpty) {
            detailParts.add(bgLabel);
          }
        }
        final detail = detailParts.isEmpty
            ? null
            : _truncate(detailParts.join(' · '), maxLiveDetailLength);

        final item = LiveLaneItem(
          serverId: serverId,
          sessionId: lane.id,
          title: title,
          project: project,
          cli: lane.backend.label,
          phase: phase,
          detail: detail,
          deepLink: buildLaneDeepLink(serverId, lane.id),
        );
        ranked.add((item: item, priority: priority, sortTime: lane.updatedAt));
      }
    }

    ranked.sort((a, b) {
      final p = a.priority.compareTo(b.priority);
      if (p != 0) return p;
      return b.sortTime.compareTo(a.sortTime);
    });

    return LiveStatusSummary(
      running: running,
      waiting: waiting,
      errored: errored,
      doneRecently: doneRecently,
      connectionState: connectionState,
      lanes: [
        for (final entry in ranked.take(maxLiveStatusLanes)) entry.item,
      ],
    );
  }

  Map<String, dynamic> toChannelPayload({
    required DateTime staleAt,
    required bool alert,
    String? headlineOverride,
    int? dismissAfterSeconds,
  }) => {
    'running': running,
    'waiting': waiting,
    'errored': errored,
    'doneRecently': doneRecently,
    'connectionState': connectionState.name,
    'headline': headlineOverride ?? headline,
    'primaryDeepLink': primaryDeepLink,
    'lanes': [for (final lane in lanes) lane.toJson()],
    'staleDateEpochSeconds': staleAt.millisecondsSinceEpoch / 1000.0,
    'alert': alert,
    'dismissAfterSeconds': ?dismissAfterSeconds,
  };

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! LiveStatusSummary) return false;
    if (other.running != running ||
        other.waiting != waiting ||
        other.errored != errored ||
        other.doneRecently != doneRecently ||
        other.connectionState != connectionState ||
        other.lanes.length != lanes.length) {
      return false;
    }
    for (var i = 0; i < lanes.length; i++) {
      if (other.lanes[i] != lanes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    running,
    waiting,
    errored,
    doneRecently,
    connectionState,
    Object.hashAll(lanes),
  );
}
