import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../ssh/ssh_connector.dart';
import 'ssh_path.dart';

export 'ssh_path.dart';

/// Classification happens before opening a channel, so every HTTP client,
/// including native OpenCode, uses the same two independently monitored paths.
bool urgentHttpRequest(String method, String target) {
  final rawPath = Uri.parse(target).path;
  final path = rawPath.startsWith('/api/') ? rawPath.substring(4) : rawPath;
  if (const {
    '/events',
    '/event',
    '/global/event',
    '/global/health',
    '/health',
    '/permission',
    '/permissions',
    '/permission/request',
    '/question',
    '/form',
    '/bypass-permissions',
    '/session/status',
    '/session/active',
  }.contains(path)) {
    return true;
  }
  if (RegExp(r'^/(permission|permissions|question)/[^/]+/(reply|reject)$')
      .hasMatch(path)) {
    return true;
  }
  if (RegExp(
    r'^/sessions?/[^/]+/(prompt|prompt_async|abort|interrupt|view|automation)$',
  ).hasMatch(path)) {
    return true;
  }
  if (RegExp(r'^/session/[^/]+/(permission|form)(/[^/]+(/reply)?)?$')
      .hasMatch(path)) {
    return true;
  }
  return method == 'GET' &&
      RegExp(r'^/sessions?/[^/]+$').hasMatch(path) &&
      !path.endsWith('/disk');
}

class DualSshConnection
    implements
        SshConnection,
        SshHealthProbe,
        RemoteStreamExecutor,
        RemoteSftpConnection,
        SshPtyConnection {
  DualSshConnection({
    required SshConnection initial,
    required Future<SshConnection> Function(ConnectionCancellation) connect,
    required void Function() onChange,
    required void Function(SshPathEvent) onEvent,
  }) {
    urgent = SshPath(
      kind: SshPathKind.urgent,
      initial: initial,
      connect: connect,
      onChange: onChange,
      onEvent: onEvent,
      beforeRetire: _primeEvents,
      drain: _drain,
    );
    bulk = SshPath(
      kind: SshPathKind.bulk,
      connect: connect,
      onChange: onChange,
      onEvent: onEvent,
      drain: _drain,
    );
  }

  late final SshPath urgent;
  late final SshPath bulk;
  final _done = Completer<void>();
  final _channels = <_RoutedChannel>{};
  final _primed = <(String, int, String), _PrimedEvents>{};
  bool _ready = false;
  bool _closed = false;

  Future<void> _primeEvents(SshConnection next) async {
    await Future.wait([
      for (final channel in _channels.toList())
        if (channel._sse && !channel._closed)
          () async {
            channel._handoff = true;
            _PrimedEvents? primed;
            try {
              final remote = await next
                  .forwardLocal(channel.host, channel.port)
                  .timeout(const Duration(seconds: 30));
              primed = _PrimedEvents(remote);
              remote.sink.add(channel._request);
              await primed.ready.future.timeout(const Duration(seconds: 30));
              if (_closed || !identical(urgent.active, next)) {
                primed.destroy();
                return;
              }
              _primed.remove(channel._eventKey)?.destroy();
              _primed[channel._eventKey] = primed;
            } catch (_) {
              primed?.destroy();
            }
          }(),
    ]);
  }

  /// A request that cannot be replayed (a prompt, an upload) finishes on the
  /// socket that carries it before that socket is retired.
  Future<void> _drain(SshConnection previous) => Future.wait([
    for (final channel in _channels)
      if (!channel._replay &&
          !channel._sse &&
          identical(channel._ssh, previous))
        channel._finished.future,
  ]).timeout(drainTimeout, onTimeout: () => const []);

  static const drainTimeout = Duration(seconds: 30);

  void startBulk() {
    _ready = true;
    bulk.startBulk();
  }

  SshPath pathFor(bool priority) =>
      !priority && _ready && bulk.active != null && !bulk.lost ? bulk : urgent;
  SshConnection get _background =>
      pathFor(false).active ??
      (throw const SocketException('Đường SSH chưa sẵn sàng.'));

  @override
  Future<void> get done => _done.future;
  @override
  Future<void> ping() async {
    final ssh = urgent.active;
    if (ssh == null) throw const SocketException('SSH đang nối lại.');
    await ssh.probe().timeout(SshPath.verifyTimeout);
    urgent.received(ssh);
  }

  @override
  Future<SshForwardChannel> forwardLocal(String host, int port) async {
    if (_closed) throw const SocketException('SSH đã đóng.');
    final channel = _RoutedChannel(this, host, port);
    _channels.add(channel);
    return channel;
  }

  /// Direct unbuffered TCP forwarding for HTTP/1.1 keep-alive and WebSockets
  /// (used by dev server port preview, bypassing HTTP replay buffering).
  Future<SshForwardChannel> forwardRawLocal(String host, int port) {
    if (_closed) throw const SocketException('SSH đã đóng.');
    return _background.forwardLocal(host, port);
  }

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) => _background.exec(command, timeout: timeout);
  @override
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
  }) => _background.execStreaming(
    command,
    timeout: timeout,
    stdin: stdin,
    onOutput: onOutput,
  );
  @override
  Future<RemoteSftp> openSftp() => _background.openRemoteSftp();
  @override
  Future<SshPtySession> openPty(
    String command, {
    int width = 120,
    int height = 40,
    String term = 'xterm-256color',
  }) async {
    if (_closed) throw const SocketException('SSH đã đóng.');
    final path = pathFor(false);
    final connection = path.active;
    if (connection == null || path.lost) {
      throw const SocketException('SSH đang nối lại.');
    }
    final session = await connection.openInteractive(
      command,
      width: width,
      height: height,
      term: term,
    );
    if (_closed || path.lost || !identical(path.active, connection)) {
      await session.close();
      throw const SocketException('Đường SSH đã thay đổi.');
    }
    // Unlike replayable HTTP reads, a PTY belongs to exactly one transport.
    return _BoundPtySession(session, connection, path);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final channel in _channels.toList()) {
      channel.destroy();
    }
    for (final primed in _primed.values) {
      primed.destroy();
    }
    _primed.clear();
    await Future.wait([urgent.close(), bulk.close()]);
    _done.complete();
  }
}

class _BoundPtySession implements SshResizablePtySession, SshPtyTransport {
  _BoundPtySession(this.session, SshConnection connection, SshPath path) {
    _changes = path.changes.stream.listen((_) {
      if (path.lost || !identical(path.active, connection)) _lost();
    });
    unawaited(
      connection.done.then<void>(
        (_) => _lost(),
        onError: (Object _) => _lost(),
      ),
    );
  }

  final SshPtySession session;
  final _transport = Completer<void>();
  late final StreamSubscription<void> _changes;
  bool _closed = false;

  void _lost() {
    if (_closed) return;
    _transport.complete();
    unawaited(close().catchError((Object _) {}));
  }

  @override
  Future<void> get transportDone => _transport.future;
  @override
  Stream<List<int>> get output => session.output;
  @override
  Future<int> get exitCode =>
      Future.any([session.exitCode, transportDone.then((_) => -1)]);
  @override
  Future<void> write(List<int> bytes) => session.write(bytes);
  @override
  Future<void> resize(int width, int height) async {
    final resizable = session;
    if (resizable is SshResizablePtySession) {
      await resizable.resize(width, height);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final cancelled = _changes.cancel();
    await session.close();
    await cancelled;
  }
}

class _RoutedChannel implements SshForwardChannel {
  _RoutedChannel(this.owner, this.host, this.port) {
    _input.stream.listen(
      _accept,
      onDone: () {},
      onError: (Object error) => _fail(error),
    );
  }
  final DualSshConnection owner;
  final String host;
  final int port;
  final _input = StreamController<List<int>>(sync: true);
  final _output = StreamController<List<int>>(sync: true);
  final _request = <int>[];
  final _response = <List<int>>[];
  final _changes = <StreamSubscription<void>>[];
  SshForwardChannel? _channel;
  StreamSubscription<List<int>>? _remote;
  bool _closed = false;
  bool _started = false;
  bool _priority = false;
  bool _read = false;
  bool _replay = false;
  bool _sse = false;
  bool _handoff = false;
  String _target = '';
  (String, int, String) get _eventKey => (host, port, _target);
  int _epoch = 0;

  @override
  Stream<List<int>> get stream => _output.stream;
  @override
  StreamSink<List<int>> get sink => _input.sink;

  void _accept(List<int> bytes) {
    if (_closed) return;
    if (_started) {
      _channel?.sink.add(bytes);
      return;
    }
    _request.addAll(bytes);
    final header = latin1.decode(_request, allowInvalid: true);
    final boundary = header.indexOf('\r\n\r\n');
    if (boundary < 0) {
      if (_request.length > 65536) {
        _fail(const HttpException('HTTP header quá lớn.'));
      }
      return;
    }
    final first = header.substring(0, header.indexOf('\r\n')).split(' ');
    if (first.length != 3) {
      _fail(const HttpException('HTTP không hợp lệ.'));
      return;
    }
    final length =
        int.tryParse(
          RegExp(
                r'content-length:\s*(\d+)',
                caseSensitive: false,
              ).firstMatch(header.substring(0, boundary))?.group(1) ??
              '0',
        ) ??
        0;
    if (RegExp(
      r'transfer-encoding:\s*chunked',
      caseSensitive: false,
    ).hasMatch(header.substring(0, boundary))) {
      if (!_completeChunks(boundary + 4)) return;
    } else if (_request.length < boundary + 4 + length) {
      return;
    }
    _started = true;
    final method = first[0];
    _target = first[1];
    final rawPath = Uri.parse(first[1]).path;
    final path = rawPath.startsWith('/api/') ? rawPath.substring(4) : rawPath;
    _priority = urgentHttpRequest(method, first[1]);
    _sse = const {'/events', '/event', '/global/event'}.contains(path);
    _read = method == 'GET' && !_sse;
    _replay =
        _read ||
        RegExp(r'^/(permissions?|question)/[^/]+/(reply|reject)$')
            .hasMatch(path) ||
        RegExp(r'^/session/[^/]+/(permission|form)/[^/]+(/reply)?$')
            .hasMatch(path);
    // Prompts are never replayed here. The durable outbox already owns their
    // identity, confirmation and uncertain-delivery policy.
    for (final lane in [owner.urgent, owner.bulk]) {
      _changes.add(
        lane.changes.stream.listen((_) {
          if (_closed) return;
          // A bulk transition must never disturb an urgent channel.
          if (_priority && lane.kind == SshPathKind.bulk) return;
          if (!identical(_path, lane)) {
            // An optional bulk connection becoming ready only migrates reads;
            // a mutation already using the fallback must finish on that socket.
            if (_priority || lane.kind != SshPathKind.bulk || !_replay) return;
          }
          if (_sse) {
            destroy();
          } else if (_replay) {
            unawaited(_open());
          }
          // Anything else stays on its socket; see [DualSshConnection._drain].
        }),
      );
    }
    unawaited(_open());
  }

  bool _completeChunks(int offset) {
    final data = latin1.decode(_request, allowInvalid: true);
    while (true) {
      final end = data.indexOf('\r\n', offset);
      if (end < 0) return false;
      final size = int.tryParse(
        data.substring(offset, end).split(';').first,
        radix: 16,
      );
      if (size == null || size < 0) {
        _fail(const HttpException('HTTP chunk không hợp lệ.'));
        return false;
      }
      offset = end + 2;
      if (size == 0) {
        return data.startsWith('\r\n', offset) ||
            data.indexOf('\r\n\r\n', offset) >= 0;
      }
      if (data.length < offset + size + 2) return false;
      offset += size + 2;
    }
  }

  SshPath? _path;
  SshConnection? _ssh;
  final _finished = Completer<void>();
  Future<void> _open() async {
    final epoch = ++_epoch;
    _channel?.destroy();
    unawaited(_remote?.cancel());
    _response.clear();
    _path = owner.pathFor(_priority);
    final ssh = _path!.active;
    if (ssh == null) {
      _fail(const SocketException('SSH đang nối lại.'));
      return;
    }
    try {
      final primed = _sse ? owner._primed.remove(_eventKey) : null;
      final channel = primed ?? await ssh.forwardLocal(host, port);
      if (_closed || epoch != _epoch) {
        channel.destroy();
        return;
      }
      _channel = channel;
      _ssh = ssh;
      _remote = channel.stream.listen(
        (bytes) {
          if (_closed || epoch != _epoch) return;
          if (_sse && _handoff) return;
          _path!.received(ssh);
          // Retain reads until EOF so a partial HTTP response can be safely
          // discarded and read again when its path is replaced.
          if (_replay) {
            _response.add(bytes);
          } else {
            _output.add(bytes);
          }
        },
        onDone: () {
          if (_closed || epoch != _epoch) return;
          scheduleMicrotask(() {
            if (_closed || epoch != _epoch) return;
            if (_replay && _path?.active == null && _path?.recovering == true) {
              return;
            }
            for (final bytes in _response) {
              _output.add(bytes);
            }
            destroy();
          });
        },
        onError: (Object error) {
          if (!_closed &&
              epoch == _epoch &&
              !(_replay && _path?.active == null)) {
            _fail(error);
          }
        },
      );
      if (primed == null) channel.sink.add(_request);
    } catch (error) {
      if (!_closed && epoch == _epoch) _fail(error);
    }
  }

  void _fail(Object error) {
    if (_closed) return;
    _output.addError(error);
    destroy();
  }

  @override
  void destroy() {
    if (_closed) return;
    _closed = true;
    _epoch++;
    _channel?.destroy();
    unawaited(_remote?.cancel());
    for (final subscription in _changes) {
      unawaited(subscription.cancel());
    }
    owner._channels.remove(this);
    _finished.complete();
    _response.clear();
    unawaited(_output.close());
  }
}

/// Subscribe on the winning SSH before retiring the previous SSE. Buffer from
/// the new EventBus subscription until the existing HTTP client reopens /events.
class _PrimedEvents implements SshForwardChannel {
  _PrimedEvents(this.channel) {
    _subscription = channel.stream.listen(
      (bytes) {
        if (_closed) return;
        _output.add(bytes);
        if (!ready.isCompleted) {
          _headers.addAll(bytes);
          final header = latin1.decode(_headers, allowInvalid: true);
          if (header.contains('\r\n\r\n')) {
            if (RegExp(r'^HTTP/1\.[01] 200 ').hasMatch(header)) {
              ready.complete();
            } else {
              ready.completeError(const HttpException('SSE chưa sẵn sàng.'));
            }
            _headers.clear();
          }
        }
      },
      onDone: () {
        if (!ready.isCompleted) {
          ready.completeError(const HttpException('SSE đã đóng.'));
        }
        unawaited(_output.close());
      },
      onError: (Object error) {
        if (!ready.isCompleted) ready.completeError(error);
        _output.addError(error);
      },
    );
  }
  final SshForwardChannel channel;
  final ready = Completer<void>();
  final _output = StreamController<List<int>>();
  final _headers = <int>[];
  late final StreamSubscription<List<int>> _subscription;
  bool _closed = false;
  @override
  Stream<List<int>> get stream => _output.stream;
  @override
  StreamSink<List<int>> get sink => channel.sink;
  @override
  void destroy() {
    if (_closed) return;
    _closed = true;
    channel.destroy();
    unawaited(_subscription.cancel());
    unawaited(_output.close());
  }
}
