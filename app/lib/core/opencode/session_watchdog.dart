import '../agents/agent_backend_id.dart';
import 'models.dart';

/// Session IDs are unique within a backend on this watchdog's server.
class WatchdogSessionKey {
  const WatchdogSessionKey(this.backend, this.sessionId);

  final AgentBackendId backend;
  final String sessionId;

  @override
  bool operator ==(Object other) =>
      other is WatchdogSessionKey &&
      backend == other.backend &&
      sessionId == other.sessionId;

  @override
  int get hashCode => Object.hash(backend, sessionId);
}

/// Keeps the owner's metadata, including its own directory, without a fallback.
class WatchdogTarget {
  const WatchdogTarget({required this.serverId, required this.session});

  final String serverId;
  final OpencodeSession session;

  AgentBackendId get backend => session.backend;
  String get sessionId => session.id;
  String get directory => session.directory;
  WatchdogSessionKey get key => WatchdogSessionKey(backend, sessionId);
}

enum WatchdogAttentionKind { permission, question, noProgress }

class WatchdogAttention {
  const WatchdogAttention({
    required this.id,
    required this.kind,
    required this.since,
  });

  /// Unique for the lifetime of one watchdog, including across reset().
  final String id;
  final WatchdogAttentionKind kind;
  final DateTime since;
}

class WatchdogPendingRequest {
  const WatchdogPendingRequest({
    required this.owner,
    required this.request,
    required this.attention,
  });

  final WatchdogTarget owner;
  final PendingRequest request;
  final WatchdogAttention attention;
  WatchdogAttentionKind get kind => attention.kind;
}

/// Only currently running tools. Results/content stay with the caller.
class WatchdogTool {
  const WatchdogTool({required this.id, required this.name, this.startedAt});

  /// Stable call/part ID, never a render index or a polling timestamp.
  final String id;
  final String name;
  final DateTime? startedAt;
}

enum WatchdogReasonKind {
  permission,
  question,
  toolRunning,
  silentChild,
  insufficientData,
}

enum WatchdogDataGap {
  metadata,
  directory,
  status,
  activityDetails,
  parentCycle,
}

class WatchdogReason {
  const WatchdogReason({
    required this.kind,
    required this.session,
    this.owner,
    this.pendingRequest,
    this.tool,
    this.elapsed,
    this.dataGap,
  });

  final WatchdogReasonKind kind;
  final WatchdogSessionKey session;
  final WatchdogTarget? owner;
  final WatchdogPendingRequest? pendingRequest;
  final WatchdogTool? tool;
  final Duration? elapsed;
  final WatchdogDataGap? dataGap;
}

class WatchdogSnooze {
  const WatchdogSnooze({required this.attention, required this.until});

  /// The exact no-progress episode the user deferred.
  final WatchdogAttention attention;
  final DateTime until;
}

class SessionWatchdogReport {
  SessionWatchdogReport._({
    required this.serverId,
    required this.root,
    required Iterable<WatchdogTarget> sessions,
    required Iterable<WatchdogPendingRequest> pendingRequests,
    required Iterable<WatchdogReason> reasons,
    required Iterable<WatchdogTarget> stopTargets,
    required this.isRunning,
    required this.lastProgressAt,
    required this.quietFor,
    required this.isStalled,
    required this.inactivityAttention,
    required this.snooze,
  }) : sessions = List.unmodifiable(sessions),
       pendingRequests = List.unmodifiable(pendingRequests),
       reasons = List.unmodifiable(reasons),
       stopTargets = List.unmodifiable(stopTargets);

  final String serverId;
  final WatchdogSessionKey root;
  final List<WatchdogTarget> sessions;
  final List<WatchdogPendingRequest> pendingRequests;
  final List<WatchdogReason> reasons;

  /// A plan only. Running sessions without a known directory are withheld.
  final List<WatchdogTarget> stopTargets;
  final bool isRunning;

  /// Includes the local observation baseline of newly seen running work.
  final DateTime? lastProgressAt;
  final Duration quietFor;

  /// Remains true during snooze; inactivityAttention is suppressed instead.
  final bool isStalled;
  final WatchdogAttention? inactivityAttention;
  final WatchdogSnooze? snooze;

  /// Caller deduplicates notifications by ID; reading does not acknowledge them.
  List<WatchdogAttention> get attentions => [
    for (final request in pendingRequests) request.attention,
    ?inactivityAttention,
  ];
}

/// Pure, synchronous bookkeeping for one server. No timers, I/O or actions.
class SessionWatchdog {
  SessionWatchdog({
    required this.serverId,
    this.inactivityThreshold = const Duration(minutes: 10),
  }) {
    if (inactivityThreshold <= Duration.zero) {
      throw ArgumentError.value(inactivityThreshold, 'inactivityThreshold');
    }
  }

  final String serverId;
  final Duration inactivityThreshold;
  final _nodes = <WatchdogSessionKey, _SessionNode>{};
  final _children = <WatchdogSessionKey, Set<WatchdogSessionKey>>{};
  final _deleted = <WatchdogSessionKey>{};
  final _trees = <WatchdogSessionKey, _TreeEpisode>{};
  DateTime? _lastNow;
  int _activitySerial = 0;
  int _attentionSerial = 0;

  /// Metadata/status/progress/tool maps are patches. Missing sessions are not
  /// deleted. A non-null permissions/questions list replaces that backend's
  /// complete pending list for that kind; null leaves it untouched.
  ///
  /// progressRevisions is a monotonic counter per session, advanced by the caller
  /// only for real changes after reconciliation. Reuse counters on replay and
  /// reconnect. Zero can seed a historical baseline without claiming progress.
  void update({
    required String serverId,
    required AgentBackendId backend,
    required DateTime now,
    Iterable<OpencodeSession> sessions = const [],
    Map<String, OpencodeSessionStatus> statuses = const {},
    Map<String, int> progressRevisions = const {},
    Map<String, List<WatchdogTool>> runningTools = const {},
    Iterable<PendingRequest>? permissions,
    Iterable<PendingRequest>? questions,
    Iterable<String> deletedSessionIds = const [],
  }) {
    if (serverId != this.serverId) {
      throw ArgumentError.value(serverId, 'serverId', 'Wrong watchdog server');
    }
    final metadata = sessions.toList();
    if (metadata.any((session) => session.backend != backend)) {
      throw ArgumentError('Session metadata must match the update backend');
    }
    final time = _time(now);
    for (final id in deletedSessionIds) {
      if (id.isNotEmpty) _delete(WatchdogSessionKey(backend, id));
    }
    for (final session in metadata) {
      final node = _node(backend, session.id);
      if (node == null) continue;
      final previousParent = node.parent;
      node.session = session;
      if (previousParent != node.parent) {
        _unlink(previousParent, node.key);
        final parent = node.parent;
        if (parent != null) (_children[parent] ??= {}).add(node.key);
      }
    }
    for (final entry in statuses.entries) {
      final node = _node(backend, entry.key);
      if (node == null) continue;
      final old = node.status;
      node.status = entry.value;
      // Message text and repeated busy/retry snapshots are not progress.
      if (old?.type != entry.value.type &&
          (old != null || entry.value.isBusy)) {
        _progress(node, time);
      }
      if (!entry.value.isBusy) node.tools.clear();
    }
    for (final entry in runningTools.entries) {
      final node = _node(backend, entry.key);
      if (node == null || (node.status != null && !node.status!.isBusy)) {
        continue;
      }
      final next = {
        for (final tool in entry.value)
          if (tool.id.isNotEmpty)
            tool.id: _RunningTool(
              tool,
              node.tools[tool.id]?.observedAt ?? time,
            ),
      };
      if (next.length != node.tools.length ||
          next.keys.any((id) => !node.tools.containsKey(id))) {
        _progress(node, time);
      }
      node.tools = next;
    }
    for (final entry in progressRevisions.entries) {
      final node = _node(backend, entry.key);
      if (node == null || entry.value < 0) continue;
      final previous = node.progressRevision;
      if (previous != null && entry.value <= previous) continue;
      node.progressRevision = entry.value;
      if (previous != null || entry.value > 0) _progress(node, time);
    }
    if (permissions != null) {
      _replaceRequests(
        backend,
        WatchdogAttentionKind.permission,
        permissions,
        time,
      );
    }
    if (questions != null) {
      _replaceRequests(
        backend,
        WatchdogAttentionKind.question,
        questions,
        time,
      );
    }
  }

  SessionWatchdogReport evaluate({
    required AgentBackendId backend,
    required String sessionId,
    required DateTime now,
  }) {
    final time = _time(now);
    final root = WatchdogSessionKey(backend, sessionId);
    final sessions = <WatchdogTarget>[];
    final pending = <WatchdogPendingRequest>[];
    final reasons = <WatchdogReason>[];
    final stopTargets = <WatchdogTarget>[];
    final visited = <WatchdogSessionKey>{};
    final queue = <WatchdogSessionKey>[root];
    DateTime? latest;
    var activitySerial = 0;
    var running = false;
    var cycle = false;

    // Each known edge/node is visited once, even with missing parents or cycles.
    for (var index = 0; index < queue.length; index++) {
      final key = queue[index];
      if (_deleted.contains(key)) continue;
      if (!visited.add(key)) {
        cycle = true;
        continue;
      }
      queue.addAll(_children[key] ?? const <WatchdogSessionKey>{});
      final node = _nodes[key];
      final metadata = node?.session;
      final owner = metadata == null
          ? null
          : WatchdogTarget(serverId: serverId, session: metadata);
      if (owner == null) {
        reasons.add(_gap(key, WatchdogDataGap.metadata));
      } else {
        sessions.add(owner);
        if (owner.directory.isEmpty) {
          reasons.add(_gap(key, WatchdogDataGap.directory, owner));
        }
      }
      if (node == null) continue;
      final at = node.activityAt;
      if (at != null && (latest == null || at.isAfter(latest))) latest = at;
      if (node.activitySerial > activitySerial) {
        activitySerial = node.activitySerial;
      }
      if (node.status == null && node.tools.isEmpty) {
        reasons.add(_gap(key, WatchdogDataGap.status, owner));
      }
      if (owner != null && owner.directory.isNotEmpty) {
        for (final request in node.requests.values) {
          final item = WatchdogPendingRequest(
            owner: owner,
            request: request.request,
            attention: request.attention,
          );
          pending.add(item);
          reasons.add(
            WatchdogReason(
              kind: item.kind == WatchdogAttentionKind.permission
                  ? WatchdogReasonKind.permission
                  : WatchdogReasonKind.question,
              session: key,
              owner: owner,
              pendingRequest: item,
              elapsed: _elapsed(time, item.attention.since),
            ),
          );
        }
      }
      if (!node.isRunning) continue;
      running = true;
      if (owner != null && owner.directory.isNotEmpty) stopTargets.add(owner);
      for (final tool in node.tools.values) {
        reasons.add(
          WatchdogReason(
            kind: WatchdogReasonKind.toolRunning,
            session: key,
            owner: owner,
            tool: tool.tool,
            elapsed: _elapsed(time, tool.tool.startedAt ?? tool.observedAt),
          ),
        );
      }
      if (node.tools.isEmpty && node.requests.isEmpty) {
        final quiet = _elapsed(time, at);
        reasons.add(
          key != root && quiet >= inactivityThreshold
              ? WatchdogReason(
                  kind: WatchdogReasonKind.silentChild,
                  session: key,
                  owner: owner,
                  elapsed: quiet,
                )
              : _gap(key, WatchdogDataGap.activityDetails, owner),
        );
      }
    }
    if (cycle) reasons.add(_gap(root, WatchdogDataGap.parentCycle));
    final quiet = _elapsed(time, latest);
    final stalled = running && latest != null && quiet >= inactivityThreshold;
    _TreeEpisode? episode;
    if (running) {
      episode = _trees.putIfAbsent(root, _TreeEpisode.new);
      if (episode.activitySerial != activitySerial) {
        episode.activitySerial = activitySerial;
        episode.attention = null;
        episode.snooze = null;
      }
      if (!stalled) {
        episode.attention = null;
      } else if (episode.snooze == null ||
          !time.isBefore(episode.snooze!.until)) {
        episode.attention ??= _attention(
          WatchdogAttentionKind.noProgress,
          time,
        );
      }
    } else {
      _trees.remove(root);
    }
    return SessionWatchdogReport._(
      serverId: serverId,
      root: root,
      sessions: sessions,
      pendingRequests: pending,
      reasons: reasons,
      stopTargets: stopTargets,
      isRunning: running,
      lastProgressAt: latest,
      quietFor: quiet,
      isStalled: stalled,
      inactivityAttention: episode?.attention,
      snooze: episode?.snooze,
    );
  }

  /// Defers this exact, still-current inactivity episode by one threshold.
  /// False rejects stale actions, including progress since the UI rendered.
  bool snooze({
    required AgentBackendId backend,
    required String sessionId,
    required String attentionId,
    required DateTime now,
  }) {
    final report = evaluate(backend: backend, sessionId: sessionId, now: now);
    final attention = report.inactivityAttention;
    if (attention == null || attention.id != attentionId) return false;
    final episode = _trees[report.root]!;
    episode.snooze = WatchdogSnooze(
      attention: attention,
      until: _lastNow!.add(inactivityThreshold),
    );
    episode.attention = null;
    return true;
  }

  /// Also forgets deletion tombstones. IDs remain unique within this instance.
  void reset() {
    _nodes.clear();
    _children.clear();
    _deleted.clear();
    _trees.clear();
    _lastNow = null;
  }

  DateTime _time(DateTime now) {
    // Local elapsed time never becomes negative or runs backwards. Remote
    // transcript timestamps are deliberately not used as progress timestamps.
    final utc = now.toUtc();
    if (_lastNow == null || utc.isAfter(_lastNow!)) _lastNow = utc;
    return _lastNow!;
  }

  _SessionNode? _node(AgentBackendId backend, String id) {
    final key = WatchdogSessionKey(backend, id);
    if (id.isEmpty || _deleted.contains(key)) return null;
    return _nodes.putIfAbsent(key, () => _SessionNode(key));
  }

  void _progress(_SessionNode node, DateTime time) {
    node.activityAt = time;
    node.activitySerial = ++_activitySerial;
  }

  WatchdogAttention _attention(WatchdogAttentionKind kind, DateTime time) =>
      WatchdogAttention(
        id: '$serverId/watchdog/${++_attentionSerial}',
        kind: kind,
        since: time,
      );

  void _unlink(WatchdogSessionKey? parent, WatchdogSessionKey key) {
    final children = _children[parent];
    children?.remove(key);
    if (children != null && children.isEmpty) _children.remove(parent);
  }

  void _delete(WatchdogSessionKey key) {
    final node = _nodes.remove(key);
    _unlink(node?.parent, key);
    _children.remove(key);
    _trees.remove(key);
    _deleted.add(key);
  }

  void _replaceRequests(
    AgentBackendId backend,
    WatchdogAttentionKind kind,
    Iterable<PendingRequest> requests,
    DateTime time,
  ) {
    final incoming = <WatchdogSessionKey, Map<String, PendingRequest>>{};
    for (final request in requests) {
      if (request.id.isEmpty) continue;
      final node = _node(backend, request.sessionId);
      if (node == null) continue;
      (incoming[node.key] ??= {})[request.id] = request;
    }
    for (final node in _nodes.values) {
      if (node.key.backend != backend) continue;
      final next = incoming[node.key] ?? const <String, PendingRequest>{};
      final removed = node.requests.keys
          .where((key) => key.$1 == kind && !next.containsKey(key.$2))
          .toList();
      var changed = removed.isNotEmpty;
      for (final key in removed) {
        node.requests.remove(key);
      }
      for (final request in next.values) {
        final key = (kind, request.id);
        final old = node.requests[key];
        if (old == null) changed = true;
        node.requests[key] = _PendingRequest(
          request,
          old?.attention ?? _attention(kind, time),
        );
      }
      if (changed) _progress(node, time);
    }
  }
}

Duration _elapsed(DateTime now, DateTime? since) =>
    since == null || now.isBefore(since)
    ? Duration.zero
    : now.difference(since);

WatchdogReason _gap(
  WatchdogSessionKey key,
  WatchdogDataGap gap, [
  WatchdogTarget? owner,
]) => WatchdogReason(
  kind: WatchdogReasonKind.insufficientData,
  session: key,
  owner: owner,
  dataGap: gap,
);

class _SessionNode {
  _SessionNode(this.key);

  final WatchdogSessionKey key;
  OpencodeSession? session;
  OpencodeSessionStatus? status;
  int? progressRevision;
  DateTime? activityAt;
  int activitySerial = 0;
  Map<String, _RunningTool> tools = {};
  final requests = <(WatchdogAttentionKind, String), _PendingRequest>{};

  WatchdogSessionKey? get parent {
    final id = session?.parentId;
    return id == null || id.isEmpty
        ? null
        : WatchdogSessionKey(key.backend, id);
  }

  bool get isRunning => status?.isBusy ?? tools.isNotEmpty;
}

class _RunningTool {
  const _RunningTool(this.tool, this.observedAt);
  final WatchdogTool tool;
  final DateTime observedAt;
}

class _PendingRequest {
  const _PendingRequest(this.request, this.attention);
  final PendingRequest request;
  final WatchdogAttention attention;
}

class _TreeEpisode {
  int activitySerial = -1;
  WatchdogAttention? attention;
  WatchdogSnooze? snooze;
}
