import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../core/storage/secure_store.dart';
import 'provider_profile.dart';

final providerRepositoryProvider =
    AsyncNotifierProvider<ProviderRepository, List<ProviderProfile>>(
      ProviderRepository.new,
      retry: (retryCount, error) => null,
    );

class ProviderRepository extends AsyncNotifier<List<ProviderProfile>> {
  static const profilesKey = 'provider-profiles.v1';

  Future<void> _pendingWrite = Future.value();

  SecureStore get _store => ref.read(secureStoreProvider);

  static String secretKey(String id) => 'provider.$id.secret';

  @override
  Future<List<ProviderProfile>> build() async {
    final store = ref.watch(secureStoreProvider);
    final raw = await store.read(profilesKey);
    if (raw == null) return const [];
    final json = jsonDecode(raw) as List<dynamic>;
    return List.unmodifiable(
      json.map(
        (item) => ProviderProfile.fromJson(item as Map<String, dynamic>),
      ),
    );
  }

  Future<List<ProviderProfile>> list() => future;

  Future<String?> readSecret(String id) async {
    await _pendingWrite;
    return _store.read(secretKey(id));
  }

  Future<void> save(ProviderProfile profile, {String? secret}) =>
      _enqueueWrite(() async {
        final validation = profile.validate();
        if (validation != null) throw ArgumentError(validation);
        final profiles = [...await list()];
        final index = profiles.indexWhere((item) => item.id == profile.id);
        if (index == -1 && (secret == null || secret.isEmpty)) {
          throw ArgumentError('Hãy nhập API key.');
        }
        if (index == -1) {
          profiles.add(profile);
        } else {
          profiles[index] = profile;
        }

        final key = secretKey(profile.id);
        final previousSecret = secret == null ? null : await _store.read(key);
        if (secret != null) await _store.write(key, secret);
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

  Future<void> _writeProfiles(List<ProviderProfile> profiles) => _store.write(
    profilesKey,
    jsonEncode(profiles.map((profile) => profile.toJson()).toList()),
  );

  Future<void> _restoreSecret(String key, String? value) =>
      value == null ? _store.delete(key) : _store.write(key, value);

  Future<void> _enqueueWrite(Future<void> Function() action) {
    final operation = _pendingWrite.then((_) => action());
    _pendingWrite = operation.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return operation;
  }

  static ProviderProfile newProfile() => ProviderProfile(
    id: const Uuid().v4(),
    name: '',
    providerKey: '',
    npm: ProviderNpm.openaiCompatible.packageName,
    baseURL: '',
    models: const [],
  );
}
