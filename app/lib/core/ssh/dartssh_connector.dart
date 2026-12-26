import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../util/redact.dart';
import '../../features/servers/server_profile.dart';
import '../../features/servers/server_secret.dart';
import '../connection/connection_failure.dart';
import 'host_key_policy.dart';
import 'ssh_algorithms.dart';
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
    var hostKeyVerified = false;
    Timer? handshakeTimer;
    final activity = StreamController<void>.broadcast(sync: true);
    try {
      cancellation.check();
      socket = await SSHSocket.connect(
        profile.host,
        profile.port,
        timeout: connectTimeout,
      );
      cancellation.check();
      client = SSHClient(
        _ObservedSocket(socket, activity),
        username: profile.username,
        algorithms: preferredSshAlgorithms,
        printDebug: (message) {
          final diagnostic = negotiatedCipherDiagnostic(message);
          if (diagnostic != null) {
            developer.log(diagnostic, name: 'rc.ssh');
          }
        },
        identities: identities,
        onPasswordRequest: profile.authType == ServerAuthType.password
            ? () => secret.password
            : null,
        onUserInfoRequest: profile.authType == ServerAuthType.password
            ? (request) =>
                  passwordResponsesForUserInfo(request, secret.password)
            : null,
        // The library's keepalive has no response deadline or failure threshold.
        keepAliveInterval: null,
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
            hostKeyVerified = accepted;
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
      return _DartSshConnection(client, activity, socket);
    } catch (error) {
      handshakeTimer?.cancel();
      socket?.destroy();
      unawaited(activity.close());
      if (client != null) {
        try {
          await client.close();
        } catch (_) {
          // Preserve the original connection failure, without library details.
        }
      }
      cancellation.check();
      final failure = verificationError is ConnectionFailure
          ? verificationError! as ConnectionFailure
          : error is ConnectionFailure
          ? error
          : classifyConnectionError(
              error,
              step: ConnectionStep.ssh,
              address: '${profile.host}:${profile.port}',
              hostKeyVerified: hostKeyVerified,
              knownSecrets: [
                ?secret.password,
                ?secret.privateKey,
                ?secret.passphrase,
              ],
            );
      final detail = failure.detail;
      final safeDetail = detail == null
          ? null
          : SecretMasker.mask(
              detail,
              knownSecrets: [
                ?secret.password,
                ?secret.privateKey,
                ?secret.passphrase,
              ],
            ).text;
      throw ConnectionFailure(
        failure.code,
        failure.code == ConnectionErrorCode.authenticationFailed &&
                profile.authType == ServerAuthType.privateKey
            ? 'SSH từ chối private key. Kiểm tra tên người dùng và public key trên server.'
            : failure.message,
        step: failure.step ?? ConnectionStep.ssh,
        detail: safeDetail,
      );
    }
  }
}

List<String>? passwordResponsesForUserInfo(
  SSHUserInfoRequest request,
  String? password,
) {
  if (password == null || password.isEmpty) return null;
  if (request.prompts.isEmpty ||
      request.prompts.any(
        (prompt) => !prompt.promptText.toLowerCase().contains('password'),
      )) {
    return null;
  }
  return List.filled(request.prompts.length, password);
}

class _DartSshConnection
    implements
        SshConnection,
        SshHealthProbe,
        SshReceiveActivity,
        RemoteStreamExecutor,
        RemoteSftpConnection,
        SshPtyConnection {
  _DartSshConnection(this._client, this._activity, this._socket) {
    unawaited(
      _client.done.then<void>(
        (_) => unawaited(_activity.close()),
        onError: (Object _) => unawaited(_activity.close()),
      ),
    );
  }

  final SSHClient _client;
  final StreamController<void> _activity;
  final SSHSocket _socket;

  @override
  Stream<void> get received => _activity.stream;

  @override
  Future<void> get done => _client.done;

  @override
  Future<void> ping() => _client.ping();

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
  Future<ExecResult> execStreaming(
    String command, {
    Duration timeout = const Duration(seconds: 10),
    List<int>? stdin,
    required void Function(String chunk) onOutput,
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

        final stdout = StringBuffer();
        final stderr = StringBuffer();
        Future<void> drain(
          Stream<Uint8List> source,
          StringBuffer target,
        ) async {
          await for (final bytes in source) {
            final chunk = utf8.decode(bytes, allowMalformed: true);
            target.write(chunk);
            onOutput(chunk);
          }
        }

        final output = Future.wait([
          drain(opened.stdout, stdout),
          drain(opened.stderr, stderr),
        ]);
        if (stdin != null && stdin.isNotEmpty) {
          opened.stdin.add(Uint8List.fromList(stdin));
        }
        await opened.stdin.close();
        await output;
        await opened.done;
        return ExecResult(
          stdout: stdout.toString(),
          stderr: stderr.toString(),
          exitCode: opened.exitCode ?? -1,
        );
      })().timeout(timeout);
    } finally {
      expired = true;
      session?.close();
    }
  }

  @override
  Future<RemoteSftp> openSftp() async => _DartRemoteSftp(await _client.sftp());

  @override
  Future<SshPtySession> openPty(
    String command, {
    int width = 120,
    int height = 40,
    String term = 'xterm-256color',
  }) async => _DartSshPtySession(
    await _client.execute(
      command,
      pty: SSHPtyConfig(width: width, height: height, type: term),
    ),
    _client.done,
  );

  @override
  Future<SshForwardChannel> forwardLocal(String host, int port) async =>
      _DartForwardChannel(await _client.forwardLocal(host, port));

  @override
  Future<void> close() {
    _socket.destroy();
    return _client.close();
  }
}

class _ObservedSocket implements SSHSocket {
  _ObservedSocket(this.socket, this.activity);
  final SSHSocket socket;
  final StreamController<void> activity;

  @override
  Stream<Uint8List> get stream => socket.stream.map((bytes) {
    if (bytes.isNotEmpty && !activity.isClosed) activity.add(null);
    return bytes;
  });
  @override
  StreamSink<List<int>> get sink => socket.sink;
  @override
  Future<void> get done => socket.done;
  @override
  Future<void> close() => socket.close();
  @override
  Future<void> flush() => socket.flush();
  @override
  void destroy() => socket.destroy();
}

class _DartSshPtySession implements SshResizablePtySession, SshPtyTransport {
  _DartSshPtySession(this._session, this.transportDone) {
    var remaining = 2;
    void ended() {
      if (--remaining == 0 && !_output.isClosed) unawaited(_output.close());
    }

    for (final stream in [_session.stdout, _session.stderr]) {
      _subscriptions.add(
        stream.listen(
          _output.add,
          onError: (Object _) =>
              _output.addError(StateError('Mất luồng đăng nhập SSH.')),
          onDone: ended,
        ),
      );
    }
    _exitCode = _session.done.then((_) => _session.exitCode ?? -1);
    unawaited(_exitCode.then<void>((_) {}, onError: (Object _) {}));
  }

  final SSHSession _session;
  @override
  final Future<void> transportDone;
  final _output = StreamController<List<int>>();
  final _subscriptions = <StreamSubscription<List<int>>>[];
  late final Future<int> _exitCode;
  bool _closed = false;

  @override
  Stream<List<int>> get output => _output.stream;
  @override
  Future<int> get exitCode => _exitCode;
  @override
  Future<void> resize(int width, int height) async {
    if (!_closed) _session.resizeTerminal(width, height);
  }

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed) throw StateError('Phiên đăng nhập đã đóng.');
    _session.stdin.add(Uint8List.fromList(bytes));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _session.close();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    unawaited(_output.close());
  }
}

class _DartRemoteSftp implements RemoteSftp {
  _DartRemoteSftp(this._client);

  final SftpClient _client;
  bool _closed = false;

  @override
  Future<bool> exists(String path) async {
    try {
      await _client.stat(path);
      return true;
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) return false;
      rethrow;
    }
  }

  @override
  Future<String> readText(String path) async {
    final file = await _client.open(path);
    try {
      final bytes = await file.readBytes();
      return utf8.decode(bytes);
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> writeText(String path, String value, {int mode = 0x180}) async {
    final file = await _client.open(
      path,
      mode:
          SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.truncate,
    );
    try {
      await file.setStat(SftpFileAttrs(mode: SftpFileMode.value(mode)));
      await file.writeBytes(Uint8List.fromList(utf8.encode(value)));
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> writeBytes(
    String path,
    List<int> value, {
    int mode = 0x180,
  }) async {
    final file = await _client.open(
      path,
      mode:
          SftpFileOpenMode.write |
          SftpFileOpenMode.create |
          SftpFileOpenMode.truncate,
    );
    try {
      await file.setStat(SftpFileAttrs(mode: SftpFileMode.value(mode)));
      await file.writeBytes(Uint8List.fromList(value));
    } finally {
      await file.close();
    }
  }

  @override
  Future<void> createDirectory(String path, {bool recursive = true}) async {
    final parts = path.split('/').where((part) => part.isNotEmpty).toList();
    if (!recursive) {
      await _mkdir(path);
      return;
    }
    var current = path.startsWith('/') ? '' : '.';
    for (final part in parts) {
      current = current.isEmpty || current == '.'
          ? '$current/$part'.replaceFirst('./', '')
          : '$current/$part';
      if (await exists(current)) continue;
      await _mkdir(current);
    }
  }

  Future<void> _mkdir(String path) async {
    try {
      await _client.mkdir(path, SftpFileAttrs(mode: SftpFileMode.value(0x1c0)));
    } on SftpStatusError catch (error) {
      // Another writer may have created the same directory after stat().
      if (error.code != 11 || !await exists(path)) {
        rethrow;
      }
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) =>
      _client.rename(oldPath, newPath);

  @override
  Future<void> delete(String path) => _client.remove(path);

  @override
  Future<List<String>> listDirectory(String path) async =>
      (await _client.listdir(path))
          .map((entry) => entry.filename)
          .where((name) => name != '.' && name != '..')
          .toList();

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _client.close();
  }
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
