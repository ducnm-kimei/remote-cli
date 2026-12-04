import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/storage/secure_store.dart';
import 'server_profile.dart';

class ServerSecret {
  const ServerSecret({this.password, this.privateKey, this.passphrase});

  final String? password;
  final String? privateKey;
  final String? passphrase;

  Map<String, dynamic> toJson() => {
    if (password != null) 'password': password,
    if (privateKey != null) 'privateKey': privateKey,
    if (passphrase != null) 'passphrase': passphrase,
  };

  factory ServerSecret.fromJson(Map<String, dynamic> json) => ServerSecret(
    password: json['password'] as String?,
    privateKey: json['privateKey'] as String?,
    passphrase: json['passphrase'] as String?,
  );

  bool _matches(ServerAuthType type) => switch (type) {
    ServerAuthType.password =>
      password != null &&
          password!.isNotEmpty &&
          privateKey == null &&
          passphrase == null,
    ServerAuthType.privateKey =>
      privateKey?.trim().startsWith('-----BEGIN') == true && password == null,
  };
}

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
        if (secret != null && !secret._matches(profile.authType)) {
          throw ArgumentError('Thông tin xác thực không phù hợp.');
        }

        if (index == -1) {
          profiles.add(profile);
        } else {
          profiles[index] = profile;
        }

        final key = secretKey(profile.id);
        final previousSecret = secret == null ? null : await _store.read(key);
        if (secret != null) {
          await _store.write(key, jsonEncode(secret.toJson()));
        }
        try {
          await _writeProfiles(profiles);
        } catch (_) {
          if (secret != null) await _restoreSecret(key, previousSecret);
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

  Future<void> _writeProfiles(List<ServerProfile> profiles) => _store.write(
    profilesKey,
    jsonEncode(profiles.map((profile) => profile.toJson()).toList()),
  );

  Future<void> _restoreSecret(String key, String? previousSecret) =>
      previousSecret == null
      ? _store.delete(key)
      : _store.write(key, previousSecret);

  // Serialize read-modify-write operations so simultaneous edits cannot lose data.
  Future<void> _enqueueWrite(Future<void> Function() action) {
    final operation = _pendingWrite.then((_) => action());
    _pendingWrite = operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return operation;
  }
}
