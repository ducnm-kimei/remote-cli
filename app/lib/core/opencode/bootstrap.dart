import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math';

import '../connection/connection_failure.dart';
import '../ssh/ssh_connector.dart';
import 'semver.dart';
import '../util/redact.dart';

const opencodeRemotePort = 4096;
const opencodeInstallTimeout = Duration(minutes: 5);

enum BootstrapStage { locatingOpencode, startingServer, openingTunnel }

class OpencodeRecoveryBudget {
  bool used = false;
  String diagnostics = '';

  bool claim() {
    if (used) return false;
    used = true;
    return true;
  }
}

String shellQuote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

class OpencodeBootstrap {
  OpencodeBootstrap(
    this.executor, {
    this.startTimeout = const Duration(seconds: 15),
    this.pollInterval = const Duration(milliseconds: 500),
    this.recoveryTimeout = const Duration(seconds: 20),
    this.cancellation,
    DateTime Function()? now,
    Future<void> Function(Duration)? delay,
  }) : _now = now ?? DateTime.now,
       _delay = delay ?? Future<void>.delayed;

  final RemoteExecutor executor;
  final Duration startTimeout;
  final Duration pollInterval;
  final Duration recoveryTimeout;
  final ConnectionCancellation? cancellation;

  Future<T> _bind<T>(Future<T> operation) =>
      cancellation?.bind(operation) ?? operation;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _delay;

  OpencodeVersion? detectedVersion;
  String? serverPassword;

  OpencodeProtocol get protocol =>
      detectedVersion?.protocol ?? OpencodeProtocol.v1;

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
      "curl -sS --connect-timeout 2 -m 2 -w '\\n%{http_code}\\n%{content_type}' "
      'http://127.0.0.1:$opencodeRemotePort/global/health';
  static String get v2HealthCommand =>
      "curl -sS --connect-timeout 2 -m 2 -w '\\n%{http_code}\\n%{content_type}' "
      '--config - http://127.0.0.1:$opencodeRemotePort/api/info';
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

  static String get restartCommand => loginShellCommand(restartScript);

  static const restartScript = r'''
set -eu
# Validate every listener before touching a process or a service manager.
rc_pids=''
if command -v lsof >/dev/null 2>&1; then
  rc_pids=$(lsof -nP -tiTCP:4096 -sTCP:LISTEN 2>/dev/null || true)
elif command -v ss >/dev/null 2>&1; then
  rc_listeners=$(ss -H -ltnp 'sport = :4096')
  rc_pids=$(printf '%s\n' "$rc_listeners" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u || true)
  if [ -n "$rc_listeners" ] && [ -z "$rc_pids" ]; then
    printf 'Không xác minh được tiến trình đang nghe cổng 4096. Không dừng tiến trình.\n' >&2
    exit 73
  fi
else
  printf 'Cần lsof hoặc ss để xác minh tiến trình trên cổng 4096.\n' >&2
  exit 73
fi
rc_is_opencode() (
  set -f
  set -- $1
  [ "$#" -ge 2 ] || exit 1
  case "${1##*/}" in
    opencode) shift ;;
    node|nodejs|bun)
      shift
      case "${1##*/}" in opencode|opencode.js) shift ;; *) exit 1 ;; esac ;;
    *) exit 1 ;;
  esac
  [ "${1:-}" = serve ] || exit 1
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --port) [ "${2:-}" != 4096 ] || exit 0 ;;
      --port=4096) exit 0 ;;
    esac
    shift
  done
  exit 1
)
for rc_pid in $rc_pids; do
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  printf 'PID=%s command=%s\n' "$rc_pid" "$rc_command"
  if ! rc_is_opencode "$rc_command"; then
    printf 'Không dừng tiến trình lạ đang nghe cổng 4096.\n' >&2
    exit 73
  fi
done
[ -n "$rc_pids" ] || exit 0
rc_label=dev.remotecli.opencode
rc_domain="gui/$(id -u)/$rc_label"
if command -v launchctl >/dev/null 2>&1 && launchctl print "$rc_domain" >/dev/null 2>&1; then
  rc_service_pid=$(launchctl print "$rc_domain" | sed -n 's/^[[:space:]]*pid = \([0-9]*\).*/\1/p')
  for rc_pid in $rc_pids; do
    if [ "$rc_service_pid" = "$rc_pid" ]; then launchctl kickstart -k "$rc_domain"; exit $?; fi
  done
fi
if command -v systemctl >/dev/null 2>&1; then
  for rc_service in remotecli-opencode opencode-remote.service; do
    rc_service_pid=$(systemctl --user show "$rc_service" -p MainPID --value 2>/dev/null || true)
    for rc_pid in $rc_pids; do
      if [ "$rc_service_pid" = "$rc_pid" ]; then systemctl --user restart "$rc_service"; exit $?; fi
    done
  done
fi
rc_wait_for_exit() {
  rc_wait_pid=$1
  rc_wait_remaining=$2
  while [ "$rc_wait_remaining" -gt 0 ]; do
    if ! kill -0 "$rc_wait_pid" 2>/dev/null; then return 0; fi
    sleep 0.1
    rc_wait_remaining=$((rc_wait_remaining - 1))
  done
  ! kill -0 "$rc_wait_pid" 2>/dev/null
}
for rc_pid in $rc_pids; do
  # Recheck after consulting the service managers before signalling a PID.
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  if [ -n "$rc_command" ] && rc_is_opencode "$rc_command"; then
    kill "$rc_pid" 2>/dev/null || true
    if rc_wait_for_exit "$rc_pid" 30; then continue; fi
    # The PID may have been reused during the SIGTERM grace period.
    rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
    if ! kill -0 "$rc_pid" 2>/dev/null; then continue; fi
    if ! rc_is_opencode "$rc_command"; then
      printf 'Không gửi SIGKILL cho tiến trình lạ hoặc chưa xác minh được: PID=%s command=%s\n' "$rc_pid" "$rc_command" >&2
      exit 73
    fi
    kill -9 "$rc_pid" 2>/dev/null || true
    if ! rc_wait_for_exit "$rc_pid" 20; then
      printf 'Không dừng được opencode PID=%s sau SIGTERM (3s) và SIGKILL (2s).\n' "$rc_pid" >&2
      exit 74
    fi
  fi
done
''';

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

  Future<String> restartServer({
    void Function(String)? onOutput,
    OpencodeProtocol protocol = OpencodeProtocol.v1,
  }) async {
    final command = protocol == OpencodeProtocol.v2
        ? v2StopCommand
        : restartCommand;
    final result = await executor.execStreaming(
      command,
      timeout: const Duration(seconds: 30),
      onOutput: onOutput ?? (_) {},
    );
    if (result.exitCode != 0) {
      throw ConnectionFailure(
        result.exitCode == 73
            ? ConnectionErrorCode.opencodePortOccupied
            : ConnectionErrorCode.serverStartFailed,
        result.exitCode == 73
            ? 'Không dừng tiến trình lạ hoặc chưa xác minh được trên cổng 4096.'
            : 'Không khởi động lại được server opencode.',
        step: ConnectionStep.health,
        details: _safeDetail('${result.stdout}\nstderr: ${result.stderr}'),
      );
    }
    return _safeDetail(result.stdout);
  }

  Future<String> ensureServer({
    void Function(BootstrapStage)? onStage,
    String? knownBinary,
    OpencodeVersion? knownVersion,
    String? knownPassword,
    Future<String> Function()? ensureV2Password,
    OpencodeRecoveryBudget? recovery,
    bool forceRestart = false,
    void Function()? onRestart,
    bool allowRestart = true,
  }) async {
    cancellation?.check();
    onStage?.call(BootstrapStage.locatingOpencode);
    final binary = knownBinary ?? await locateBinary();
    cancellation?.check();
    final version = knownVersion ?? await detectVersion(binary);
    detectedVersion = version;
    final password = version.protocol == OpencodeProtocol.v2
        ? knownPassword ??
              await ensureV2Password?.call() ??
              generateServerPassword()
        : null;
    serverPassword = password;
    final budget = recovery ?? OpencodeRecoveryBudget();
    final initial = forceRestart
        ? null
        : await _healthCheck(protocol: version.protocol, password: password);
    cancellation?.check();
    var healthDetail = initial?.$2;
    var healthTimedOut = initial?.$3 ?? false;
    if (initial?.$5 == true) {
      throw const ConnectionFailure(
        ConnectionErrorCode.opencodeProtocolMismatch,
        'Phiên bản opencode không khớp giao thức.',
        step: ConnectionStep.health,
        detail: 'HTTP 200 trả về HTML thay vì JSON.',
      );
    }
    if (!forceRestart && healthDetail == null) return binary;
    var restarting = forceRestart || initial?.$3 == true;
    if (version.protocol == OpencodeProtocol.v2 && initial?.$4 == 401) {
      final verified = await executor.exec(v2ListenerCheckCommand);
      cancellation?.check();
      if (verified.exitCode != 0) {
        throw const ConnectionFailure(
          ConnectionErrorCode.opencodeV2PasswordMismatch,
          'Cổng 4096 có opencode v2 với mật khẩu khác.',
          step: ConnectionStep.health,
          detail: 'Không khởi động lại vì tiến trình trên cổng 4096 chưa được xác minh là opencode serve.',
        );
      }
      restarting = true;
    }
    var restartDetail = '';
    DateTime? recoveryDeadline;
    if (restarting && !allowRestart) {
      throw const ConnectionFailure(
        ConnectionErrorCode.opencodeUnresponsive,
        'opencode chưa sẵn sàng sau khi khởi động lại.',
        step: ConnectionStep.health,
      );
    }
    if (restarting) {
      if (!budget.claim()) {
        throw ConnectionFailure(
          ConnectionErrorCode.opencodeUnresponsive,
          'opencode trên server không phản hồi',
          step: ConnectionStep.health,
          detail: _safeDetail(
            'Đã thử khởi động lại tự động một lần.\n${budget.diagnostics}\n$healthDetail',
          ),
        );
      }
      onRestart?.call();
      final watch = Stopwatch()..start();
      developer.log('event=start step=restartOpencode', name: 'rc.connect');
      try {
        restartDetail = await _bind(restartServer(protocol: version.protocol));
        budget.diagnostics = restartDetail;
        developer.log(
          'event=ok step=restartOpencode elapsedMs=${watch.elapsedMilliseconds}',
          name: 'rc.connect',
        );
        recoveryDeadline = _now().add(recoveryTimeout);
      } catch (error) {
        developer.log(
          'event=error step=restartOpencode elapsedMs=${watch.elapsedMilliseconds} errorType=${error.runtimeType}',
          name: 'rc.connect',
          level: 1000,
        );
        if (error is ConnectionFailure &&
            error.code == ConnectionErrorCode.serverStartFailed) {
          throw ConnectionFailure(
            ConnectionErrorCode.opencodeUnresponsive,
            'opencode trên server không phản hồi',
            step: ConnectionStep.health,
            detail: _safeDetail(
              'Thời gian chờ health: 2000ms\n$healthDetail\n${error.detail}',
            ),
          );
        }
        rethrow;
      }
      if (version.protocol == OpencodeProtocol.v1) {
        final restartGrace = _now().add(const Duration(seconds: 2));
        while (_now().isBefore(restartGrace) &&
            _now().isBefore(recoveryDeadline)) {
          final remaining = restartGrace.difference(_now());
          final health = await _healthCheck(
            protocol: version.protocol,
            password: password,
            timeout: _min(remaining, const Duration(seconds: 2)),
          );
          healthDetail = health.$2;
          if (health.$1) return binary;
          final wait = restartGrace.difference(_now());
          if (wait <= Duration.zero) break;
          await _delay(_min(pollInterval, wait));
        }
      }
    }

    onStage?.call(BootstrapStage.startingServer);
    cancellation?.check();
    final started = version.protocol == OpencodeProtocol.v2
        ? await _bind(
            executor.execStreaming(
              startCommand(binary, protocol: version.protocol),
              stdin: utf8.encode('$password\n'),
              onOutput: (_) {},
            ),
          )
        : await _bind(executor.exec(startCommand(binary)));
    if (started.exitCode == 0) {
      final deadline = recoveryDeadline ?? _now().add(startTimeout);
      while (_now().isBefore(deadline)) {
        final remaining = deadline.difference(_now());
        final health = await _healthCheck(
          protocol: version.protocol,
          password: password,
          timeout: _min(remaining, const Duration(seconds: 3)),
        );
        if (health.$5) {
          throw const ConnectionFailure(
            ConnectionErrorCode.opencodeProtocolMismatch,
            'Phiên bản opencode không khớp giao thức.',
            step: ConnectionStep.health,
            detail: 'HTTP 200 trả về HTML thay vì JSON.',
          );
        }
        healthDetail = health.$2;
        healthTimedOut = health.$3;
        if (healthDetail == null) {
          return binary;
        }
        final wait = deadline.difference(_now());
        if (wait <= Duration.zero) break;
        await _delay(_min(pollInterval, wait));
      }
    }
    if (allowRestart &&
        !restarting &&
        healthTimedOut &&
        started.exitCode == 0) {
      return ensureServer(
        knownBinary: binary,
        knownVersion: version,
        knownPassword: password,
        onStage: onStage,
        recovery: budget,
        forceRestart: true,
        onRestart: onRestart,
      );
    }
    String? logTail;
    try {
      final log = await executor.exec(
        logCommand,
        timeout: const Duration(seconds: 3),
      );
      logTail = log.stdout
          .split('\n')
          .where((line) => line.isNotEmpty && !_containsPassword(line))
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
        '${started.stderr.trim().isEmpty ? '' : '\nstderr: ${_lastLines(_withoutPasswordLines(started.stderr), 10)}'}';
    if (started.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.serverStartFailed,
        'Không khởi động được server opencode.',
        step: ConnectionStep.startServer,
        detail: _safeDetail('$commandDetail\n$logTail', password),
      );
    }
    throw ConnectionFailure(
      restarting
          ? ConnectionErrorCode.opencodeUnresponsive
          : ConnectionErrorCode.opencodeUnhealthy,
      'opencode trên server không phản hồi',
      step: ConnectionStep.health,
      detail: _safeDetail(
        'Thời gian chờ: ${(restarting ? recoveryTimeout : startTimeout).inSeconds}s\n$restartDetail\n$commandDetail\n$healthDetail\n$logTail',
        password,
      ),
    );
  }

  Future<String> locateBinary() async {
    cancellation?.check();
    final diagnostics = <String>[];
    final login = await _bind(executor.exec(loginLookup));
    diagnostics.add(
      _commandDiagnostic('command -v opencode (login shell)', login),
    );
    final loginPath = _absolutePath(login.stdout);
    if (loginPath != null && await _isExecutable(loginPath)) return loginPath;

    final interactive = await _bind(executor.exec(interactiveLookup));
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

    final probe = await _bind(executor.exec(probeCommand));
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

  Future<OpencodeVersion> detectVersion(String binary) async {
    cancellation?.check();
    final result = await _bind(
      executor.exec('${shellQuote(binary)} --version'),
    );
    if (result.exitCode != 0) {
      throw const ConnectionFailure(
        ConnectionErrorCode.opencodeProtocolMismatch,
        'Không xác định được phiên bản opencode.',
        step: ConnectionStep.locateOpencode,
        detail: 'Lệnh opencode --version thất bại.',
      );
    }
    final version = OpencodeVersion.parseOutput(result.stdout);
    if (version == null) {
      throw const ConnectionFailure(
        ConnectionErrorCode.opencodeProtocolMismatch,
        'Không xác định được phiên bản opencode.',
        step: ConnectionStep.locateOpencode,
        detail: 'Kết quả opencode --version không có phiên bản hợp lệ.',
      );
    }
    return version;
  }

  static String generateServerPassword() => base64UrlEncode(
    List<int>.generate(32, (_) => Random.secure().nextInt(256)),
  ).replaceAll('=', '');

  Future<bool> _isExecutable(String path) async =>
      (await _bind(
        executor.exec(
          'test -f ${shellQuote(path)} && test -x ${shellQuote(path)}',
        ),
      )).exitCode ==
      0;

  Future<(bool, String?, bool, int?, bool)> _healthCheck({
    OpencodeProtocol protocol = OpencodeProtocol.v1,
    String? password,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (timeout <= Duration.zero) {
      return (false, 'Health probe timed out.', true, null, false);
    }
    try {
      cancellation?.check();
      final result = await _bind(() async {
        final command = protocol == OpencodeProtocol.v2
            ? v2HealthCommand
            : healthCommand;
        final operation = protocol == OpencodeProtocol.v2
            ? executor.execStreaming(
                command,
                timeout: timeout,
                stdin: utf8.encode('user = "opencode:${password ?? ''}"\n'),
                onOutput: (_) {},
              )
            : executor.exec(command, timeout: timeout);
        return operation.timeout(timeout);
      }());
      if (result.exitCode != 0) {
        return (
          false,
          'GET ${protocol == OpencodeProtocol.v2 ? '/api/info' : '/global/health'}: exit code ${result.exitCode}'
              '${result.stderr.trim().isEmpty ? '' : '\nstderr: ${_lastLines(result.stderr, 5)}'}',
          result.exitCode == 28,
          null,
          false,
        );
      }
      final lines = result.stdout.split('\n');
      while (lines.isNotEmpty && lines.last.isEmpty) {
        lines.removeLast();
      }
      final statusIndex = lines.lastIndexWhere(
        (line) => RegExp(r'^\d{3}$').hasMatch(line.trim()),
      );
      final status = statusIndex < 0
          ? null
          : int.tryParse(lines[statusIndex].trim());
      if (status != 200) {
        return (
          false,
          'GET ${protocol == OpencodeProtocol.v2 ? '/api/info' : '/global/health'}: HTTP status ${status ?? 'unknown'}',
          false,
          status,
          false,
        );
      }
      final contentType = statusIndex + 1 < lines.length
          ? lines[statusIndex + 1].toLowerCase()
          : '';
      final body = lines.take(statusIndex).join('\n');
      if (contentType.contains('text/html') ||
          body.trimLeft().startsWith('<')) {
        return (
          false,
          'HTTP 200 trả về HTML thay vì JSON.',
          false,
          status,
          true,
        );
      }
      final json = jsonDecode(body);
      if (protocol == OpencodeProtocol.v2) {
        if (json is Map && json['version'] is String) {
          return (true, null, false, status, false);
        }
        return (
          false,
          'GET /api/info: JSON thiếu version.',
          false,
          status,
          false,
        );
      }
      if (json is Map && json['healthy'] == true) {
        return (true, null, false, status, false);
      }
      return (
        false,
        'GET /global/health: HTTP 200, healthy=false.',
        false,
        status,
        false,
      );
    } on ConnectionCancelled {
      rethrow;
    } on TimeoutException catch (error) {
      return (
        false,
        'Thời gian chờ health: ${timeout.inMilliseconds}ms\n${error.runtimeType}: $error',
        true,
        null,
        false,
      );
    } on FormatException catch (error) {
      return (false, '${error.runtimeType}: $error', false, null, false);
    } catch (error) {
      return (false, '${error.runtimeType}: $error', false, null, false);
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

  static String startCommand(
    String binary, {
    OpencodeProtocol protocol = OpencodeProtocol.v1,
  }) {
    if (protocol == OpencodeProtocol.v2) return v2StartCommand(binary);
    final directory = binary.substring(0, binary.lastIndexOf('/'));
    final script =
        'mkdir -p ~/.local/state/remote-cli && cd ~ && '
        '(PATH=${shellQuote(directory)}:"\$PATH" nohup ${shellQuote(binary)} '
        'serve --hostname 127.0.0.1 --port $opencodeRemotePort '
        '>> ~/.local/state/remote-cli/opencode.log 2>&1 < /dev/null &)';
    return '/bin/sh -c ${shellQuote(script)}';
  }

  static String v2StartCommand(String binary) {
    final directory = binary.substring(0, binary.lastIndexOf('/'));
    final script =
        'IFS= read -r OPENCODE_SERVER_PASSWORD || exit 1; '
        'export OPENCODE_SERVER_PASSWORD; '
        'mkdir -p ~/.local/state/remote-cli && cd ~ && '
        '(PATH=${shellQuote(directory)}:"\$PATH" nohup ${shellQuote(binary)} '
        'serve --hostname 127.0.0.1 --port $opencodeRemotePort '
        '>> ~/.local/state/remote-cli/opencode.log 2>&1 < /dev/null &)';
    return '/bin/sh -c ${shellQuote(script)}';
  }

  static String get v2ListenerCheckCommand =>
      '/bin/sh -c ${shellQuote(_v2ListenerScript)} -- check';

  static String get v2StopCommand =>
      '/bin/sh -c ${shellQuote(_v2ListenerScript)} -- stop';

  static const _v2ListenerScript = r'''
set -eu
rc_pids=''
if command -v lsof >/dev/null 2>&1; then
  rc_pids=$(lsof -nP -tiTCP:4096 -sTCP:LISTEN 2>/dev/null || true)
elif command -v ss >/dev/null 2>&1; then
  rc_listeners=$(ss -H -ltnp 'sport = :4096')
  rc_pids=$(printf '%s\n' "$rc_listeners" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u || true)
  if [ -n "$rc_listeners" ] && [ -z "$rc_pids" ]; then exit 73; fi
else
  exit 73
fi
rc_is_opencode_serve_4096() (
  set -f
  set -- $1
  [ "$#" -ge 2 ] || exit 1
  case "${1##*/}" in
    opencode) shift ;;
    node|nodejs|bun)
      shift
      case "${1##*/}" in opencode|opencode.js) shift ;; *) exit 1 ;; esac ;;
    *) exit 1 ;;
  esac
  [ "${1:-}" = serve ] || exit 1
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --port) [ "${2:-}" = 4096 ] && exit 0 ;;
      --port=4096) exit 0 ;;
    esac
    shift
  done
  exit 1
)
if [ -z "$rc_pids" ]; then
  [ "${1:-check}" = stop ] && exit 0
  exit 73
fi
for rc_pid in $rc_pids; do
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  rc_is_opencode_serve_4096 "$rc_command" || exit 73
done
[ "${1:-check}" = stop ] || exit 0
for rc_pid in $rc_pids; do
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  if [ -n "$rc_command" ] && rc_is_opencode_serve_4096 "$rc_command"; then
    kill "$rc_pid" 2>/dev/null || true
    rc_wait=30
    while kill -0 "$rc_pid" 2>/dev/null && [ "$rc_wait" -gt 0 ]; do
      sleep 0.1
      rc_wait=$((rc_wait - 1))
    done
    if kill -0 "$rc_pid" 2>/dev/null; then
      rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
      rc_is_opencode_serve_4096 "$rc_command" || exit 73
      kill -9 "$rc_pid" 2>/dev/null || true
    fi
  fi
done
''';

  static Duration _min(Duration a, Duration b) => a < b ? a : b;

  static bool _containsPassword(String line) =>
      RegExp(r'password', caseSensitive: false).hasMatch(line);

  static String _withoutPasswordLines(String value) =>
      value.split('\n').where((line) => !_containsPassword(line)).join('\n');

  static String _safeDetail(String value, [String? secret]) {
    if (secret != null && secret.isNotEmpty) {
      value = value.replaceAll(secret, '[đã ẩn]');
    }
    value = _withoutPasswordLines(value);
    final masked = SecretMasker.mask(value);
    var text = masked.text;
    for (final placeholder in masked.secrets.keys) {
      text = text.replaceAll(placeholder, '[đã ẩn]');
    }
    text = _lastLines(text, 40);
    return text.length > 4000 ? text.substring(text.length - 4000) : text;
  }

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
