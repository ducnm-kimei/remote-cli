import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_provider.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/onboarding/model_provider_screen.dart';
import 'package:remote_cli/features/onboarding/temporary_prompt.dart';
import 'package:remote_cli/features/servers/provider_apply_notice.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_onboarding.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';
import '../../support/widget_helpers.dart';

class _OnboardingConnectionManager extends FakeConnectionManager {
  _OnboardingConnectionManager(this.ssh);

  final FakeSshConnection? ssh;

  @override
  FakeSshConnection? sshFor(String serverId) => ssh;
}

Future<void> pumpOnboarding(
  WidgetTester tester,
  FakeOnboardingClient client,
  Widget child, {
  FakeSshConnection? ssh,
}) async {
  final manager = _OnboardingConnectionManager(ssh)..clients['s'] = client;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        connectionManagerProvider.overrideWith(() => manager),
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
      ],
      child: MaterialApp(home: child),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final state in ['busy', 'unknown', 'permission', 'question']) {
    testWidgets('API key saves without disposal or test prompts while $state', (
      tester,
    ) async {
      final client = FakeOnboardingClient();
      switch (state) {
        case 'busy':
          client.otherStatuses['attached'] = const OpencodeSessionStatus(
            type: 'busy',
          );
        case 'unknown':
          client.failActivityCheck = true;
        case 'permission':
          client.permissions.add(
            const PendingRequest(id: 'permission', sessionId: 'attached'),
          );
        case 'question':
          client.questions.add(
            const PendingRequest(id: 'question', sessionId: 'attached'),
          );
      }
      await pumpOnboarding(
        tester,
        client,
        const ModelProviderScreen(serverId: 's'),
      );
      await tester.ensureVisible(find.text('Nhập API key'));
      await tester.tap(find.text('Nhập API key'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('provider-catalog-search')),
        'OpenAI',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('OpenAI').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('provider-api-key-input')),
        'fixture-api-key',
      );
      await tester.pump();
      await tester.tap(find.text('Lưu & kiểm tra'));
      await tester.pumpAndSettle();
      expect(client.savedKeys, {'openai': 'fixture-api-key'});
      expect(client.disposeCalls, 0);
      expect(client.prompts, isEmpty);
      final pending = ProviderScope.containerOf(
        tester.element(find.byType(ModelProviderScreen)),
      ).read(pendingProviderApplicationsProvider)['s'];
      expect(pending, isNotNull);
      expect(pending!.message, contains('Đã lưu. Sẽ có hiệu lực'));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'disconnect saves auth removal without disposing a busy session',
    (tester) async {
      final client = FakeOnboardingClient()
        ..connected.add('openai')
        ..otherStatuses['attached'] = const OpencodeSessionStatus(type: 'busy');
      await pumpOnboarding(
        tester,
        client,
        const ModelProviderScreen(serverId: 's'),
      );
      await tester.scrollUntilVisible(
        find.text('OpenAI'),
        250,
        scrollable: find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('OpenAI'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Đăng xuất'));
      await tester.pumpAndSettle();
      expect(client.deletedAuth, ['openai']);
      expect(client.disposeCalls, 0);
      final pending = ProviderScope.containerOf(
        tester.element(find.byType(ModelProviderScreen)),
      ).read(pendingProviderApplicationsProvider)['s'];
      expect(pending!.changes.single.shouldExist, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  for (final automatic in [false, true]) {
    testWidgets(
      'OAuth ${automatic ? 'auto' : 'code'} completion defers provider reload while another session runs',
      (tester) async {
        final client = FakeOnboardingClient()
          ..otherStatuses['attached'] = const OpencodeSessionStatus(
            type: 'busy',
          )
          ..authorization = OAuthAuthorization(
            url: '',
            method: automatic ? 'auto' : 'code',
            instructions: 'Fixture instructions',
          );
        var done = false;
        await pumpOnboarding(
          tester,
          client,
          OAuthSetupScreen(
            serverId: 's',
            providerId: 'openai',
            providerName: 'ChatGPT',
            methods: (await client.providerAuthMethods())['openai']!,
            onDone: () async => done = true,
          ),
        );
        final container = ProviderScope.containerOf(
          tester.element(find.byType(OAuthSetupScreen)),
        );
        await tester.tap(find.text('ChatGPT (headless)'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tiếp tục'));
        await tester.pumpAndSettle();
        if (!automatic) {
          await tester.enterText(
            find.byKey(const ValueKey('oauth-code-input')),
            'fixture-code',
          );
          await tester.tap(find.text('Xác nhận mã'));
          await tester.pumpAndSettle();
        }
        expect(done, isTrue);
        expect(client.disposeCalls, 0);
        expect(
          container.read(pendingProviderApplicationsProvider)['s']!.message,
          contains('1 session'),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'free banner offers setup and unavailable default can be replaced',
    (tester) async {
      final client = FakeOnboardingClient()..defaultModel = 'missing/model';
      await pumpOnboarding(
        tester,
        client,
        Scaffold(
          body: FreeModelBanner(serverId: 's', onOpen: () {}),
        ),
      );
      expect(
        find.byKey(const ValueKey('free-model-onboarding-banner')),
        findsOneWidget,
      );
      await tester.tap(find.text('Dùng miễn phí'));
      await tester.pumpAndSettle();
      expect(client.defaultModel, 'opencode/deepseek-v4.1-flash-free');
      expect(
        find.text('Đang dùng model miễn phí · Thiết lập model riêng ›'),
        findsOneWidget,
      );
    },
  );

  testWidgets('banner hides when a paid provider is connected', (tester) async {
    final client = FakeOnboardingClient()..connected.add('openai');
    await pumpOnboarding(
      tester,
      client,
      Scaffold(
        body: FreeModelBanner(serverId: 's', onOpen: () {}),
      ),
    );
    expect(
      find.byKey(const ValueKey('free-model-onboarding-banner')),
      findsNothing,
    );
  });

  testWidgets(
    'OAuth code uses original method index and renders conditional wire prompts',
    (tester) async {
      final client = FakeOnboardingClient();
      final methods = [
        ProviderAuthMethod(type: 'api', label: 'API'),
        ProviderAuthMethod.fromJson({
          'type': 'oauth',
          'label': 'Device code login',
          'prompts': [
            {
              'type': 'select',
              'key': 'deployment',
              'message': 'Deployment',
              'options': [
                {'label': 'Public label', 'value': 'public'},
                {'label': 'Enterprise label', 'value': 'enterprise'},
              ],
            },
            {
              'type': 'text',
              'key': 'enterpriseUrl',
              'message': 'Enterprise URL',
              'when': {'key': 'deployment', 'op': 'eq', 'value': 'enterprise'},
            },
          ],
        }),
      ];
      var done = false;
      await pumpOnboarding(
        tester,
        client,
        OAuthSetupScreen(
          serverId: 's',
          providerId: 'github-copilot',
          providerName: 'Copilot',
          methods: methods,
          onDone: () async => done = true,
        ),
      );
      await tester.tap(find.text('Device code login'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('oauth-prompt-enterpriseUrl')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('oauth-prompt-deployment')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Enterprise label').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('oauth-prompt-enterpriseUrl')),
        'company.ghe.com',
      );
      await tester.tap(find.text('Tiếp tục'));
      await tester.pumpAndSettle();
      expect(client.authorizedMethod, 1);
      expect(client.authorizedInputs, {
        'deployment': 'enterprise',
        'enterpriseUrl': 'company.ghe.com',
      });
      expect(find.byKey(const ValueKey('oauth-device-code')), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('oauth-code-input')),
        'fixture-code',
      );
      await tester.tap(find.text('Xác nhận mã'));
      await tester.pumpAndSettle();
      expect(client.callbackMethod, 1);
      expect(client.callbackCode, 'fixture-code');
      expect(done, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'OAuth auto starts a ten-minute cancellable callback and hides browser',
    (tester) async {
      final client = FakeOnboardingClient()
        ..authorization = const OAuthAuthorization(
          url: '',
          method: 'auto',
          instructions: 'Use ABCD-EFGH',
        )
        ..callbackGate = Completer<void>();
      await pumpOnboarding(
        tester,
        client,
        OAuthSetupScreen(
          serverId: 's',
          providerId: 'openai',
          providerName: 'ChatGPT',
          methods: (await client.providerAuthMethods())['openai']!,
          onDone: () async {},
        ),
      );
      expect(find.text('ChatGPT (browser)'), findsNothing);
      await tester.tap(find.text('ChatGPT (headless)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tiếp tục'));
      await tester.pump();
      await tester.pump();
      expect(client.authorizedMethod, 2);
      expect(client.callbackMethod, 2);
      expect(client.callbackCode, isNull);
      expect(client.callbackTimeout, const Duration(minutes: 10));
      expect(find.text('Đang chờ bạn xác nhận trên ChatGPT…'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Huỷ'),
        200,
        scrollable: find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
      expect(client.callbackCancelled, isTrue);
      expect(find.text('Tiếp tục'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'API key is obscured and verifies using the cheapest model then suggests default',
    (tester) async {
      final client = FakeOnboardingClient();
      await pumpOnboarding(
        tester,
        client,
        const ModelProviderScreen(serverId: 's'),
      );
      await tester.ensureVisible(find.text('Nhập API key'));
      await tester.tap(find.text('Nhập API key'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('provider-catalog-search')),
        'OpenAI',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('OpenAI').last);
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('provider-api-key-input'));
      expect(tester.widget<TextField>(input).obscureText, isTrue);
      await tester.enterText(input, 'fixture-api-key');
      await tester.pump();
      await tester.tap(find.text('Lưu & kiểm tra'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      for (
        var i = 0;
        i < 5 && find.text('Đặt model mặc định?').evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(client.savedKeys, {'openai': 'fixture-api-key'});
      expect(client.prompts.single.model!.modelId, 'cheap');
      expect(client.deleted, ['ses_0']);
      expect(
        ProviderScope.containerOf(
          tester.element(find.byType(ModelProviderScreen)),
        ).read(ephemeralSessionRegistryProvider('s')).sessionIds,
        {'ses_0'},
      );
      expect(find.text('Đặt model mặc định?'), findsOneWidget);
      await tester.tap(find.text('Để sau'));
      await tester.pumpAndSettle();
      expect(client.defaultModel, 'opencode/big-pickle');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'assistant sends masked content and cleans up when leaving mid-response',
    (tester) async {
      final client = FakeOnboardingClient()..replyReady = false;
      await pumpOnboarding(
        tester,
        client,
        const ProviderAssistantScreen(serverId: 's'),
      );
      await tester.enterText(
        find.byKey(const ValueKey('assistant-source-input')),
        'api_key = "sk-fake-1234567890abcdefghij"',
      );
      await tester.pump();
      await tester.ensureVisible(find.text('Tạo cấu hình'));
      await tester.tap(find.text('Tạo cấu hình'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      final preview = tester.widget<SelectableText>(
        find.byKey(const ValueKey('assistant-masked-preview')),
      );
      expect(preview.data, contains('<SECRET_1>'));
      expect(preview.data, isNot(contains('sk-fake')));
      expect(client.prompts.single.text, isNot(contains('sk-fake')));
      expect(client.prompts.single.system, contains('@ai-sdk/openai'));
      await tester.pumpWidget(const SizedBox());
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(client.aborted, ['ses_0']);
      expect(client.deleted, ['ses_0']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('assistant restores key only in the secure review field', (
    tester,
  ) async {
    final client = FakeOnboardingClient()..reply = assistantFixture;
    await pumpOnboarding(
      tester,
      client,
      const ProviderAssistantScreen(serverId: 's'),
    );
    await tester.enterText(
      find.byKey(const ValueKey('assistant-source-input')),
      'api_key = "sk-fake-1234567890abcdefghij"',
    );
    await tester.pump();
    await tester.ensureVisible(find.text('Tạo cấu hình'));
    await tester.tap(find.text('Tạo cấu hình'));
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('assistant-review-apply')),
      250,
      scrollable: find
          .descendant(
            of: find.byType(ListView).first,
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await tester.tap(find.byKey(const ValueKey('assistant-review-apply')));
    await tester.pumpAndSettle();
    final secureField = tester.widget<TextFormField>(
      find.byKey(const ValueKey('provider-api-key')),
    );
    expect(secureField.controller!.text, 'sk-fake-1234567890abcdefghij');
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is TextField &&
            widget.controller == secureField.controller &&
            widget.obscureText,
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('provider-set-default')), findsNothing);
    expect(client.prompts.single.text, isNot(contains('sk-fake')));
    expect(client.deleted, ['ses_0']);
    await tester.tap(find.text('Huỷ').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'assistant restores independent header and URL secrets in review',
    (tester) async {
      final value = jsonDecode(assistantFixture) as Map<String, dynamic>;
      value['baseURL'] = 'https://api.example-relay.test/v1?key=<SECRET_2>';
      value['headers'] = {
        'Authorization': 'Bearer <SECRET_1>',
        'x-api-key': '<SECRET_3>',
        'X-Custom': '<SECRET_4>',
        'User-Agent': 'opencode/2.4.4',
      };
      final client = FakeOnboardingClient()..reply = jsonEncode(value);
      await pumpOnboarding(
        tester,
        client,
        const ProviderAssistantScreen(serverId: 's'),
      );
      await tester.enterText(
        find.byKey(const ValueKey('assistant-source-input')),
        '''api_key = "fixture-primary"
base_url = "https://api.example-relay.test/v1?key=fixture-query"
http_headers = { "Authorization" = "Bearer fixture-primary", "x-api-key" = "fixture-second", "X-Custom" = "sk-header-fixture", "User-Agent" = "opencode/2.4.4" }''',
      );
      await tester.pump();
      await tester.ensureVisible(find.text('Tạo cấu hình'));
      await tester.tap(find.text('Tạo cấu hình'));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('assistant-review-apply')),
        250,
        scrollable: find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(find.byKey(const ValueKey('assistant-review-apply')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextFormField>(
              find.byKey(const ValueKey('provider-base-url')),
            )
            .controller!
            .text,
        'https://api.example-relay.test/v1?key=fixture-query',
      );
      for (final (index, expected) in [
        (0, 'Bearer {file:~/.config/opencode/relay.key}'),
        (1, 'fixture-second'),
        (2, 'sk-header-fixture'),
        (3, 'opencode/2.4.4'),
      ]) {
        expect(
          tester
              .widget<TextField>(
                find.byKey(ValueKey('provider-header-value-$index')),
              )
              .controller!
              .text,
          expected,
        );
      }
      for (final secret in [
        'fixture-primary',
        'fixture-query',
        'fixture-second',
        'sk-header-fixture',
      ]) {
        expect(client.prompts.single.text, isNot(contains(secret)));
      }
      await tester.tap(find.text('Huỷ').last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'repair masks edited config, echoed errors and conversation with one map',
    (tester) async {
      final client = FakeOnboardingClient()..reply = assistantFixture;
      final ssh = FakeSshConnection()
        ..execHandler = (_) => throw StateError(
          'HTTP 403: sid=fixture-cookie; sid%3Dfixture-cookie; sk-header-fixture; fixture-query; fixture-token; fixture-changed-key',
        );
      await pumpOnboarding(
        tester,
        client,
        const ProviderAssistantScreen(serverId: 's'),
        ssh: ssh,
      );
      await tester.enterText(
        find.byKey(const ValueKey('assistant-source-input')),
        'api_key = "fixture-primary"',
      );
      await tester.pump();
      await tester.ensureVisible(find.text('Tạo cấu hình'));
      await tester.tap(find.text('Tạo cấu hình'));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('assistant-review-apply')),
        250,
        scrollable: find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.tap(find.byKey(const ValueKey('assistant-review-apply')));
      await tester.pumpAndSettle();
      await enterField(tester, 'provider-api-key', 'fixture-changed-key');
      await enterField(
        tester,
        'provider-base-url',
        'https://api.example-relay.test/v1?key=fixture-query&token=fixture-token',
      );
      await enterField(tester, 'provider-header-value-0', 'opencode/2.4.4');
      for (final (index, name, secret) in [
        (1, 'Cookie', 'sid=fixture-cookie'),
        (2, 'X-Custom', 'sk-header-fixture'),
      ]) {
        await tester.ensureVisible(find.text('Thêm header'));
        await tester.tap(find.text('Thêm header'));
        await tester.pumpAndSettle();
        await enterField(tester, 'provider-header-name-$index', name);
        await enterField(tester, 'provider-header-value-$index', secret);
      }
      await tester.tap(find.byKey(const ValueKey('provider-save')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Nhờ trợ lý sửa cấu hình?'), findsOneWidget);
      final safeError = tester
          .widget<Text>(
            find
                .descendant(
                  of: find.byType(AlertDialog),
                  matching: find.byType(Text),
                )
                .at(1),
          )
          .data!;
      expect(safeError, contains('<SECRET_'));
      await tester.tap(find.text('Nhờ trợ lý sửa'));
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpAndSettle();
      expect(client.prompts, hasLength(2));
      final repair = client.prompts.last.text;
      expect(repair, contains('Cấu hình trước:'));
      expect(repair, contains('"Cookie":"<SECRET_'));
      expect(repair, contains('"X-Custom":"<SECRET_'));
      expect(repair, contains('?key=<SECRET_'));
      expect(repair, contains('&token=<SECRET_'));
      expect(repair, contains('opencode/2.4.4'));
      final previous = (jsonDecode(
        repair.split('Cấu hình trước:\n')[1].split('\nLỗi đã che:')[0],
      ) as Map<String, dynamic>);
      expect(previous['apiKeyPlaceholder'], isNot('<SECRET_1>'));
      final displayed = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((widget) => widget.data ?? '')
          .join('\n');
      for (final secret in [
        'fixture-primary',
        'sid=fixture-cookie',
        'sid%3Dfixture-cookie',
        'sk-header-fixture',
        'fixture-query',
        'fixture-token',
        'fixture-changed-key',
      ]) {
        expect(repair, isNot(contains(secret)));
        expect(safeError, isNot(contains(secret)));
        expect(displayed, isNot(contains(secret)));
      }
      expect(client.deleted, ['ses_0', 'ses_1']);
      expect(tester.takeException(), isNull);
    },
  );

  for (final login in [true, false]) {
    testWidgets(
      'quota notice opens ${login ? 'account login' : 'API key entry'}',
      (tester) async {
        final client = FakeOnboardingClient()
          ..retryingModels.addAll(['deepseek-v4.1-flash-free', 'big-pickle']);
        await pumpOnboarding(
          tester,
          client,
          const ModelProviderScreen(serverId: 's'),
        );
        Finder outerScrollable() => find
            .descendant(
              of: find.byType(ListView).first,
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('Provider riêng (relay)'),
          250,
          scrollable: outerScrollable(),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Provider riêng (relay)'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('assistant-source-input')),
          'https://api.example-relay.test/v1',
        );
        await tester.pump();
        await tester.ensureVisible(find.text('Tạo cấu hình'));
        await tester.tap(find.text('Tạo cấu hình'));
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('free-zen-quota-notice')),
          250,
          scrollable: outerScrollable(),
        );
        await tester.pumpAndSettle();
        expect(find.text(freeZenQuotaMessage), findsOneWidget);
        expect(find.textContaining('Bad state:'), findsNothing);
        final action = find.text(
          login ? 'Đăng nhập ChatGPT/Copilot' : 'Nhập API key',
        );
        await tester.ensureVisible(action);
        await tester.pumpAndSettle();
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(
          find.text(login ? 'Chọn tài khoản để đăng nhập' : 'Chọn provider'),
          findsOneWidget,
        );
        expect(client.aborted, ['ses_0', 'ses_1']);
        expect(client.deleted, ['ses_0', 'ses_1']);
        expect(client.defaultModel, 'opencode/big-pickle');
        expect(tester.takeException(), isNull);
      },
    );
  }
}
