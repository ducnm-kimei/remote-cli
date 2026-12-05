import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_controls.dart';
import 'package:remote_cli/features/chat/chat_image_picker.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _Picker implements ChatImagePicker {
  List<XFile> gallery = [];
  XFile? camera;
  int galleryCalls = 0;
  int cameraCalls = 0;

  @override
  Future<List<XFile>> pickGallery() async {
    galleryCalls++;
    return gallery;
  }

  @override
  Future<XFile?> pickCamera() async {
    cameraCalls++;
    return camera;
  }
}

void main() {
  late ProviderContainer container;
  late FakeChatClient client;
  late FakeLanesController lanes;
  late _Picker picker;

  setUp(() {
    client = FakeChatClient();
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {chatLane.id: chatLane}),
    );
    picker = _Picker();
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        outboxTimerProvider.overrideWithValue((_, _) => _NoTimer()),
        laneClientProvider('server').overrideWithValue(client),
        lanesControllerProvider('server').overrideWith(() => lanes),
        chatImagePickerProvider.overrideWithValue(picker),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<void> showChat(WidgetTester tester, {Lane? lane}) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: IosTheme.material(Brightness.light),
          home: ChatScreen(serverId: 'server', lane: lane ?? chatLane),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> openPicker(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('chat-attach-image')));
    await tester.pumpAndSettle();
  }

  testWidgets('cancelling the image picker preserves the draft', (tester) async {
    await showChat(tester);
    await tester.enterText(find.byKey(const ValueKey('chat-input')), 'Bản nháp');
    await tester.pump();
    await openPicker(tester);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();

    expect(picker.galleryCalls, 0);
    expect(picker.cameraCalls, 0);
    expect(
      container.read(chatPreferencesProvider(chatKey)).draft,
      'Bản nháp',
    );
    expect(
      tester.widget<TextField>(find.byKey(const ValueKey('chat-input'))).controller!.text,
      'Bản nháp',
    );
  });

  testWidgets('gallery images show previews and can be removed individually', (
    tester,
  ) async {
    picker.gallery = [
      XFile.fromData(
        Uint8List.fromList([137, 80, 78, 71]),
        name: 'screenshot.png',
        length: 4,
        mimeType: 'image/png',
      ),
      XFile.fromData(
        Uint8List.fromList([255, 216, 255]),
        name: 'camera.jpg',
        length: 3,
        mimeType: 'image/jpeg',
      ),
    ];
    await showChat(tester);
    await openPicker(tester);
    await tester.tap(find.text('Chọn từ thư viện ảnh'));
    await tester.pumpAndSettle();

    expect(picker.galleryCalls, 1);
    expect(
      container.read(chatPreferencesProvider(chatKey)).attachments,
      isNotEmpty,
      reason: tester
          .widgetList<Text>(find.byType(Text))
          .map((text) => text.data)
          .whereType<String>()
          .join(' | '),
    );
    expect(find.byKey(const ValueKey('chat-image-previews')), findsOneWidget);
    expect(
      container.read(chatPreferencesProvider(chatKey)).attachments,
      hasLength(2),
    );
    await tester.tap(find.byKey(const ValueKey('remove-image-0')));
    await tester.pump();
    expect(
      container
          .read(chatPreferencesProvider(chatKey))
          .attachments
          .single
          .filename,
      endsWith('.jpg'),
    );
    expect(find.byKey(const ValueKey('remove-image-0')), findsOneWidget);
  });

  testWidgets('camera capture adds a preview and non-image backends explain the disabled control', (
    tester,
  ) async {
    picker.camera = XFile.fromData(
      Uint8List.fromList([255, 216, 255]),
      name: 'capture.jpg',
      length: 3,
      mimeType: 'image/jpeg',
    );
    await showChat(tester);
    await openPicker(tester);
    await tester.tap(find.text('Chụp ảnh'));
    await tester.pumpAndSettle();
    expect(picker.cameraCalls, 1);
    expect(
      container
          .read(chatPreferencesProvider(chatKey))
          .attachments
          .single
          .filename,
      endsWith('.jpg'),
    );

    final claudeLane = Lane(
      id: 'claude:session',
      backend: AgentBackendId.claude,
      title: 'Claude',
      directory: '/project',
      projectId: 'p',
      updatedAt: chatLane.updatedAt,
    );
    lanes = FakeLanesController(
      'server',
      LaneState(lanes: {claudeLane.id: claudeLane}),
    );
    await showChat(tester, lane: claudeLane);
    final attach = tester.widget<ChatComposerButton>(
      find.byKey(const ValueKey('chat-attach-image')),
    );
    expect(attach.onPressed, isNull);
    expect(
      find.byTooltip('Backend này chưa hỗ trợ nhận ảnh'),
      findsOneWidget,
    );
  });
}

class _NoTimer implements Timer {
  bool _active = true;

  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}
