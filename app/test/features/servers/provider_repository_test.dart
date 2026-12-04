import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/provider_profile.dart';
import 'package:remote_cli/features/servers/provider_repository.dart';

import '../../support/fake_secure_store.dart';

void main() {
  late ProviderContainer container;
  late FakeSecureStore store;
  late ProviderRepository repository;

  setUp(() {
    store = FakeSecureStore();
    container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    repository = container.read(providerRepositoryProvider.notifier);
  });

  final profile = ProviderProfile(
    id: 'provider-id',
    name: 'Provider',
    providerKey: 'provider-key',
    npm: ProviderNpm.openaiCompatible.packageName,
    baseURL: 'https://api.example/v1',
    models: const ['model-a'],
  );

  test('stores API key separately from provider profile data', () async {
    await repository.save(profile, secret: 'fixture-value');
    expect(await repository.readSecret(profile.id), 'fixture-value');
    final rawProfiles = store.values[ProviderRepository.profilesKey]!;
    expect(rawProfiles, isNot(contains('fixture-value')));
    expect(jsonDecode(rawProfiles), hasLength(1));
    expect(
      store.values[ProviderRepository.secretKey(profile.id)],
      'fixture-value',
    );
  });

  test(
    'editing can preserve secret and deletion removes its secure key',
    () async {
      await repository.save(profile, secret: 'fixture-value');
      final updated = ProviderProfile(
        id: profile.id,
        name: 'Provider edited',
        providerKey: profile.providerKey,
        npm: profile.npm,
        baseURL: profile.baseURL,
        models: profile.models,
      );
      await repository.save(updated);
      expect(await repository.readSecret(profile.id), 'fixture-value');
      await repository.delete(profile.id);
      expect(await repository.list(), isEmpty);
      expect(await repository.readSecret(profile.id), isNull);
    },
  );
}
