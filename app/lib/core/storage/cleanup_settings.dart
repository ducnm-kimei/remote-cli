import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'secure_store.dart';

final cleanupSettingsProvider =
    AsyncNotifierProvider<CleanupSettings, Map<String, int>>(
      CleanupSettings.new,
    );

class CleanupSettings extends AsyncNotifier<Map<String, int>> {
  static const _key = 'ui.completed-hours.v1';
  Future<void> _tail = Future.value();

  @override
  Future<Map<String, int>> build() async {
    final raw = await ref.read(secureStoreProvider).read(_key);
    if (raw == null) return const {};
    final values = jsonDecode(raw) as Map<String, dynamic>;
    return {
      for (final entry in values.entries)
        if (const [0, 6, 24, 72, 168].contains(entry.value))
          entry.key: entry.value as int,
    };
  }

  Future<void> setHours(String serverId, int hours) {
    if (!const [0, 6, 24, 72, 168].contains(hours)) {
      throw ArgumentError.value(hours);
    }
    final operation = _tail.then((_) async {
      final values = {
        ...(state.asData?.value ?? await future),
        serverId: hours,
      };
      await ref.read(secureStoreProvider).write(_key, jsonEncode(values));
      if (ref.mounted) state = AsyncData(values);
    });
    _tail = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }
}
