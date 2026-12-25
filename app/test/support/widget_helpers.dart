import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/main.dart';
import 'package:remote_cli/router.dart';

class RecordingServerRepository extends ServerRepository {
  final saves = <({ServerProfile profile, ServerSecret? secret})>[];

  @override
  Future<void> save(ServerProfile profile, {ServerSecret? secret}) {
    saves.add((profile: profile, secret: secret));
    return super.save(profile, secret: secret);
  }
}

Future<void> openSessionOptions(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('session-options')));
  await tester.pumpAndSettle();
}

Future<void> selectSessionOption(WidgetTester tester, String key) async {
  await openSessionOptions(tester);
  final option = find.byKey(ValueKey(key));
  expect(tester.widget<PopupMenuItem<String>>(option).enabled, isTrue);
  await tester.tap(option);
  await tester.pump();
}

Future<void> pumpTestApp(
  WidgetTester tester,
  ProviderContainer container, {
  String location = '/',
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  container.read(routerProvider).go(location);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const RemoteCliApp(),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> enterField(WidgetTester tester, String key, String value) async {
  final field = find.byKey(ValueKey(key));
  await tester.ensureVisible(field);
  await tester.enterText(field, value);
  await tester.pumpAndSettle();
}

Future<void> enterServerDetails(
  WidgetTester tester, {
  String name = 'Server mới',
  String host = 'test.example.com',
  String port = '22',
  String username = 'test-user',
}) async {
  await enterField(tester, 'server-name', name);
  await enterField(tester, 'server-host', host);
  await enterField(tester, 'server-port', port);
  await enterField(tester, 'server-username', username);
}

Future<void> tapSave(WidgetTester tester) async {
  final save = find.widgetWithText(FilledButton, 'Lưu');
  await tester.ensureVisible(save);
  await tester.tap(save);
  await tester.pumpAndSettle();
}

Future<void> selectPrivateKey(WidgetTester tester) async {
  final segment = find.text('Private key');
  await tester.ensureVisible(segment);
  await tester.tap(segment);
  await tester.pumpAndSettle();
}

String fieldText(WidgetTester tester, String key) =>
    tester.widget<TextFormField>(find.byKey(ValueKey(key))).controller!.text;
