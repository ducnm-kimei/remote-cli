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

/// Password of the opencode v2 server, relative to the remote home directory.
/// Service definitions read it at start; it never enters a plist, a unit, a
/// command line or a log.
const opencodePasswordFile = '.local/state/remote-cli/opencode.password';
const opencodeServiceLabel = 'dev.remotecli.opencode';

enum BootstrapStage { locatingOpencode, startingServer, openingTunnel }

enum OpencodeServiceKind { none, launchd, systemd }

/// The service manager keeping `opencode serve` alive, when there is one.
class OpencodeService {
  const OpencodeService(this.kind, {this.unit, this.path, this.home = ''});

  final OpencodeServiceKind kind;

  /// systemd unit including its `.service` suffix.
  final String? unit;

  /// On-disk LaunchAgent plist or systemd unit.
  final String? path;
  final String home;

  bool get managed => kind != OpencodeServiceKind.none;

  /// Parses `serviceInspectCommand` output: home, kind, unit, file.
  factory OpencodeService.parse(String output) {
    final lines = output.trim().split('\n');
    String line(int index) => index < lines.length ? lines[index].trim() : '';
    final path = line(3);
    if (path.isEmpty || path == '-') {
      return const OpencodeService(OpencodeServiceKind.none);
    }
    return switch (line(1)) {
      'launchd' => OpencodeService(
        OpencodeServiceKind.launchd,
        path: path,
        home: line(0),
      ),
      'systemd' => OpencodeService(
        OpencodeServiceKind.systemd,
        unit: line(2),
        path: path,
        home: line(0),
      ),
      _ => const OpencodeService(OpencodeServiceKind.none),
    };
  }
}

class OpencodeRestart {
  const OpencodeRestart({required this.detail, required this.serviceManaged});

  final String detail;
  final bool serviceManaged;
}

/// One health request against the server on port 4096.
class _Probe {
  const _Probe({
    this.ok = false,
    this.detail,
    this.timedOut = false,
    this.status,
    this.html = false,
    this.refused = false,
    this.version,
  });

  final bool ok;
  final String? detail;
  final bool timedOut;
  final int? status;
  final bool html;
  final bool refused;
  final String? version;
}

enum _ServerKind { v1, v2, v2Auth, none, html, unresponsive, unavailable }

class _Running {
  const _Running(this.kind, {this.protocol, this.version, this.detail});

  final _ServerKind kind;
  final OpencodeProtocol? protocol;
  final String? version;
  final String? detail;
}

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

  /// Version of the CLI on disk. It only decides restarts and start commands.
  OpencodeVersion? detectedVersion;

  /// Version reported by the server on port 4096, when it answers.
  String? runningVersion;
  String? binaryPath;
  String? serverPassword;
  OpencodeUpdateStatus update = OpencodeUpdateStatus.unknown;
  OpencodeProtocol? _runningProtocol;

  /// Protocol of the server the app will talk to: the running server's when
  /// it answers, otherwise the installed binary's.
  OpencodeProtocol get protocol =>
      _runningProtocol ?? detectedVersion?.protocol ?? OpencodeProtocol.v1;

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

  static String _curl(String path, {bool auth = false, bool headers = false}) =>
      "curl -sS --connect-timeout 2 -m 2 -w '\\n%{http_code}\\n%{content_type}' "
      '${auth ? '--config - ' : ''}'
      '${headers ? '--dump-header - ' : ''}'
      '${shellQuote('http://127.0.0.1:$opencodeRemotePort$path')}';
  static String get healthCommand => _curl('/global/health');
  static String get v2HealthCommand => _curl('/api/info', auth: true);
  static const readPasswordCommand =
      'cat "\$HOME/$opencodePasswordFile" 2>/dev/null';
  static const logCommand = 'tail -n 20 ~/.local/state/remote-cli/opencode.log';

  // Sessions, pending permissions and questions of the running server, read
  // with that server's own protocol before any restart.
  static String get v1SessionStatusCommand => _curl('/session/status');
  static String get v1PermissionCommand => _curl('/permission');
  static String get v1QuestionCommand => _curl('/question');
  static String v1GlobalSessionsCommand({String? cursor}) => _curl(
    '/experimental/session?${Uri(queryParameters: {'limit': '200', 'archived': 'true', 'cursor': ?cursor}).query}',
    headers: true,
  );
  static String get v2ActiveSessionsCommand =>
      _curl('/api/session/active', auth: true);
  static String get v2PermissionRequestsCommand =>
      _curl('/api/permission/request', auth: true);
  static String get v2FormsCommand => _curl('/api/form', auth: true);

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

  /// Which manager owns `opencode serve`: home, kind, unit and service file.
  static const serviceInspectScript = r'''
set -eu
printf '%s\n' "$HOME"
rc_label=dev.remotecli.opencode
if command -v launchctl >/dev/null 2>&1 && launchctl print "gui/$(id -u)/$rc_label" >/dev/null 2>&1; then
  printf 'launchd\n-\n%s\n' "$HOME/Library/LaunchAgents/$rc_label.plist"
  exit 0
fi
if command -v systemctl >/dev/null 2>&1; then
  for rc_unit in remotecli-opencode.service opencode-remote.service; do
    rc_file="$HOME/.config/systemd/user/$rc_unit"
    if [ -f "$rc_file" ] || [ "$(systemctl --user show "$rc_unit" -p LoadState --value 2>/dev/null || true)" = loaded ]; then
      printf 'systemd\n%s\n%s\n' "$rc_unit" "$rc_file"
      exit 0
    fi
  done
fi
printf 'none\n-\n-\n'
''';
  static String get serviceInspectCommand =>
      '/bin/sh -c ${shellQuote(serviceInspectScript)}';

  /// Restarts through the service manager or stops a verified unmanaged
  /// listener. Arguments: none|launchd|systemd, unit, reload|-. When run
  /// without arguments, it detects a manager by the verified listener PID.
  static const restartScript = r'''
set -eu
rc_kind=${1:-auto}
rc_unit=${2:-}
rc_reload=${3:-}
case "$rc_kind" in
  launchd)
    rc_domain="gui/$(id -u)"
    rc_job="$rc_domain/dev.remotecli.opencode"
    if [ "$rc_reload" = reload ]; then
      launchctl bootout "$rc_job"
      rc_wait=50
      while launchctl print "$rc_job" >/dev/null 2>&1; do
        if [ "$rc_wait" -eq 0 ]; then
          printf 'LaunchAgent opencode chưa dừng sau 5 giây.\n' >&2
          exit 74
        fi
        sleep 0.1
        rc_wait=$((rc_wait - 1))
      done
      launchctl bootstrap "$rc_domain" "$HOME/Library/LaunchAgents/dev.remotecli.opencode.plist"
    else
      launchctl kickstart -k "$rc_job"
    fi
    exit 0
    ;;
  systemd)
    [ "$rc_reload" != reload ] || systemctl --user daemon-reload
    systemctl --user restart "$rc_unit"
    exit 0
    ;;
esac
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
# Validate every listener before touching a process or a service manager.
for rc_pid in $rc_pids; do
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  if ! rc_is_opencode "$rc_command"; then
    printf 'Không dừng tiến trình lạ đang nghe cổng 4096.\n' >&2
    exit 73
  fi
  printf 'PID=%s\n' "$rc_pid"
done
if [ "$rc_kind" = auto ] && [ -n "$rc_pids" ]; then
  rc_job="gui/$(id -u)/dev.remotecli.opencode"
  rc_managed_pid=$(launchctl print "$rc_job" 2>/dev/null | sed -n 's/^[[:space:]]*pid = \([0-9]*\).*/\1/p')
  if [ "$rc_pids" = "$rc_managed_pid" ]; then
    launchctl kickstart -k "$rc_job"
    exit 0
  fi
  for rc_unit in remotecli-opencode.service opencode-remote.service; do
    rc_managed_pid=$(systemctl --user show "$rc_unit" -p MainPID --value 2>/dev/null || true)
    if [ "$rc_pids" = "$rc_managed_pid" ]; then
      systemctl --user restart "$rc_unit"
      exit 0
    fi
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
  # Recheck the command before signalling a PID.
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  if [ -n "$rc_command" ] && rc_is_opencode "$rc_command"; then
    kill "$rc_pid" 2>/dev/null || true
    if rc_wait_for_exit "$rc_pid" 30; then continue; fi
    # The PID may have been reused during the SIGTERM grace period.
    rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
    if ! kill -0 "$rc_pid" 2>/dev/null; then continue; fi
    if ! rc_is_opencode "$rc_command"; then
      printf 'Không gửi SIGKILL cho tiến trình lạ hoặc chưa xác minh được: PID=%s\n' "$rc_pid" >&2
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

  static String get restartCommand =>
      serviceRestartCommand(const OpencodeService(OpencodeServiceKind.none));

  static String serviceRestartCommand(
    OpencodeService service, {
    bool reload = false,
  }) =>
      '/bin/sh -c ${shellQuote(restartScript)} -- ${service.kind.name} '
      '${shellQuote(service.unit ?? '-')} ${reload ? 'reload' : '-'}';

  /// Replaces the password file atomically; the secret arrives on stdin.
  static const writePasswordScript = r'''
set -eu
umask 077
rc_dir="$HOME/.local/state/remote-cli"
mkdir -p "$rc_dir"
rc_tmp=$(mktemp "$rc_dir/.opencode.password.XXXXXX")
trap 'rm -f "$rc_tmp"' EXIT
cat > "$rc_tmp"
chmod 600 "$rc_tmp"
mv -f "$rc_tmp" "$rc_dir/opencode.password"
''';

  static String get writePasswordCommand =>
      '/bin/sh -c ${shellQuote(writePasswordScript)}';

  /// Writes a service file from stdin. Arguments: path, plist|- .
  static const serviceFileWriteScript = r'''
set -eu
rc_target=$1
mkdir -p "$(dirname "$rc_target")"
rc_tmp=$(mktemp "$rc_target.remote-cli.XXXXXX")
trap 'rm -f "$rc_tmp"' EXIT
cat > "$rc_tmp"
if [ "$2" = plist ]; then
  plutil -lint -- "$rc_tmp" >/dev/null
fi
chmod 644 "$rc_tmp"
mv -f "$rc_tmp" "$rc_target"
''';

  static String serviceFileWriteCommand(String path, {bool plist = false}) =>
      '/bin/sh -c ${shellQuote(serviceFileWriteScript)} -- '
      '${shellQuote(path)} ${plist ? 'plist' : '-'}';

  /// Shell command a v2 service runs: the password is read from its private
  /// file at start, never embedded in the plist or unit.
  static String serviceWrapper(String binary) =>
      'IFS= read -r OPENCODE_SERVER_PASSWORD < "\$HOME/$opencodePasswordFile" '
      '|| exit 1; export OPENCODE_SERVER_PASSWORD; '
      'exec ${shellQuote(binary)} serve --hostname 127.0.0.1 --port '
      '$opencodeRemotePort';

  static String servicePath(String binary) =>
      '${binary.substring(0, binary.lastIndexOf('/'))}:'
      '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin';

  static String _xml(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  static String launchAgentPlist(
    String binary, {
    required String home,
    required bool password,
  }) {
    final program = password
        ? '<string>/bin/sh</string>\n    <string>-c</string>\n'
              '    <string>${_xml(serviceWrapper(binary))}</string>'
        : [
                binary,
                'serve',
                '--hostname',
                '127.0.0.1',
                '--port',
                '$opencodeRemotePort',
              ]
              .map((argument) => '<string>${_xml(argument)}</string>')
              .join('\n    ');
    final log = '$home/Library/Logs/remotecli-opencode.log';
    return '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$opencodeServiceLabel</string>
  <key>ProgramArguments</key>
  <array>
    $program
  </array>
  <key>WorkingDirectory</key>
  <string>${_xml(home)}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${_xml(servicePath(binary))}</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>2</integer>
  <key>StandardOutPath</key>
  <string>${_xml(log)}</string>
  <key>StandardErrorPath</key>
  <string>${_xml(log)}</string>
</dict>
</plist>
''';
  }

  static String _systemd(String value) => value
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('%', '%%')
      .replaceAll(r'$', r'$$');

  static String systemdUnit(String binary, {required bool password}) {
    final start = password
        ? '/bin/sh -c "${_systemd(serviceWrapper(binary))}"'
        : '"${_systemd(binary)}" serve --hostname 127.0.0.1 --port '
              '$opencodeRemotePort';
    return '''[Unit]
Description=OpenCode server for remote-cli (loopback only)
StartLimitIntervalSec=0

[Service]
Type=simple
WorkingDirectory=%h
Environment="PATH=${_systemd(servicePath(binary))}"
ExecStart=$start
Restart=always
RestartSec=2
StandardOutput=journal
StandardError=journal
SyslogIdentifier=remotecli-opencode

[Install]
WantedBy=default.target
''';
  }

  /// A service file is current when it runs this binary and its password
  /// handling matches the target protocol.
  static bool serviceFileMatches(
    String content, {
    required String binary,
    required bool password,
  }) =>
      content.contains(binary) &&
      content.contains('opencode.password') == password;

  static ConnectionFailure protocolMismatchFailure({
    String? installedVersion,
  }) => ConnectionFailure(
    ConnectionErrorCode.opencodeProtocolMismatch,
    newerSemver(installedVersion, maxTestedOpencode)
        ? 'opencode $installedVersion mới hơn bản app đã kiểm '
              '(≤ $maxTestedOpencode), hãy cập nhật app.'
        : 'Phiên bản opencode không khớp giao thức. Hãy khởi động lại '
              'opencode; nếu vẫn lỗi, hãy cập nhật app.',
    step: ConnectionStep.health,
    detail: 'HTTP 200 trả về HTML thay vì JSON.',
  );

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

  Future<void> upgrade({
    required void Function(String) onOutput,
    Future<String> Function()? ensureV2Password,
  }) async {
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
    final protocol = (await detectVersion(binary)).protocol;
    final password = protocol == OpencodeProtocol.v2
        ? await ensureV2Password?.call()
        : null;
    await restartServer(
      onOutput: onOutput,
      binary: binary,
      protocol: protocol,
      password: password,
    );
  }

  /// Stops the server on port 4096 and lets its service manager, if any,
  /// start it again. Without a manager the caller starts the server itself.
  Future<OpencodeRestart> restartServer({
    void Function(String)? onOutput,
    OpencodeProtocol protocol = OpencodeProtocol.v1,
    String? password,
    String? binary,
    bool stopUnmanaged = true,
  }) async {
    var service = const OpencodeService(OpencodeServiceKind.none);
    try {
      final inspected = await _bind(
        executor.exec(
          serviceInspectCommand,
          timeout: const Duration(seconds: 5),
        ),
      );
      service = OpencodeService.parse(inspected.stdout);
    } on ConnectionCancelled {
      rethrow;
    } catch (_) {
      // Without a readable answer nothing is assumed about a service manager.
    }
    var reload = false;
    if (!service.managed && !stopUnmanaged) {
      return const OpencodeRestart(detail: '', serviceManaged: false);
    }
    if (service.managed) {
      if (protocol == OpencodeProtocol.v2 && password != null) {
        await _writePassword(password);
      }
      if (binary != null &&
          (protocol == OpencodeProtocol.v1 || password != null)) {
        reload = await _ensureServiceFile(
          service,
          binary: binary,
          password: protocol == OpencodeProtocol.v2,
        );
      }
    }
    final result = await _bind(
      executor.execStreaming(
        serviceRestartCommand(service, reload: reload),
        timeout: const Duration(seconds: 30),
        onOutput: (_) {},
      ),
    );
    final detail = _safeDetail(
      '${result.stdout}${result.stderr.isEmpty ? '' : '\nstderr: ${result.stderr}'}',
      password,
    );
    if (detail.isNotEmpty) onOutput?.call('$detail\n');
    if (result.exitCode != 0) {
      throw ConnectionFailure(
        result.exitCode == 73
            ? ConnectionErrorCode.opencodePortOccupied
            : ConnectionErrorCode.serverStartFailed,
        result.exitCode == 73
            ? 'Không dừng tiến trình lạ hoặc chưa xác minh được trên cổng 4096.'
            : 'Không khởi động lại được server opencode.',
        step: ConnectionStep.health,
        detail: detail,
      );
    }
    return OpencodeRestart(detail: detail, serviceManaged: service.managed);
  }

  Future<void> _writePassword(String password) async {
    final written = await _bind(
      executor.execStreaming(
        writePasswordCommand,
        stdin: utf8.encode('$password\n'),
        onOutput: (_) {},
      ),
    );
    if (written.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.serverStartFailed,
        'Không lưu được mật khẩu opencode.',
        step: ConnectionStep.health,
        detail: _safeDetail(written.stderr, password),
      );
    }
  }

  /// Rewrites the plist/unit when it does not run [binary] the target way.
  Future<bool> _ensureServiceFile(
    OpencodeService service, {
    required String binary,
    required bool password,
  }) async {
    final path = service.path;
    if (path == null) return false;
    final plist = service.kind == OpencodeServiceKind.launchd;
    final current = await _bind(
      executor.exec('cat ${shellQuote(path)} 2>/dev/null || true'),
    );
    if (serviceFileMatches(
      current.stdout,
      binary: binary,
      password: password,
    )) {
      return false;
    }
    final content = plist
        ? launchAgentPlist(binary, home: service.home, password: password)
        : systemdUnit(binary, password: password);
    final written = await _bind(
      executor.execStreaming(
        serviceFileWriteCommand(path, plist: plist),
        stdin: utf8.encode(content),
        onOutput: (_) {},
      ),
    );
    if (written.exitCode != 0) {
      throw ConnectionFailure(
        ConnectionErrorCode.serverStartFailed,
        'Không cập nhật được cấu hình dịch vụ opencode.',
        step: ConnectionStep.health,
        detail: _safeDetail('${written.stdout}\n${written.stderr}'),
      );
    }
    return true;
  }

  /// Reads the installed CLI and the running server without changing either,
  /// so reconnects pick the protocol of whichever server is up.
  Future<String?> inspect({
    String? knownBinary,
    OpencodeVersion? knownVersion,
    String? knownPassword,
    Future<String> Function()? ensureV2Password,
  }) async {
    final running = await _probeRunning(
      knownPassword: knownPassword,
      ensureV2Password: ensureV2Password,
    );
    final binary = await _inspectInstalled(knownBinary, knownVersion, running);
    if (running?.protocol case final protocol?) {
      _acceptRunning(protocol, running!.version);
    }
    return binary;
  }

  Future<String?> ensureServer({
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
    serverPassword ??= knownPassword;
    final budget = recovery ?? OpencodeRecoveryBudget();
    final running = forceRestart
        ? null
        : await _probeRunning(
            knownPassword: knownPassword,
            ensureV2Password: ensureV2Password,
          );
    final binary = await _inspectInstalled(knownBinary, knownVersion, running);
    final installed = detectedVersion;
    cancellation?.check();
    final healthDetail = running?.detail ?? '';
    Future<void> launch({required bool stopFirst, required bool timedOut}) =>
        _launchInstalled(
          binary: binary!,
          installed: installed!,
          budget: budget,
          onStage: onStage,
          onRestart: onRestart,
          allowRestart: allowRestart,
          ensureV2Password: ensureV2Password,
          stopFirst: stopFirst,
          healthDetail: healthDetail,
          healthTimedOut: timedOut,
        );
    switch (running?.kind) {
      case _ServerKind.v1:
      case _ServerKind.v2:
        _acceptRunning(running!.protocol!, running.version);
        if (update.upgrade && allowRestart) {
          // The running server is older than the installed CLI. Restart it
          // only when nothing on it waits for work or for the user.
          final idle = await serverIsIdle(
            protocol: running.protocol!,
            password: serverPassword,
          );
          cancellation?.check();
          if (idle) await launch(stopFirst: true, timedOut: false);
        }
      case _ServerKind.html:
        throw protocolMismatchFailure(installedVersion: installed?.value);
      case _ServerKind.v2Auth:
        if (installed!.protocol == OpencodeProtocol.v1) {
          throw ConnectionFailure(
            ConnectionErrorCode.opencodeV2PasswordMismatch,
            'Cổng 4096 có opencode v2 với mật khẩu khác.',
            step: ConnectionStep.health,
            detail:
                'File chạy trên server là opencode ${installed.value}; không '
                'tự khởi động lại vì sẽ hạ cấp server đang chạy.',
          );
        }
        final verified = await _bind(executor.exec(v2ListenerCheckCommand));
        cancellation?.check();
        if (verified.exitCode != 0) {
          throw const ConnectionFailure(
            ConnectionErrorCode.opencodeV2PasswordMismatch,
            'Cổng 4096 có opencode v2 với mật khẩu khác.',
            step: ConnectionStep.health,
            detail:
                'Không khởi động lại vì tiến trình trên cổng 4096 chưa được '
                'xác minh là opencode serve.',
          );
        }
        await launch(stopFirst: true, timedOut: false);
      case _ServerKind.unresponsive:
        await launch(stopFirst: true, timedOut: true);
      case _ServerKind.none:
      case _ServerKind.unavailable:
      case null:
        await launch(stopFirst: forceRestart, timedOut: false);
    }
    return binary;
  }

  Future<String?> _inspectInstalled(
    String? knownBinary,
    OpencodeVersion? knownVersion,
    _Running? running,
  ) async {
    detectedVersion = null;
    binaryPath = null;
    try {
      final binary = await _locate(knownBinary);
      detectedVersion = knownVersion ?? await detectVersion(binary);
    } on ConnectionCancelled {
      rethrow;
    } catch (_) {
      if (running?.protocol == null) rethrow;
    }
    return binaryPath;
  }

  Future<void> _launchInstalled({
    required String binary,
    required OpencodeVersion installed,
    required OpencodeRecoveryBudget budget,
    required bool allowRestart,
    required bool stopFirst,
    required String healthDetail,
    required bool healthTimedOut,
    Future<String> Function()? ensureV2Password,
    void Function(BootstrapStage)? onStage,
    void Function()? onRestart,
  }) async {
    final password = installed.protocol == OpencodeProtocol.v2
        ? serverPassword ??=
              await ensureV2Password?.call() ??
              OpencodeBootstrap.generateServerPassword()
        : null;
    final restarting = stopFirst;
    var serviceManaged = false;
    var restartDetail = '';
    var detail = healthDetail;
    DateTime? recoveryDeadline;
    final previousVersion = runningVersion;
    bool ready(_Probe health) =>
        health.ok &&
        !(update.upgrade &&
            compareOpencodeVersions(
                  installed: previousVersion,
                  running: health.version,
                ) ==
                OpencodeUpdateState.current);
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
            'Đã thử khởi động lại tự động một lần.\n${budget.diagnostics}\n$detail',
            password,
          ),
        );
      }
      onRestart?.call();
      final watch = Stopwatch()..start();
      developer.log('event=start step=restartOpencode', name: 'rc.connect');
      try {
        final restart = await _bind(
          restartServer(
            protocol: installed.protocol,
            password: password,
            binary: binary,
          ),
        );
        restartDetail = restart.detail;
        serviceManaged = restart.serviceManaged;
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
              'Thời gian chờ health: 2000ms\n$detail\n${error.detail}',
              password,
            ),
          );
        }
        rethrow;
      }
      if (installed.protocol == OpencodeProtocol.v1) {
        final restartGrace = _now().add(const Duration(seconds: 2));
        while (_now().isBefore(restartGrace) &&
            _now().isBefore(recoveryDeadline)) {
          final remaining = restartGrace.difference(_now());
          final health = await _probe(
            protocol: installed.protocol,
            timeout: _min(remaining, const Duration(seconds: 2)),
          );
          detail = health.detail ?? detail;
          if (ready(health)) {
            _acceptRunning(installed.protocol, health.version);
            return;
          }
          final wait = restartGrace.difference(_now());
          if (wait <= Duration.zero) break;
          await _delay(_min(pollInterval, wait));
        }
      }
    }

    onStage?.call(BootstrapStage.startingServer);
    cancellation?.check();
    if (!restarting) {
      final start = await restartServer(
        protocol: installed.protocol,
        password: password,
        binary: binary,
        stopUnmanaged: false,
      );
      serviceManaged = start.serviceManaged;
      restartDetail = start.detail;
    }
    var started = const ExecResult(stdout: '', stderr: '', exitCode: 0);
    if (!serviceManaged) {
      // A service manager starts its own server; the app never competes for
      // the port with KeepAlive or Restart.
      if (password != null) await _writePassword(password);
      started = installed.protocol == OpencodeProtocol.v2
          ? await _bind(
              executor.execStreaming(
                startCommand(binary, protocol: installed.protocol),
                stdin: utf8.encode('$password\n'),
                onOutput: (_) {},
              ),
            )
          : await _bind(executor.exec(startCommand(binary)));
    }
    if (started.exitCode == 0) {
      final deadline = recoveryDeadline ?? _now().add(startTimeout);
      while (_now().isBefore(deadline)) {
        final remaining = deadline.difference(_now());
        final health = await _probe(
          protocol: installed.protocol,
          password: password,
          timeout: _min(remaining, const Duration(seconds: 3)),
        );
        if (health.html) {
          throw protocolMismatchFailure(installedVersion: installed.value);
        }
        detail =
            health.detail ??
            'Server vẫn báo phiên bản ${health.version ?? 'không xác định'}.';
        healthTimedOut = health.timedOut;
        if (ready(health)) {
          _acceptRunning(installed.protocol, health.version);
          return;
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
      await ensureServer(
        knownBinary: binary,
        knownVersion: installed,
        knownPassword: password,
        onStage: onStage,
        recovery: budget,
        forceRestart: true,
        onRestart: onRestart,
      );
      return;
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
        'Thời gian chờ: ${(restarting ? recoveryTimeout : startTimeout).inSeconds}s\n$restartDetail\n$commandDetail\n$detail\n$logTail',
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

  /// Whether the running server has no busy session, pending permission or
  /// pending question. Anything unreadable counts as busy.
  Future<bool> serverIsIdle({
    required OpencodeProtocol protocol,
    String? password,
  }) async {
    try {
      if (protocol == OpencodeProtocol.v2) {
        final active = await _readJson(
          v2ActiveSessionsCommand,
          password: password,
        );
        return !_v2Busy(active) &&
            !_hasRows(
              await _readJson(v2PermissionRequestsCommand, password: password),
            ) &&
            !_hasRows(await _readJson(v2FormsCommand, password: password));
      }
      final watch = Stopwatch()..start();
      bool expired() => watch.elapsed >= const Duration(seconds: 12);
      if (!await _v1IdleInDirectory()) return false;
      // v1's activity endpoints are directory-scoped. Sessions in other
      // projects or worktrees can still be using the same listening process.
      final checked = <String>{};
      final cursors = <String>{};
      String? cursor;
      do {
        if (expired()) return false;
        final rows = await _readJson(
          v1GlobalSessionsCommand(cursor: cursor),
          onHeaders: (headers) => cursor = _sessionCursor(headers),
        );
        if (rows is! List) return false;
        for (final row in rows) {
          final directory = row is Map ? row['directory'] : null;
          if (directory is! String || directory.isEmpty) return false;
          if (checked.add(directory) &&
              (expired() || !await _v1IdleInDirectory(directory))) {
            return false;
          }
        }
        if (cursor != null && !cursors.add(cursor!)) return false;
      } while (cursor != null);
      return true;
    } on ConnectionCancelled {
      rethrow;
    } catch (_) {
      return false;
    }
  }

  static String generateServerPassword() => base64UrlEncode(
    List<int>.generate(32, (_) => Random.secure().nextInt(256)),
  ).replaceAll('=', '');

  Future<bool> _v1IdleInDirectory([String? directory]) async {
    final query = directory == null
        ? ''
        : '?directory=${Uri.encodeQueryComponent(directory)}';
    return !_v1Busy(await _readJson(_curl('/session/status$query'))) &&
        !_hasRows(await _readJson(_curl('/permission$query'))) &&
        !_hasRows(await _readJson(_curl('/question$query')));
  }

  static String? _sessionCursor(String headers) {
    final next = RegExp(
      r'^x-next-cursor:[ \t]*([^\r\n]+)',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(headers);
    if (next != null) return next.group(1)!.trim();
    final link = RegExp(r'<([^>]+)>;\s*rel="?next"?').firstMatch(headers);
    return link == null
        ? null
        : Uri.tryParse(link.group(1)!)?.queryParameters['cursor'];
  }

  Future<String> _locate(String? knownBinary) async {
    binaryPath = knownBinary ?? await locateBinary();
    return binaryPath!;
  }

  void _acceptRunning(OpencodeProtocol protocol, String? version) {
    _runningProtocol = protocol;
    runningVersion = version;
    update = OpencodeUpdateStatus.compare(
      installed: detectedVersion?.value,
      running: version,
    );
  }

  /// Probes the server on port 4096 with each protocol until one answers.
  Future<_Running?> _probeRunning({
    String? knownPassword,
    Future<String> Function()? ensureV2Password,
  }) async {
    final v1 = await _probe();
    if (v1.ok) {
      return _Running(
        _ServerKind.v1,
        protocol: OpencodeProtocol.v1,
        version: v1.version,
      );
    }
    if (v1.refused) return _Running(_ServerKind.none, detail: v1.detail);
    var password = serverPassword ?? knownPassword;
    var v2 = await _probe(protocol: OpencodeProtocol.v2, password: password);
    if (v2.status == 401) {
      final servicePassword = await _readServicePassword();
      if (servicePassword != null && servicePassword != password) {
        password = servicePassword;
        v2 = await _probe(protocol: OpencodeProtocol.v2, password: password);
      } else if (password == null && ensureV2Password != null) {
        password = await ensureV2Password();
        v2 = await _probe(protocol: OpencodeProtocol.v2, password: password);
      }
    }
    if (v2.ok) {
      serverPassword = password;
      return _Running(
        _ServerKind.v2,
        protocol: OpencodeProtocol.v2,
        version: v2.version,
      );
    }
    if (v2.status == 401) {
      serverPassword = password;
      return const _Running(_ServerKind.v2Auth);
    }
    if (v1.timedOut || v2.timedOut) {
      return _Running(
        _ServerKind.unresponsive,
        detail: '${v1.detail}\n${v2.detail}',
      );
    }
    if (v2.html || v1.html && v2.status == 404) {
      return _Running(_ServerKind.html, detail: v2.detail);
    }
    return _Running(
      _ServerKind.unavailable,
      detail: '${v1.detail}\n${v2.detail}',
    );
  }

  Future<String?> _readServicePassword() async {
    try {
      final result = await _bind(
        executor.exec(readPasswordCommand, timeout: const Duration(seconds: 3)),
      );
      final password = result.stdout.trim();
      if (result.exitCode == 0 &&
          RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(password)) {
        return password;
      }
    } on ConnectionCancelled {
      rethrow;
    } catch (_) {
      // A service installed without the app may not have a password file.
    }
    return null;
  }

  Future<bool> _isExecutable(String path) async =>
      (await _bind(
        executor.exec(
          'test -f ${shellQuote(path)} && test -x ${shellQuote(path)}',
        ),
      )).exitCode ==
      0;

  Future<_Probe> _probe({
    OpencodeProtocol protocol = OpencodeProtocol.v1,
    String? password,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (timeout <= Duration.zero) {
      return const _Probe(detail: 'Health probe timed out.', timedOut: true);
    }
    final path = protocol == OpencodeProtocol.v2
        ? '/api/info'
        : '/global/health';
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
        return _Probe(
          detail:
              'GET $path: exit code ${result.exitCode}'
              '${result.stderr.trim().isEmpty ? '' : '\nstderr: ${_lastLines(result.stderr, 5)}'}',
          timedOut: result.exitCode == 28,
          refused: result.exitCode == 7,
        );
      }
      final response = _splitResponse(result.stdout);
      if (response.status != 200) {
        return _Probe(
          detail: 'GET $path: HTTP status ${response.status ?? 'unknown'}',
          status: response.status,
        );
      }
      if (response.contentType.contains('text/html') ||
          response.body.trimLeft().startsWith('<')) {
        return _Probe(
          detail: 'HTTP 200 trả về HTML thay vì JSON.',
          status: response.status,
          html: true,
        );
      }
      final json = jsonDecode(response.body);
      if (protocol == OpencodeProtocol.v2) {
        if (json is Map && json['version'] is String) {
          return _Probe(ok: true, status: 200, version: json['version']);
        }
        return _Probe(
          detail: 'GET /api/info: JSON thiếu version.',
          status: 200,
        );
      }
      if (json is Map && json['healthy'] == true) {
        return _Probe(
          ok: true,
          status: 200,
          version: json['version'] is String ? json['version'] : null,
        );
      }
      return _Probe(
        detail: 'GET /global/health: HTTP 200, healthy=false.',
        status: 200,
      );
    } on ConnectionCancelled {
      rethrow;
    } on TimeoutException catch (error) {
      return _Probe(
        detail:
            'Thời gian chờ health: ${timeout.inMilliseconds}ms\n${error.runtimeType}: $error',
        timedOut: true,
      );
    } on FormatException catch (error) {
      return _Probe(detail: '${error.runtimeType}: $error');
    } catch (error) {
      return _Probe(detail: '${error.runtimeType}: $error');
    }
  }

  Future<Object?> _readJson(
    String command, {
    String? password,
    void Function(String)? onHeaders,
  }) async {
    const timeout = Duration(seconds: 5);
    final result = await _bind(() async {
      final operation = command.contains('--config -')
          ? executor.execStreaming(
              command,
              timeout: timeout,
              stdin: utf8.encode('user = "opencode:${password ?? ''}"\n'),
              onOutput: (_) {},
            )
          : executor.exec(command, timeout: timeout);
      return operation.timeout(timeout);
    }());
    final response = _splitResponse(result.stdout);
    if (result.exitCode != 0 || response.status != 200) {
      throw ConnectionFailure(
        ConnectionErrorCode.opencodeUnhealthy,
        'opencode không phản hồi.',
        step: ConnectionStep.health,
        detail:
            'HTTP ${response.status ?? 'unknown'}, exit code ${result.exitCode}',
      );
    }
    var body = response.body;
    if (onHeaders != null) {
      final separator = RegExp(r'\r?\n\r?\n').firstMatch(body);
      if (separator == null) {
        throw const FormatException('Missing HTTP headers');
      }
      onHeaders(body.substring(0, separator.start));
      body = body.substring(separator.end);
    }
    return jsonDecode(body);
  }

  static bool _v1Busy(Object? json) {
    if (json is! Map) {
      throw const FormatException('Phản hồi trạng thái session không hợp lệ.');
    }
    return json.values.any((value) => value is! Map || value['type'] != 'idle');
  }

  static bool _v2Busy(Object? json) {
    final data = json is Map ? json['data'] : null;
    if (data is! Map) {
      throw const FormatException('Phản hồi session đang chạy không hợp lệ.');
    }
    return data.values.any((value) => value is! Map || value['type'] != 'idle');
  }

  static bool _hasRows(Object? json) {
    final rows = json is Map ? json['data'] : json;
    if (rows is! List) {
      throw const FormatException('Phản hồi quyền/câu hỏi không hợp lệ.');
    }
    return rows.isNotEmpty;
  }

  static ({String body, int? status, String contentType}) _splitResponse(
    String output,
  ) {
    final lines = output.split('\n');
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    final statusIndex = lines.lastIndexWhere(
      (line) => RegExp(r'^\d{3}$').hasMatch(line.trim()),
    );
    return (
      body: statusIndex < 0 ? '' : lines.take(statusIndex).join('\n'),
      status: statusIndex < 0 ? null : int.tryParse(lines[statusIndex].trim()),
      contentType: statusIndex + 1 < lines.length
          ? lines[statusIndex + 1].toLowerCase()
          : '',
    );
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
        'umask 077; '
        'mkdir -p ~/.local/state/remote-cli && '
        'printf "%s\\n" "\$OPENCODE_SERVER_PASSWORD" > ~/.local/state/remote-cli/opencode-v2.password && '
        'cd ~ && '
        '(PATH=${shellQuote(directory)}:"\$PATH" nohup ${shellQuote(binary)} '
        'serve --hostname 127.0.0.1 --port $opencodeRemotePort '
        '>> ~/.local/state/remote-cli/opencode.log 2>&1 < /dev/null &)';
    return '/bin/sh -c ${shellQuote(script)}';
  }

  static String get v2ListenerCheckCommand =>
      '/bin/sh -c ${shellQuote(_v2ListenerScript)} -- check';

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
[ -n "$rc_pids" ] || exit 73
for rc_pid in $rc_pids; do
  rc_command=$(ps -p "$rc_pid" -ww -o command= 2>/dev/null || true)
  rc_is_opencode_serve_4096 "$rc_command" || exit 73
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
