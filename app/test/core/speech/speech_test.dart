import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/speech/speech_service.dart';
import 'package:remote_cli/core/speech/speech_transcript.dart';

class _FakeSpeechEngine implements SpeechEngine {
  bool allowInit = true;
  int initCalls = 0;
  int listenCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;
  String? lastLocale;
  bool? lastOnDevice;

  void Function(String status)? _onStatus;
  void Function(String error, bool permanent)? _onError;
  void Function(String words, bool isFinal)? _onResult;
  void Function(double level)? _onSoundLevel;

  @override
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function(String error, bool permanent) onError,
  }) async {
    initCalls++;
    _onStatus = onStatus;
    _onError = onError;
    return allowInit;
  }

  @override
  Future<void> listen({
    required String localeId,
    required bool onDevice,
    required void Function(String words, bool isFinal) onResult,
    required void Function(double level) onSoundLevel,
  }) async {
    listenCalls++;
    lastLocale = localeId;
    lastOnDevice = onDevice;
    _onResult = onResult;
    _onSoundLevel = onSoundLevel;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }

  void emitResult(String words, {bool isFinal = false}) {
    _onResult?.call(words, isFinal);
  }

  void emitSoundLevel(double level) {
    _onSoundLevel?.call(level);
  }

  void emitStatus(String status) {
    _onStatus?.call(status);
  }

  void emitError(String error, {bool permanent = false}) {
    _onError?.call(error, permanent);
  }
}

void main() {
  group('speech_transcript', () {
    test('joins segments across sessions with a single space', () {
      final first = joinTranscriptSegments('', 'sửa lỗi');
      final second = joinTranscriptSegments(first, 'ở màn đăng nhập');
      expect(second, 'sửa lỗi ở màn đăng nhập');
    });

    test('does not duplicate partial text when finalized', () {
      const committed = 'sửa lỗi';
      final live = composeTranscriptText(
        committed: committed,
        partial: 'ở màn đăng nhập',
      );
      expect(live, 'sửa lỗi ở màn đăng nhập');

      final finalized = joinTranscriptSegments(committed, 'ở màn đăng nhập');
      final afterFinal = composeTranscriptText(
        committed: finalized,
        partial: '',
      );
      expect(afterFinal, 'sửa lỗi ở màn đăng nhập');
    });

    test('inserts text at cursor inside existing text and moves cursor after insertion', () {
      final res = insertTextAtCursor(
        originalText: 'Xin chào bạn!',
        selectionStart: 9,
        selectionEnd: 9,
        insertion: 'tất cả ',
      );
      expect(res.text, 'Xin chào tất cả bạn!');
      expect(res.cursorOffset, 16);
    });

    test('separates dictated words from the surrounding text', () {
      final res = insertTextAtCursor(
        originalText: 'Xin chàobạn',
        selectionStart: 8,
        selectionEnd: 8,
        insertion: 'tất cả',
      );
      expect(res.text, 'Xin chào tất cả bạn');
      expect(res.cursorOffset, 16);
    });

    test('adds no space before punctuation or after a line break', () {
      final res = insertTextAtCursor(
        originalText: 'Dòng một\n.',
        selectionStart: 9,
        selectionEnd: 9,
        insertion: 'hai',
      );
      expect(res.text, 'Dòng một\nhai.');
    });

    test('appends at end when selection is invalid (-1)', () {
      final res = insertTextAtCursor(
        originalText: 'Hello ',
        selectionStart: -1,
        selectionEnd: -1,
        insertion: 'world',
      );
      expect(res.text, 'Hello world');
      expect(res.cursorOffset, 11);
    });
  });

  group('SpeechSessionController', () {
    test(
      'automatically restarts engine when cut off mid-dictation and joins text',
      () async {
        final engine = _FakeSpeechEngine();
        final controller = SpeechSessionController(
          engine,
          restartDelay: Duration.zero,
        );
        addTearDown(controller.dispose);

        TextInsertionResult? latest;
        final started = await controller.start(
          localeId: 'vi-VN',
          silenceTimeout: const Duration(seconds: 4),
          initialText: '',
          selectionStart: 0,
          selectionEnd: 0,
          onTextChanged: (r) => latest = r,
          onCancelled: (_) {},
        );
        expect(started, isTrue);
        expect(engine.listenCalls, 1);
        expect(engine.lastOnDevice, isTrue);

        engine.emitResult('sửa lỗi', isFinal: true);
        expect(latest?.text, 'sửa lỗi');

        // Simulate iOS cutting off after ~1 min or pause.
        engine.emitStatus('done');
        await Future<void>.delayed(Duration.zero);
        expect(engine.listenCalls, 2);
        expect(controller.state.isListening, isTrue);

        engine.emitResult('ở màn đăng nhập', isFinal: false);
        expect(latest?.text, 'sửa lỗi ở màn đăng nhập');
        expect(controller.state.partialText, 'ở màn đăng nhập');

        engine.emitResult('ở màn đăng nhập', isFinal: true);
        expect(latest?.text, 'sửa lỗi ở màn đăng nhập');
        expect(controller.state.partialText, '');

        await controller.stop();
        expect(controller.state.isListening, isFalse);
        expect(latest?.text, 'sửa lỗi ở màn đăng nhập');
      },
    );

    test('stops automatically when silence exceeds threshold', () async {
      final engine = _FakeSpeechEngine();
      final controller = SpeechSessionController(
        engine,
        restartDelay: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.start(
        localeId: 'vi-VN',
        silenceTimeout: const Duration(milliseconds: 60),
        initialText: '',
        selectionStart: 0,
        selectionEnd: 0,
        onTextChanged: (_) {},
        onCancelled: (_) {},
      );
      expect(controller.state.isListening, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(controller.state.isListening, isFalse);
      expect(engine.stopCalls, greaterThanOrEqualTo(1));
    });

    test('cancel restores original input text and cursor', () async {
      final engine = _FakeSpeechEngine();
      final controller = SpeechSessionController(
        engine,
        restartDelay: Duration.zero,
      );
      addTearDown(controller.dispose);

      TextInsertionResult? latest;
      TextInsertionResult? restored;
      await controller.start(
        localeId: 'vi-VN',
        silenceTimeout: const Duration(seconds: 4),
        initialText: 'đoạn đầu cuối',
        selectionStart: 9,
        selectionEnd: 9,
        onTextChanged: (r) => latest = r,
        onCancelled: (r) => restored = r,
      );

      engine.emitResult('giữa ', isFinal: false);
      expect(latest?.text, 'đoạn đầu giữa cuối');

      await controller.cancel();
      expect(controller.state.isListening, isFalse);
      expect(restored?.text, 'đoạn đầu cuối');
      expect(restored?.cursorOffset, 9);
      expect(engine.cancelCalls, 1);
    });

    test(
      'sets permissionDenied and does not re-prompt repeatedly when denied',
      () async {
        final engine = _FakeSpeechEngine()..allowInit = false;
        final controller = SpeechSessionController(
          engine,
          restartDelay: Duration.zero,
        );
        addTearDown(controller.dispose);

        final first = await controller.start(
          localeId: 'vi-VN',
          silenceTimeout: const Duration(seconds: 4),
          initialText: '',
          selectionStart: 0,
          selectionEnd: 0,
          onTextChanged: (_) {},
          onCancelled: (_) {},
        );
        expect(first, isFalse);
        expect(controller.state.permissionDenied, isTrue);
        expect(controller.state.error, isNotNull);
        expect(engine.initCalls, 1);

        // Calling start again while denied should not re-trigger OS prompt.
        final second = await controller.start(
          localeId: 'vi-VN',
          silenceTimeout: const Duration(seconds: 4),
          initialText: '',
          selectionStart: 0,
          selectionEnd: 0,
          onTextChanged: (_) {},
          onCancelled: (_) {},
        );
        expect(second, isFalse);
        expect(engine.initCalls, 1);
      },
    );
  });
}
