import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';

import '../../features/servers/server_profile.dart';
import '../../features/servers/server_secret.dart';
import '../connection/connection_failure.dart';
import 'host_key_policy.dart';
import 'ssh_connector.dart';

class DartSshConnector implements SshConnector {
  const DartSshConnector();

  static const connectTimeout = Duration(seconds: 10);
  static const keepAliveInterval = Duration(seconds: 15);

  @override
  Future<SshConnection> connect({
    required ServerProfile profile,
    required ServerSecret secret,
    required HostKeyVerifier onVerifyHostKey,
    required ConnectionCancellation cancellation,
  }) async {
    List<SSHKeyPair>? identities;
    if (!secret.matches(profile.authType)) {
      throw const ConnectionFailure(
        ConnectionErrorCode.authenticationFailed,
        'Thiếu thông tin xác thực. Hãy sửa server và nhập lại.',
      );
    }
    if (profile.authType == ServerAuthType.privateKey) {
      try {
        identities = SSHKeyPair.fromPem(secret.privateKey!, secret.passphrase);
      } catch (_) {
        // Decoder exceptions can contain key material; never propagate them.
        throw const ConnectionFailure(
          ConnectionErrorCode.invalidPrivateKey,
          'Không đọc được private key. Kiểm tra định dạng và cụm mật khẩu.',
        );
      }
    }

    SSHSocket? socket;
    SSHClient? client;
    Object? verificationError;
    Timer? handshakeTimer;
    try {
      cancellation.check();
      socket = await SSHSocket.connect(
        profile.host,
        profile.port,
        timeout: connectTimeout,
      );
      cancellation.check();
      client = SSHClient(
        socket,
        username: profile.username,
        identities: identities,
        onPasswordRequest: profile.authType == ServerAuthType.password
            ? () => secret.password
            : null,
        keepAliveInterval: keepAliveInterval,
        authTimeout: connectTimeout,
        onVerifyHostKey: (type, bytes) async {
          // Give the person time to read the TOFU dialog. The network handshake
          // is bounded separately, before the dialog and again after it.
          handshakeTimer?.cancel();
          try {
            final accepted = await cancellation.bind(
              onVerifyHostKey(
                HostKeyInfo(
                  host: profile.host,
                  port: profile.port,
                  keyType: type,
                  fingerprint: parseHostKeyFingerprint(bytes),
                ),
              ),
            );
            cancellation.check();
            handshakeTimer = Timer(connectTimeout, () => socket?.destroy());
            return accepted;
          } catch (error) {
            verificationError = error;
            return false;
          }
        },
      );
      final activeClient = client;
      // Observe transport errors from the beginning, including failed auth.
      unawaited(activeClient.done.then<void>((_) {}, onError: (Object _) {}));
      handshakeTimer = Timer(connectTimeout, socket.destroy);
      unawaited(
        cancellation.whenCancelled.then((_) async {
          try {
            await activeClient.close();
          } catch (_) {
            // The transport can already be closed after a network error.
          }
        }),
      );
      await cancellation.bind(client.authenticated);
      handshakeTimer?.cancel();
      cancellation.check();
      return _DartSshConnection(client);
    } catch (error) {
      handshakeTimer?.cancel();
      socket?.destroy();
      if (client != null) {
        try {
          await client.close();
        } catch (_) {
          // Preserve the original connection failure, without library details.
        }
      }
      cancellation.check();
      if (verificationError is ConnectionFailure) throw verificationError!;
      if (error is ConnectionFailure) rethrow;
      if (error is SSHAuthFailError) {
        throw ConnectionFailure(
          ConnectionErrorCode.authenticationFailed,
          profile.authType == ServerAuthType.password
              ? 'Sai tên người dùng hoặc mật khẩu SSH.'
              : 'SSH từ chối private key. Kiểm tra tên người dùng và public key trên server.',
        );
      }
      if (error is SSHHostkeyError || verificationError != null) {
        throw const ConnectionFailure(
          ConnectionErrorCode.hostKeyRejected,
          'Đã huỷ xác minh host key.',
        );
      }
      if (error is SocketException ||
          error is TimeoutException ||
          error is SSHSocketError ||
          error is SSHAuthAbortError ||
          error is SSHHandshakeError) {
        throw const ConnectionFailure(
          ConnectionErrorCode.hostUnreachable,
          'Không tới được host SSH. Kiểm tra host, cổng và kết nối mạng.',
        );
      }
      throw const ConnectionFailure(
        ConnectionErrorCode.unknown,
        'Không thể thiết lập kết nối SSH. Vui lòng thử lại.',
      );
    }
  }
}

class _DartSshConnection implements SshConnection {
  _DartSshConnection(this._client);

  final SSHClient _client;

  @override
  Future<void> get done => _client.done;

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    SSHSession? session;
    var expired = false;
    try {
      return await (() async {
        final opened = await _client.execute(command);
        session = opened;
        if (expired) {
          opened.close();
          throw TimeoutException('Lệnh SSH hết thời gian chờ.');
        }
        final output = await Future.wait([
          utf8.decoder.bind(opened.stdout).join(),
          utf8.decoder.bind(opened.stderr).join(),
          opened.stdin.close().then((_) => ''),
        ], eagerError: true);
        await opened.done;
        return ExecResult(
          stdout: output[0],
          stderr: output[1],
          exitCode: opened.exitCode ?? -1,
        );
      })().timeout(timeout);
    } finally {
      expired = true;
      session?.close();
    }
  }

  @override
  Future<SshForwardChannel> forwardLocal(String host, int port) async =>
      _DartForwardChannel(await _client.forwardLocal(host, port));

  @override
  Future<void> close() => _client.close();
}

class _DartForwardChannel implements SshForwardChannel {
  _DartForwardChannel(this._channel);

  final SSHForwardChannel _channel;

  @override
  Stream<List<int>> get stream => _channel.stream;

  @override
  StreamSink<List<int>> get sink => _channel.sink;

  @override
  void destroy() => _channel.destroy();
}
