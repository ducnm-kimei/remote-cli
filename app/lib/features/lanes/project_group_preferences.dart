import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';

typedef ProjectGroupKey = ({String serverId, String directory});

String projectGroupStorageKey(ProjectGroupKey key) =>
    jsonEncode([key.serverId, key.directory]);

final projectGroupPreferencesProvider =
    AsyncNotifierProvider<ProjectGroupPreferencesController, Set<String>>(
      ProjectGroupPreferencesController.new,
      retry: (count, error) => null,
    );

class ProjectGroupPreferencesController extends AsyncNotifier<Set<String>> {
  static const storageKey = 'ui.project-groups.v1';
  Future<void> _tail = Future.value();

  @override
  Future<Set<String>> build() async {
    final raw = await ref.read(secureStoreProvider).read(storageKey);
    if (raw == null) return const {};
    final decoded = jsonDecode(raw);
    return decoded is List ? Set.unmodifiable(decoded.whereType<String>()) : {};
  }

  Future<void> setCollapsed(ProjectGroupKey key, bool collapsed) {
    final operation = _tail.then((_) async {
      final next = {...(state.asData?.value ?? await future)};
      final id = projectGroupStorageKey(key);
      collapsed ? next.add(id) : next.remove(id);
      await ref
          .read(secureStoreProvider)
          .write(storageKey, jsonEncode(next.toList()));
      if (ref.mounted) state = AsyncData(Set.unmodifiable(next));
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }
}
