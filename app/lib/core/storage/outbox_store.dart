import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../outbox/outbox_item.dart';
import 'secure_store.dart';

final outboxStoreProvider = Provider(
  (ref) => OutboxStore(ref.read(secureStoreProvider)),
);

// Use the same device-local storage as session preferences and handoff recovery.
// Each server has its own key, so concurrent servers never overwrite each other.
class OutboxStore {
  const OutboxStore(this.storage);
  final SecureStore storage;

  static String key(String serverId) => 'chat.outbox.v1.$serverId';

  Future<List<OutboxItem>> read(String serverId) async {
    final raw = await storage.read(key(serverId));
    if (raw == null) return [];
    return (jsonDecode(raw) as List)
        .map(
          (row) => OutboxItem.fromJson(Map<String, dynamic>.from(row as Map)),
        )
        .where((item) => item.serverId == serverId)
        .toList();
  }

  Future<void> write(String serverId, List<OutboxItem> items) => storage.write(
    key(serverId),
    jsonEncode(items.map((item) => item.toJson()).toList()),
  );
}
