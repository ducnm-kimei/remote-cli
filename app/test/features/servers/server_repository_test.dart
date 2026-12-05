import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

void main() {
  late FakeSecureStore store;
  late ProviderContainer container;
  late ServerRepository repository;

  setUp(() async {
    store = FakeSecureStore();
    container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    repository = container.read(serverRepositoryProvider.notifier);
    await container.read(serverRepositoryProvider.future);
  });

  test('empty storage returns no profiles or secret', () async {
    expect(await repository.list(), isEmpty);
    expect(await repository.get('missing'), isNull);
    expect(await repository.readSecret('missing'), isNull);
  });

  test('save persists profiles separately from secrets and reloads', () async {
    final profile = testServer();
    await repository.save(profile, secret: testPasswordSecret);

    expect((await repository.list()).single.toJson(), profile.toJson());
    expect((await repository.get(profile.id))!.toJson(), profile.toJson());
    expect(
      (await repository.readSecret(profile.id))!.password,
      'test-password',
    );
    expect(
      store.values[ServerRepository.profilesKey],
      isNot(contains('test-password')),
    );
    expect(jsonDecode(store.values['server.${profile.id}.secret']!), {
      'password': 'test-password',
    });
    expect(
      container.read(serverRepositoryProvider).requireValue.single.id,
      profile.id,
    );

    final reloaded = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(reloaded.dispose);
    expect(
      (await reloaded.read(serverRepositoryProvider.future)).single.toJson(),
      profile.toJson(),
    );
  });

  test('update replaces the profile and retains an omitted secret', () async {
    final profile = testServer(hostKeyFingerprint: 'SHA256:test-fingerprint');
    await repository.save(profile, secret: testPasswordSecret);
    final secretBefore = store.values[ServerRepository.secretKey(profile.id)];
    final updated = ServerProfile.fromJson({
      ...profile.toJson(),
      'name': 'Tên mới',
      'port': 2222,
    });
    await repository.save(updated);

    expect((await repository.list()).single.toJson(), updated.toJson());
    expect(store.values[ServerRepository.secretKey(profile.id)], secretBefore);
  });

  test(
    'opencode server passwords are generated per server and retained securely',
    () async {
      final first = testServer();
      final second = testServer(id: '00000000-0000-4000-8000-000000000002');
      await repository.save(first, secret: testPasswordSecret);
      await repository.save(second, secret: testPasswordSecret);

      final firstPassword = await repository.ensureOpencodePassword(first.id);
      final secondPassword = await repository.ensureOpencodePassword(second.id);
      expect(firstPassword, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(base64Url.decode('$firstPassword='), hasLength(32));
      expect(secondPassword, isNot(firstPassword));
      expect(await repository.ensureOpencodePassword(first.id), firstPassword);
      expect(
        (await repository.readSecret(first.id))!.opencodePassword,
        firstPassword,
      );
      expect(
        store.values[ServerRepository.profilesKey],
        isNot(contains(firstPassword)),
      );
    },
  );

  test(
    'switching auth replaces the whole secret including old password',
    () async {
      final profile = testServer();
      await repository.save(profile, secret: testPasswordSecret);
      final updated = testServer(authType: ServerAuthType.privateKey);
      await repository.save(
        updated,
        secret: const ServerSecret(
          privateKey: testPrivateKey,
          passphrase: 'test-passphrase',
        ),
      );

      expect((await repository.readSecret(profile.id))!.toJson(), {
        'privateKey': testPrivateKey,
        'passphrase': 'test-passphrase',
      });
      expect(
        store.values[ServerRepository.profilesKey],
        isNot(contains(testPrivateKey)),
      );
      expect(
        store.values[ServerRepository.secretKey(profile.id)],
        isNot(contains('password')),
      );
    },
  );

  test('new profiles and auth changes require a matching secret', () async {
    final profile = testServer();
    await expectLater(repository.save(profile), throwsStateError);
    await expectLater(
      repository.save(
        profile,
        secret: const ServerSecret(privateKey: testPrivateKey),
      ),
      throwsArgumentError,
    );
    expect(store.values, isEmpty);

    await repository.save(profile, secret: testPasswordSecret);
    await expectLater(
      repository.save(testServer(authType: ServerAuthType.privateKey)),
      throwsStateError,
    );
    expect(
      (await repository.get(profile.id))!.authType,
      ServerAuthType.password,
    );
    expect(
      (await repository.readSecret(profile.id))!.password,
      'test-password',
    );
  });

  test(
    'delete removes the profile and its secret, preserving other servers',
    () async {
      final first = testServer();
      final second = testServer(id: '00000000-0000-4000-8000-000000000002');
      await repository.save(first, secret: testPasswordSecret);
      await repository.save(second, secret: testPasswordSecret);
      await repository.delete(first.id);

      expect(await repository.get(first.id), isNull);
      expect(await repository.readSecret(first.id), isNull);
      expect(
        store.values.containsKey(ServerRepository.secretKey(first.id)),
        isFalse,
      );
      expect((await repository.list()).single.id, second.id);
      expect(await repository.readSecret(second.id), isNotNull);
      expect(
        (jsonDecode(
          store.values[ServerRepository.profilesKey]!,
        ) as List).length,
        1,
      );
    },
  );

  test('simultaneous saves do not overwrite each other', () async {
    await Future.wait([
      repository.save(testServer(), secret: testPasswordSecret),
      repository.save(
        testServer(id: '00000000-0000-4000-8000-000000000002'),
        secret: testPasswordSecret,
      ),
    ]);
    expect(await repository.list(), hasLength(2));
  });

  test(
    'saving another server retains the existing CLI choice version',
    () async {
      final selected = testServer().withBackends({
        AgentBackendId.opencode,
        AgentBackendId.claude,
      });
      final another = testServer(id: '00000000-0000-4000-8000-000000000002');
      await repository.save(selected, secret: testPasswordSecret);
      await repository.save(another, secret: testPasswordSecret);

      expect((await repository.get(selected.id))!.cliChoiceVersion, 1);
      final savedProfiles =
          jsonDecode(store.values[ServerRepository.profilesKey]!) as List;
      final first = ServerProfile.fromJson(
        savedProfiles.first as Map<String, dynamic>,
      );
      expect(first.cliChoiceVersion, 1);
    },
  );

  test('failed profile write restores old credentials and state', () async {
    final profile = testServer();
    await repository.save(profile, secret: testPasswordSecret);
    store.failNextWriteForKey = ServerRepository.profilesKey;
    await expectLater(
      repository.save(
        testServer(name: 'Không được lưu'),
        secret: const ServerSecret(password: 'test-replacement-password'),
      ),
      throwsStateError,
    );

    expect((await repository.get(profile.id))!.name, profile.name);
    expect(
      (await repository.readSecret(profile.id))!.password,
      'test-password',
    );
    await repository.save(testServer(name: 'Thử lại'));
    expect((await repository.get(profile.id))!.name, 'Thử lại');
  });

  test('failed creation removes its orphan secret', () async {
    final profile = testServer();
    store.failNextWriteForKey = ServerRepository.profilesKey;
    await expectLater(
      repository.save(profile, secret: testPasswordSecret),
      throwsStateError,
    );

    expect(await repository.list(), isEmpty);
    expect(store.values, isEmpty);
  });

  test('failed deletion restores credentials and keeps the profile', () async {
    final profile = testServer();
    await repository.save(profile, secret: testPasswordSecret);
    store.failNextWriteForKey = ServerRepository.profilesKey;
    await expectLater(repository.delete(profile.id), throwsStateError);

    expect(await repository.get(profile.id), isNotNull);
    expect(
      (await repository.readSecret(profile.id))!.password,
      'test-password',
    );
  });

  test(
    'failed secret deletion keeps the profile available for retry',
    () async {
      final profile = testServer();
      await repository.save(profile, secret: testPasswordSecret);
      store.failNextDelete = true;
      await expectLater(repository.delete(profile.id), throwsStateError);
      expect(await repository.get(profile.id), isNotNull);
      expect(await repository.readSecret(profile.id), isNotNull);
    },
  );
}
