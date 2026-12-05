import 'dart:convert';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';
import 'server_profile.dart';
import 'server_secret.dart';

export 'server_secret.dart';

final serverRepositoryProvider =
    AsyncNotifierProvider<ServerRepository, List<ServerProfile>>(
      ServerRepository.new,
      retry: (retryCount, error) => null,
    );

class ServerRepository extends AsyncNotifier<List<ServerProfile>> {
  static const profilesKey = 'servers.v1';

  Future<void> _pendingWrite = Future.value();

  SecureStore get _store => ref.read(secureStoreProvider);

  static String secretKey(String id) => 'server.$id.secret';

  @override
  Future<List<ServerProfile>> build() async {
    final store = ref.watch(secureStoreProvider);
    final raw = await store.read(profilesKey);
    if (raw == null) return const [];

    final json = jsonDecode(raw) as List<dynamic>;
    return List.unmodifiable(
      json.map((item) => ServerProfile.fromJson(item as Map<String, dynamic>)),
    );
  }

  Future<List<ServerProfile>> list() => future;

  Future<ServerProfile?> get(String id) async {
    for (final profile in await list()) {
      if (profile.id == id) return profile;
    }
    return null;
  }

  Future<void> save(ServerProfile profile, {ServerSecret? secret}) =>
      _enqueueWrite(() async {
        final profiles = [...await list()];
        final index = profiles.indexWhere((item) => item.id == profile.id);
        final needsSecret =
            index == -1 || profiles[index].authType != profile.authType;
        if (secret == null && needsSecret) {
          throw StateError('Cần nhập thông tin xác thực.');
        }
        if (secret != null && !secret.matches(profile.authType)) {
          throw ArgumentError('Thông tin xác thực không phù hợp.');
        }

        if (index == -1) {
          profiles.add(profile);
        } else {
          profiles[index] = profile;
        }

        final key = secretKey(profile.id);
        final previousRaw = secret == null ? null : await _store.read(key);
        final previousSecret = previousRaw == null
            ? null
            : ServerSecret.fromJson(
                jsonDecode(previousRaw) as Map<String, dynamic>,
              );
        final storedSecret = secret?.withOpencodePassword(
          secret.opencodePassword ?? previousSecret?.opencodePassword,
        );
        if (storedSecret != null) {
          await _store.write(key, jsonEncode(storedSecret.toJson()));
        }
        try {
          await _writeProfiles(profiles);
        } catch (_) {
          if (secret != null) await _restoreSecret(key, previousRaw);
          rethrow;
        }
        state = AsyncData(List.unmodifiable(profiles));
      });

  Future<void> delete(String id) => _enqueueWrite(() async {
    final profiles = [...await list()]
      ..removeWhere((profile) => profile.id == id);
    final key = secretKey(id);
    final previousSecret = await _store.read(key);
    await _store.delete(key);
    try {
      await _writeProfiles(profiles);
    } catch (_) {
      await _restoreSecret(key, previousSecret);
      rethrow;
    }
    state = AsyncData(List.unmodifiable(profiles));
  });

  Future<ServerSecret?> readSecret(String id) async {
    await _pendingWrite;
    final raw = await _store.read(secretKey(id));
    return raw == null
        ? null
        : ServerSecret.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<String> ensureOpencodePassword(String id) => _enqueueWrite(() async {
    final key = secretKey(id);
    final raw = await _store.read(key);
    if (raw == null) throw StateError('Thiếu thông tin xác thực server.');
    final values = Map<String, dynamic>.from(
      jsonDecode(raw) as Map<String, dynamic>,
    );
    final existing = values['opencodePassword'];
    if (existing is String && existing.isNotEmpty) return existing;
    final password = base64UrlEncode(
      List<int>.generate(32, (_) => Random.secure().nextInt(256)),
    ).replaceAll('=', '');
    values['opencodePassword'] = password;
    await _store.write(key, jsonEncode(values));
    return password;
  });

  Future<void> _writeProfiles(List<ServerProfile> profiles) => _store.write(
    profilesKey,
    jsonEncode(profiles.map((profile) => profile.toJson()).toList()),
  );

  Future<void> _restoreSecret(String key, String? previousSecret) =>
      previousSecret == null
      ? _store.delete(key)
      : _store.write(key, previousSecret);

  // Serialize read-modify-write operations so simultaneous edits cannot lose data.
  Future<T> _enqueueWrite<T>(Future<T> Function() action) {
    final operation = _pendingWrite.then((_) => action());
    _pendingWrite = operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return operation;
  }
}
