import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';
import 'lanes_controller.dart';
import 'lane_state.dart';
import 'backend_lanes.dart';
import 'stale_lane_monitor.dart';
import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../ui/shell/session_selection.dart';
import '../../core/storage/cleanup_settings.dart';
import 'session_tree_guard.dart';

typedef SessionKey = ({String serverId, String sessionId});

String sessionStorageKey(SessionKey key) =>
    jsonEncode([key.serverId, key.sessionId]);

class SessionFlags {
  const SessionFlags({
    this.pinned = false,
    this.archived = false,
    this.lastInteractedAt,
    this.completionHoldAt,
    this.autoArchived = false,
    this.autoRestoreAttempts = 0,
    this.autoRestoreAt,
    this.autoArchiveMark,
  });

  final bool pinned;
  final bool archived;
  final DateTime? lastInteractedAt;
  final DateTime? completionHoldAt;
  final bool autoArchived;

  /// Failed automatic un-archive tries for the current auto-archive (185).
  final int autoRestoreAttempts;
  final DateTime? autoRestoreAt;

  /// Server `updatedAt` right after the app archived it. Later server updates
  /// mean real activity; comparing server times only keeps clock skew out.
  final DateTime? autoArchiveMark;
}

const sessionRecency = Duration(days: 7);

bool isSessionArchived(Lane lane, SessionFlags flags) =>
    lane.remoteArchived ?? (lane.archivedAt != null || flags.archived);

bool isCompletedSession(
  Lane lane,
  SessionFlags flags,
  DateTime now, {
  Duration? completedAfter = const Duration(hours: 24),
  bool hasOpenedSessions = false,
}) {
  // Old daemons keep their original list behavior, including unknown timestamps.
  if (hasOpenedSessions ||
      lane.backend == AgentBackendId.opencode ||
      lane.origin == null ||
      lane.sessionState == null ||
      flags.pinned ||
      lane.liveOnTerminal == true ||
      lane.isWaiting ||
      lane.isRunning ||
      completedAfter == null) {
    return false;
  }
  if (flags.lastInteractedAt != null &&
      now.difference(flags.lastInteractedAt!) <= sessionRecency) {
    return false;
  }
  final threshold = lane.origin == SessionOrigin.app
      ? sessionRecency
      : completedAfter;
  return lane.updatedAt.millisecondsSinceEpoch > 0 &&
      now.difference(lane.updatedAt) > threshold &&
      (lane.sessionState == AgentSessionState.finished ||
          lane.sessionState == AgentSessionState.stopped);
}

final sessionListNowProvider = Provider<DateTime>(
  (ref) => ref.watch(staleLaneClockProvider)(),
);

class SessionPreferences {
  const SessionPreferences([this.entries = const {}]);

  final Map<String, SessionFlags> entries;

  SessionFlags flags(SessionKey key) =>
      entries[sessionStorageKey(key)] ?? const SessionFlags();
}

final sessionPreferencesProvider =
    AsyncNotifierProvider<SessionPreferencesController, SessionPreferences>(
      SessionPreferencesController.new,
      retry: (count, error) => null,
    );

class SessionPreferencesController extends AsyncNotifier<SessionPreferences> {
  static const storageKey = 'ui.sessions.v1';
  Future<void> _tail = Future.value();

  @override
  Future<SessionPreferences> build() async {
    ref.listen(selectedSessionProvider, (_, key) {
      if (key == null ||
          backendForSession(key.sessionId) == AgentBackendId.opencode) {
        return;
      }
      final at = ref.read(staleLaneClockProvider)();
      scheduleMicrotask(() {
        if (ref.mounted) {
          unawaited(recordInteraction(key, at).catchError((Object _) {}));
        }
      });
    });
    final raw = await ref.read(secureStoreProvider).read(storageKey);
    if (raw == null) return const SessionPreferences();
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    return SessionPreferences(
      Map.unmodifiable(
        decoded.map((key, value) {
          final flags = value as Map<String, dynamic>;
          return MapEntry(
            key,
            SessionFlags(
              pinned: flags['pinned'] == true,
              archived: flags['archived'] == true,
              lastInteractedAt: DateTime.tryParse(
                flags['lastInteractedAt'] as String? ?? '',
              ),
              completionHoldAt: DateTime.tryParse(
                flags['completionHoldAt'] as String? ?? '',
              ),
              autoArchived: flags['autoArchived'] == true,
              autoRestoreAttempts: flags['autoRestoreAttempts'] as int? ?? 0,
              autoRestoreAt: DateTime.tryParse(
                flags['autoRestoreAt'] as String? ?? '',
              ),
              autoArchiveMark: DateTime.tryParse(
                flags['autoArchiveMark'] as String? ?? '',
              ),
            ),
          );
        }),
      ),
    );
  }

  Future<void> recordInteraction(SessionKey key, DateTime at) async {
    final previous = state.asData?.value ?? await future;
    final old = previous.flags(key).lastInteractedAt;
    if (old == null || at.isAfter(old)) {
      await setFlags(key, lastInteractedAt: at);
    }
  }

  Future<void> setFlags(
    SessionKey key, {
    bool? pinned,
    bool? archived,
    DateTime? lastInteractedAt,
    DateTime? completionHoldAt,
    bool? autoArchived,
    int? autoRestoreAttempts,
    DateTime? autoRestoreAt,
    DateTime? autoArchiveMark,
    bool clearAutoRestore = false,
    bool remove = false,
  }) {
    final operation = _tail.then((_) async {
      final previous = state.asData?.value ?? await future;
      final old = previous.flags(key);
      final entries = {...previous.entries};
      final next = SessionFlags(
        pinned: pinned ?? old.pinned,
        archived: archived ?? old.archived,
        completionHoldAt: completionHoldAt ?? old.completionHoldAt,
        autoArchived: autoArchived ?? old.autoArchived,
        autoRestoreAttempts: clearAutoRestore
            ? 0
            : autoRestoreAttempts ?? old.autoRestoreAttempts,
        autoRestoreAt: clearAutoRestore
            ? null
            : autoRestoreAt ?? old.autoRestoreAt,
        autoArchiveMark:
            autoArchiveMark ?? (clearAutoRestore ? null : old.autoArchiveMark),
        lastInteractedAt:
            lastInteractedAt == null ||
                (old.lastInteractedAt?.isAfter(lastInteractedAt) ?? false)
            ? old.lastInteractedAt
            : lastInteractedAt,
      );
      if (remove ||
          (!next.pinned &&
              !next.archived &&
              !next.autoArchived &&
              next.autoRestoreAttempts == 0 &&
              next.completionHoldAt == null &&
              next.lastInteractedAt == null)) {
        entries.remove(sessionStorageKey(key));
      } else {
        entries[sessionStorageKey(key)] = next;
      }
      await ref
          .read(secureStoreProvider)
          .write(
            storageKey,
            jsonEncode({
              for (final entry in entries.entries)
                entry.key: {
                  'pinned': entry.value.pinned,
                  'archived': entry.value.archived,
                  'autoArchived': entry.value.autoArchived,
                  if (entry.value.autoRestoreAttempts > 0)
                    'autoRestoreAttempts': entry.value.autoRestoreAttempts,
                  'autoRestoreAt': ?entry.value.autoRestoreAt
                      ?.toUtc()
                      .toIso8601String(),
                  'autoArchiveMark': ?entry.value.autoArchiveMark
                      ?.toUtc()
                      .toIso8601String(),
                  'completionHoldAt': ?entry.value.completionHoldAt
                      ?.toUtc()
                      .toIso8601String(),
                  'lastInteractedAt': ?entry.value.lastInteractedAt
                      ?.toUtc()
                      .toIso8601String(),
                },
            }),
          );
      if (ref.mounted) {
        state = AsyncData(SessionPreferences(Map.unmodifiable(entries)));
      }
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }
}

final sessionArchiveSupportProvider = FutureProvider.family<bool, String>((
  ref,
  serverId,
) async {
  final client = ref.watch(laneClientProvider(serverId));
  return client == null ? false : client.supportsSessionArchive();
});

/// The same live set backs counts and badges, independent of search text.
final activeSessionsProvider = Provider.family<List<Lane>, String>((ref, id) {
  final state = ref.watch(allBackendLanesProvider(id));
  final parents = ref.watch(sessionTreeParentsProvider(id));
  final preferences = ref.watch(sessionPreferencesProvider).asData?.value;
  ref.watch(sessionListNowProvider);
  final now = ref.read(staleLaneClockProvider)();
  final hours = ref.watch(cleanupSettingsProvider).asData?.value[id] ?? 24;
  return state.lanes.values
      .where(
        (lane) =>
            !state.childSessionIds.contains(lane.key) &&
            !isSessionArchived(
              lane,
              preferences?.flags((serverId: id, sessionId: lane.key)) ??
                  const SessionFlags(),
            ) &&
            !isCompletedSession(
              lane,
              preferences?.flags((serverId: id, sessionId: lane.key)) ??
                  const SessionFlags(),
              now,
              completedAfter: hours == 0 ? null : Duration(hours: hours),
              hasOpenedSessions:
                  parents.containsValue(laneRelationId(lane)) ||
                  state.displayParents.containsValue(laneRelationId(lane)) ||
                  state.sessionParents.containsValue(lane.id) ||
                  state.lanes.values.any(
                    (child) =>
                        child.parentSessionId == lane.id ||
                        child.parentSessionId ==
                            '${lane.backend.name}:${lane.id}',
                  ),
            ),
      )
      .toList();
});

final recentProjectProvider =
    AsyncNotifierProvider<RecentProjectController, Map<String, String>>(
      RecentProjectController.new,
      retry: (count, error) => null,
    );

class RecentProjectController extends AsyncNotifier<Map<String, String>> {
  static const storageKey = 'ui.server-projects.v1';
  String get preferenceKey => storageKey;
  Future<void> _tail = Future.value();

  @override
  Future<Map<String, String>> build() async {
    final raw = await ref.read(secureStoreProvider).read(preferenceKey);
    if (raw == null) return const {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    return Map.unmodifiable({
      for (final entry in decoded.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    });
  }

  Future<void> remember(String serverId, String directory) {
    if (directory.isEmpty) return Future.value();
    final operation = _tail.then((_) async {
      final previous = state.asData?.value ?? await future;
      final next = Map<String, String>.unmodifiable({
        ...previous,
        serverId: directory,
      });
      await ref
          .read(secureStoreProvider)
          .write(preferenceKey, jsonEncode(next));
      if (ref.mounted) state = AsyncData(next);
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }
}
