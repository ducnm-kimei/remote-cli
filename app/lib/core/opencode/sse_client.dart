import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'opencode_event.dart';

// LineSplitter and the streaming UTF-8 decoder retain partial lines/code points.
Stream<Map<String, dynamic>> parseSse(Stream<List<int>> bytes) async* {
  var data = <String>[];
  await for (final line
      in bytes.transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.isEmpty) {
      if (data.isNotEmpty) {
        try {
          final value = jsonDecode(data.join('\n'));
          if (value is Map<String, dynamic>) yield value;
        } on FormatException {
          // Ignore malformed frames without losing subsequent events.
        }
      }
      data = [];
    } else if (line == 'data') {
      data.add('');
    } else if (line.startsWith('data:')) {
      final value = line.substring(5);
      data.add(value.startsWith(' ') ? value.substring(1) : value);
    }
  }
  // An event without its terminating blank line is discarded at EOF.
}

class SseClient {
  SseClient({
    required this.baseUrl,
    this.connectTimeout = const Duration(seconds: 5),
    this.idleTimeout = const Duration(seconds: 45),
    this.retryDelay = backoffFor,
    this.reconnectAutomatically = true,
  });

  final Uri baseUrl;
  final Duration connectTimeout;
  final Duration idleTimeout;
  final Duration Function(int attempt) retryDelay;
  final bool reconnectAutomatically;

  late final _controller = StreamController<OpencodeEvent>(
    onListen: () => _running = _run(),
    onCancel: _stop,
  );
  HttpClient? _http;
  Timer? _retryTimer;
  Completer<void>? _retryWake;
  Future<void>? _running;
  bool _closed = false;
  void Function()? onTransportFailure;

  Stream<OpencodeEvent> get events => _controller.stream;

  static Duration backoffFor(int attempt) =>
      Duration(seconds: const [1, 2, 5, 10][attempt.clamp(0, 3)]);

  Future<void> _run() async {
    var attempt = 0;
    var reconnecting = false;
    try {
      while (!_closed) {
        final http = HttpClient()
          ..connectionTimeout = connectTimeout
          ..findProxy = (_) => 'DIRECT';
        _http = http;
        try {
          final request = await http
              .getUrl(baseUrl.resolve('/global/event'))
              .timeout(connectTimeout);
          request.followRedirects = false;
          request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
          final response = await request.close().timeout(connectTimeout);
          if (response.statusCode != HttpStatus.ok) {
            throw const HttpException('Không mở được SSE.');
          }
          if (_closed) break;
          if (reconnecting) _emit(const OpencodeEvent(type: 'reconnected'));
          reconnecting = false;
          await for (final json in parseSse(response.timeout(idleTimeout))) {
            if (_closed) break;
            attempt = 0;
            final event = OpencodeEvent.fromJson(json);
            if (event.type.isNotEmpty) _emit(event);
          }
          if (!_closed) _notifyTransportFailure();
        } catch (_) {
          // The app delegates to ConnectionManager; standalone clients may retry.
          if (!_closed) _notifyTransportFailure();
        } finally {
          http.close(force: true);
          _http = null;
        }
        if (_closed || !reconnectAutomatically) break;
        reconnecting = true;
        _emit(const OpencodeEvent(type: 'reconnecting'));
        final wake = Completer<void>();
        _retryWake = wake;
        _retryTimer = Timer(retryDelay(attempt++), wake.complete);
        await wake.future;
        _retryTimer = null;
        _retryWake = null;
      }
    } finally {
      unawaited(_controller.close());
    }
  }

  void _emit(OpencodeEvent event) {
    if (!_closed) _controller.add(event);
  }

  void _notifyTransportFailure() {
    try {
      onTransportFailure?.call();
    } catch (_) {
      // A monitoring callback must not stop the stream from being closed.
    }
  }

  void _stop() {
    _closed = true;
    _http?.close(force: true);
    _retryTimer?.cancel();
    final wake = _retryWake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> close() async {
    _stop();
    await _running;
  }
}
