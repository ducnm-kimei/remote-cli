import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/clipboard/clipboard_image_service.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/storage/chat_image_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_image_picker.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/message_view.dart';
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

class _EmptyClipboard implements ClipboardImageService {
  @override
  Future<bool> hasImage() async => false;

  @override
  Future<ClipboardImageData?> readImage() async => null;
}

class _MemoryXFile extends XFile {
  _MemoryXFile(
    List<int> bytes, {
    required String name,
    required String mimeType,
  }) : _bytes = Uint8List.fromList(bytes),
       super.fromData(
         Uint8List.fromList(bytes),
         name: name,
         length: bytes.length,
         mimeType: mimeType,
       );

  final Uint8List _bytes;

  @override
  Future<int> length() async => _bytes.length;

  @override
  Future<Uint8List> readAsBytes() async => Uint8List.fromList(_bytes);
}

class _TestChatImageStore extends ChatImageStore {
  _TestChatImageStore(this.supportDirectory)
    : super(applicationSupportDirectory: () async => supportDirectory);

  final Directory supportDirectory;
  int nextFile = 0;

  @override
  Future<String> persist(List<int> bytes, {required String filename}) async {
    final directory = Directory('${supportDirectory.path}/chat-images')
      ..createSync(recursive: true);
    final extension = filename.contains('.')
        ? '.${filename.split('.').last}'
        : '';
    final file = File('${directory.path}/test-${nextFile++}$extension')
      ..writeAsBytesSync(bytes);
    return file.path;
  }

  @override
  Future<void> delete(String path) async {
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  }
}

void main() {
  late ProviderContainer container;
  late FakeChatClient client;
  late FakeLanesController lanes;
  late _Picker picker;
  late Directory imageSupport;

  setUp(() async {
    imageSupport = Directory.systemTemp.createTempSync('remote-cli-images-');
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
        clipboardImageServiceProvider.overrideWithValue(_EmptyClipboard()),
        chatImageStoreProvider.overrideWithValue(
          _TestChatImageStore(imageSupport),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await imageSupport.delete(recursive: true);
    });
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
    await tester.tap(find.byTooltip('Thêm nội dung'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-attach-image')));
    await tester.pumpAndSettle();
  }

  Future<void> finishPick(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> chooseAction(WidgetTester tester, String label) async {
    final action = tester.widget<CupertinoActionSheetAction>(
      find.ancestor(
        of: find.text(label),
        matching: find.byType(CupertinoActionSheetAction),
      ),
    );
    action.onPressed();
    await finishPick(tester);
  }

  testWidgets('cancelling the image picker preserves the draft', (
    tester,
  ) async {
    await showChat(tester);
    await tester.enterText(
      find.byKey(const ValueKey('chat-input')),
      'Bản nháp',
    );
    await tester.pump();
    await openPicker(tester);
    await tester.tap(find.text('Huỷ'));
    await tester.pumpAndSettle();

    expect(picker.galleryCalls, 0);
    expect(picker.cameraCalls, 0);
    expect(container.read(chatPreferencesProvider(chatKey)).draft, 'Bản nháp');
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('chat-input')))
          .controller!
          .text,
      'Bản nháp',
    );
  });

  testWidgets('gallery images show previews and can be removed individually', (
    tester,
  ) async {
    picker.gallery = [
      _MemoryXFile(
        [137, 80, 78, 71],
        name: 'screenshot.png',
        mimeType: 'image/png',
      ),
      _MemoryXFile([255, 216, 255], name: 'camera.jpg', mimeType: 'image/jpeg'),
    ];
    await showChat(tester);
    await openPicker(tester);
    await chooseAction(tester, 'Chọn từ thư viện ảnh');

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
    final durablePath = container
        .read(chatPreferencesProvider(chatKey))
        .attachments
        .first
        .localPath;
    expect(durablePath, startsWith('${imageSupport.path}/chat-images/'));
    expect(File(durablePath).readAsBytesSync(), [137, 80, 78, 71]);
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

  testWidgets(
    'camera capture adds a preview and non-image backends explain the disabled control',
    (tester) async {
      picker.camera = _MemoryXFile(
        [255, 216, 255],
        name: 'capture.jpg',
        mimeType: 'image/jpeg',
      );
      await showChat(tester);
      await openPicker(tester);
      await chooseAction(tester, 'Chụp ảnh');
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
      await tester.tap(find.byTooltip('Thêm nội dung'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chat-attach-image')), findsNothing);
      expect(find.text('Backend này chưa hỗ trợ nhận ảnh'), findsOneWidget);
      expect(find.text('Dán văn bản'), findsOneWidget);
    },
  );

  testWidgets('chat history labels image attachments and upload status', (
    tester,
  ) async {
    final message = ChatMessage(
      info: MessageInfo(
        id: 'image-message',
        sessionId: chatKey.sessionId,
        role: 'user',
      ),
      parts: [
        ChatPart({
          'id': 'image-part',
          'type': 'file',
          'filename': 'screenshot.png',
          'mime': 'image/png',
        }),
      ],
      delivery: MessageDelivery.uploading,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: CupertinoTheme(
          data: const CupertinoThemeData(),
          child: Scaffold(body: MessageView(message: message, busy: false)),
        ),
      ),
    );

    expect(find.text('screenshot.png'), findsOneWidget);
    expect(find.text('Đang tải ảnh lên…'), findsOneWidget);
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
