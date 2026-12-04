import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/onboarding/device_login_view.dart';
import 'package:remote_cli/features/onboarding/model_picker_content.dart';
import 'package:remote_cli/features/onboarding/model_provider_screen.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_onboarding.dart';
import '../../support/fake_secure_store.dart';

class _DeviceClient extends FakeOnboardingClient {
  String? authorizedProvider;

  @override
  Future<Map<String, List<ProviderAuthMethod>>> providerAuthMethods() async => {
    'openai': [ProviderAuthMethod(type: 'oauth', label: 'ChatGPT headless')],
    'github-copilot': [
      ProviderAuthMethod(type: 'oauth', label: 'Device code login'),
    ],
  };

  @override
  Future<OAuthAuthorization> authorizeProvider({
    required String providerId,
    required int method,
    Map<String, dynamic> inputs = const {},
  }) {
    authorizedProvider = providerId;
    return super.authorizeProvider(
      providerId: providerId,
      method: method,
      inputs: inputs,
    );
  }
}

void main() {
  for (final brightness in Brightness.values) {
    for (final size in [const Size(390, 844), const Size(1180, 820)]) {
      testWidgets(
        'device login layout, copy and open in $brightness at $size',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          String? copied;
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            (call) async {
              if (call.method == 'Clipboard.setData') {
                copied = (call.arguments as Map)['text'] as String;
              }
              return null;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(SystemChannels.platform, null),
          );
          var opened = false;
          await tester.pumpWidget(
            MaterialApp(
              theme: IosTheme.material(brightness),
              home: Scaffold(
                body: DeviceLoginView(
                  providerId: 'github-copilot',
                  providerName: 'GitHub Copilot',
                  authorization: const OAuthAuthorization(
                    url: 'https://github.com/login/device',
                    method: 'auto',
                    instructions: 'Enter code: 8F3K-QW7D',
                  ),
                  waiting: true,
                  completing: false,
                  onOpen: () => opened = true,
                  onCancel: () {},
                ),
              ),
            ),
          );
          expect(find.text('GitHub Copilot'), findsOneWidget);
          expect(find.text('8F3K-QW7D'), findsOneWidget);
          expect(find.text('Đã lấy mã từ server'), findsOneWidget);
          expect(
            find.text('Đang chờ bạn xác nhận trên GitHub…'),
            findsOneWidget,
          );
          await tester.tap(find.text('Sao chép mã'));
          expect(copied, '8F3K-QW7D');
          await tester.tap(find.text('Mở github.com/login/device'));
          expect(opened, isTrue);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final entry in [
    (ModelSetupAction.chatgpt, 'openai', 'ChatGPT headless'),
    (ModelSetupAction.copilot, 'github-copilot', 'Device code login'),
  ]) {
    testWidgets('${entry.$1.name} setup opens the correct OAuth provider', (
      tester,
    ) async {
      final client = _DeviceClient()
        ..authorization = const OAuthAuthorization(
          url: 'https://github.com/login/device',
          method: 'auto',
          instructions: 'Enter code: ABCD-EFGH',
        )
        ..callbackGate = Completer<void>();
      final manager = FakeConnectionManager()..clients['s'] = client;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionManagerProvider.overrideWith(() => manager),
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
          ],
          child: MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: ModelProviderScreen(serverId: 's', initialAction: entry.$1),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(OAuthSetupScreen), findsOneWidget);
      await tester.tap(find.text(entry.$3));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tiếp tục'));
      await tester.pump();
      await tester.pump();
      expect(client.authorizedProvider, entry.$2);
      expect(find.byKey(const ValueKey('oauth-device-code')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(client.callbackCancelled, isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}
