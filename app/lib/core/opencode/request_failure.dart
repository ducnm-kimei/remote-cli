import 'dart:async';
import 'dart:io';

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
    statusCode: error is OpencodeHttpException ? error.statusCode : null,
    kind: switch (error) {
      OpencodeHttpException() => 'http',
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
