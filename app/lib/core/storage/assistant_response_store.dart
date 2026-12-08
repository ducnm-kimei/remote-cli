import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../opencode/models.dart';
import 'secure_store.dart';

class ResponseCacheEntry {
  const ResponseCacheEntry({
    this.createdAt,
    this.response,
    this.inspectedVersion,
  });
  final DateTime? createdAt;
  final AssistantResponse? response;
  final String? inspectedVersion;
}

final assistantResponseStoreProvider = Provider(
  (ref) => AssistantResponseStore(ref.read(secureStoreProvider)),
);

/// Session metadata only. This cache never contains messages or credentials.
class AssistantResponseStore {
  AssistantResponseStore(this.storage);
  final SecureStore storage;
  final _loads = <String, Future<Map<String, ResponseCacheEntry>>>{};
  Future<void> _writes = Future.value();

  static String key(String serverId) =>
      'lanes.responses.v1.${base64Url.encode(utf8.encode(serverId))}';

  Future<Map<String, ResponseCacheEntry>> load(String serverId) =>
      _loads.putIfAbsent(serverId, () async {
        try {
          final raw = await storage.read(key(serverId));
          if (raw == null) return <String, ResponseCacheEntry>{};
          return {
            for (final entry in jsonObject(jsonDecode(raw)).entries)
              entry.key: ResponseCacheEntry(
                createdAt: responseTime(jsonObject(entry.value)['createdAt']),
                response: AssistantResponse.fromJson(jsonObject(entry.value)),
                inspectedVersion: jsonString(
                  jsonObject(entry.value)['inspectedVersion'],
                ),
              ),
          };
        } catch (_) {
          return <String, ResponseCacheEntry>{};
        }
      });

  Future<void> record(
    String serverId,
    String id, {
    DateTime? createdAt,
    AssistantResponse? response,
    String? inspectedVersion,
  }) async {
    final entries = await load(serverId);
    final old = entries[id];
    final next = ResponseCacheEntry(
      createdAt: old?.createdAt ?? createdAt,
      response: old?.response?.advance(response) ?? response,
      inspectedVersion: inspectedVersion ?? old?.inspectedVersion,
    );
    if (old?.createdAt == next.createdAt &&
        old?.response?.id == next.response?.id &&
        old?.inspectedVersion == next.inspectedVersion) {
      return;
    }
    entries[id] = next;
    final encoded = jsonEncode({
      for (final entry in entries.entries)
        entry.key: {
          if (entry.value.createdAt != null)
            'createdAt': entry.value.createdAt!.toIso8601String(),
          ...?entry.value.response?.toJson(),
          'inspectedVersion': ?entry.value.inspectedVersion,
        },
    });
    _writes = _writes
        .catchError((Object _) {})
        .then((_) => storage.write(key(serverId), encoded));
    await _writes;
  }
}
