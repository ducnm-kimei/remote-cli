import 'dart:async';
import 'dart:convert';

import '../connection/connection_failure.dart';
import '../ssh/ssh_connector.dart';

const opencodeRemotePort = 4096;

enum BootstrapStage { locatingOpencode, startingServer, openingTunnel }

String shellQuote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

class OpencodeBootstrap {
  OpencodeBootstrap(
    this.executor, {
    this.startTimeout = const Duration(seconds: 15),
    this.pollInterval = const Duration(milliseconds: 500),
    DateTime Function()? now,
    Future<void> Function(Duration)? delay,
  }) : _now = now ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed;

  final RemoteExecutor executor;
  final Duration startTimeout;
  final Duration pollInterval;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _delay;

  static const loginLookup = r"$SHELL -lc 'command -v opencode'";
  static const interactiveLookup =
      r"""$SHELL -lic 'printf "__RC_BEGIN__%s__RC_END__" "$(command -v opencode)"'""";

  static const _probeScript = r'''
for rc_candidate in "$HOME/.opencode/bin/opencode" "$HOME"/.nvm/versions/node/*/bin/opencode /opt/homebrew/bin/opencode /usr/local/bin/opencode "$HOME/.local/bin/opencode" "$HOME/.bun/bin/opencode"; do
  if [ -f "$rc_candidate" ] && [ -x "$rc_candidate" ]; then printf '%s\n' "$rc_candidate"; fi
done
rc_npm_prefix=$(npm prefix -g 2>/dev/null)
if [ -n "$rc_npm_prefix" ] && [ -f "$rc_npm_prefix/bin/opencode" ] && [ -x "$rc_npm_prefix/bin/opencode" ]; then printf '%s\n' "$rc_npm_prefix/bin/opencode"; fi
''';

  static String get probeCommand => '/bin/sh -c ${shellQuote(_probeScript)}';
  static String get healthCommand =>
      "curl -s -m 2 -w '\\n%{http_code}' "
      'http://127.0.0.1:$opencodeRemotePort/global/health';
  static const logCommand = 'tail -n 20 ~/.local/state/remote-cli/opencode.log';

  Future<String> ensureServer({void Function(BootstrapStage)? onStage}) async {
    onStage?.call(BootstrapStage.locatingOpencode);
    final binary = await locateBinary();
    if (await _isHealthy()) return binary;

    onStage?.call(BootstrapStage.startingServer);
    final started = await executor.exec(startCommand(binary));
    if (started.exitCode == 0) {
      final deadline = _now().add(startTimeout);
      while (_now().isBefore(deadline)) {
        final remaining = deadline.difference(_now());
        if (await _isHealthy(
          timeout: _min(remaining, const Duration(seconds: 3)),
        )) {
          return binary;
        }
        final wait = deadline.difference(_now());
        if (wait <= Duration.zero) break;
        await _delay(_min(pollInterval, wait));
      }
    }
    String? logTail;
    try {
      final log = await executor.exec(
        logCommand,
        timeout: const Duration(seconds: 3),
      );
      logTail = log.stdout
          .split('\n')
          .where((line) => line.isNotEmpty)
          .toList()
          .reversed
          .take(20)
          .toList()
          .reversed
          .join('\n');
    } catch (_) {
      logTail = 'Không đọc được log khởi động.';
    }
    throw ConnectionFailure(
      ConnectionErrorCode.serverStartFailed,
      'Server opencode không khởi động được trong 15 giây.',
      details: logTail,
    );
  }

  Future<String> locateBinary() async {
    final login = await executor.exec(loginLookup);
    final loginPath = _absolutePath(login.stdout);
    if (loginPath != null && await _isExecutable(loginPath)) return loginPath;

    final interactive = await executor.exec(interactiveLookup);
    final marked = RegExp(
      r'__RC_BEGIN__(.*?)__RC_END__',
      dotAll: true,
    ).firstMatch(interactive.stdout);
    final interactivePath = _absolutePath(marked?.group(1) ?? '');
    if (interactivePath != null && await _isExecutable(interactivePath)) {
      return interactivePath;
    }

    final probe = await executor.exec(probeCommand);
    final candidates = probe.stdout
        .split('\n')
        .map(_absolutePath)
        .whereType<String>()
        .toSet()
        .toList();
    // Shell globs sort lexically (v9 after v20); compare nvm versions numerically.
    final nvmPattern = RegExp(
      r'/\.nvm/versions/node/v(\d+)\.(\d+)\.(\d+)/bin/opencode$',
    );
    final nvm = candidates.where((path) => nvmPattern.hasMatch(path)).toList()
      ..sort((a, b) {
        final av = nvmPattern.firstMatch(a)!;
        final bv = nvmPattern.firstMatch(b)!;
        for (var i = 1; i <= 3; i++) {
          final order = int.parse(bv.group(i)!)
              .compareTo(int.parse(av.group(i)!));
          if (order != 0) return order;
        }
        return 0;
      });
    final ordered = [
      ...candidates.where((path) => path.endsWith('/.opencode/bin/opencode')),
      ...nvm,
      ...candidates.where(
        (path) =>
            !nvm.contains(path) && !path.endsWith('/.opencode/bin/opencode'),
      ),
    ];
    for (final path in ordered) {
      if (await _isExecutable(path)) return path;
    }
    throw const ConnectionFailure(
      ConnectionErrorCode.opencodeMissing,
      'Server chưa cài opencode.',
    );
  }

  Future<bool> _isExecutable(String path) async =>
      (await executor.exec(
        'test -f ${shellQuote(path)} && test -x ${shellQuote(path)}',
      )).exitCode ==
      0;

  Future<bool> _isHealthy({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (timeout <= Duration.zero) return false;
    try {
      final result = await executor
          .exec(healthCommand, timeout: timeout)
          .timeout(timeout);
      if (result.exitCode != 0) return false;
      final separator = result.stdout.lastIndexOf('\n');
      if (separator == -1 ||
          result.stdout.substring(separator + 1).trim() != '200') {
        return false;
      }
      final json = jsonDecode(result.stdout.substring(0, separator));
      return json is Map && json['healthy'] == true;
    } on TimeoutException {
      return false;
    } on FormatException {
      return false;
    }
  }

  static String? _absolutePath(String output) {
    final path = output.trim();
    return path.startsWith('/') && !RegExp(r'[\x00-\x1f\x7f]').hasMatch(path)
        ? path
        : null;
  }

  static String startCommand(String binary) {
    final directory = binary.substring(0, binary.lastIndexOf('/'));
    final script =
        'mkdir -p ~/.local/state/remote-cli && cd ~ && '
        '(PATH=${shellQuote(directory)}:"\$PATH" nohup ${shellQuote(binary)} '
        'serve --hostname 127.0.0.1 --port $opencodeRemotePort '
        '>> ~/.local/state/remote-cli/opencode.log 2>&1 < /dev/null &)';
    return '/bin/sh -c ${shellQuote(script)}';
  }

  static Duration _min(Duration a, Duration b) => a < b ? a : b;
}
