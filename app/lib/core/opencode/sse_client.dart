import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'opencode_event.dart';
import 'opencode_v2_adapter.dart';
import 'tunnel_http.dart';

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
    Map<String, String> headers = const {},
    this.endpoint = '/global/event',
    this.connectTimeout = const Duration(seconds: 5),
    // opencode sends `server.heartbeat` events, so a quiet stream is normal
    // during long tool runs or while the app was suspended. Keep this a slow
    // backstop: SSH keepalive already detects a dead tunnel sooner, and the
    // old 45s value tore healthy connections down after a short background.
    this.idleTimeout = const Duration(seconds: 120),
    this.retryDelay = backoffFor,
    this.reconnectAutomatically = true,
  }) : headers = Map.of(headers),
       _scope = TunnelHttpScope.forUrl(baseUrl);

  final Uri baseUrl;
  final Map<String, String> headers;
  String endpoint;
  final Duration connectTimeout;
  final Duration idleTimeout;
  final Duration Function(int attempt) retryDelay;
  final bool reconnectAutomatically;
  final TunnelHttpScope _scope;

  late final _controller = StreamController<OpencodeEvent>(
    onListen: () => _running = _run(),
    onCancel: _stop,
  );
  TunnelHttpOperation? _operation;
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
        TunnelHttpOperation? operation;
        var streaming = false;
        try {
          operation = _scope.open(exclusive: 'sse');
          _operation = operation;
          operation.http.connectionTimeout = connectTimeout;
          final response = await operation
              .bind(
                (() async {
                  final request = await operation!.open(
                    'GET',
                    baseUrl.resolve(endpoint),
                  );
                  request.headers.set(
                    HttpHeaders.acceptHeader,
                    'text/event-stream',
                  );
                  headers.forEach(request.headers.set);
                  return request.close();
                })(),
              )
              .timeout(connectTimeout);
          if (response.statusCode != HttpStatus.ok) {
            throw const HttpException('Không mở được SSE.');
          }
          if (_closed) break;
          if (reconnecting) _emit(const OpencodeEvent(type: 'reconnected'));
          reconnecting = false;
          final v2 = OpencodeV2EventAdapter();
          streaming = true;
          await for (final json in parseSse(response.timeout(idleTimeout))) {
            if (_closed) break;
            attempt = 0;
            final frames = json['data'] is Map && json['properties'] == null
                ? v2.convert(json)
                : [json];
            for (final frame in frames) {
              final event = OpencodeEvent.fromJson(frame);
              if (event.type.isNotEmpty) _emit(event);
            }
          }
          operation.close();
          if (!_closed && !_scope.closed && !operation.superseded) {
            _notifyTransportFailure();
          }
        } on TimeoutException {
          operation?.close();
          if (_closed || _scope.closed || operation?.superseded == true) {
            break;
          }
          // A quiet SSE stream without heartbeats is not a broken SSH tunnel;
          // SshKeepalive monitors tunnel health. Silently reopen the stream.
          // Managed clients, and requests that never got a response, must
          // report the loss instead of looping unnoticed.
          if (streaming && reconnectAutomatically) continue;
          _notifyTransportFailure();
        } catch (_) {
          operation?.close();
          // The app delegates to ConnectionManager; standalone clients may retry.
          if (!_closed && !_scope.closed && operation?.superseded != true) {
            _notifyTransportFailure();
          }
        } finally {
          operation?.close();
          _operation = null;
        }
        if (_closed ||
            !reconnectAutomatically ||
            _scope.closed ||
            operation?.superseded == true) {
          break;
        }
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
    _operation?.close();
    _retryTimer?.cancel();
    final wake = _retryWake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> close() async {
    _stop();
    await _running;
  }
}
