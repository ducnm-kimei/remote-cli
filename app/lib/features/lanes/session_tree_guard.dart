import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/connection/history_client.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/opencode_v2_client.dart';
import '../../core/opencode/onboarding_models.dart';
import '../../core/opencode/semver.dart';
import '../../core/storage/pending_reply_store.dart';
import '../../core/storage/secure_store.dart';
import '../../core/outbox/outbox_controller.dart';
import '../../router.dart';
import '../../ui/shell/session_selection.dart';
import '../handoff/handoff_repository.dart';
import '../handoff/handoff_service.dart';
import 'lane_state.dart';
import 'session_tree.dart';

export 'session_tree.dart' show laneRelationId, relationId, relationRef;
import 'lanes_controller.dart';
import 'session_preferences.dart';
import 'stale_lane_monitor.dart';

const manualSessionArchive = #manualSessionArchive;

// A ready-connection update must keep the same transport and shared SSE stream.
final guardedSessionClientProvider =
    Provider.family<OpencodeClient, ({String serverId, OpencodeClient source})>(
      (ref, key) => guardSessionTransport(
        key.source,
        (id, directory) async {
          if (!ref.mounted) throw StateError('Kết nối bảo vệ phiên đã đóng.');
          await guardAutomaticArchive(ref, key.serverId, id, directory);
          if (!ref.mounted) throw StateError('Kết nối bảo vệ phiên đã đóng.');
        },
        observeMetadata: (value) async {
          if (!ref.mounted) return;
          await ref
              .read(sessionTreeGuardProvider(key.serverId))
              .observeMetadata(value);
        },
      ),
    );

final _observedSessionTreeParentsProvider =
    NotifierProvider.family<SessionTreeParents, Map<String, String>, String>(
      SessionTreeParents.new,
    );

// Active-session counts also need openers whose children are off the current
// page. Seed that UI from a full read per bridge connection, independently of
// the branch reads used for archive checks.
final _sessionTreeParentSnapshotProvider =
    FutureProvider.family<Map<String, String>, String>((ref, serverId) async {
      final bridge = ref.watch(
        laneClientProvider(serverId).select(
          (client) => client is MultiAgentClient
              ? client.bridge
              : client is BridgeSessionClient
              ? client.bridge
              : null,
        ),
      );
      if (bridge == null) return const {};
      final snapshot = await bridge.sessionLinks();
      // Display only: a degraded ledger still lists real edges (including
      // inferred sprint edges), and hiding them would detach children.
      if (snapshot['edges'] is! List) return const {};
      return {
        for (final value in snapshot['edges'] as List)
          _relationKey(jsonObject(value)['opened']): _relationKey(
            jsonObject(value)['opener'],
          ),
      };
    }, retry: (count, error) => null);

final sessionTreeParentsProvider = Provider.family<Map<String, String>, String>(
  (ref, serverId) => Map.unmodifiable({
    ...?ref.watch(_sessionTreeParentSnapshotProvider(serverId)).asData?.value,
    ...ref.watch(_observedSessionTreeParentsProvider(serverId)),
  }),
);

String _relationKey(Object? value) {
  final reference = jsonObject(value);
  return relationId(reference['backend'] as String, reference['id'] as String);
}

class SessionTreeParents extends Notifier<Map<String, String>> {
  SessionTreeParents(this.serverId);
  final String serverId;
  @override
  Map<String, String> build() => const {};
  void publish(Map<String, dynamic> parents) => state = Map.unmodifiable(
    parents.map((key, value) => MapEntry(key, value as String)),
  );
}

final sessionTreeGuardProvider = Provider.family<SessionTreeGuard, String>((
  ref,
  serverId,
) {
  final store = ref.read(secureStoreProvider);
  return SessionTreeGuard(
    read: () => store.read('ui.session-tree.v1.$serverId'),
    write: (value) => store.write('ui.session-tree.v1.$serverId', value),
    now: ref.read(staleLaneClockProvider),
    holds: (lane) async {
      // A reply the user already chose but that has not reached the server.
      final store = ref.read(pendingReplyStoreProvider);
      for (final id in {lane.id, lane.key}) {
        if ((await store.read(serverId, id)).isNotEmpty) return true;
      }
      return false;
    },
    onParents: (parents) {
      if (ref.mounted) {
        ref
            .read(_observedSessionTreeParentsProvider(serverId).notifier)
            .publish(parents);
      }
    },
    protections: () {
      if (!ref.mounted) throw StateError('Chưa xác minh được bảo vệ phiên.');
      final container = ref.container;
      final preferences = container
          .read(sessionPreferencesProvider)
          .asData
          ?.value;
      final state = container.read(lanesControllerProvider(serverId));
      final selected = container.read(selectedSessionProvider);
      final outbox = container.read(outboxControllerProvider(serverId));
      final at = container.read(staleLaneClockProvider)();
      final uri = container.read(routerProvider.exists)
          ? container
                .read(routerProvider)
                .routeInformationProvider
                .value
                .uri
                .pathSegments
          : const <String>[];
      final routeId =
          uri.length == 4 &&
              ((uri[0] == 'chat' && uri[2] == serverId) ||
                  (uri[0] == 'servers' && uri[1] == serverId))
          ? uri[3]
          : null;
      return [
        for (final lane in state.lanes.values)
          {
            'session': relationRef(laneRelationId(lane)),
            'pinned':
                preferences?.flags((
                  serverId: serverId,
                  sessionId: lane.key,
                )).pinned ==
                true,
            'until':
                (preferences == null ||
                    !outbox.loaded ||
                    outbox.storageError != null ||
                    outbox.items.any((row) => row.sessionId == lane.id) ||
                    (selected?.serverId == serverId &&
                        selected?.sessionId == lane.id) ||
                    routeId == lane.id)
                ? at.add(const Duration(minutes: 5)).millisecondsSinceEpoch /
                      1000
                : null,
          },
      ];
    },
  );
});

/// The server forest is authoritative across CLIs. The persisted native cache
/// also protects a standalone OpenCode connection and records confirmed deletes.
class SessionTreeGuard {
  SessionTreeGuard({
    required this.read,
    required this.write,
    required this.now,
    this.protections,
    this.onParents,
    this.holds,
  });
  final Future<String?> Function() read;
  final Future<void> Function(String) write;
  final DateTime Function() now;
  final List<Map<String, dynamic>> Function()? protections;
  final void Function(Map<String, dynamic>)? onParents;

  /// Local evidence that a session still waits for its owner (pending reply).
  final Future<bool> Function(Lane lane)? holds;
  Future<void> syncProtections(OpencodeClient shared) async {
    final bridge = shared is MultiAgentClient
        ? shared.bridge
        : shared is BridgeSessionClient
        ? shared.bridge
        : null;
    if (bridge == null) return;
    await bridge.request(
      'POST',
      '/session-links/protect',
      body: {'protections': protections?.call() ?? []},
    );
  }

  Future<void> _tail = Future.value();

  Future<void> observeMetadata(Object? response) {
    final operation = _tail.then((_) async {
      final raw = await read();
      final cache = raw == null
          ? <String, dynamic>{}
          : jsonObject(jsonDecode(raw));
      final parents = {...jsonObject(cache['parents'])};
      final directories = {...jsonObject(cache['directories'])};
      final data = response is Map && response.containsKey('data')
          ? response['data']
          : response;
      for (final value in data is List ? data : [data]) {
        final row = jsonObject(value);
        final id = jsonString(row['id']);
        if (id == null) continue;
        final key = 'opencode:$id';
        final session = OpencodeSession.fromJson(row);
        directories[key] = session.directory;
        final parent = jsonObject(jsonObject(row['metadata'])['rcParent']);
        final opener = parent['backend'] is String && parent['id'] is String
            ? relationId(parent['backend'], parent['id'])
            : session.parentId == null
            ? null
            : 'opencode:${session.parentId}';
        if (opener != null) {
          if (parents[key] != null && parents[key] != opener) {
            throw StateError('Người mở phiên đã thay đổi.');
          }
          parents[key] = opener;
        }
      }
      onParents?.call(parents);
      await write(
        jsonEncode({...cache, 'parents': parents, 'directories': directories}),
      );
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  Future<bool> allows(
    OpencodeClient shared,
    Lane lane, {
    LaneState? local,
    String? takeover,
  }) {
    final operation = _tail.then((_) => _allows(shared, lane, local, takeover));
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  Future<bool> _allows(
    OpencodeClient shared,
    Lane lane,
    LaneState? local,
    String? takeover,
  ) async {
    final bridge = shared is MultiAgentClient
        ? shared.bridge
        : shared is BridgeSessionClient
        ? shared.bridge
        : null;
    final transport = shared is MultiAgentClient ? shared.opencode : shared;
    // Reads performed while holding this guard's serialization slot cannot
    // enqueue another metadata observation behind themselves.
    final native = transport is _GuardedRequests
        ? transport.delegate
        : transport;
    final root = laneRelationId(lane);
    if (local != null &&
        sessionDescendants(
          local.lanes.values,
          lane,
          parentOf: (child) => displaySessionParent(local, child),
        ).any(
          (child) =>
              (child.isRunning || child.isWaiting) &&
              laneRelationId(child) != takeover,
        )) {
      return false;
    }
    if (local != null) {
      // An unanswered question/permission card, or a stored reply that has not
      // been delivered, keeps the session and (through the tree) its ancestors.
      final branch = [
        lane,
        ...sessionDescendants(
          local.lanes.values,
          lane,
          parentOf: (child) => displaySessionParent(local, child),
        ),
      ];
      for (final row in branch) {
        if (row.isWaiting ||
            local.permissions.values.contains(row.id) ||
            local.questions.values.contains(row.id) ||
            (holds != null && await holds!(row))) {
          return false;
        }
      }
    } else if (holds != null && await holds!(lane)) {
      return false;
    }
    final raw = await read();
    final cache = raw == null
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    final parents = Map<String, dynamic>.from(jsonObject(cache['parents']));
    final directories = Map<String, dynamic>.from(
      jsonObject(cache['directories']),
    );
    final releases = Map<String, dynamic>.from(jsonObject(cache['releases']));
    final states = <Map<String, dynamic>>[];
    final closed = <String, bool>{};
    final seen = <String>{};
    final verifiedParents = <String, String>{};
    final branchNodes = {root};
    var fullSnapshot = false;
    // Continuations (compact/fork/leader rollover): previous -> newer. Children
    // recorded under an older generation belong to the newest one.
    final nextOf = <String, String>{};
    final previousOf = <String, String>{};

    List<String> generations(String key) {
      var newest = key;
      final walked = <String>{};
      while (nextOf[newest] != null && walked.add(newest)) {
        newest = nextOf[newest]!;
      }
      final members = <String>[];
      String? current = newest;
      while (current != null && !members.contains(current)) {
        members.add(current);
        current = previousOf[current];
      }
      return members.contains(key) ? members : [key];
    }

    List<String> childrenOf(String key) {
      final members = generations(key);
      return parents.keys
          .where((child) => members.contains(parents[child]))
          .toList();
    }

    void edge(String parent, String child, {bool verified = true}) {
      if (parents[child] != null && parents[child] != parent) {
        throw StateError('Người mở phiên đã thay đổi.');
      }
      var ancestor = parent;
      final visited = {child};
      while (visited.add(ancestor)) {
        if (parents[ancestor] is! String) break;
        ancestor = parents[ancestor] as String;
      }
      if (ancestor == child) throw StateError('Quan hệ phiên có chu trình.');
      parents[child] = parent;
      if (verified) verifiedParents[child] = parent;
    }

    Future<bool> loadBranch(String key) async {
      final snapshot = await bridge!.sessionLinks(root: relationRef(key));
      if (snapshot['degraded'] != false || snapshot['edges'] is! List) {
        return false;
      }
      if (snapshot.containsKey('scoped')) {
        if (snapshot['scoped'] != true || snapshot['nodes'] is! List) {
          return false;
        }
        branchNodes.addAll((snapshot['nodes'] as List).map(_relationKey));
        branchNodes.add(key);
      } else {
        fullSnapshot = true;
      }
      for (final value in snapshot['lineage'] as List? ?? const []) {
        final row = jsonObject(value);
        final previous = _relationKey(row['previous']);
        final newer = _relationKey(row['newer']);
        if (previous != newer) {
          nextOf[previous] = newer;
          previousOf[newer] = previous;
        }
      }
      for (final value in snapshot['edges'] as List) {
        final row = jsonObject(value);
        edge(_relationKey(row['opener']), _relationKey(row['opened']));
      }
      return true;
    }

    if (bridge != null && !await loadBranch(root)) return false;
    for (final entry
        in local?.sessionParents.entries ??
            const <MapEntry<String, String>>[]) {
      edge('opencode:${entry.value}', 'opencode:${entry.key}', verified: false);
    }
    for (final child in local?.lanes.values ?? const <Lane>[]) {
      final parent = child.parentSessionId;
      if (parent != null) {
        edge(
          sessionParentRelationKey(child, parent),
          laneRelationId(child),
          verified: false,
        );
      }
    }
    final protectionRows =
        protections?.call() ?? const <Map<String, dynamic>>[];

    Future<void> visit(String key) async {
      if (!seen.add(key)) return;
      if (seen.length > 256) throw StateError('Cây phiên vượt giới hạn.');
      final reference = relationRef(key);
      if (reference['backend'] != 'opencode') return;
      if (native == null || native is BridgeSessionClient) {
        throw StateError('Chưa đọc được trạng thái OpenCode.');
      }
      final id = reference['id'] as String;
      final directory = directories[key] as String? ?? lane.directory;
      Map<String, dynamic> info;
      try {
        final response = await native.request(
          'GET',
          '/session/${Uri.encodeComponent(id)}',
          query: native.protocol == OpencodeProtocol.v1
              ? {'directory': directory}
              : const {},
        );
        info = jsonObject(
          native.protocol == OpencodeProtocol.v1
              ? response
              : jsonObject(response)['data'],
        );
        if (info['id'] != id) throw const FormatException('Missing session');
      } on OpencodeHttpException catch (error) {
        // A deleted child stays closed when the bridge ledger recorded the edge
        // (it was seen opening) and no live lane row contradicts the 404.
        final recorded =
            directories.containsKey(key) ||
            (verifiedParents.containsKey(key) &&
                !(local?.lanes.containsKey(id) ?? false));
        if (error.statusCode != 404 || !recorded) rethrow;
        closed[key] = true;
        states.add({'session': reference, 'closed': true});
        return;
      }
      final session = OpencodeSession.fromJson(info);
      directories[key] = session.directory;
      final parent = jsonObject(jsonObject(info['metadata'])['rcParent']);
      if (parent['backend'] is String && parent['id'] is String) {
        edge(relationId(parent['backend'], parent['id']), key);
      } else if (session.parentId != null) {
        edge('opencode:${session.parentId}', key);
      }
      closed[key] = session.archivedAt != null || info['archived'] == true;
      if (closed[key] == true) {
        final status = await native.sessionStatus(directory: session.directory);
        final permissions = await native.pendingPermissions(
          directory: session.directory,
        );
        final questions = await native.pendingQuestions(
          directory: session.directory,
        );
        if (status[id]?.isBusy == true ||
            [...permissions, ...questions].any((row) => row.sessionId == id)) {
          closed[key] = false;
        }
      }
      states.add({'session': reference, 'closed': closed[key]});
      final cursors = <String>{};
      String? cursor;
      do {
        final response = await native.request(
          'GET',
          native.protocol == OpencodeProtocol.v1
              ? '/session/${Uri.encodeComponent(id)}/children'
              : '/session',
          query: native.protocol == OpencodeProtocol.v1
              ? {'directory': session.directory}
              : {'parentID': id, 'limit': '64', 'cursor': ?cursor},
        );
        final rows = native.protocol == OpencodeProtocol.v1
            ? response
            : jsonObject(response)['data'];
        if (rows is! List) throw const FormatException('Missing children');
        for (final row in rows) {
          final child = OpencodeSession.fromJson(jsonObject(row));
          if (child.id.isEmpty || child.parentId != id) {
            throw const FormatException('Invalid child');
          }
          final childKey = 'opencode:${child.id}';
          directories[childKey] = child.directory;
          edge(key, childKey);
        }
        cursor = native.protocol == OpencodeProtocol.v1
            ? null
            : jsonString(jsonObject(jsonObject(response)['cursor'])['next']);
        if (cursor != null && !cursors.add(cursor)) {
          throw const FormatException('Repeated cursor');
        }
      } while (cursor != null);
      for (final child in childrenOf(key)) {
        await visit(child);
      }
    }

    await visit(root);
    // Cross-CLI edges can lead back to a native grandchild.
    final descendants = <String>{};
    void collect(String key) {
      for (final child in childrenOf(key)) {
        if (!descendants.add(child)) {
          throw StateError('Cây phiên có chu trình.');
        }
        collect(child);
      }
    }

    int parentCount;
    do {
      parentCount = parents.length;
      descendants.clear();
      collect(root);
      for (final child in descendants) {
        // A native-only edge can connect a session that already has its own
        // ledger subtree. Read it before checking its descendants.
        if (bridge != null && !fullSnapshot && !branchNodes.contains(child)) {
          if (!await loadBranch(child)) return false;
        }
        await visit(child);
      }
    } while (bridge != null && !fullSnapshot && parents.length != parentCount);
    // A normal handoff successor is not a child in the ownership ledger. Only
    // fresh server/native relationship evidence may exempt a direct branch.
    final verifiedTakeover =
        takeover != null && verifiedParents[takeover] == root ? takeover : null;
    await write(
      jsonEncode({
        'parents': parents,
        'directories': directories,
        'releases': releases,
      }),
    );
    onParents?.call(parents);
    if (bridge != null) {
      final edges = <Map<String, dynamic>>[];
      if (fullSnapshot) {
        // Legacy snapshots lack lineage membership for filtering cached edges.
        for (final entry in parents.entries) {
          edges.add({
            'opener': relationRef(entry.value as String),
            'opened': relationRef(entry.key),
          });
        }
      } else {
        final childrenByParent = <String, List<String>>{};
        for (final entry in parents.entries) {
          childrenByParent
              .putIfAbsent(entry.value as String, () => [])
              .add(entry.key);
        }
        final pending = branchNodes.toList();
        while (pending.isNotEmpty) {
          final parent = pending.removeLast();
          for (final child in childrenByParent[parent] ?? const <String>[]) {
            edges.add({
              'opener': relationRef(parent),
              'opened': relationRef(child),
            });
            if (branchNodes.add(child)) pending.add(child);
          }
        }
      }
      final result = jsonObject(
        await bridge.request(
          'POST',
          '/session-links/check',
          body: {
            'session': relationRef(root),
            'edges': edges,
            'states': states,
            'protections': protectionRows,
            'directories': [
              for (final entry in directories.entries)
                if (entry.value is String &&
                    (entry.value as String).startsWith('/') &&
                    (entry.key == root ||
                        parents.containsKey(entry.key) ||
                        descendants.contains(entry.key)))
                  {'session': relationRef(entry.key), 'directory': entry.value},
              for (final row in [lane, ...?local?.lanes.values])
                if (row.directory.startsWith('/') &&
                    (laneRelationId(row) == root ||
                        descendants.contains(laneRelationId(row))))
                  {
                    'session': relationRef(laneRelationId(row)),
                    'directory': row.directory,
                  },
            ],
            if (verifiedTakeover != null)
              'takeover': relationRef(verifiedTakeover),
          },
        ),
      );
      final ready = result['readyAt'];
      return result['blocked'] == false &&
          (ready == null ||
              ready is num && now().millisecondsSinceEpoch >= ready * 1000);
    }
    bool held(String key) => protectionRows.any(
      (row) =>
          row['session'] is Map &&
          relationId(row['session']['backend'], row['session']['id']) == key &&
          (row['pinned'] == true ||
              row['until'] is num &&
                  row['until'] * 1000 > now().millisecondsSinceEpoch),
    );
    if (held(root)) return false;
    if (descendants.isEmpty) return true;
    bool takenOver(String key) {
      final visited = <String>{};
      while (visited.add(key)) {
        if (key == verifiedTakeover && parents[key] == root) return true;
        if (parents[key] is! String) break;
        key = parents[key] as String;
      }
      return false;
    }

    final blocked = descendants.any(
      (id) => !takenOver(id) && (closed[id] != true || held(id)),
    );
    if (descendants.every(takenOver)) return true;
    if (blocked) {
      releases[root] = null;
    } else {
      releases[root] ??= now().millisecondsSinceEpoch;
    }
    await write(
      jsonEncode({
        'parents': parents,
        'directories': directories,
        'releases': releases,
      }),
    );
    return !blocked &&
        now().millisecondsSinceEpoch - (releases[root] as int) >= 300000;
  }
}

/// Handoff uses the native transport directly. Keep the archive gate at that
/// transport too; explicit UI archive uses a zone to bypass only this tree gate.
OpencodeClient guardSessionTransport(
  OpencodeClient native,
  Future<void> Function(String, String) beforeArchive, {
  Future<void> Function(Object?)? observeMetadata,
}) {
  if (native is BridgeSessionClient) return native;
  if (native is MultiAgentClient) {
    native.decorateOpencode(
      (delegate) => guardSessionTransport(
        delegate,
        beforeArchive,
        observeMetadata: observeMetadata,
      ),
    );
    return native;
  }
  if (native is _GuardedRequests) native = native.delegate;
  return native.protocol == OpencodeProtocol.v2
      ? _GuardedV2(native, beforeArchive, observeMetadata)
      : _GuardedV1(native, beforeArchive, observeMetadata);
}

Future<void> _beforeArchive(
  String method,
  String path,
  Map<String, dynamic>? body,
  Map<String, String> query,
  Future<void> Function(String, String) guard,
) async {
  if (Zone.current[manualSessionArchive] == true) return;
  final parts = path.split('/');
  if (method == 'PATCH' &&
      parts.length == 3 &&
      parts[1] == 'session' &&
      (body?['archived'] == true ||
          (jsonObject(body?['time'])['archived'] as num? ?? 0) > 0)) {
    await guard(Uri.decodeComponent(parts[2]), query['directory'] ?? '');
  }
}

mixin _GuardedRequests on OpencodeClient {
  OpencodeClient get delegate;
  Future<void> Function(String, String) get guard;
  Future<void> Function(Object?)? get observe;
  Future<void> _observe(Object? response) async {
    try {
      await observe?.call(response);
    } catch (_) {
      // An unavailable relationship cache must not hide a session snapshot.
      // The archive gate reads/writes the same cache and still fails closed.
    }
  }

  bool get _nativeSnapshots =>
      delegate.runtimeType == OpencodeClient ||
      delegate.runtimeType == OpencodeV1Client ||
      delegate.runtimeType == OpencodeV2Client;

  @override
  bool get supportsImageInput => delegate.supportsImageInput;
  @override
  bool get supportsTodos => delegate.supportsTodos;
  @override
  bool get supportsProviderLogin => delegate.supportsProviderLogin;
  @override
  bool get supportsDefaultModelUpdate => delegate.supportsDefaultModelUpdate;
  @override
  String get eventPath => delegate.eventPath;
  @override
  Map<String, String> get requestHeaders => delegate.requestHeaders;
  @override
  void close() => delegate.close();
  @override
  void setDefaultSystemPrompt(Future<String?> Function() resolver) =>
      delegate.setDefaultSystemPrompt(resolver);
  @override
  Future<String?> defaultSystemPrompt() => delegate.defaultSystemPrompt();
  @override
  Future<OpencodeHealth> health() => delegate.health();
  @override
  Future<ProviderCatalog> providerCatalog() => delegate.providerCatalog();
  @override
  Future<Map<String, List<ProviderAuthMethod>>> providerAuthMethods() =>
      delegate.providerAuthMethods();
  @override
  Future<OAuthAuthorization> authorizeProvider({
    required String providerId,
    required int method,
    Map<String, dynamic> inputs = const {},
  }) => delegate.authorizeProvider(
    providerId: providerId,
    method: method,
    inputs: inputs,
  );
  @override
  Future<void> providerOAuthCallback({
    required String providerId,
    required int method,
    String? code,
    Duration? timeout,
    Future<void>? cancelWhen,
  }) => delegate.providerOAuthCallback(
    providerId: providerId,
    method: method,
    code: code,
    timeout: timeout,
    cancelWhen: cancelWhen,
  );
  @override
  Future<void> saveProviderApiKey(String providerId, String key) =>
      delegate.saveProviderApiKey(providerId, key);
  @override
  Future<void> deleteProviderAuth(String providerId) =>
      delegate.deleteProviderAuth(providerId);
  @override
  Future<Map<String, dynamic>> serverConfig({String? directory}) =>
      delegate is OpencodeV2Client
      ? (delegate as OpencodeV2Client).serverConfig(directory: directory)
      : delegate.serverConfig();
  @override
  Future<void> setDefaultModel(String model) => delegate.setDefaultModel(model);
  @override
  Future<List<OpencodeProject>> projects() => delegate.projects();
  @override
  Future<List<OpencodeSession>> sessions(String directory) async {
    if (_nativeSnapshots) return super.sessions(directory);
    final rows = await delegate.sessions(directory);
    await _observe(rows.map((row) => row.toJson()).toList());
    return rows;
  }

  @override
  Future<List<OpencodeSession>?> globalSessions() async {
    if (_nativeSnapshots) return super.globalSessions();
    final rows = await delegate.globalSessions();
    if (rows != null) {
      await _observe(rows.map((row) => row.toJson()).toList());
    }
    return rows;
  }

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) => delegate.createSession(
    directory,
    title: title,
    askToolPermission: askToolPermission,
  );
  @override
  Future<void> deleteSession(String id, {required String directory}) =>
      delegate.deleteSession(id, directory: directory);
  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    if (archivedAt != null &&
        !restore &&
        Zone.current[manualSessionArchive] != true) {
      await guard(id, directory);
    }
    return delegate.updateSession(
      id,
      directory: directory,
      title: title,
      archivedAt: archivedAt,
      restore: restore,
    );
  }

  @override
  Future<bool> supportsSessionArchive() => delegate.supportsSessionArchive();
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) => delegate.sessionStatus(directory: directory);
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) =>
      delegate.pendingPermissions(directory: directory);
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) =>
      delegate.pendingQuestions(directory: directory);
  // Chat's history adapter recognizes the concrete native client. Keep its read
  // budget and custom parsers while the archive decorator owns only mutations.
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) => historyClient(
    delegate,
  ).messagePage(sessionId, directory: directory, limit: limit, before: before);
  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) =>
      historyClient(delegate)
          .messages(sessionId, directory: directory, limit: limit);
  @override
  Future<ChatMessage> message(
    String sessionId,
    String messageId, {
    required String directory,
  }) =>
      historyClient(delegate)
          .message(sessionId, messageId, directory: directory);
  @override
  Future<List<OpencodeTodo>> todos(
    String sessionId, {
    required String directory,
  }) => delegate.todos(sessionId, directory: directory);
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
    List<ChatImageAttachment> attachments = const [],
  }) => attachments.isNotEmpty
      ? promptWithAttachments(
          sessionId,
          directory: directory,
          text: text,
          messageId: messageId,
          model: model,
          agent: agent,
          system: system,
          tools: tools,
          noReply: noReply,
          attachments: attachments,
        )
      : delegate.promptAsync(
          sessionId,
          directory: directory,
          text: text,
          messageId: messageId,
          model: model,
          agent: agent,
          system: system,
          tools: tools,
          noReply: noReply,
        );
  @override
  Future<void> promptWithAttachments(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
    List<ChatImageAttachment> attachments = const [],
  }) => delegate.promptWithAttachments(
    sessionId,
    directory: directory,
    text: text,
    messageId: messageId,
    model: model,
    agent: agent,
    system: system,
    tools: tools,
    noReply: noReply,
    attachments: attachments,
  );
  @override
  bool get supportsContextCompaction => delegate.supportsContextCompaction;
  @override
  String? get contextCompactionUnavailableReason =>
      delegate.contextCompactionUnavailableReason;
  @override
  Future<ContextCompactionOutcome> compactSession(
    String sessionId, {
    required String directory,
    ChatModel? model,
  }) => delegate.compactSession(sessionId, directory: directory, model: model);
  @override
  Future<void> abort(String sessionId, {required String directory}) =>
      delegate.abort(sessionId, directory: directory);
  @override
  Future<void> reconcileStoppedTurn(
    String sessionId, {
    required String directory,
  }) => delegate.reconcileStoppedTurn(sessionId, directory: directory);
  @override
  Future<void> sendTurn(
    String sessionId,
    String? messageId,
    Future<void> Function() send,
  ) => delegate.sendTurn(sessionId, messageId, send);
  @override
  Future<void> interruptTurn(
    String sessionId,
    Future<void> Function() interrupt, {
    Future<void> Function()? reconcile,
  }) => delegate.interruptTurn(sessionId, interrupt, reconcile: reconcile);
  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) => delegate.permissionRequests(directory: directory);
  @override
  Future<List<QuestionRequest>> questionRequests({required String directory}) =>
      delegate.questionRequests(directory: directory);
  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) => delegate.replyPermission(
    requestId,
    reply,
    directory: directory,
    message: message,
  );
  @override
  Future<void> replyQuestion(
    String requestId,
    List<List<String>> answers, {
    required String directory,
  }) => delegate.replyQuestion(requestId, answers, directory: directory);
  @override
  Future<void> rejectQuestion(String requestId, {required String directory}) =>
      delegate.rejectQuestion(requestId, directory: directory);
  @override
  Future<ChatOptions> chatOptions({required String directory}) =>
      delegate.chatOptions(directory: directory);
  @override
  Future<void> disposeProviders() => delegate.disposeProviders();
  @override
  Future<Map<String, Set<String>>> configuredProviders() =>
      delegate.configuredProviders();
  @override
  Future<bool> hasProvider(
    String providerKey, {
    Set<String> modelIds = const {},
  }) => delegate.hasProvider(providerKey, modelIds: modelIds);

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
    await _beforeArchive(method, path, body, query, guard);
    final result = await delegate.request(
      method,
      path,
      query: query,
      body: body,
      requestTimeout: requestTimeout,
      cancelWhen: cancelWhen,
      onResponse: onResponse,
    );
    if (method == 'GET' &&
        (path == '/session' ||
            path == '/experimental/session' ||
            RegExp(r'^/session/[^/]+(?:/children)?$').hasMatch(path))) {
      await _observe(result);
    }
    return result;
  }
}

class _GuardedV1 extends OpencodeClient with _GuardedRequests {
  _GuardedV1(this.delegate, this.guard, this.observe)
    : super(
        baseUrl: delegate.baseUrl,
        timeout: historyClient(delegate).timeout,
      );
  @override
  final OpencodeClient delegate;
  @override
  final Future<void> Function(String, String) guard;
  @override
  final Future<void> Function(Object?)? observe;
}

class _GuardedV2 extends OpencodeV2Client with _GuardedRequests {
  _GuardedV2(this.delegate, this.guard, this.observe)
    : super(
        baseUrl: delegate.baseUrl,
        timeout: historyClient(delegate).timeout,
        password: '',
      );
  @override
  final OpencodeClient delegate;
  @override
  final Future<void> Function(String, String) guard;
  @override
  final Future<void> Function(Object?)? observe;
}

Future<void> guardAutomaticArchive(
  Ref ref,
  String serverId,
  String id,
  String directory,
) async {
  if (!ref.mounted) throw StateError('Kết nối bảo vệ phiên đã đóng.');
  // These callbacks run after provider construction. Read the current graph
  // without making the transport depend on its own lane-client consumer.
  final container = ref.container;
  final client = container.read(laneClientProvider(serverId));
  final lane =
      container.read(lanesControllerProvider(serverId)).lanes[id] ??
      Lane(
        id: id,
        title: '',
        directory: directory,
        projectId: '',
        updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
  if (client == null) {
    throw StateError('Chưa xác minh được cây phiên.');
  }
  bool matches(LaneLink? link) =>
      link != null &&
      link.accepted &&
      link.serverId == serverId &&
      link.oldId == id &&
      link.sourceBackend == lane.backend &&
      link.directory == lane.directory;
  final contextual = Zone.current[handoffSessionArchive];
  final retained = container
      .read(handoffRepositoryProvider)
      .asData
      ?.value
      .outgoing(serverId, id);
  final link = contextual is LaneLink && matches(contextual)
      ? contextual
      : matches(retained)
      ? retained
      : null;
  final allowed = await container
      .read(sessionTreeGuardProvider(serverId))
      .allows(
        client,
        lane,
        local: container.read(lanesControllerProvider(serverId)),
        takeover: link?.takeoverReference,
      );
  if (!allowed) throw StateError('Phiên còn phiên con hoặc chưa im đủ 5 phút.');
}

Future<bool> guardNativeHandoffArchive(
  Ref ref,
  OpencodeClient client,
  LaneLink link,
) async {
  if (!ref.mounted) return false;
  if (!link.accepted ||
      link.takeoverReference == null ||
      link.sourceBackend != AgentBackendId.opencode) {
    return false;
  }
  final container = ref.container;
  final shared = container.read(laneClientProvider(link.serverId));
  if (shared == null ||
      !identical(
        sessionClient(shared, link.oldId),
        sessionClient(client, link.oldId),
      )) {
    return false;
  }
  final local = container.read(lanesControllerProvider(link.serverId));
  final source =
      local.lanes[link.oldId] ??
      Lane(
        id: link.oldId,
        backend: link.sourceBackend,
        title: link.oldTitle,
        directory: link.directory,
        projectId: '',
        updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
  if (source.id != link.oldId ||
      source.backend != link.sourceBackend ||
      source.directory != link.directory) {
    return false;
  }
  return container
      .read(sessionTreeGuardProvider(link.serverId))
      .allows(shared, source, local: local, takeover: link.takeoverReference);
}
