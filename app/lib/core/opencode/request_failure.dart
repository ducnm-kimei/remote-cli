import 'dart:async';
import 'dart:io';

import '../bridge/models.dart';
import 'opencode_client.dart';

// Never retain the original exception: its message may contain a response body,
// URL, headers or credentials. Only these categories are safe for diagnostics.
class OpencodeRequestFailure implements Exception {
  const OpencodeRequestFailure({
    required this.endpoint,
    required this.kind,
    required this.attempts,
    this.statusCode,
  });

  final String endpoint;
  final String kind;
  final int attempts;
  final int? statusCode;

  factory OpencodeRequestFailure.from(
    Object error, {
    required String endpoint,
    int attempts = 1,
  }) => OpencodeRequestFailure(
    endpoint: error is OpencodeHttpException
        ? '${error.method} ${error.path}'
        : endpoint,
    attempts: attempts,
    statusCode: switch (error) {
      OpencodeHttpException(:final statusCode) => statusCode,
      RcBridgeException(:final status) => status,
      _ => null,
    },
    kind: switch (error) {
      OpencodeHttpException() => 'http',
      RcBridgeException(code: 'codex_protocol_unsupported') =>
        'codex_protocol_unsupported',
      RcBridgeException(code: 'session_not_found') => 'session_not_found',
      RcBridgeException(code: 'invalid_directory') => 'invalid_directory',
      RcBridgeException(code: 'terminal_owner_unknown') =>
        'terminal_owner_unknown',
      RcBridgeException(status: final int _) => 'http',
      TimeoutException() => 'timeout',
      SocketException() => 'socket',
      HttpException() => 'transport',
      FormatException() => 'invalid_response',
      UnsupportedOnV2() => 'unsupported_on_v2',
      _ => 'unknown',
    },
  );

  bool get retryable =>
      const {'timeout', 'socket', 'transport'}.contains(kind) ||
      const {500, 502, 503, 504}.contains(statusCode);

  String get description => switch (kind) {
    'http' => 'HTTP $statusCode',
    'timeout' => 'hết thời gian chờ',
    'socket' => 'lỗi socket',
    'transport' => 'mất kết nối HTTP',
    'invalid_response' => 'phản hồi không hợp lệ',
    'snapshot_overlap' => 'tin nhắn đang thay đổi, cần đồng bộ lại',
    'unsupported_on_v2' => 'Chưa hỗ trợ trên opencode v2 (đang làm)',
    'codex_protocol_unsupported' => 'Giao thức Codex chưa được hỗ trợ',
    'session_not_found' => 'Không tìm thấy phiên trên server',
    'invalid_directory' => 'Thư mục đã chọn không tồn tại trên server',
    'terminal_owner_unknown' =>
      'Chưa xác minh được terminal đang giữ phiên Codex nào',
    _ => 'lỗi không xác định',
  };

  @override
  String toString() => '$endpoint: $description ($attempts lần).';
}

Future<T> retryOpencodeRead<T>(
  Future<T> Function() read, {
  required String endpoint,
  required Duration timeout,
  required bool Function() isCurrent,
}) async {
  for (var attempt = 1; ; attempt++) {
    try {
      return await read().timeout(timeout);
    } catch (error) {
      final failure = OpencodeRequestFailure.from(
        error,
        endpoint: endpoint,
        attempts: attempt,
      );
      if (!failure.retryable || attempt == 3 || !isCurrent()) throw failure;
      await Future<void>.delayed(Duration(milliseconds: 150 * attempt));
      if (!isCurrent()) throw failure;
    }
  }
}
