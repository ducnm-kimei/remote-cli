import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';

import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import '../storage/secure_store.dart';
import '../opencode/semver.dart';
import 'rc_bridge_client.dart';

const rcBridgeRemotePort = 4097;
const rcBridgeAsset = '../bridge/rc_bridge.py';

String _quote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";
String _login(String command) => r'${SHELL:-/bin/sh} -lc ' + _quote(command);

class RcBridgeConnection {
  RcBridgeConnection(this.client, this.forwarder, this.info);

  final RcBridgeClient client;
  final PortForwarder forwarder;
  final BridgeInfo info;

  Future<void> close() async {
    await client.close();
    await forwarder.close();
  }
}

class RcBridgeBootstrap {
  RcBridgeBootstrap(
    this.executor, {
    required this.secureStore,
    required this.serverId,
    Future<String> Function()? loadScript,
    this.startTimeout = const Duration(seconds: 20),
    this.pollInterval = const Duration(milliseconds: 300),
    this.cancellation,
  }) : loadScript = loadScript ?? (() => rootBundle.loadString(rcBridgeAsset));

  final RemoteExecutor executor;
  final SecureStore secureStore;
  final String serverId;
  final Future<String> Function() loadScript;
  final Duration startTimeout;
  final Duration pollInterval;
  final ConnectionCancellation? cancellation;
  String? _password;

  static String get pythonCommand => _login('python3 --version');
  static String get uploadCommand =>
      _login('python3 -c ${_quote(uploadScript)}');
  static String get checkListenerCommand => _login(
    'python3 "\$HOME/.local/share/remote-cli/bridge/rc_bridge.py" --check-listener --port 4097',
  );
  static String get stopListenerCommand => _login(
    'python3 "\$HOME/.local/share/remote-cli/bridge/rc_bridge.py" --stop-listener --port 4097',
  );
  static String get healthCommand => _login(
    "curl -sS --connect-timeout 2 --max-time 3 --config - -w '\\n%{http_code}' 'http://127.0.0.1:4097/info?auth=false'",
  );

  static String get startCommand => _login(r'''
set -eu
exec 3<&0
nohup python3 "$HOME/.local/share/remote-cli/bridge/rc_bridge.py" --port 4097 <&3 3<&- >/dev/null 2>&1 &
''');

  // Hash both byte streams on the remote host without a new Dart dependency.
  // Only differing content reaches disk, via a private atomic replacement.
  static const uploadScript = r'''
import hashlib, os, pathlib, sys, tempfile
source = sys.stdin.buffer.read()
target = pathlib.Path.home() / '.local/share/remote-cli/bridge/rc_bridge.py'
same = target.exists() and hashlib.sha256(target.read_bytes()).digest() == hashlib.sha256(source).digest()
if not same:
    target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, name = tempfile.mkstemp(dir=str(target.parent))
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(source)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, str(target))
    finally:
        if os.path.exists(name): os.unlink(name)
print('unchanged' if same else 'changed')
''';

  Future<T> _bind<T>(Future<T> operation) =>
      cancellation?.bind(operation) ?? operation;

  Future<ExecResult> _exec(String command) => _bind(executor.exec(command));

  Future<ExecResult> _stdin(String command, String input) => _bind(
    executor.execStreaming(
      command,
      stdin: utf8.encode(input),
      onOutput: (_) {},
      timeout: const Duration(seconds: 15),
    ),
  );

  Future<String> _ensurePassword() async {
    final key = 'rc.bridge.password.$serverId';
    final stored = await secureStore.read(key);
    if (stored != null && RegExp(r'^[A-Za-z0-9_-]{32,128}$').hasMatch(stored)) {
      return stored;
    }
    final random = Random.secure();
    final generated = base64UrlEncode(
      List.generate(32, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
    await secureStore.write(key, generated);
    return generated;
  }

  Future<(BridgeInfo?, int?)> _health() async {
    try {
      final result = await _stdin(healthCommand, 'user = "rc:$_password"\n');
      if (result.exitCode != 0) return (null, null);
      final split = result.stdout.lastIndexOf('\n');
      if (split < 0) return (null, null);
      final status = int.tryParse(result.stdout.substring(split + 1).trim());
      if (status != 200) return (null, status);
      final info = BridgeInfo.fromJson(
        bridgeObject(jsonDecode(result.stdout.substring(0, split))),
      );
      if (info.version.split('.').first != '1') {
        throw const RcBridgeException(
          'protocol_mismatch',
          'Server dùng phiên bản rc-bridge chưa được hỗ trợ.',
        );
      }
      return (info, status);
    } on ConnectionCancelled {
      rethrow;
    } on RcBridgeException {
      rethrow;
    } catch (_) {
      return (null, null);
    }
  }

  Future<void> restartSafely() async {
    final checked = await _exec(checkListenerCommand);
    if (checked.exitCode != 0) {
      throw const RcBridgeException(
        'port_occupied',
        'Không thể xác nhận rc-bridge trên cổng 4097 để khởi động lại an toàn. '
            'Có thể cổng bị ứng dụng khác chiếm, bridge chạy từ đường dẫn/lệnh khác, '
            'hoặc server thiếu công cụ/quyền kiểm tra tiến trình. '
            'Trên server, chạy "lsof -nP -iTCP:4097 -sTCP:LISTEN", '
            'rồi "ps -p <PID> -ww -o command=" để kiểm tra PID đang nghe. '
            'Chỉ khi xác nhận đó là Python chạy đúng '
            '"\$HOME/.local/share/remote-cli/bridge/rc_bridge.py" '
            'và đã kết thúc các lượt đang chạy, dùng "kill -TERM <PID>" '
            '(thay <PID> bằng PID vừa kiểm tra). '
            'Nếu là ứng dụng khác, hãy đổi cổng của ứng dụng đó. Sau đó kết nối lại.',
      );
    }
    final stopped = await _exec(stopListenerCommand);
    if (stopped.exitCode != 0) {
      throw const RcBridgeException(
        'restart_failed',
        'Không dừng được tiến trình rc-bridge đã xác minh.',
      );
    }
  }

  Future<BridgeInfo> ensureServer({bool forceRestart = false}) async {
    cancellation?.check();
    final python = await _exec(pythonCommand);
    final version = RegExp(r'Python (\d+)\.(\d+)')
        .firstMatch('${python.stdout}\n${python.stderr}');
    if (python.exitCode != 0 ||
        version == null ||
        int.parse(version[1]!) < 3 ||
        (version[1] == '3' && int.parse(version[2]!) < 8)) {
      throw const RcBridgeException(
        'python_missing',
        'rc-bridge cần Python 3.8 trở lên. Hãy cài hoặc cập nhật python3 trên server.',
      );
    }
    final uploaded = await _stdin(uploadCommand, await loadScript());
    if (uploaded.exitCode != 0 ||
        !{'changed', 'unchanged'}.contains(uploaded.stdout.trim())) {
      throw const RcBridgeException(
        'upload_failed',
        'Không tải được rc-bridge lên server.',
      );
    }
    _password = await _bind(_ensurePassword());
    final initial = await _health();
    if (initial.$1 != null &&
        compareSemver(initial.$1!.version, '1.1.0') >= 0 &&
        !forceRestart &&
        uploaded.stdout.trim() == 'unchanged') {
      return initial.$1!;
    }
    if (initial.$1 != null ||
        initial.$2 == 401 ||
        forceRestart ||
        await _hasVerifiedListener()) {
      await restartSafely();
    }
    final started = await _stdin(startCommand, '$_password\n');
    if (started.exitCode != 0) {
      throw const RcBridgeException(
        'start_failed',
        'Không khởi động được rc-bridge trên server.',
      );
    }
    final deadline = DateTime.now().add(startTimeout);
    do {
      cancellation?.check();
      final health = await _health();
      if (health.$1 != null) return health.$1!;
      if (DateTime.now().isAfter(deadline)) break;
      await _bind(Future<void>.delayed(pollInterval));
    } while (true);
    throw const RcBridgeException(
      'health_timeout',
      'rc-bridge không phản hồi /info trên cổng 4097.',
    );
  }

  Future<bool> _hasVerifiedListener() async =>
      (await _exec(checkListenerCommand)).exitCode == 0;

  Future<RcBridgeConnection> connect({PortForwarder? forwarder}) async {
    await ensureServer();
    final tunnel = forwarder ?? LocalForwarder(executor as SshConnection);
    RcBridgeClient? client;
    try {
      final port = await _bind(tunnel.start(rcBridgeRemotePort));
      client = RcBridgeClient(
        baseUrl: Uri.parse('http://127.0.0.1:$port'),
        password: _password!,
      );
      final info = await _bind(client.info());
      return RcBridgeConnection(client, tunnel, info);
    } catch (_) {
      await client?.close();
      await tunnel.close();
      rethrow;
    }
  }
}
