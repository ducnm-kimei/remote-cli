enum ConnectionErrorCode {
  authenticationFailed,
  invalidPrivateKey,
  hostUnreachable,
  hostKeyChanged,
  hostKeyRejected,
  opencodeMissing,
  serverStartFailed,
  tunnelFailed,
  storageFailed,
  serverMissing,
  connectionLost,
  unknown,
}

class ConnectionFailure implements Exception {
  const ConnectionFailure(this.code, this.message, {this.details});

  final ConnectionErrorCode code;
  final String message;
  final String? details;

  @override
  String toString() => message;
}
