import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/opencode/opencode_v2_adapter.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/onboarding/model_picker_content.dart';
import 'package:remote_cli/features/onboarding/model_provider_screen.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_onboarding.dart';
import '../../support/fake_secure_store.dart';

class _V2Onboarding extends FakeOnboardingClient {
  @override
  bool get supportsProviderLogin => false;
  @override
  bool get supportsDefaultModelUpdate => false;
}

void main() {
  testWidgets(
    'v2 provider screen offers CLI setup and suppresses initial login',
    (tester) async {
      final client = _V2Onboarding();
      final manager = FakeConnectionManager()..clients['s'] = client;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            connectionManagerProvider.overrideWith(() => manager),
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
          ],
          child: const MaterialApp(
            home: ModelProviderScreen(
              serverId: 's',
              initialAction: ModelSetupAction.chatgpt,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Cấu hình provider bằng CLI trên server: `opencode auth`'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('setup-chatgpt')), findsNothing);
      expect(find.byKey(const ValueKey('setup-apiKey')), findsNothing);
      expect(find.text('Đăng xuất'), findsNothing);
      expect(client.authorizedMethod, isNull);
      await tester.tap(find.byKey(const ValueKey('model-opencode/big-pickle')));
      await tester.pumpAndSettle();
      expect(
        find.text('Chọn model cho từng lane trong màn hình chat.'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('native form uses existing question UI with conditional fields', (
    tester,
  ) async {
    final wire = jsonObject(
      jsonObject(
        jsonDecode(
          File('test/fixtures/opencode_v2/conditional_form.json')
              .readAsStringSync(),
        ),
      )['data'],
    );
    final request = QuestionRequest.fromJson(v2Form(wire));
    List<List<String>>? submitted;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: QuestionCard(
              request: request,
              onReply: (value) => submitted = value,
              onReject: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('details'), findsNothing);
    expect(find.text('hidden'), findsNothing);
    await tester.tap(find.byKey(ValueKey('${request.id}-0-Không')));
    await tester.pumpAndSettle();
    expect(find.text('details'), findsNothing);
    await tester.ensureVisible(find.byKey(ValueKey('${request.id}-send')));
    await tester.tap(find.byKey(ValueKey('${request.id}-send')));
    expect(submitted, isNotNull);
    expect(v2FormAnswer(request, submitted!), {
      'answer': {'enabled': false, 'hidden': 3},
    });
    await tester.ensureVisible(find.byKey(ValueKey('${request.id}-0-Có')));
    await tester.tap(find.byKey(ValueKey('${request.id}-0-Có')));
    await tester.pumpAndSettle();
    expect(find.text('details'), findsOneWidget);
    expect(find.textContaining('https://example.com/verify'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
