import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../ssh/ssh_connector.dart';

Future<String> loadRccScript() async {
  final data = await rootBundle.load('assets/rcc.gz');
  return utf8.decode(
    gzip.decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    ),
  );
}

/// State of `rcc` on one server. Aliases are `on`, `off` or `user` (the user
/// already defines that name, so it is left alone).
class RccStatus {
  const RccStatus({
    this.installed = false,
    this.conflict = false,
    this.inPath = false,
    this.aliases = const {},
    this.error,
  });

  factory RccStatus.fromJson(Map<String, dynamic> json) => RccStatus(
    installed: json['installed'] == true,
    conflict: json['conflict'] == true,
    inPath: json['inPath'] == true,
    aliases: {
      if (json['aliases'] case final Map<String, dynamic> values)
        for (final entry in values.entries) entry.key: '${entry.value}',
    },
    error: json['error'] as String?,
  );

  final bool installed;
  final bool conflict;
  final bool inPath;
  final Map<String, String> aliases;
  final String? error;

  /// What the user should know, or null when everything is ready.
  String? get problem {
    if (error == 'broken_markers') {
      return 'Khối "# >>> remote-cli >>>" trong file cấu hình shell bị hỏng nên chưa sửa alias.';
    }
    if (conflict) {
      return '~/.local/bin/rcc đã có sẵn và không do remote-cli tạo, nên được giữ nguyên.';
    }
    if (error != null || !installed) {
      return 'Chưa cài được rcc trên server; các chức năng khác vẫn dùng được.';
    }
    if (!inPath) {
      return '~/.local/bin chưa có trong PATH nên gõ "rcc" sẽ không tìm thấy lệnh.';
    }
    return null;
  }
}

class RccInstaller {
  RccInstaller(this.executor, {Future<String> Function()? loadScript})
    : loadScript = loadScript ?? loadRccScript;

  final RemoteExecutor executor;
  final Future<String> Function() loadScript;

  static String _quote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";
  static String _login(String command) =>
      r'${SHELL:-/bin/sh} -lc ' + _quote(command);

  // Replace only differing content, atomically, then let rcc set itself up.
  static const uploadScript = r'''
import hashlib, os, pathlib, subprocess, sys, tempfile
source = sys.stdin.buffer.read()
target = pathlib.Path.home() / '.local/share/remote-cli/rcc/rcc.py'
if not target.exists() or hashlib.sha256(target.read_bytes()).digest() != hashlib.sha256(source).digest():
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
sys.exit(subprocess.run([sys.executable, str(target), '--setup', 'install'],
                        stdin=subprocess.DEVNULL, timeout=10).returncode)
''';

  static String get installCommand =>
      _login('python3 -c ${_quote(uploadScript)}');

  static String setupCommand(String action) => _login(
    'python3 "\$HOME/.local/share/remote-cli/rcc/rcc.py" --setup $action',
  );

  Future<RccStatus> _run(String command, [String input = '']) async {
    try {
      final result = await executor.execStreaming(
        command,
        stdin: utf8.encode(input),
        onOutput: (_) {},
        timeout: const Duration(seconds: 15),
      );
      if (result.exitCode == 0) {
        return RccStatus.fromJson(
          jsonDecode(result.stdout.trim()) as Map<String, dynamic>,
        );
      }
    } catch (_) {
      // Reported through the status below.
    }
    return const RccStatus(error: 'failed');
  }

  Future<RccStatus> install() async {
    try {
      return await _run(installCommand, await loadScript());
    } catch (_) {
      return const RccStatus(error: 'failed');
    }
  }

  Future<RccStatus> status() => _run(setupCommand('status'));

  /// Only call after the user agreed to change their shell configuration.
  Future<RccStatus> setAliases(bool enabled) =>
      _run(setupCommand(enabled ? 'alias-on' : 'alias-off'));
}
