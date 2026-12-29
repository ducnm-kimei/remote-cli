import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'speech_transcript.dart';

const supportedSpeechLocales = ['vi-VN', 'en-US'];
const defaultSpeechLocale = 'vi-VN';
const defaultSpeechSilenceSeconds = 4;
const minSpeechSilenceSeconds = 2;
const maxSpeechSilenceSeconds = 10;

/// Abstraction over platform speech recognition for unit testing.
abstract interface class SpeechEngine {
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function(String error, bool permanent) onError,
  });

  Future<void> listen({
    required String localeId,
    required bool onDevice,
    required void Function(String words, bool isFinal) onResult,
    required void Function(double level) onSoundLevel,
  });

  Future<void> stop();
  Future<void> cancel();
}

/// Real device implementation backed by `speech_to_text` (Apple Speech /
/// Android SpeechRecognizer). Prefers on-device recognition when supported.
class PlatformSpeechEngine implements SpeechEngine {
  PlatformSpeechEngine([SpeechToText? speech])
    : _speech = speech ?? SpeechToText();

  final SpeechToText _speech;

  @override
  Future<bool> initialize({
    required void Function(String status) onStatus,
    required void Function(String error, bool permanent) onError,
  }) => _speech.initialize(
    onStatus: onStatus,
    onError: (err) => onError(err.errorMsg, err.permanent),
  );

  @override
  Future<void> listen({
    required String localeId,
    required bool onDevice,
    required void Function(String words, bool isFinal) onResult,
    required void Function(double level) onSoundLevel,
  }) => _speech.listen(
    onResult: (res) => onResult(res.recognizedWords, res.finalResult),
    onSoundLevelChange: onSoundLevel,
    listenOptions: SpeechListenOptions(
      localeId: localeId,
      onDevice: onDevice,
      listenMode: ListenMode.dictation,
      partialResults: true,
      cancelOnError: false,
    ),
  );

  @override
  Future<void> stop() => _speech.stop();

  @override
  Future<void> cancel() => _speech.cancel();
}

final speechEngineProvider = Provider<SpeechEngine>(
  (ref) => PlatformSpeechEngine(),
);

class SpeechSessionState {
  const SpeechSessionState({
    this.isListening = false,
    this.localeId = defaultSpeechLocale,
    this.committedText = '',
    this.partialText = '',
    this.soundLevel = 0,
    this.elapsed = Duration.zero,
    this.permissionDenied = false,
    this.error,
  });

  final bool isListening;
  final String localeId;
  final String committedText;
  final String partialText;
  final double soundLevel;
  final Duration elapsed;
  final bool permissionDenied;
  final String? error;

  String get fullText =>
      composeTranscriptText(committed: committedText, partial: partialText);

  SpeechSessionState copyWith({
    bool? isListening,
    String? localeId,
    String? committedText,
    String? partialText,
    double? soundLevel,
    Duration? elapsed,
    bool? permissionDenied,
    String? error,
    bool clearError = false,
  }) => SpeechSessionState(
    isListening: isListening ?? this.isListening,
    localeId: localeId ?? this.localeId,
    committedText: committedText ?? this.committedText,
    partialText: partialText ?? this.partialText,
    soundLevel: soundLevel ?? this.soundLevel,
    elapsed: elapsed ?? this.elapsed,
    permissionDenied: permissionDenied ?? this.permissionDenied,
    error: clearError ? null : (error ?? this.error),
  );
}

/// Manages a continuous dictation session that automatically restarts when iOS
/// or Android cuts off after ~1 minute or a brief pause, stopping only when
/// the user stops/cancels or silence exceeds [silenceTimeout].
class SpeechSessionController extends ChangeNotifier {
  SpeechSessionController(
    this._engine, {
    this.restartDelay = const Duration(milliseconds: 120),
    this.preferOnDevice = true,
  });

  final SpeechEngine _engine;
  final Duration restartDelay;
  final bool preferOnDevice;

  SpeechSessionState _state = const SpeechSessionState();
  SpeechSessionState get state => _state;

  bool _initialized = false;
  bool _userStopped = false;
  bool _restarting = false;
  bool _onDeviceFallback = false;
  bool _disposed = false;
  int _sessionGen = 0;

  Duration _silenceTimeout = const Duration(
    seconds: defaultSpeechSilenceSeconds,
  );
  Timer? _silenceTimer;
  Timer? _elapsedTimer;
  Timer? _restartTimer;
  DateTime? _startedAt;

  String _initialText = '';
  int _initialSelectionStart = 0;
  int _initialSelectionEnd = 0;

  void Function(TextInsertionResult result)? _onTextChanged;
  void Function(TextInsertionResult result)? _onCancelled;

  void _emit(SpeechSessionState next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
  }

  /// Starts listening and inserting dictated text at `[selectionStart, selectionEnd]`
  /// inside [initialText].
  Future<bool> start({
    required String localeId,
    required Duration silenceTimeout,
    required String initialText,
    required int selectionStart,
    required int selectionEnd,
    required void Function(TextInsertionResult result) onTextChanged,
    required void Function(TextInsertionResult result) onCancelled,
  }) async {
    if (_state.isListening) return true;
    if (_state.permissionDenied) {
      // Do not keep re-prompting once permission was denied in this session.
      return false;
    }

    _silenceTimeout = silenceTimeout;
    _initialText = initialText;
    _initialSelectionStart = selectionStart;
    _initialSelectionEnd = selectionEnd;
    _onTextChanged = onTextChanged;
    _onCancelled = onCancelled;
    _userStopped = false;
    _restarting = false;
    _onDeviceFallback = false;
    _sessionGen++;

    if (!_initialized) {
      final ok = await _engine.initialize(
        onStatus: _handleStatus,
        onError: _handleError,
      );
      if (!ok) {
        _emit(
          _state.copyWith(
            isListening: false,
            permissionDenied: true,
            error: 'Chưa được cấp quyền micro hoặc nhận dạng giọng nói. Hãy mở Cài đặt để bật quyền.',
          ),
        );
        return false;
      }
      _initialized = true;
    }

    _startedAt = DateTime.now();
    _emit(
      SpeechSessionState(
        isListening: true,
        localeId: supportedSpeechLocales.contains(localeId)
            ? localeId
            : defaultSpeechLocale,
      ),
    );
    _startTimers();
    await _beginEngineListen(_sessionGen);
    return true;
  }

  Future<void> _beginEngineListen(int gen) async {
    if (_disposed ||
        _userStopped ||
        gen != _sessionGen ||
        !_state.isListening) {
      return;
    }
    try {
      await _engine.listen(
        localeId: _state.localeId,
        onDevice: preferOnDevice && !_onDeviceFallback,
        onResult: (words, isFinal) => _handleResult(gen, words, isFinal),
        onSoundLevel: (level) => _handleSoundLevel(gen, level),
      );
    } catch (_) {
      if (preferOnDevice && !_onDeviceFallback) {
        _onDeviceFallback = true;
        try {
          await _engine.listen(
            localeId: _state.localeId,
            onDevice: false,
            onResult: (words, isFinal) => _handleResult(gen, words, isFinal),
            onSoundLevel: (level) => _handleSoundLevel(gen, level),
          );
          return;
        } catch (_) {}
      }
      await stop();
    }
  }

  void _handleResult(int gen, String words, bool isFinal) {
    if (_disposed ||
        _userStopped ||
        gen != _sessionGen ||
        !_state.isListening) {
      return;
    }
    _resetSilenceTimer();
    if (isFinal) {
      final nextCommitted = joinTranscriptSegments(_state.committedText, words);
      _emit(_state.copyWith(committedText: nextCommitted, partialText: ''));
    } else {
      _emit(_state.copyWith(partialText: words));
    }
    _notifyText();
  }

  void _handleSoundLevel(int gen, double level) {
    if (_disposed ||
        _userStopped ||
        gen != _sessionGen ||
        !_state.isListening) {
      return;
    }
    // Normalize typical dB range (-2..10) into 0..1 for waveform bars.
    final normalized = ((level + 2.0) / 12.0).clamp(0.0, 1.0);
    _emit(_state.copyWith(soundLevel: normalized));
  }

  void _handleStatus(String status) {
    if (_disposed || _userStopped || !_state.isListening) return;
    if (status == 'done' || status == 'notListening') {
      _commitPartialAndRestart();
    }
  }

  void _handleError(String error, bool permanent) {
    if (_disposed || _userStopped || !_state.isListening) return;
    final lower = error.toLowerCase();
    if (lower.contains('permission') ||
        lower.contains('not_authorized') ||
        lower.contains('denied')) {
      _userStopped = true;
      _cancelTimers();
      _emit(
        _state.copyWith(
          isListening: false,
          permissionDenied: true,
          error: 'Chưa được cấp quyền micro hoặc nhận dạng giọng nói. Hãy mở Cài đặt để bật quyền.',
        ),
      );
      return;
    }
    if (preferOnDevice &&
        !_onDeviceFallback &&
        (lower.contains('on_device') ||
            lower.contains('language') ||
            lower.contains('unsupported'))) {
      _onDeviceFallback = true;
      _commitPartialAndRestart();
      return;
    }
    if (!permanent ||
        lower.contains('speech_timeout') ||
        lower.contains('no_match')) {
      _commitPartialAndRestart();
    }
  }

  void _commitPartialAndRestart() {
    if (_restarting || _userStopped || !_state.isListening || _disposed) return;
    _restarting = true;
    final gen = _sessionGen;

    if (_state.partialText.trim().isNotEmpty) {
      final nextCommitted = joinTranscriptSegments(
        _state.committedText,
        _state.partialText,
      );
      _emit(_state.copyWith(committedText: nextCommitted, partialText: ''));
      _notifyText();
    }

    _restartTimer?.cancel();
    if (restartDelay == Duration.zero) {
      _restarting = false;
      unawaited(_beginEngineListen(gen));
    } else {
      _restartTimer = Timer(restartDelay, () {
        _restarting = false;
        unawaited(_beginEngineListen(gen));
      });
    }
  }

  Future<void> toggleLocale() async {
    if (!_state.isListening || _disposed) return;
    final nextLocale = _state.localeId == 'vi-VN' ? 'en-US' : 'vi-VN';
    if (_state.partialText.trim().isNotEmpty) {
      final nextCommitted = joinTranscriptSegments(
        _state.committedText,
        _state.partialText,
      );
      _emit(
        _state.copyWith(
          localeId: nextLocale,
          committedText: nextCommitted,
          partialText: '',
        ),
      );
      _notifyText();
    } else {
      _emit(_state.copyWith(localeId: nextLocale));
    }
    _restarting = true;
    _sessionGen++;
    final gen = _sessionGen;
    try {
      await _engine.stop();
    } catch (_) {}
    _restarting = false;
    _resetSilenceTimer();
    await _beginEngineListen(gen);
  }

  Future<void> stop() async {
    if (!_state.isListening && !_restarting) return;
    _userStopped = true;
    _restarting = false;
    _sessionGen++;
    _cancelTimers();

    final finalCommitted = _state.partialText.trim().isNotEmpty
        ? joinTranscriptSegments(_state.committedText, _state.partialText)
        : _state.committedText;

    _emit(
      _state.copyWith(
        isListening: false,
        committedText: finalCommitted,
        partialText: '',
        soundLevel: 0,
      ),
    );
    _notifyText();
    try {
      await _engine.stop();
    } catch (_) {}
  }

  Future<void> cancel() async {
    _userStopped = true;
    _restarting = false;
    _sessionGen++;
    _cancelTimers();

    _emit(
      _state.copyWith(
        isListening: false,
        committedText: '',
        partialText: '',
        soundLevel: 0,
        elapsed: Duration.zero,
      ),
    );
    final restored = TextInsertionResult(
      text: _initialText,
      cursorOffset: _initialSelectionEnd.clamp(0, _initialText.length),
    );
    _onCancelled?.call(restored);
    try {
      await _engine.cancel();
    } catch (_) {}
  }

  /// Clears a remembered permission denial (e.g. after returning from OS Settings).
  void clearPermissionDenied() {
    if (!_state.permissionDenied) return;
    _initialized = false;
    _emit(_state.copyWith(permissionDenied: false, clearError: true));
  }

  void _notifyText() {
    final result = insertTextAtCursor(
      originalText: _initialText,
      selectionStart: _initialSelectionStart,
      selectionEnd: _initialSelectionEnd,
      insertion: _state.fullText,
    );
    _onTextChanged?.call(result);
  }

  void _startTimers() {
    _cancelTimers();
    _resetSilenceTimer();
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed || !_state.isListening || _startedAt == null) return;
      _emit(_state.copyWith(elapsed: DateTime.now().difference(_startedAt!)));
    });
  }

  void _resetSilenceTimer() {
    _silenceTimer?.cancel();
    _silenceTimer = Timer(_silenceTimeout, () {
      if (_disposed || !_state.isListening) return;
      unawaited(stop());
    });
  }

  void _cancelTimers() {
    _silenceTimer?.cancel();
    _silenceTimer = null;
    _elapsedTimer?.cancel();
    _elapsedTimer = null;
    _restartTimer?.cancel();
    _restartTimer = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelTimers();
    super.dispose();
  }
}
