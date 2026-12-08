import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../bridge/models.dart';
import 'secure_store.dart';

final terminalQueueStoreProvider = Provider(
  (ref) => TerminalQueueStore(ref.watch(secureStoreProvider)),
);

/// Durable pending terminal messages. A sent-but-unconfirmed item survives an
/// app restart as `unknown`, so the app never sends it again automatically.
class TerminalQueueStore {
  const TerminalQueueStore(this.storage);
  final SecureStore storage;

  static String key(String serverId, String sessionId) =>
      'chat.terminalQueue.v1.$serverId.$sessionId';

  Future<List<TerminalQueueItem>> read(
    String serverId,
    String sessionId,
  ) async {
    final raw = await storage.read(key(serverId, sessionId));
    if (raw == null) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return [
      for (final row in decoded)
        if (row is Map)
          TerminalQueueItem.fromJson(Map<String, dynamic>.from(row)),
    ];
  }

  Future<void> write(
    String serverId,
    String sessionId,
    List<TerminalQueueItem> items,
  ) => storage.write(
    key(serverId, sessionId),
    jsonEncode([for (final item in items) item.toJson()]),
  );
}
