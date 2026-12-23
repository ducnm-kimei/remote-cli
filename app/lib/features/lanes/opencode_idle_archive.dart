import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/opencode/ephemeral_session_provider.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_event.dart';
import '../../core/opencode/semver.dart';
import '../../core/outbox/outbox_controller.dart';
import '../../router.dart';
import '../../ui/shell/session_selection.dart';
import '../handoff/handoff_controller.dart';
import 'lane_state.dart';
import 'lanes_controller.dart';
import 'session_preferences.dart';
import 'stale_lane_monitor.dart';
import 'session_tree_guard.dart';

final opencodeIdleArchiveTimerProvider = Provider<StaleLaneTimerFactory>(
  (ref) =>
      (interval, callback) => Timer.periodic(interval, (_) => callback()),
);

Set<SessionKey> idleArchiveOpenSessions(Uri? uri, SessionKey? selected) {
  final path = uri?.pathSegments ?? const <String>[];
  return {
    ?selected,
    if (path.length == 4 &&
        ((path[0] == 'chat' && path[1] == 'session') ||
            (path[0] == 'servers' && path[2] == 'lanes')))
      (serverId: path[0] == 'chat' ? path[2] : path[1], sessionId: path[3]),
  };
}

/// Bind presence and local protections without coupling the sweep to a route.
OpencodeIdleArchiver createOpencodeIdleArchiver(
  Ref ref,
  String serverId, {
  required LaneState Function() lanes,
  required bool Function() enabled,
  required void Function(OpencodeEvent) onUpdated,
}) {
  final now = ref.read(staleLaneClockProvider);
  GoRouteInformationProvider? route;
  Set<SessionKey> opened = {};
  late final OpencodeIdleArchiver monitor;

  void observeViews() {
    if (!ref.mounted) return;
    // Headless provider tests need no navigator. In the app the router is already
    // built; attach lazily as well for controllers initialized before navigation.
    if (route == null && ref.read(routerProvider.exists)) {
      route = ref.read(routerProvider).routeInformationProvider;
      route!.addListener(observeViews);
    }
    final next = idleArchiveOpenSessions(
      route?.value.uri,
      ref.read(selectedSessionProvider),
    ).where((key) => key.serverId == serverId).toSet();
    final changed = opened.length != next.length || !opened.containsAll(next);
    final viewed = changed ? {...opened, ...next} : next;
    final at = now();
    for (final key in viewed) {
      if (backendForSession(key.sessionId) != AgentBackendId.opencode) continue;
      // Persist each sweep while viewing, and on leaving, so a long read still
      // gets a quiet window after closing or an app restart.
      monitor.noteInteraction(key.sessionId, at);
      unawaited(
        ref
            .read(sessionPreferencesProvider.notifier)
            .recordInteraction(key, at)
            .catchError((Object _) {}),
      );
    }
    opened = next;
  }

  monitor = OpencodeIdleArchiver(
    client: () => ref.mounted ? ref.read(laneClientProvider(serverId)) : null,
    lanes: lanes,
    preferences: () => ref.read(sessionPreferencesProvider).asData?.value,
    serverId: serverId,
    enabled: () => ref.mounted && enabled(),
    beforeCheck: observeViews,
    canClose: (lane) async {
      final client = ref.read(laneClientProvider(serverId));
      return client != null &&
          await ref
              .read(sessionTreeGuardProvider(serverId))
              .allows(client, lane, local: lanes());
    },
    protected: (id) {
      if (opened.contains((serverId: serverId, sessionId: id))) return true;
      final outbox = ref.read(outboxControllerProvider(serverId));
      return !outbox.loaded ||
          outbox.storageError != null ||
          outbox.items.any((item) => item.sessionId == id) ||
          ref.read(handoffControllerProvider(serverId))[id]?.transferring ==
              true ||
          ref
              .read(ephemeralSessionRegistryProvider(serverId))
              .isEphemeral(id, title: lanes().lanes[id]?.title);
    },
    onArchived: (session) async {
      await ref
          .read(sessionPreferencesProvider.notifier)
          .setFlags(
            (serverId: serverId, sessionId: session.id),
            autoArchived: true,
            clearAutoRestore: true,
            autoArchiveMark: session.updatedAt,
          );
      if (!ref.mounted) return;
      onUpdated(
        OpencodeEvent(
          type: 'session.updated',
          directory: session.directory,
          properties: {
            'info': {...session.toJson(), 'archivedBy': 'auto'},
          },
        ),
      );
    },
    onRestored: (session) => onUpdated(
      OpencodeEvent(
        type: 'session.updated',
        directory: session.directory,
        properties: {
          'info': {
            ...session.toJson(),
            'archivedBy': null,
            'time': {...jsonObject(session.toJson()['time']), 'archived': 0},
          },
        },
      ),
    ),
    now: now,
    timerFactory: ref.read(opencodeIdleArchiveTimerProvider),
  );
  final selection = ref.container.listen(selectedSessionProvider, (_, _) {
    observeViews();
  });
  ref.onDispose(() {
    monitor.stop();
    selection.close();
    route?.removeListener(observeViews);
  });
  observeViews();
  return monitor;
}

/// Native metadata only: no transcript, todo, abort or delete requests.
class OpencodeIdleArchiver {
  OpencodeIdleArchiver({
    required this.client,
    required this.lanes,
    required this.preferences,
    required this.serverId,
    required this.enabled,
    required this.protected,
    required this.onArchived,
    required this.onRestored,
    required this.now,
    required this.timerFactory,
    this.beforeCheck,
    this.canClose,
  });

  static const quietPeriod = Duration(minutes: 5);
  static const interval = Duration(minutes: 1);
  static const batchSize = 4;
  static const maxTreeSize = 64;
  final OpencodeClient? Function() client;
  final LaneState Function() lanes;
  final SessionPreferences? Function() preferences;
  final String serverId;
  final bool Function() enabled;
  final bool Function(String) protected;
  final Future<void> Function(OpencodeSession) onArchived;
  final void Function(OpencodeSession) onRestored;
  final DateTime Function() now;
  final StaleLaneTimerFactory timerFactory;
  final void Function()? beforeCheck;
  final Future<bool> Function(Lane)? canClose;
  final _interactions = <String, DateTime>{};
  final _attempted = <String, int>{};
  final _archiveSupport = <OpencodeClient, bool>{};
  Timer? _timer;
  bool _checking = false;
  int _generation = 0;
  int _sequence = 0;

  void noteInteraction(String id, DateTime at) {
    if (_interactions[id] == null || at.isAfter(_interactions[id]!)) {
      _interactions[id] = at;
    }
  }

  void start() {
    final shared = client();
    final native = shared is MultiAgentClient ? shared.opencode : shared;
    if (native == null || native is BridgeSessionClient) return;
    _timer ??= timerFactory(interval, () => unawaited(check()));
    unawaited(check());
  }

  void stop() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _archiveSupport.clear();
  }

  bool _ready(int generation, OpencodeClient shared) {
    if (generation != _generation ||
        !identical(client(), shared) ||
        !enabled()) {
      return false;
    }
    final state = lanes();
    return state.hasSnapshot &&
        !state.isLoading &&
        !state.reconnecting &&
        state.error == null &&
        preferences() != null;
  }

  SessionFlags _flags(String id) =>
      preferences()!.flags((serverId: serverId, sessionId: id));

  bool _oldEnough(String id, Iterable<DateTime?> activity) {
    final flags = _flags(id);
    final times = [
      ...activity,
      flags.lastInteractedAt,
      flags.completionHoldAt,
      _interactions[id],
    ].whereType<DateTime>();
    if (times.isEmpty) return false;
    final latest = times.reduce((a, b) => a.isAfter(b) ? a : b);
    return latest.millisecondsSinceEpoch > 0 &&
        now().difference(latest) >= quietPeriod;
  }

  bool _localEligible(Lane lane, {Lane? beforeArchive}) =>
      lane.backend == AgentBackendId.opencode &&
      !_flags(lane.id).pinned &&
      (beforeArchive != null || !isSessionArchived(lane, _flags(lane.id))) &&
      lane.status != LaneStatus.busy &&
      !lane.isRunning &&
      !lane.isWaiting &&
      !protected(lane.id) &&
      _oldEnough(lane.id, [
        beforeArchive?.updatedAt ?? lane.updatedAt,
        lane.lastActivityAt,
      ]);

  Future<void> check() async {
    if (_checking || !enabled()) return;
    beforeCheck?.call();
    final shared = client();
    final native = shared is MultiAgentClient ? shared.opencode : shared;
    final generation = _generation;
    if (shared == null ||
        native == null ||
        native is BridgeSessionClient ||
        !_ready(generation, shared)) {
      return;
    }
    _checking = true;
    try {
      final candidates = lanes().lanes.values.where(_localEligible).toList()
        ..sort((a, b) {
          final order = (_attempted[a.id] ?? -1).compareTo(
            _attempted[b.id] ?? -1,
          );
          return order != 0 ? order : a.id.compareTo(b.id);
        });
      _attempted.removeWhere((id, _) => !lanes().lanes.containsKey(id));
      for (final lane in candidates.take(batchSize)) {
        if (!_ready(generation, shared)) return;
        _attempted[lane.id] = _sequence++;
        try {
          final supported = _archiveSupport[native] ??= await native
              .supportsSessionArchive();
          if (!supported) return;
          final tree = await _readTree(
            native,
            lane,
            () => _ready(generation, shared),
          );
          for (final child
              in tree
                  .skip(1)
                  .toList()
                  .reversed
                  .where((row) => row.archivedAt == null)
                  .take(batchSize)) {
            await _archive(
              native,
              shared,
              Lane(
                id: child.id,
                title: child.title,
                directory: child.directory,
                projectId: child.projectId,
                updatedAt: child.updatedAt!,
              ),
              generation,
            );
          }
          await _archive(native, shared, lane, generation);
        } catch (_) {
          // Missing metadata/state/children means keep the session and retry on
          // a later sweep. A failed candidate never monopolizes the batch.
        }
      }
    } finally {
      _checking = false;
    }
  }

  Future<bool> _safe(
    OpencodeClient native,
    OpencodeClient shared,
    Lane lane,
    int generation, {
    Lane? beforeArchive,
  }) async {
    if (!_ready(generation, shared)) return false;
    if (canClose != null && !await canClose!(lane)) return false;
    final tree = await _readTree(
      native,
      lane,
      () => _ready(generation, shared),
    );
    if (!_ready(generation, shared)) return false;
    if (beforeArchive == null && tree.first.archivedAt != null) return false;
    final ids = tree.map((row) => row.id).toSet();
    if (tree.skip(1).any((row) => row.archivedAt == null)) return false;
    if (!_treeEligible(tree, lane, beforeArchive: beforeArchive)) return false;
    if (shared is MultiAgentClient && shared.bridge.processSignals) {
      for (final row in tree) {
        if ((await shared.bridge.session(row.id)).liveKind == 'headless') {
          return false;
        }
      }
    }
    final directories = native.protocol == OpencodeProtocol.v2
        ? {''}
        : tree.map((row) => row.directory).toSet();
    for (final directory in directories) {
      if (!_ready(generation, shared)) return false;
      final query = native.protocol == OpencodeProtocol.v1
          ? {'directory': directory}
          : const <String, String>{};
      final permissions = _rows(
        await native.request(
          'GET',
          native.protocol == OpencodeProtocol.v1
              ? '/permission'
              : '/permission/request',
          query: query,
        ),
        native.protocol,
      );
      if (!_ready(generation, shared)) return false;
      final questions = _rows(
        await native.request(
          'GET',
          native.protocol == OpencodeProtocol.v1 ? '/question' : '/form',
          query: query,
        ),
        native.protocol,
      );
      if (!_ready(generation, shared)) return false;
      for (final request in [...permissions, ...questions]) {
        final owner = jsonString(request['sessionID']);
        if (owner == null || ids.contains(owner)) return false;
      }
      final response = await native.request(
        'GET',
        native.protocol == OpencodeProtocol.v1
            ? '/session/status'
            : '/session/active',
        query: query,
      );
      final statuses = _object(
        native.protocol == OpencodeProtocol.v1
            ? response
            : _object(response)['data'],
      );
      for (final id in ids) {
        if (statuses.containsKey(id) &&
            _object(statuses[id])['type'] != 'idle') {
          return false;
        }
      }
      // Both native APIs omit idle sessions from a successfully read map.
    }
    if (!_ready(generation, shared)) return false;
    return _treeEligible(tree, lane, beforeArchive: beforeArchive);
  }

  bool _treeEligible(
    List<OpencodeSession> tree,
    Lane lane, {
    Lane? beforeArchive,
  }) {
    final ids = tree.map((row) => row.id).toSet();
    final local = lanes();
    // A known child disappearing from an incomplete server response is unsafe.
    for (final child in local.sessionParents.keys) {
      var id = child;
      final seen = <String>{};
      while (seen.add(id) && local.sessionParents[id] != null) {
        id = local.sessionParents[id]!;
        if (id == lane.id && !ids.contains(child)) return false;
      }
    }
    for (final row in tree) {
      if (_flags(row.id).pinned ||
          protected(row.id) ||
          !_oldEnough(row.id, [
            beforeArchive != null && row.id == lane.id
                ? beforeArchive.updatedAt
                : row.updatedAt,
            if (row.id != lane.id) row.archivedAt,
          ])) {
        return false;
      }
    }
    final latest = lanes().lanes[lane.id] ?? lane;
    return _localEligible(latest, beforeArchive: beforeArchive) &&
        ![
          ...lanes().permissions.values,
          ...lanes().questions.values,
        ].any(ids.contains);
  }

  Future<void> _archive(
    OpencodeClient native,
    OpencodeClient shared,
    Lane lane,
    int generation,
  ) async {
    if (!await _safe(native, shared, lane, generation)) return;
    // Repeat all remote and local checks immediately before PATCH, including
    // newly spawned descendants, restored/viewed timestamps and queued prompts.
    if (!await _safe(native, shared, lane, generation)) return;
    final beforeArchive = lanes().lanes[lane.id] ?? lane;
    OpencodeSession archived;
    try {
      archived = await native.updateSession(
        lane.id,
        directory: lane.directory,
        archivedAt: now(),
      );
    } catch (error) {
      if (error is OpencodeHttpException &&
          error.method == 'PATCH' &&
          const {404, 405, 501}.contains(error.statusCode)) {
        _archiveSupport[native] = false;
        return;
      }
      // V2 PATCH returns 204 and its client then GETs the session. That GET can
      // fail after archive succeeded; an uncertain PATCH also needs compensation.
      await _restore(native, shared, lane, generation);
      return;
    }
    var safe = false;
    try {
      safe = await _safe(
        native,
        shared,
        lane,
        generation,
        beforeArchive: beforeArchive,
      );
    } catch (_) {
      // Native archive has no compare-and-set. Compensate on uncertain reads.
    }
    if (!safe) {
      await _restore(native, shared, lane, generation);
    } else if (_ready(generation, shared) &&
        lanes().lanes.containsKey(lane.id)) {
      await onArchived(archived);
    }
  }

  Future<void> _restore(
    OpencodeClient native,
    OpencodeClient shared,
    Lane lane,
    int generation,
  ) async {
    final restored = await native.updateSession(
      lane.id,
      directory: lane.directory,
      restore: true,
    );
    if (_ready(generation, shared)) onRestored(restored);
  }

  Future<List<OpencodeSession>> _readTree(
    OpencodeClient native,
    Lane lane,
    bool Function() current,
  ) async {
    final protocol = native.protocol;
    final rootResponse = await native.request(
      'GET',
      '/session/${Uri.encodeComponent(lane.id)}',
      query: protocol == OpencodeProtocol.v1
          ? {'directory': lane.directory}
          : const {},
    );
    final root = OpencodeSession.fromJson(
      protocol == OpencodeProtocol.v1
          ? _object(rootResponse)
          : _object(_object(rootResponse)['data']),
    );
    if (root.id != lane.id) {
      throw const FormatException('Invalid root session');
    }
    final tree = [root];
    final seen = {root.id};
    for (var index = 0; index < tree.length; index++) {
      final parent = tree[index];
      final cursors = <String>{};
      String? cursor;
      do {
        if (!current()) throw StateError('Connection changed');
        final response = await native.request(
          'GET',
          protocol == OpencodeProtocol.v1
              ? '/session/${Uri.encodeComponent(parent.id)}/children'
              : '/session',
          query: protocol == OpencodeProtocol.v1
              ? {'directory': parent.directory}
              : {'parentID': parent.id, 'limit': '64', 'cursor': ?cursor},
        );
        for (final json in _rows(response, protocol)) {
          final child = OpencodeSession.fromJson(json);
          if (child.id.isEmpty ||
              child.parentId != parent.id ||
              !seen.add(child.id) ||
              tree.length >= maxTreeSize) {
            throw const FormatException('Incomplete session tree');
          }
          tree.add(child);
        }
        final pagination = protocol == OpencodeProtocol.v1
            ? null
            : _object(response)['cursor'];
        cursor = pagination == null
            ? null
            : _object(pagination)['next'] as String?;
        if (cursor != null &&
            (!cursors.add(cursor) || cursors.length >= maxTreeSize)) {
          throw const FormatException('Invalid session cursor');
        }
      } while (cursor != null);
    }
    if (tree.any(
      (row) =>
          row.directory.isEmpty ||
          row.updatedAt == null ||
          row.updatedAt!.millisecondsSinceEpoch <= 0,
    )) {
      throw const FormatException('Missing session metadata');
    }
    return tree;
  }
}

Map<String, dynamic> _object(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Invalid metadata object');
  }
  return value;
}

List<Map<String, dynamic>> _rows(Object? response, OpencodeProtocol protocol) {
  final data = protocol == OpencodeProtocol.v1
      ? response
      : _object(response)['data'];
  if (data is! List) throw const FormatException('Invalid metadata list');
  return data.map(_object).toList();
}
