import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';

import '../util/redact.dart';

enum ConnectionErrorCode {
  authenticationFailed,
  invalidPrivateKey,
  hostUnreachable,
  hostKeyChanged,
  hostKeyRejected,
  opencodeMissing,
  opencodeUnhealthy,
  opencodeUnresponsive,
  opencodePortOccupied,
  opencodeProtocolMismatch,
  opencodeV2PasswordMismatch,
  opencodeInstallFailed,
  opencodeUpgradeFailed,
  serverStartFailed,
  tunnelFailed,
  storageFailed,
  serverMissing,
  connectionLost,
  unknown,
}

enum ConnectionStep {
  ssh,
  hostKey,
  locateOpencode,
  startServer,
  tunnel,
  health,
}

class ConnectionFailure implements Exception {
  const ConnectionFailure(
    this.code,
    this.message, {
    this.step,
    String? details,
    String? detail,
  }) : detail = detail ?? details;

  final ConnectionErrorCode code;
  final String message;
  final ConnectionStep? step;
  final String? detail;

  String? get details => detail;

  @override
  String toString() => message;
}

ConnectionFailure classifyConnectionError(
  Object error, {
  required ConnectionStep step,
  String? address,
  bool hostKeyVerified = false,
  Iterable<String> knownSecrets = const [],
}) {
  String? redact(String? value) => value == null
      ? null
      : SecretMasker.mask(value, knownSecrets: knownSecrets).text;
  if (error is ConnectionFailure) {
    return ConnectionFailure(
      error.code,
      error.message,
      step: error.step ?? step,
      detail: redact(error.detail),
    );
  }
  final detail = redact('${error.runtimeType}: $error')!;
  if (error is SSHAuthFailError) {
    return ConnectionFailure(
      ConnectionErrorCode.authenticationFailed,
      'Sai tên người dùng hoặc mật khẩu SSH.',
      step: ConnectionStep.ssh,
      detail: detail,
    );
  }
  if (error is SSHHostkeyError) {
    return ConnectionFailure(
      ConnectionErrorCode.hostKeyRejected,
      'Host key bị từ chối. Kiểm tra fingerprint rồi thử lại.',
      step: ConnectionStep.hostKey,
      detail: detail,
    );
  }
  if (hostKeyVerified &&
      (error is SocketException ||
          error is SSHSocketError ||
          error is SSHAuthAbortError ||
          error is SSHHandshakeError ||
          error is TimeoutException)) {
    return ConnectionFailure(
      ConnectionErrorCode.authenticationFailed,
      'Server đóng kết nối khi đăng nhập — kiểm tra tên người dùng hoặc quyền SSH.',
      step: ConnectionStep.ssh,
      detail: detail,
    );
  }
  if (error is SocketException) {
    final message = error.message.toLowerCase();
    final dnsFailure =
        message.contains('failed host lookup') ||
        message.contains('nodename nor servname') ||
        message.contains('no address associated with hostname');
    return ConnectionFailure(
      ConnectionErrorCode.hostUnreachable,
      dnsFailure
          ? 'Không phân giải được tên host SSH.'
          : 'Không tới được ${address ?? 'host SSH'}. Kiểm tra host, cổng và mạng.',
      step: ConnectionStep.ssh,
      detail: detail,
    );
  }
  if (error is TimeoutException) {
    return ConnectionFailure(
      ConnectionErrorCode.hostUnreachable,
      'Hết thời gian kết nối tới ${address ?? 'host SSH'}.',
      step: ConnectionStep.ssh,
      detail: detail,
    );
  }
  if (error is SSHSocketError ||
      error is SSHAuthAbortError ||
      error is SSHHandshakeError) {
    return ConnectionFailure(
      ConnectionErrorCode.hostUnreachable,
      'Không tới được ${address ?? 'host SSH'}. Kiểm tra host, cổng và mạng.',
      step: ConnectionStep.ssh,
      detail: detail,
    );
  }
  return ConnectionFailure(
    ConnectionErrorCode.unknown,
    'Không thể kết nối server. Vui lòng thử lại.',
    step: step,
    detail: detail,
  );
}
