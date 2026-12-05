import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/servers/server_list_screen.dart';

import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';

void main() {
  late FakeSecureStore store;
  late RecordingServerRepository repository;
  late ProviderContainer container;

  setUp(() {
    store = FakeSecureStore();
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(store),
        serverRepositoryProvider.overrideWith(() {
          repository = RecordingServerRepository();
          return repository;
        }),
      ],
    );
    addTearDown(container.dispose);
  });

  testWidgets('empty form shows required errors without calling save', (
    tester,
  ) async {
    await pumpTestApp(tester, container, location: '/servers/new');
    expect(fieldText(tester, 'server-port'), '22');
    await tapSave(tester);

    expect(find.text('Nhập tên server.'), findsOneWidget);
    expect(find.text('Nhập host.'), findsOneWidget);
    expect(find.text('Nhập tên người dùng.'), findsOneWidget);
    expect(find.text('Nhập mật khẩu.'), findsOneWidget);
    expect(repository.saves, isEmpty);
    expect(store.writeCount, 0);
  });

  for (final port in ['0', '70000', '']) {
    testWidgets('port "$port" is rejected', (tester) async {
      await pumpTestApp(tester, container, location: '/servers/new');
      await enterServerDetails(tester, port: port);
      await enterField(tester, 'server-password', 'test-password');
      await tapSave(tester);

      expect(find.text('Cổng phải từ 1 đến 65535.'), findsOneWidget);
      expect(repository.saves, isEmpty);
    });
  }

  testWidgets('valid password form calls repository and returns to the list', (
    tester,
  ) async {
    await pumpTestApp(tester, container, location: '/servers/new');
    await enterServerDetails(
      tester,
      name: '  Server mới  ',
      host: '  test.example.com  ',
      port: '65535',
      username: '  test-user  ',
    );
    await enterField(tester, 'server-password', ' test-password ');
    await tapSave(tester);

    final saved = repository.saves.single;
    expect(saved.profile.name, 'Server mới');
    expect(saved.profile.host, 'test.example.com');
    expect(saved.profile.username, 'test-user');
    expect(saved.profile.port, 65535);
    expect(saved.profile.authType, ServerAuthType.password);
    expect(saved.profile.hostKeyFingerprint, isNull);
    expect(saved.profile.createdAt.isUtc, isTrue);
    expect(
      saved.profile.id,
      matches(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ),
    );
    expect(saved.secret!.password, ' test-password ');
    expect(find.byType(ServerListScreen), findsOneWidget);
    expect(find.text('Server mới'), findsOneWidget);
    expect(find.text('test-user@test.example.com:65535'), findsOneWidget);
  });

  testWidgets('password can be shown and hidden', (tester) async {
    await pumpTestApp(tester, container, location: '/servers/new');
    final field = find.descendant(
      of: find.byKey(const ValueKey('server-password')),
      matching: find.byType(TextField),
    );
    expect(tester.widget<TextField>(field).obscureText, isTrue);
    await tester.tap(find.byTooltip('Hiện mật khẩu'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).obscureText, isFalse);
    await tester.tap(find.byTooltip('Ẩn mật khẩu'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).obscureText, isTrue);
  });

  testWidgets(
    'private key requires a PEM prefix and preserves other fields when selected',
    (tester) async {
      await pumpTestApp(tester, container, location: '/servers/new');
      await enterServerDetails(tester);
      await selectPrivateKey(tester);
      expect(fieldText(tester, 'server-name'), 'Server mới');
      expect(fieldText(tester, 'server-host'), 'test.example.com');
      await tapSave(tester);
      expect(find.text('Dán private key PEM.'), findsOneWidget);

      await enterField(tester, 'server-private-key', 'test-invalid-key');
      await tapSave(tester);
      expect(
        find.text('Private key phải bắt đầu bằng -----BEGIN.'),
        findsOneWidget,
      );
      expect(repository.saves, isEmpty);
    },
  );

  for (final passphrase in ['', 'test-passphrase']) {
    testWidgets(
      'private key saves with ${passphrase.isEmpty ? 'no' : 'a'} passphrase',
      (tester) async {
        await pumpTestApp(tester, container, location: '/servers/new');
        await enterServerDetails(tester);
        await selectPrivateKey(tester);
        await enterField(tester, 'server-private-key', testPrivateKey);
        if (passphrase.isNotEmpty) {
          await enterField(tester, 'server-passphrase', passphrase);
        }
        await tapSave(tester);

        final saved = repository.saves.single;
        expect(saved.profile.authType, ServerAuthType.privateKey);
        expect(saved.profile.hasSelectedBackends, isFalse);
        expect(saved.profile.cliChoiceVersion, 0);
        expect(saved.secret!.privateKey, testPrivateKey);
        expect(
          saved.secret!.passphrase,
          passphrase.isEmpty ? isNull : passphrase,
        );
        expect(saved.secret!.password, isNull);
        expect(find.byType(ServerListScreen), findsOneWidget);
      },
    );
  }

  testWidgets('edit loads metadata and blank password preserves credentials', (
    tester,
  ) async {
    final original = testServer(hostKeyFingerprint: 'SHA256:test-fingerprint');
    await container
        .read(serverRepositoryProvider.notifier)
        .save(original, secret: testPasswordSecret);
    repository.saves.clear();
    await pumpTestApp(
      tester,
      container,
      location: '/servers/${original.id}/edit',
    );

    expect(find.text('Sửa server'), findsOneWidget);
    expect(fieldText(tester, 'server-host'), original.host);
    expect(fieldText(tester, 'server-password'), isEmpty);
    await enterField(tester, 'server-name', 'Đã sửa');
    await tapSave(tester);

    final saved = repository.saves.single;
    expect(saved.secret, isNull);
    expect(saved.profile.id, original.id);
    expect(saved.profile.createdAt, original.createdAt);
    expect(saved.profile.hostKeyFingerprint, original.hostKeyFingerprint);
    expect(
      (await repository.readSecret(original.id))!.password,
      'test-password',
    );
    expect(find.text('Đã sửa'), findsOneWidget);
  });

  testWidgets('edit with a new password replaces the old secret', (
    tester,
  ) async {
    final original = testServer();
    await container
        .read(serverRepositoryProvider.notifier)
        .save(original, secret: testPasswordSecret);
    repository.saves.clear();
    await pumpTestApp(
      tester,
      container,
      location: '/servers/${original.id}/edit',
    );
    await enterField(tester, 'server-password', 'test-new-password');
    await tapSave(tester);

    expect(
      (await repository.readSecret(original.id))!.password,
      'test-new-password',
    );
    expect((await repository.list()), hasLength(1));
  });

  testWidgets(
    'changing auth while editing requires credentials for the new type',
    (tester) async {
      final original = testServer();
      await container
          .read(serverRepositoryProvider.notifier)
          .save(original, secret: testPasswordSecret);
      repository.saves.clear();
      await pumpTestApp(
        tester,
        container,
        location: '/servers/${original.id}/edit',
      );
      await selectPrivateKey(tester);
      await tapSave(tester);

      expect(find.text('Dán private key PEM.'), findsOneWidget);
      expect(repository.saves, isEmpty);
      expect(
        (await repository.get(original.id))!.authType,
        ServerAuthType.password,
      );
    },
  );

  testWidgets(
    'editing a private key with blank secret keeps key and passphrase',
    (tester) async {
      final original = testServer(authType: ServerAuthType.privateKey);
      await container
          .read(serverRepositoryProvider.notifier)
          .save(
            original,
            secret: const ServerSecret(
              privateKey: testPrivateKey,
              passphrase: 'test-passphrase',
            ),
          );
      repository.saves.clear();
      await pumpTestApp(
        tester,
        container,
        location: '/servers/${original.id}/edit',
      );
      expect(fieldText(tester, 'server-private-key'), isEmpty);
      expect(fieldText(tester, 'server-passphrase'), isEmpty);
      await tapSave(tester);

      expect(repository.saves.single.secret, isNull);
      expect((await repository.readSecret(original.id))!.toJson(), {
        'privateKey': testPrivateKey,
        'passphrase': 'test-passphrase',
      });
    },
  );

  testWidgets('storage failure keeps the form available for retry', (
    tester,
  ) async {
    await pumpTestApp(tester, container, location: '/servers/new');
    await enterServerDetails(tester);
    await enterField(tester, 'server-password', 'test-password');
    store.failNextWriteForKey = ServerRepository.profilesKey;
    await tapSave(tester);

    expect(
      find.text('Không thể lưu server. Vui lòng thử lại.'),
      findsOneWidget,
    );
    expect(fieldText(tester, 'server-name'), 'Server mới');
    expect(await repository.list(), isEmpty);
    await tapSave(tester);
    expect(find.byType(ServerListScreen), findsOneWidget);
    expect(find.text('Server mới'), findsOneWidget);
  });

  testWidgets('missing edit id shows an error without creating a server', (
    tester,
  ) async {
    await pumpTestApp(tester, container, location: '/servers/missing/edit');
    expect(find.text('Không tìm thấy server.'), findsOneWidget);
    expect(find.text('Lưu'), findsNothing);
    expect(repository.saves, isEmpty);
  });

  testWidgets(
    'forget host key persists immediately while keeping credentials and unsaved form fields',
    (tester) async {
      final original = testServer(
        hostKeyFingerprint: 'SHA256:test-fingerprint',
      );
      await container
          .read(serverRepositoryProvider.notifier)
          .save(original, secret: testPasswordSecret);
      repository.saves.clear();
      await pumpTestApp(
        tester,
        container,
        location: '/servers/${original.id}/edit',
      );
      await enterField(tester, 'server-name', 'Tên chưa lưu');
      final forget = find.text('Quên host key');
      await tester.ensureVisible(forget);
      await tester.tap(forget);
      await tester.pumpAndSettle();
      expect((await repository.get(original.id))!.hostKeyFingerprint, isNull);
      expect(
        (await repository.readSecret(original.id))!.password,
        testPasswordSecret.password,
      );
      expect(fieldText(tester, 'server-name'), 'Tên chưa lưu');
      expect(find.text('Quên host key'), findsNothing);
      await tapSave(tester);
      expect((await repository.get(original.id))!.hostKeyFingerprint, isNull);
      expect((await repository.get(original.id))!.name, 'Tên chưa lưu');
    },
  );

  testWidgets('forget host key failure retains the pin for retry', (
    tester,
  ) async {
    final original = testServer(hostKeyFingerprint: 'SHA256:test-fingerprint');
    await container
        .read(serverRepositoryProvider.notifier)
        .save(original, secret: testPasswordSecret);
    await pumpTestApp(
      tester,
      container,
      location: '/servers/${original.id}/edit',
    );
    store.failNextWriteForKey = ServerRepository.profilesKey;
    final forget = find.text('Quên host key');
    await tester.ensureVisible(forget);
    await tester.tap(forget);
    await tester.pumpAndSettle();
    expect(
      (await repository.get(original.id))!.hostKeyFingerprint,
      original.hostKeyFingerprint,
    );
    expect(
      find.text('Không thể quên host key. Vui lòng thử lại.'),
      findsOneWidget,
    );
    expect(forget, findsOneWidget);
  });

  for (final size in [const Size(390, 844), const Size(1024, 1366)]) {
    testWidgets('form fits and is centered at ${size.width}pt', (tester) async {
      await pumpTestApp(
        tester,
        container,
        location: '/servers/new',
        size: size,
      );
      final formRect = tester.getRect(find.byType(Form));
      expect(formRect.width, lessThanOrEqualTo(560));
      expect(
        formRect.center.dx,
        closeTo(size.width >= 768 ? 190 : size.width / 2, 1),
      );
      expect(tester.takeException(), isNull);
    });
  }
}
