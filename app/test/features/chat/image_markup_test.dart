import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/clipboard/clipboard_image_service.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/speech/speech_service.dart';
import 'package:remote_cli/core/storage/chat_image_store.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/image_markup_geometry.dart';
import 'package:remote_cli/features/chat/image_markup_screen.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

class _FakeClipboardService implements ClipboardImageService {
  bool available = false;
  ClipboardImageData? data;
  int hasImageCalls = 0;

  @override
  Future<bool> hasImage() async {
    hasImageCalls++;
    return available;
  }

  @override
  Future<ClipboardImageData?> readImage() async => data;
}

class _StubSpeechEngine implements SpeechEngine {
  @override
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function(String error, bool permanent) onError,
  }) async => true;

  @override
  Future<void> listen({
    required String localeId,
    required bool onDevice,
    required void Function(String words, bool isFinal) onResult,
    required void Function(double level) onSoundLevel,
  }) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}
}

class _TestImageStore extends ChatImageStore {
  _TestImageStore(this.dir)
    : super(applicationSupportDirectory: () async => dir);
  final Directory dir;
  int _seq = 0;

  @override
  Future<String> persist(List<int> bytes, {required String filename}) async {
    final target = Directory('${dir.path}/chat-images')
      ..createSync(recursive: true);
    final file = File('${target.path}/img_${_seq++}_$filename')
      ..writeAsBytesSync(bytes);
    return file.path;
  }

  @override
  Future<void> delete(String path) async {
    final f = File(path);
    if (f.existsSync()) f.deleteSync();
  }
}

Future<ui.Image> _solidImage(int width, int height, Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    Paint()..color = color,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  return image;
}

void main() {
  group('image_markup_geometry', () {
    test(
      'maps screen coordinates to 4000x3000 image coordinates accurately',
      () {
        const imageSize = Size(4000, 3000);
        const canvasSize = Size(400, 600);
        // Fitted rect inside 400x600 with 4:3 aspect ratio is 400x300 centered at y=150..450.
        final rect = computeContainedImageRect(canvasSize, imageSize);
        expect(rect.left, closeTo(0, 0.001));
        expect(rect.top, closeTo(150, 0.001));
        expect(rect.width, closeTo(400, 0.001));
        expect(rect.height, closeTo(300, 0.001));

        // Top-left of displayed image maps to (0, 0).
        final topLeft = screenToImagePoint(
          const Offset(0, 150),
          canvasSize: canvasSize,
          imageSize: imageSize,
        );
        expect(topLeft!.dx, closeTo(0, 0.001));
        expect(topLeft.dy, closeTo(0, 0.001));

        // Center of displayed image (200, 300) maps to (2000, 1500).
        final center = screenToImagePoint(
          const Offset(200, 300),
          canvasSize: canvasSize,
          imageSize: imageSize,
        );
        expect(center!.dx, closeTo(2000, 0.001));
        expect(center.dy, closeTo(1500, 0.001));

        // Quarter point (100, 225) maps to (1000, 750) and round-trips back.
        final quarter = screenToImagePoint(
          const Offset(100, 225),
          canvasSize: canvasSize,
          imageSize: imageSize,
        );
        expect(quarter!.dx, closeTo(1000, 0.001));
        expect(quarter.dy, closeTo(750, 0.001));
        final roundTrip = imageToScreenPoint(
          quarter,
          canvasSize: canvasSize,
          imageSize: imageSize,
        );
        expect(roundTrip.dx, closeTo(100, 0.001));
        expect(roundTrip.dy, closeTo(225, 0.001));
      },
    );

    test(
      'renderAnnotatedPng exports full resolution with stroke at mapped pixel',
      () async {
        final base = await _solidImage(400, 300, const Color(0xFFFFFFFF));
        addTearDown(base.dispose);

        // Stroke mapped from scaled canvas (200x300) center -> image center (200, 150).
        final mappedCenter = screenToImagePoint(
          const Offset(100, 150),
          canvasSize: const Size(200, 300),
          imageSize: const Size(400, 300),
        )!;

        final pngBytes = await renderAnnotatedPng(base, [
          MarkupStroke(
            tool: MarkupTool.freehand,
            color: MarkupColor.red,
            points: [
              Offset(mappedCenter.dx - 20, mappedCenter.dy),
              Offset(mappedCenter.dx + 20, mappedCenter.dy),
            ],
            strokeWidth: 10,
          ),
        ]);

        final codec = await ui.instantiateImageCodec(pngBytes);
        final frame = await codec.getNextFrame();
        final exported = frame.image;
        addTearDown(exported.dispose);

        expect(exported.width, 400);
        expect(exported.height, 300);

        final rgba = await exported.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        final data = rgba!.buffer.asUint8List();
        final centerIdx = (150 * 400 + 200) * 4;
        // Red stroke pixel at center (200, 150): R high, G & B low.
        expect(data[centerIdx], greaterThan(200));
        expect(data[centerIdx + 1], lessThan(100));
        expect(data[centerIdx + 2], lessThan(100));

        // Corner (10, 10) remains white.
        final cornerIdx = (10 * 400 + 10) * 4;
        expect(data[cornerIdx], 255);
        expect(data[cornerIdx + 1], 255);
        expect(data[cornerIdx + 2], 255);
      },
    );
  });

  group('ChatScreen voice, clipboard paste, and image markup entry points', () {
    late Directory tempDir;
    late FakeChatClient client;
    late FakeLanesController lanes;
    late _FakeClipboardService clipboard;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('rc-markup-test-');
      client = FakeChatClient();
      lanes = FakeLanesController(
        'server',
        LaneState(lanes: {chatLane.id: chatLane}),
      );
      clipboard = _FakeClipboardService();
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    Widget buildApp(ProviderContainer container) => UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: IosTheme.material(Brightness.light),
        home: ChatScreen(serverId: 'server', lane: chatLane),
      ),
    );

    testWidgets(
      'shows mic button, edit button on image tray, and enables paste only when clipboard has image',
      (tester) async {
        final imgFile = File('${tempDir.path}/sample.png')
          ..writeAsBytesSync(Uint8List.fromList([137, 80, 78, 71]));
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(FakeSecureStore()),
            outboxTimerProvider.overrideWithValue((_, _) => _NoTimer()),
            laneClientProvider('server').overrideWithValue(client),
            lanesControllerProvider('server').overrideWith(() => lanes),
            clipboardImageServiceProvider.overrideWithValue(clipboard),
            speechEngineProvider.overrideWithValue(_StubSpeechEngine()),
            chatImageStoreProvider.overrideWithValue(_TestImageStore(tempDir)),
          ],
        );
        addTearDown(container.dispose);

        // Pre-populate one attachment so the image tray renders.
        final chatKey = (serverId: 'server', sessionId: chatLane.id);
        container.read(chatPreferencesProvider(chatKey).notifier).attachments([
          ChatImageAttachment(
            localPath: imgFile.path,
            filename: 'sample.png',
            mimeType: 'image/png',
            sizeBytes: 4,
          ),
        ]);

        await tester.pumpWidget(buildApp(container));
        await tester.pumpAndSettle();

        // 1. Mic button and edit button on attachment thumbnail are visible.
        expect(find.byKey(const ValueKey('chat-voice-button')), findsOneWidget);
        expect(find.byKey(const ValueKey('edit-image-0')), findsOneWidget);

        // 2. When clipboard has NO image, "Dán ảnh" is disabled (opacity 0.4, Semantics disabled).
        clipboard.available = false;
        await tester.tap(find.byTooltip('Thêm nội dung'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-attach-image')));
        await tester.pumpAndSettle();
        expect(clipboard.hasImageCalls, 1);

        final pasteFinder = find.byKey(const ValueKey('attach-paste-image'));
        expect(pasteFinder, findsOneWidget);
        final disabledOpacity = tester.widget<Opacity>(
          find.descendant(of: pasteFinder, matching: find.byType(Opacity)),
        );
        expect(disabledOpacity.opacity, lessThan(1.0));

        // Dismiss sheet.
        await tester.tap(find.text('Huỷ'));
        await tester.pumpAndSettle();

        // 3. When clipboard HAS an image, "Dán ảnh" is enabled and pastes into tray.
        clipboard.available = true;
        clipboard.data = ClipboardImageData(
          bytes: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]),
          filename: 'clipboard.jpg',
          mimeType: 'image/jpeg',
        );
        await tester.tap(find.byTooltip('Thêm nội dung'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-attach-image')));
        await tester.pumpAndSettle();
        expect(clipboard.hasImageCalls, 2);

        final enabledOpacity = tester.widget<Opacity>(
          find.descendant(of: pasteFinder, matching: find.byType(Opacity)),
        );
        expect(enabledOpacity.opacity, 1.0);

        await tester.tap(pasteFinder);
        await tester.pumpAndSettle();

        final attachments = container
            .read(chatPreferencesProvider(chatKey))
            .attachments;
        expect(attachments.length, 2);
        expect(attachments.last.filename, 'clipboard.jpg');
      },
    );
  });
}
