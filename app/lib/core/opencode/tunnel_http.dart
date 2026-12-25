import 'dart:async';
import 'dart:io';

// Shared by API calls and SSE. Closing a connection cancels every request that
// owns its URL, including an SSE client retained by an offscreen provider.
class TunnelHttpScope {
  static final _scopes = <String, TunnelHttpScope>{};

  static TunnelHttpScope forUrl(Uri url) =>
      _scopes.putIfAbsent(url.origin, TunnelHttpScope.new);

  final _operations = <TunnelHttpOperation>{};
  bool closed = false;

  TunnelHttpOperation open({String? exclusive}) {
    if (closed) throw const HttpException('Kết nối đã đóng.');
    if (exclusive != null) {
      for (final operation in _operations.toList()) {
        if (operation.exclusive == exclusive) {
          operation.superseded = true;
          operation.close();
        }
      }
    }
    final operation = TunnelHttpOperation._(this, exclusive);
    _operations.add(operation);
    return operation;
  }

  void close() {
    closed = true;
    for (final operation in _operations.toList()) {
      operation.close();
    }
    _scopes.removeWhere((_, scope) => identical(scope, this));
  }
}

class TunnelHttpOperation {
  TunnelHttpOperation._(this._scope, this.exclusive);

  final TunnelHttpScope _scope;
  final String? exclusive;
  // Dart negotiates gzip and decompresses the response stream, including
  // responses replayed byte-for-byte by ConnectionForwarder.
  final http = HttpClient()
    ..autoUncompress = true
    ..findProxy = (_) => 'DIRECT';
  final _cancelled = Completer<Never>();
  HttpClientRequest? _request;
  bool closed = false;
  bool superseded = false;

  Future<T> bind<T>(Future<T> operation) =>
      Future.any([operation, _cancelled.future]);

  Future<HttpClientRequest> open(String method, Uri url) async {
    if (closed) throw const HttpException('Đã huỷ yêu cầu.');
    final request = await http.openUrl(method, url);
    _request = request;
    if (closed) {
      request.abort();
      throw const HttpException('Đã huỷ yêu cầu.');
    }
    // HTTP responses and SSE cannot reuse a socket across connection attempts.
    request.persistentConnection = false;
    request.followRedirects = false;
    return request;
  }

  void close() {
    if (closed) return;
    closed = true;
    _request?.abort();
    http.close(force: true);
    _scope._operations.remove(this);
    // A listener is installed before IO starts (also for connect cancellation).
    _cancelled.completeError(const HttpException('Đã huỷ yêu cầu.'));
  }
}
