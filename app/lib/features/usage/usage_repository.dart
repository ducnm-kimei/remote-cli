import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/onboarding_models.dart';
import '../../core/storage/secure_store.dart';
import '../handoff/handoff_repository.dart';
import '../lanes/bridge_connection_provider.dart';
import '../servers/server_repository.dart';
import 'usage_summary.dart';

final usageSourceProvider = Provider<UsageSource>((ref) => const UsageSource());

/// Read the usage payload without changing the existing lane client's API.
class UsageSource {
  const UsageSource();

  Future<List<UsageSession>> load(
    OpencodeClient client,
    String serverId,
  ) async {
    final http = HttpClient()
      ..connectionTimeout = client.timeout
      ..findProxy = (_) => 'DIRECT';
    try {
      final rows = await (() async {
        final request = await http.getUrl(
          client.baseUrl
              .resolve('/session')
              .replace(queryParameters: {'scope': 'global'}),
        );
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        final response = await request.close();
        if (response.statusCode != 200) {
          throw OpencodeHttpException(response.statusCode, 'GET', '/session');
        }
        final decoded = jsonDecode(await utf8.decoder.bind(response).join());
        if (decoded is! List) {
          throw const FormatException('Dữ liệu Usage không hợp lệ.');
        }
        return decoded.whereType<Map>().map(jsonObject).toList();
      })().timeout(client.timeout);
      ProviderCatalog? catalog;
      try {
        catalog = await client.providerCatalog();
      } catch (_) {
        // Missing catalog must never turn an unknown price into free usage.
      }
      return [
        for (final row in rows)
          if (jsonString(row['id']) != null) _session(serverId, row, catalog),
      ];
    } finally {
      http.close(force: true);
    }
  }

  UsageSession _session(
    String serverId,
    Map<String, dynamic> row,
    ProviderCatalog? catalog,
  ) {
    final model = jsonObject(row['model']);
    final providerId = jsonString(model['providerID']);
    final modelId = jsonString(model['id']) ?? jsonString(model['modelID']);
    final provider = catalog?.providers
        .where((entry) => entry.id == providerId)
        .firstOrNull;
    return UsageSession.fromJson(
      serverId,
      {...row}..remove('usageFree'),
      // Custom providers sometimes report zero prices as placeholders.
      free:
          providerId == 'opencode' && provider?.models[modelId]?.isFree == true,
      providerName: provider?.name,
    );
  }
}

class UsageData {
  const UsageData({
    this.byServer = const {},
    this.updatedAt,
    this.refreshing = false,
    this.staleServers = const [],
    this.error,
  });

  final Map<String, List<UsageSession>> byServer;
  final DateTime? updatedAt;
  final bool refreshing;
  final List<String> staleServers;
  final String? error;
  Iterable<UsageSession> get sessions => byServer.values.expand((rows) => rows);
}

final usageRepositoryProvider =
    AsyncNotifierProvider<UsageRepository, UsageData>(
      UsageRepository.new,
      retry: (count, error) => null,
    );

class UsageRepository extends AsyncNotifier<UsageData> {
  static const storageKey = 'usage.sessions.v1';
  Future<void>? _refreshing;

  @override
  Future<UsageData> build() async {
    final raw = await ref.read(secureStoreProvider).read(storageKey);
    if (raw == null) return const UsageData();
    try {
      final root = jsonObject(jsonDecode(raw));
      final servers = jsonObject(root['servers']);
      return UsageData(
        updatedAt: jsonTime(root['updated']),
        staleServers: servers.keys.toList(),
        byServer: {
          for (final entry in servers.entries)
            entry.key: [
              if (entry.value is List)
                for (final row in (entry.value as List).whereType<Map>())
                  UsageSession.fromJson(entry.key, jsonObject(row)),
            ],
        },
      );
    } on FormatException {
      return const UsageData();
    }
  }

  Future<void> refresh() => _refreshing ??= _refresh().whenComplete(() {
    _refreshing = null;
  });

  Future<void> _refresh() async {
    final previous = state.asData?.value ?? await future;
    if (!ref.mounted) return;
    state = AsyncData(
      UsageData(
        byServer: previous.byServer,
        updatedAt: previous.updatedAt,
        refreshing: true,
        staleServers: previous.staleServers,
      ),
    );
    try {
      final profiles = await ref.read(serverRepositoryProvider.future);
      if (!ref.mounted) return;
      final connections = ref.read(connectionManagerProvider);
      final manager = ref.read(connectionManagerProvider.notifier);
      final source = ref.read(usageSourceProvider);
      final next = <String, List<UsageSession>>{
        for (final profile in profiles)
          if (previous.byServer.containsKey(profile.id))
            profile.id: previous.byServer[profile.id]!,
      };
      final stale = <String>[];
      var loaded = false;
      await Future.wait([
        for (final profile in profiles)
          (() async {
            final client = manager.clientFor(profile.id);
            final bridge = ref
                .read(bridgeTransportProvider(profile.id))
                .asData
                ?.value
                ?.client;
            if (connections[profile.id]?.status != ConnectionStatus.ready ||
                (client == null && bridge == null)) {
              stale.add(profile.id);
              return;
            }
            final merged = <String, UsageSession>{};
            var serverLoaded = false;
            if (client != null) {
              try {
                for (final row in await source.load(client, profile.id)) {
                  merged[row.id] = row;
                }
                serverLoaded = true;
              } catch (_) {}
            }
            if (bridge != null) {
              try {
                for (final raw in await bridge.usageSessions()) {
                  final session = UsageSession.fromJson(profile.id, raw);
                  if (session.id.isNotEmpty) {
                    merged[session.id] = session;
                  }
                }
                serverLoaded = true;
              } catch (_) {}
            }
            if (serverLoaded) {
              next[profile.id] = merged.values.toList();
              loaded = true;
            } else {
              stale.add(profile.id);
            }
          })(),
      ]);
      if (!ref.mounted) return;
      final updatedAt = loaded ? DateTime.now() : previous.updatedAt;
      String? error;
      try {
        await ref
            .read(secureStoreProvider)
            .write(
              storageKey,
              jsonEncode({
                'updated': updatedAt?.millisecondsSinceEpoch,
                'servers': {
                  for (final entry in next.entries)
                    entry.key: entry.value.map((row) => row.toJson()).toList(),
                },
              }),
            );
      } catch (_) {
        error = 'Không lưu được Usage trên máy. Kéo xuống để thử lại.';
      }
      if (ref.mounted) {
        state = AsyncData(
          UsageData(
            byServer: next,
            updatedAt: updatedAt,
            staleServers: stale,
            error: error,
          ),
        );
      }
    } catch (_) {
      if (ref.mounted) {
        state = AsyncData(
          UsageData(
            byServer: previous.byServer,
            updatedAt: previous.updatedAt,
            staleServers: previous.byServer.keys.toList(),
            error: 'Không tải được Usage. Kéo xuống để thử lại.',
          ),
        );
      }
    }
  }
}

final usagePricesProvider =
    AsyncNotifierProvider<UsagePrices, Map<String, UsagePrice>>(
      UsagePrices.new,
      retry: (count, error) => null,
    );

class UsagePrices extends AsyncNotifier<Map<String, UsagePrice>> {
  static const storageKey = 'usage.prices.v1';
  Future<void> _tail = Future.value();

  @override
  Future<Map<String, UsagePrice>> build() async {
    final raw = await ref.read(secureStoreProvider).read(storageKey);
    if (raw == null) return const {};
    return jsonObject(jsonDecode(raw)).map(
      (key, value) => MapEntry(key, UsagePrice.fromJson(jsonObject(value))),
    );
  }

  Future<void> save(UsageModelKey model, UsagePrice price) {
    if (!price.isValid) {
      throw ArgumentError('Giá phải là số không âm, hữu hạn.');
    }
    final operation = _tail.then((_) async {
      final previous = state.asData?.value ?? await future;
      final next = {...previous, usagePriceKey(model): price};
      await ref
          .read(secureStoreProvider)
          .write(
            storageKey,
            jsonEncode(next.map((key, value) => MapEntry(key, value.toJson()))),
          );
      if (ref.mounted) state = AsyncData(Map.unmodifiable(next));
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }
}

/// One avoided replay per accepted handoff. Session counters are an estimate
/// of the old context; summary length uses approximately four characters/token.
final usageSavingsProvider = Provider<List<UsageSaving>>((ref) {
  final links = ref.watch(handoffRepositoryProvider).asData?.value.links ?? [];
  final sessions =
      ref.watch(usageRepositoryProvider).asData?.value.sessions ?? [];
  final lookup = {
    for (final session in sessions) (session.serverId, session.id): session,
  };
  return [
    for (final link in links)
      if (link.accepted)
        if (lookup[(link.serverId, link.oldId)] case final old?)
          if (lookup[(link.serverId, link.newId)] case final next?)
            if ((next.createdAt ?? next.updatedAt) case final at?)
              UsageSaving(
                at: at,
                tokens: math.max(
                  0,
                  old.tokens.context - (link.summary.runes.length / 4).ceil(),
                ),
              ),
  ];
});
