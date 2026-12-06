import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';
import 'lanes_controller.dart';
import 'lane_state.dart';
import 'backend_lanes.dart';

typedef SessionKey = ({String serverId, String sessionId});

String sessionStorageKey(SessionKey key) =>
    jsonEncode([key.serverId, key.sessionId]);

class SessionFlags {
  const SessionFlags({this.pinned = false, this.archived = false});

  final bool pinned;
  final bool archived;
}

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
            ),
          );
        }),
      ),
    );
  }

  Future<void> setFlags(
    SessionKey key, {
    bool? pinned,
    bool? archived,
    bool remove = false,
  }) {
    final operation = _tail.then((_) async {
      final previous = state.asData?.value ?? await future;
      final old = previous.flags(key);
      final entries = {...previous.entries};
      final next = SessionFlags(
        pinned: pinned ?? old.pinned,
        archived: archived ?? old.archived,
      );
      if (remove || (!next.pinned && !next.archived)) {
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
  final preferences = ref.watch(sessionPreferencesProvider).asData?.value;
  return state.lanes.values
      .where(
        (lane) =>
            !state.childSessionIds.contains(lane.key) &&
            lane.archivedAt == null &&
            preferences?.flags((serverId: id, sessionId: lane.key)).archived !=
                true,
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
