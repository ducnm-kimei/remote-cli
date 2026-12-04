import 'dart:async';
import 'dart:convert';

import '../connection/connection_failure.dart';
import '../ssh/ssh_connector.dart';

const opencodeRemotePort = 4096;
const opencodeInstallTimeout = Duration(minutes: 5);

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

  static String loginShellCommand(String script) =>
      r'${SHELL:-/bin/sh} -lc ' + shellQuote(script);

  static String get installerToolCommand => loginShellCommand(
    'if command -v curl >/dev/null 2>&1; then printf curl; '
    'elif command -v wget >/dev/null 2>&1; then printf wget; '
    'else printf \'Không tìm thấy curl hoặc wget.\\n\' >&2; exit 127; fi',
  );

  static String installCommand(String downloader, {String? home}) {
    final fetch = switch (downloader) {
      'curl' => 'curl -fsSL https://opencode.ai/install | bash',
      'wget' => 'wget -qO- https://opencode.ai/install | bash',
      _ => throw ArgumentError.value(downloader, 'downloader'),
    };
    final environment = home == null
        ? ''
        : 'export HOME=${shellQuote(home)}; '
              'export XDG_CONFIG_HOME=${shellQuote('$home/.config')}; '
              'export XDG_DATA_HOME=${shellQuote('$home/.local/share')}; ';
    return loginShellCommand(
      '$environment bash -o pipefail -c ${shellQuote(fetch)}',
    );
  }

  static String upgradeCommand(String binary) =>
      loginShellCommand('${shellQuote(binary)} upgrade');

  static String get restartCommand => loginShellCommand(r'''
set -eu
rc_label=dev.remotecli.opencode
rc_domain="gui/$(id -u)/$rc_label"
if command -v launchctl >/dev/null 2>&1 && launchctl print "$rc_domain" >/dev/null 2>&1; then
  launchctl kickstart -k "$rc_domain"
  exit $?
fi
if command -v systemctl >/dev/null 2>&1 && systemctl --user cat remotecli-opencode >/dev/null 2>&1; then
  systemctl --user restart remotecli-opencode
  exit $?
fi
if command -v lsof >/dev/null 2>&1; then
  rc_pids=$(lsof -tiTCP:4096 -sTCP:LISTEN 2>/dev/null || true)
  for rc_pid in $rc_pids; do
    rc_command=$(ps -p "$rc_pid" -o command= 2>/dev/null || true)
    case "$rc_command" in
      *opencode*serve*4096*) kill "$rc_pid" ;;
      *) printf 'Không dừng tiến trình lạ đang nghe cổng 4096.\n' >&2; exit 1 ;;
    esac
  done
  exit 0
fi
printf 'Không tìm được dịch vụ hoặc tiến trình opencode để khởi động lại.\n' >&2
exit 1
''');

  Future<String> install({required void Function(String) onOutput}) async {
    final tool = await executor.exec(
      installerToolCommand,
      timeout: const Duration(seconds: 15),
    );
    if (tool.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.opencodeInstallFailed,
        'Server không có curl hoặc wget để tải bộ cài opencode.',
        details: _lastLines(
          tool.stderr.isEmpty
              ? 'Không tìm thấy curl hoặc wget trong PATH của login shell.'
              : tool.stderr,
          20,
        ),
      );
    }
    final downloader = tool.stdout.trim();
    if (downloader != 'curl' && downloader != 'wget') {
      throw const ConnectionFailure(
        ConnectionErrorCode.opencodeInstallFailed,
        'Không xác định được curl hoặc wget trên server.',
      );
    }
    final result = await executor.execStreaming(
      installCommand(downloader),
      timeout: opencodeInstallTimeout,
      onOutput: onOutput,
    );
    if (result.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.opencodeInstallFailed,
        'Cài opencode thất bại. Kiểm tra kết nối Internet và thử lại.',
        details: _lastLines('${result.stdout}${result.stderr}', 20),
      );
    }
    try {
      return await locateBinary();
    } on ConnectionFailure {
      throw const ConnectionFailure(
        ConnectionErrorCode.opencodeInstallFailed,
        'Bộ cài đã chạy nhưng không tìm thấy binary opencode. Kiểm tra log cuối.',
        step: ConnectionStep.locateOpencode,
      );
    }
  }

  Future<void> upgrade({required void Function(String) onOutput}) async {
    final binary = await locateBinary();
    final upgraded = await executor.execStreaming(
      upgradeCommand(binary),
      timeout: opencodeInstallTimeout,
      onOutput: onOutput,
    );
    if (upgraded.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.opencodeUpgradeFailed,
        'Cập nhật opencode thất bại. Kiểm tra kết nối Internet và log cuối.',
        details: _lastLines('${upgraded.stdout}${upgraded.stderr}', 20),
      );
    }
    final restarted = await executor.execStreaming(
      restartCommand,
      timeout: const Duration(seconds: 30),
      onOutput: onOutput,
    );
    if (restarted.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.opencodeUpgradeFailed,
        'Đã cập nhật binary nhưng không khởi động lại được server opencode.',
        details: _lastLines('${restarted.stdout}${restarted.stderr}', 20),
      );
    }
  }

  Future<void> restartServer({void Function(String)? onOutput}) async {
    final result = await executor.execStreaming(
      restartCommand,
      timeout: const Duration(seconds: 30),
      onOutput: onOutput ?? (_) {},
    );
    if (result.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.serverStartFailed,
        'Không khởi động lại được server opencode.',
        details: _lastLines('${result.stdout}${result.stderr}', 20),
      );
    }
  }

  Future<String> ensureServer({
    void Function(BootstrapStage)? onStage,
    String? knownBinary,
  }) async {
    onStage?.call(BootstrapStage.locatingOpencode);
    final binary = knownBinary ?? await locateBinary();
    var healthDetail = (await _healthCheck()).$2;
    if (healthDetail == null) return binary;

    onStage?.call(BootstrapStage.startingServer);
    final started = await executor.exec(startCommand(binary));
    if (started.exitCode == 0) {
      final deadline = _now().add(startTimeout);
      while (_now().isBefore(deadline)) {
        final remaining = deadline.difference(_now());
        final health = await _healthCheck(
          timeout: _min(remaining, const Duration(seconds: 3)),
        );
        healthDetail = health.$2;
        if (healthDetail == null) {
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
    final commandDetail =
        'Lệnh khởi động: exit code ${started.exitCode}'
        '${started.stderr.trim().isEmpty ? '' : '\nstderr: ${_lastLines(started.stderr, 10)}'}';
    if (started.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.serverStartFailed,
        'Không khởi động được server opencode.',
        step: ConnectionStep.startServer,
        detail: _lastLines('$commandDetail\n$logTail', 20),
      );
    }
    throw ConnectionFailure(
      ConnectionErrorCode.opencodeUnhealthy,
      'opencode không phản hồi.',
      step: ConnectionStep.health,
      detail: _lastLines('$commandDetail\n$healthDetail\n$logTail', 20),
    );
  }

  Future<String> locateBinary() async {
    final diagnostics = <String>[];
    final login = await executor.exec(loginLookup);
    diagnostics.add(
      _commandDiagnostic('command -v opencode (login shell)', login),
    );
    final loginPath = _absolutePath(login.stdout);
    if (loginPath != null && await _isExecutable(loginPath)) return loginPath;

    final interactive = await executor.exec(interactiveLookup);
    diagnostics.add(
      _commandDiagnostic(
        'command -v opencode (interactive shell)',
        interactive,
      ),
    );
    final marked = RegExp(
      r'__RC_BEGIN__(.*?)__RC_END__',
      dotAll: true,
    ).firstMatch(interactive.stdout);
    final interactivePath = _absolutePath(marked?.group(1) ?? '');
    if (interactivePath != null && await _isExecutable(interactivePath)) {
      return interactivePath;
    }

    final probe = await executor.exec(probeCommand);
    diagnostics.add(_commandDiagnostic('opencode path probe', probe));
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
    throw ConnectionFailure(
      ConnectionErrorCode.opencodeMissing,
      'Không tìm thấy opencode.',
      step: ConnectionStep.locateOpencode,
      detail: diagnostics.join('\n'),
    );
  }

  Future<bool> _isExecutable(String path) async =>
      (await executor.exec(
        'test -f ${shellQuote(path)} && test -x ${shellQuote(path)}',
      )).exitCode ==
      0;

  Future<(bool, String?)> _healthCheck({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (timeout <= Duration.zero) return (false, 'Health probe timed out.');
    try {
      final result = await executor
          .exec(healthCommand, timeout: timeout)
          .timeout(timeout);
      if (result.exitCode != 0) {
        return (
          false,
          'GET /global/health: exit code ${result.exitCode}'
              '${result.stderr.trim().isEmpty ? '' : '\nstderr: ${_lastLines(result.stderr, 5)}'}',
        );
      }
      final separator = result.stdout.lastIndexOf('\n');
      if (separator == -1 ||
          result.stdout.substring(separator + 1).trim() != '200') {
        return (
          false,
          'GET /global/health: HTTP status '
              '${separator == -1 ? 'unknown' : result.stdout.substring(separator + 1).trim()}',
        );
      }
      final json = jsonDecode(result.stdout.substring(0, separator));
      if (json is Map && json['healthy'] == true) return (true, null);
      return (false, 'GET /global/health: HTTP 200, healthy=false.');
    } on TimeoutException catch (error) {
      return (false, '${error.runtimeType}: $error');
    } on FormatException catch (error) {
      return (false, '${error.runtimeType}: $error');
    } catch (error) {
      return (false, '${error.runtimeType}: $error');
    }
  }

  static String _commandDiagnostic(String label, ExecResult result) =>
      '$label: exit code ${result.exitCode}'
      '${result.stderr.trim().isEmpty ? '' : '\nstderr: ${_lastLines(result.stderr, 5)}'}';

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

  static String _lastLines(String text, int count) => text
      .split('\n')
      .where((line) => line.isNotEmpty)
      .toList()
      .reversed
      .take(count)
      .toList()
      .reversed
      .join('\n');
}
