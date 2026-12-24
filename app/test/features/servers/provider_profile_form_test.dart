import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/provider_profile_form.dart';
import 'package:remote_cli/features/servers/provider_repository.dart';

import '../../support/fake_secure_store.dart';
import '../../support/widget_helpers.dart';

void main() {
  testWidgets(
    'Anthropic URL and API-like provider ID warnings do not block saving',
    (tester) async {
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(FakeSecureStore())],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) {
                  return TextButton(
                    onPressed: () => showProviderProfileForm(context),
                    child: const Text('Mở form'),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Mở form'));
      await tester.pumpAndSettle();
      await enterField(tester, 'provider-name', 'Fixture');
      await enterField(tester, 'provider-key', 'sk-fixture-provider-id');
      expect(
        find.byKey(const ValueKey('provider-key-warning')),
        findsOneWidget,
      );
      final field = tester.widget<TextFormField>(
        find.byKey(const ValueKey('provider-key')),
      );
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is TextField &&
              widget.controller == field.controller &&
              widget.obscureText,
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('provider-npm')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('@ai-sdk/anthropic').last);
      await tester.pumpAndSettle();
      await enterField(tester, 'provider-base-url', 'https://api.example');
      expect(
        find.byKey(const ValueKey('provider-anthropic-url-warning')),
        findsOneWidget,
      );
      await enterField(tester, 'provider-base-url', 'https://api.example/v1');
      expect(
        find.byKey(const ValueKey('provider-anthropic-url-warning')),
        findsNothing,
      );
      await enterField(tester, 'provider-base-url', 'https://api.example');
      await enterField(tester, 'provider-api-key', 'fixture-value');
      await enterField(tester, 'provider-models', 'fixture-model');
      await tester.tap(find.byKey(const ValueKey('provider-save')));
      await tester.pumpAndSettle();
      final saved = await container.read(providerRepositoryProvider.future);
      expect(saved.single.providerKey, 'sk-fixture-provider-id');
      expect(saved.single.baseURL, 'https://api.example');
      expect(find.byType(ProviderProfileFormDialog), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'provider form validates key, endpoint, model and secret fields',
    (tester) async {
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(FakeSecureStore())],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(body: ProviderProfileFormDialog()),
          ),
        ),
      );

      await enterField(tester, 'provider-name', 'Xingchi');
      await enterField(tester, 'provider-key', 'Xingchi');
      await enterField(tester, 'provider-base-url', 'https://api.example/v1');
      await enterField(tester, 'provider-api-key', 'fixture-value');
      await enterField(tester, 'provider-models', 'gpt-6.1-sol');
      await tester.tap(find.byKey(const ValueKey('provider-save')));
      await tester.pumpAndSettle();

      expect(
        find.text('Chỉ dùng chữ thường, số và dấu gạch ngang.'),
        findsOneWidget,
      );
      expect(find.text('Hồ sơ provider mới'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('provider form rejects invalid header pairs and default models', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(FakeSecureStore())],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: ProviderProfileFormDialog()),
        ),
      ),
    );
    await enterField(tester, 'provider-name', 'Xingchi');
    await enterField(tester, 'provider-key', 'xingchi');
    await enterField(tester, 'provider-base-url', 'https://api.example/v1');
    await enterField(tester, 'provider-api-key', 'fixture-value');
    await enterField(tester, 'provider-models', 'gpt-6.1-sol');
    await enterField(tester, 'provider-default-model', 'unknown-model');
    await tester.tap(find.text('Thêm header'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('provider-save')));
    await tester.pumpAndSettle();
    expect(
      find.text('Model mặc định phải có trong danh sách.'),
      findsOneWidget,
    );

    await enterField(tester, 'provider-default-model', 'gpt-6.1-sol');
    await enterField(tester, 'provider-header-name-0', 'bad name');
    await enterField(tester, 'provider-header-value-0', 'header-value');
    await tester.tap(find.byKey(const ValueKey('provider-save')));
    await tester.pumpAndSettle();
    expect(find.text('Tên header “bad name” không hợp lệ.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
