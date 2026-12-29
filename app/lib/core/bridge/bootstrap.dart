import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';

import '../ssh/local_forwarder.dart';
import '../ssh/ssh_connector.dart';
import '../storage/secure_store.dart';
import '../opencode/semver.dart';
import 'rc_bridge_client.dart';
import 'rcc_installer.dart';

const rcBridgeRemotePort = 4097;
const rcBridgeAsset = 'assets/rc_bridge.gz';

Future<String> loadRcBridgeScript() async {
  final data = await rootBundle.load(rcBridgeAsset);
  return utf8.decode(
    gzip.decode(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    ),
  );
}

String _quote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";
String _login(String command) => r'${SHELL:-/bin/sh} -lc ' + _quote(command);

class RcBridgeConnection {
  RcBridgeConnection(
    this.client,
    this.forwarder,
    this.info, {
    this.session,
    this.keychain,
    this.rcc,
    this.upgradeTimer,
  });

  final RcBridgeClient client;
  final PortForwarder forwarder;
  final BridgeInfo info;
  final String? session;
  final bool? keychain;
  final RccStatus? rcc;
  final Timer? upgradeTimer;
  Future<void>? _closing;

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    upgradeTimer?.cancel();
    // Stop accepting sockets even when SSE is awaiting a health probe.
    await Future.wait([
      Future<void>.sync(client.close),
      Future<void>.sync(forwarder.close),
    ]);
  }
}

class RcBridgeBootstrap {
  RcBridgeBootstrap(
    this.executor, {
    required this.secureStore,
    required this.serverId,
    Future<String> Function()? loadScript,
    this.loadRccScript,
    this.startTimeout = const Duration(seconds: 20),
    this.pollInterval = const Duration(milliseconds: 300),
    this.registerRetryDelay = const Duration(milliseconds: 300),
    this.cancellation,
    this.onAuthRejected,
  }) : loadScript = loadScript ?? loadRcBridgeScript;

  final RemoteExecutor executor;
  final SecureStore secureStore;
  final String serverId;
  final Future<String> Function() loadScript;
  final Future<String> Function()? loadRccScript;
  final Duration startTimeout;
  final Duration pollInterval;
  final Duration registerRetryDelay;
  final ConnectionCancellation? cancellation;
  final void Function()? onAuthRejected;
  String? _password;
  String? _session;
  bool? _keychain;
  bool _upgradeDeferred = false;
  bool _legacyUpgrade = false;
  String? _upgradeNotice;
  Future<bool>? _reauth;
  DateTime? _authBlockedUntil;

  // Prefer Homebrew Python on macOS and validate it with a smoke test before
  // using it. /usr/bin/python3 (Xcode's Python) is only a last resort.
  static const _pythonResolver = r'''
rc_python=
rc_python_usable() {
  rc_candidate="$1"
  rc_min_major="$2"
  rc_min_minor="$3"
  rc_allow_fallback="$4"
  [ -x "$rc_candidate" ] || return 1
  if [ "$rc_allow_fallback" != fallback ]; then
    case "$rc_candidate" in
      /usr/bin/python3|/Applications/Xcode.app/*) return 1 ;;
    esac
  fi
  if [ "$rc_candidate" = /usr/bin/python3 ] &&
      [ "$(uname -s)" = Darwin ] &&
      ! xcode-select -p >/dev/null 2>&1; then
    return 1
  fi
  rc_version=$("$rc_candidate" --version 2>&1) || return 1
  rc_version=$(printf '%s\n' "$rc_version" | sed -n 's/^Python \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p' | head -n 1)
  [ -n "$rc_version" ] || return 1
  rc_major=${rc_version%% *}
  rc_minor=${rc_version#* }
  if [ "$rc_major" -lt "$rc_min_major" ] ||
      { [ "$rc_major" -eq "$rc_min_major" ] && [ "$rc_minor" -lt "$rc_min_minor" ]; }; then
    return 1
  fi
  if [ "$rc_candidate" != /usr/bin/python3 ]; then
    rc_real=$("$rc_candidate" -c 'import os, sys; print(os.path.realpath(sys.executable))' 2>/dev/null) || return 1
    case "$rc_real" in
      /Applications/Xcode.app/*) return 1 ;;
    esac
  fi
  if ! "$rc_candidate" -c 'import select, sqlite3, ssl, zoneinfo, socket' >/dev/null 2>&1; then
    if [ "$rc_major" -eq 3 ] && [ "$rc_minor" -lt 9 ]; then
      "$rc_candidate" -c 'import select, sqlite3, ssl, socket' >/dev/null 2>&1 || return 1
    else
      return 1
    fi
  fi
}
rc_python_pick() {
  for rc_candidate in \
    /opt/homebrew/bin/python3.12 \
    /opt/homebrew/bin/python3.11 \
    /opt/homebrew/bin/python3.10 \
    /opt/homebrew/bin/python3 \
    /usr/local/bin/python3.12 \
    /usr/local/bin/python3.11 \
    /usr/local/bin/python3.10 \
    /usr/local/bin/python3 \
    "$(command -v python3 2>/dev/null || true)"
  do
    [ -n "$rc_candidate" ] || continue
    case "$rc_candidate" in
      /usr/bin/python3|/Applications/Xcode.app/*) continue ;;
    esac
    if rc_python_usable "$rc_candidate" "$1" "$2" preferred; then
      rc_python="$rc_candidate"
      return 0
    fi
  done
  return 1
}
rc_python_pick 3 10 || rc_python_pick 3 8 || {
  rc_path="$(command -v python3 2>/dev/null || true)"
  for rc_candidate in "$rc_path" /usr/bin/python3; do
    [ -n "$rc_candidate" ] || continue
    case "$rc_candidate" in
      /Applications/Xcode.app/*) continue ;;
    esac
    if rc_python_usable "$rc_candidate" 3 8 fallback; then
      rc_python="$rc_candidate"
      break
    fi
  done
}
true
''';
  static String _withPython(String body) => _login(
    _pythonResolver +
        r'''
if [ -z "$rc_python" ]; then exit 127; fi
''' +
        body,
  );
  // On a Mac without Command Line Tools, running the /usr/bin/python3 stub
  // opens an installer dialog on the desktop, so check before running it.
  static String get pythonCommand => _withPython(r'''
printf '%s\n' "$rc_python"
"$rc_python" --version
''');
  static String get uploadCommand =>
      _withPython('"\$rc_python" -c ${_quote(uploadScript)}');
  static String get uploadManagedCommand =>
      _withPython('"\$rc_python" -c ${_quote(uploadScript)} managed');
  static String get uploadAuthCommand =>
      _withPython('"\$rc_python" -c ${_quote(uploadScript)} auth');
  static const authHelperPath =
      r'$HOME/.local/share/remote-cli/bridge/rc_bridge_auth.py';
  static const _listenerScript = r'''
rc_dir="$HOME/.local/share/remote-cli/bridge"
rc_script="$rc_dir/rc_bridge.py"
if [ -f "$rc_dir/rc_bridge_managed.py" ] &&
    "$rc_python" "$rc_dir/rc_bridge_managed.py" --check-listener --port 4097; then
  rc_script="$rc_dir/rc_bridge_managed.py"
fi
''';
  static String get checkListenerCommand => _withPython(
    '$_listenerScript"\$rc_python" "\$rc_script" --check-listener --port 4097',
  );
  static String get stopListenerCommand => _withPython('''
set -eu
$_listenerScript"\$rc_python" "\$rc_script" --stop-listener --port 4097
if [ "\$(uname -s)" = Darwin ]; then
  rc_service="gui/\$(id -u)/dev.remotecli.bridge"
  if launchctl print "\$rc_service" >/dev/null 2>&1; then
    launchctl bootout "\$rc_service" >/dev/null 2>&1 || exit 1
  fi
fi
''');
  // The bridge keeps salted hashes of every device password; registering never
  // restarts it. The password travels over stdin only.
  static String get registerPasswordCommand => _withPython(
    '$bridgeHelper"\$rc_python" "\$rc_script" --register-password',
  );
  static const bridgeHelper = r'''
rc_dir="$HOME/.local/share/remote-cli/bridge"
rc_script="$rc_dir/rc_bridge_managed.py"
if [ ! -f "$rc_script" ]; then rc_script="$rc_dir/rc_bridge.py"; fi
''';
  static String get platformCommand => _login('uname -s');
  static String get healthCommand => _login(
    "curl -sS --connect-timeout 2 --max-time 10 --config - -w '\\n%{http_code}' 'http://127.0.0.1:4097/info?auth=false&bootstrap=managed'",
  );
  static String get guardedUpgradeCommand => _withPython(
    '"\$rc_python" -c ${_quote(guardedUpgradeScript)} ${_quote(stopListenerCommand)} ${_quote(startManagedCommand)} ${_quote(startCommand)}',
  );

  static String get startCommand => _launcher(managed: false);
  static String get startManagedCommand => _launcher(managed: true);
  static String _launcher({required bool managed}) => _withPython('''
set -eu
if [ "\$(uname -s)" = Darwin ]; then
  RC_BRIDGE_PYTHON="\$rc_python" "\$rc_python" -c ${_quote(launchAgentScript)} ${managed ? 'managed' : ''}
else
  RC_BRIDGE_PYTHON="\$rc_python" "\$rc_python" -c ${_quote(linuxLauncherScript)} ${managed ? 'managed' : ''}
fi
''');

  // The login shell may be bash, zsh or dash and, over SSH without a tty, may
  // not preserve stdin through shell redirections. Let Python own the stdin
  // pipe and hand the password to the detached bridge itself.
  static const linuxLauncherScript = r'''
import os, pathlib, subprocess, sys
password = sys.stdin.buffer.readline(4098)
if not password.endswith(b'\n') or not 1 < len(password) <= 4097:
    sys.exit(1)
selected_python = os.environ.get('RC_BRIDGE_PYTHON', '')
if selected_python and os.path.isabs(selected_python):
    sys.executable = selected_python
home = pathlib.Path.home()
filename = 'rc_bridge_managed.py' if sys.argv[1:] == ['managed'] else 'rc_bridge.py'
script = str(home / '.local/share/remote-cli/bridge' / filename)
log = home / '.local/state/remote-cli/bridge.log'
try:
    log.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    output = open(str(log), 'ab')
except OSError:
    output = subprocess.DEVNULL
child = subprocess.Popen(['nohup', sys.executable, script, '--port', '4097'],
                         stdin=subprocess.PIPE, stdout=output, stderr=output,
                         start_new_session=True)
child.stdin.write(password)
child.stdin.close()
''';

  // launchd cannot inherit SSH stdin. Hand the bridge password over a private,
  // one-shot socket; neither the plist nor the filesystem stores its bytes.
  static const launchAgentScript = r'''
import os, pathlib, plistlib, shutil, socket, subprocess, sys, tempfile
password = sys.stdin.buffer.readline(4098)
if not password.endswith(b'\n') or not 1 < len(password) <= 4097:
    sys.exit(1)
selected_python = os.environ.get('RC_BRIDGE_PYTHON', '')
if selected_python and os.path.isabs(selected_python):
    sys.executable = selected_python
home = pathlib.Path.home()
filename = 'rc_bridge_managed.py' if sys.argv[1:] == ['managed'] else 'rc_bridge.py'
script = str(home / '.local/share/remote-cli/bridge' / filename)
label = 'dev.remotecli.bridge'
domain = 'gui/' + str(os.getuid())
service = domain + '/' + label
launcher = """
import os, socket, sys
try:
    os.chdir(sys.argv[2])
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(3)
        channel.connect('s')
        password = b''
        while not password.endswith(b'\\n') and len(password) <= 4096:
            chunk = channel.recv(4098 - len(password))
            if not chunk:
                break
            password += chunk
    if not password.endswith(b'\\n') or not 1 < len(password) <= 4097:
        sys.exit(0)
    reader, writer = os.pipe()
    os.write(writer, password)
    os.close(writer)
    os.dup2(reader, 0)
    os.close(reader)
    os.chdir(os.path.dirname(sys.argv[1]))
    os.execv(sys.executable, [sys.executable, sys.argv[1], '--port', '4097'])
except (OSError, ValueError):
    # A crash may trigger one launchd retry. No live handoff means a clean exit,
    # so an occupied port cannot turn into an endless KeepAlive restart loop.
    sys.exit(0)
"""
def launchctl(*args):
    return subprocess.run(['launchctl', *args], stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          timeout=2).returncode
broker = None
runtime = None
started = False
try:
    os.umask(0o077)
    state = home / '.local/state/remote-cli'
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    runtime = tempfile.mkdtemp(prefix='launch-', dir=str(state))
    # Relative socket names also work with long HOME paths on macOS.
    os.chdir(runtime)
    broker = socket.socket(socket.AF_UNIX)
    broker.bind('s')
    os.chmod('s', 0o600)
    broker.listen(1)
    broker.settimeout(3)
    agents = home / 'Library/LaunchAgents'
    agents.mkdir(parents=True, exist_ok=True)
    target = agents / (label + '.plist')
    python_dir = os.path.dirname(sys.executable)
    path_parts = [part for part in os.environ.get('PATH', '').split(':') if part]
    if python_dir:
        path_parts = [python_dir] + [part for part in path_parts if part != python_dir]
    plist = {'Label': label, 'ProgramArguments': [sys.executable, '-c', launcher, script, runtime],
             'RunAtLoad': True, 'KeepAlive': {'SuccessfulExit': False},
             'LimitLoadToSessionType': 'Aqua',
             'EnvironmentVariables': {'HOME': str(home), 'PATH': ':'.join(path_parts)},
             'StandardOutPath': '/dev/null', 'StandardErrorPath': '/dev/null'}
    fd, name = tempfile.mkstemp(dir=str(agents))
    try:
        with os.fdopen(fd, 'wb') as stream:
            os.fchmod(stream.fileno(), 0o600)
            plistlib.dump(plist, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, str(target))
    finally:
        if os.path.exists(name): os.unlink(name)
    # Reload the definition, including its new one-shot handoff address.
    if launchctl('print', service) == 0 and launchctl('bootout', service) != 0:
        raise OSError('service stop failed')
    if launchctl('bootstrap', domain, str(target)) != 0:
        raise OSError('GUI domain unavailable')
    channel, _ = broker.accept()
    with channel:
        channel.settimeout(2)
        channel.sendall(password)
    started = True
except (OSError, ValueError, subprocess.TimeoutExpired):
    # Background SSH sessions and machines without a GUI login still work.
    # All diagnostics, including command output, remain private.
    pass
finally:
    if broker is not None: broker.close()
    if runtime is not None:
        os.chdir(str(home))
        shutil.rmtree(runtime, ignore_errors=True)
if not started:
    try:
        launchctl('bootout', service)
    except (OSError, subprocess.TimeoutExpired):
        pass
    child = subprocess.Popen(['nohup', sys.executable, script, '--port', '4097'],
                             stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
    child.stdin.write(password)
    child.stdin.close()
''';

  // A healthy bridge still needs restarting if its LaunchAgent plist points at
  // Xcode's Python or an interpreter that cannot run the bridge.
  static const launchAgentCheckScript = r'''
import os, pathlib, plistlib, re, subprocess, sys
plist = pathlib.Path.home() / 'Library/LaunchAgents/dev.remotecli.bridge.plist'
try:
    config = plistlib.loads(plist.read_bytes())
except (OSError, ValueError, TypeError):
    sys.exit(0)
arguments = config.get('ProgramArguments')
if not isinstance(arguments, list) or not arguments or not isinstance(arguments[0], str):
    sys.exit(0)
python = arguments[0]
if not os.path.isabs(python):
    sys.exit(1)
if python == '/usr/bin/python3' or '/Applications/Xcode.app/' in os.path.realpath(python):
    sys.exit(1)
if python.startswith('/Applications/Xcode.app/'):
    sys.exit(1)
if not (os.path.isfile(python) and os.access(python, os.X_OK)):
    sys.exit(1)
try:
    version = subprocess.run([python, '--version'], stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=5)
    smoke = subprocess.run([python, '-c', 'import select, sqlite3, ssl, zoneinfo, socket'],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
except (OSError, subprocess.SubprocessError):
    sys.exit(1)
match = re.search(r'Python ([0-9]+)\.([0-9]+)', version.stdout.decode('utf-8', 'replace'))
if version.returncode != 0 or match is None:
    sys.exit(1)
major, minor = int(match[1]), int(match[2])
if (major, minor) < (3, 8):
    sys.exit(1)
if smoke.returncode != 0:
    if (major, minor) < (3, 9):
        try:
            smoke = subprocess.run([python, '-c', 'import select, sqlite3, ssl, socket'],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        except (OSError, subprocess.SubprocessError):
            sys.exit(1)
    if smoke.returncode != 0:
        sys.exit(1)
sys.exit(0)
''';
  static String get launchAgentCheckCommand => _login(
    r'''
if [ "$(uname -s)" != Darwin ]; then exit 0; fi
''' +
        _pythonResolver +
        r'''
if [ -z "$rc_python" ]; then exit 1; fi
"$rc_python" -c ''' +
        _quote(launchAgentCheckScript),
  );

  // Hash both byte streams on the remote host without a new Dart dependency.
  // Only differing content reaches disk, via a private atomic replacement.
  static const uploadScript = r'''
import fcntl, hashlib, os, pathlib, sys, tempfile
source = sys.stdin.buffer.read()
files = {'managed': 'rc_bridge_managed.py', 'auth': 'rc_bridge_auth.py'}
filename = files[sys.argv[1]] if len(sys.argv) > 1 else 'rc_bridge.py'
target = pathlib.Path.home() / '.local/share/remote-cli/bridge' / filename
target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
guard = target.with_name('auth.lock' if filename == files['auth'] else 'upgrade.lock').open('a')
try:
    fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    print('busy')
    sys.exit(75)
digest = hashlib.sha256(source).hexdigest()
same = target.exists() and hashlib.sha256(target.read_bytes()).hexdigest() == digest
if not same:
    fd, name = tempfile.mkstemp(dir=str(target.parent))
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(source)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, str(target))
    finally:
        if os.path.exists(name): os.unlink(name)
print('unchanged' if same else 'changed', digest)
''';

  static const guardedUpgradeScript = r'''
import base64, fcntl, hashlib, json, os, pathlib, re, signal, subprocess, sys, tempfile, time
from urllib.error import HTTPError
from urllib.request import Request, ProxyHandler, build_opener

os.umask(0o077)
signal.signal(signal.SIGHUP, signal.SIG_IGN)
data = json.load(sys.stdin)
source = data['source'].encode()
password = data['password']
target = pathlib.Path.home() / '.local/share/remote-cli/bridge/rc_bridge_managed.py'
health_path = '/info?auth=false&bootstrap=managed'
digest = hashlib.sha256(source).hexdigest()
opener = build_opener(ProxyHandler({}))

def request(path, method='GET'):
    authorization = 'Basic ' + base64.b64encode(('rc:' + password).encode()).decode()
    headers = {'Authorization': authorization}
    with opener.open(Request('http://127.0.0.1:4097' + path, method=method, headers=headers), timeout=4) as response:
        return json.load(response)

def health(checksum, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            if request(health_path).get('scriptSha256') == checksum:
                return True
        except (OSError, ValueError):
            pass
        time.sleep(0.25)
    return False

def replace(contents, path):
    fd, name = tempfile.mkstemp(dir=str(target.parent))
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(contents)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name): os.unlink(name)

def run(command, input_text=''):
    try:
        return subprocess.run(command, input=input_text, text=True, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=25).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False

def guarded_upgrade():
    current = request(health_path)
    managed = current.get('managedBridge') is True
    manual = data.get('migrateLegacy') is True
    def version(value):
        return tuple(int(part) for part in value.split('.'))
    match = re.search(rb'^VERSION = "([0-9]+\.[0-9]+\.[0-9]+)"$', source, re.M)
    if not match or version(match[1].decode()) < version(current['version']):
        return 'unchanged'
    if not managed and not current.get('guardedUpgrade') and not manual:
        return 'legacy'
    # This endpoint returns the startup digest, never the disposable legacy
    # helper's compatibility hash. Unknown identity cannot prove a rollback.
    previous_hash = current.get('scriptSha256')
    if not isinstance(previous_hash, str) or not re.fullmatch(r'[0-9a-f]{64}', previous_hash):
        return 'runtime_sha_unknown'
    if managed and previous_hash == digest:
        return 'updated'
    if not current.get('guardedUpgrade') and not manual:
        return 'legacy'
    active_path = target if managed else target.with_name('rc_bridge.py')
    rollback = target.with_name('rc_bridge_rollback.py')
    existing = active_path.read_bytes() if active_path.is_file() else None
    previous = existing
    backup = rollback.read_bytes() if rollback.is_file() else None
    inactive = target.read_bytes() if not managed and target.exists() else None
    if previous is None or hashlib.sha256(previous).hexdigest() != previous_hash:
        previous = backup
        if previous is None or hashlib.sha256(previous).hexdigest() != previous_hash:
            return 'rollback_missing'
    rejected = target.with_name('upgrade-rejected')
    if rejected.exists() and rejected.read_text().strip() == digest:
        return 'rolled_back'
    compile(source, str(target), 'exec')
    if existing != previous:
        replace(previous, active_path)
    if not run([sys.executable, str(active_path), '--check-listener', '--port', '4097']):
        return 'unsafe'
    if previous != backup:
        replace(previous, rollback)
    if current.get('guardedUpgrade'):
        try:
            if not request('/upgrade/prepare', 'POST').get('ready'):
                return 'busy'
        except HTTPError as error:
            if error.code == 409:
                return 'busy'
            raise
    stop, start, start_legacy = (['/bin/sh', '-c', command] for command in sys.argv[1:4])
    restore = start if managed else start_legacy
    if not run(stop):
        if not health(previous_hash, 3) and not (run(restore, password + '\n') and health(previous_hash, 14)):
            return 'rollback_failed'
        return 'unsafe'
    try:
        replace(source, target)
        if run(start, password + '\n') and health(digest, 14):
            return 'updated'
    except OSError:
        pass
    run(stop)
    if not managed:
        if inactive is not None:
            replace(inactive, target)
        elif target.exists():
            target.unlink()
    replace(previous, active_path)
    if run(restore, password + '\n') and health(previous_hash, 14):
        replace(digest.encode(), rejected)
        return 'rolled_back'
    return 'rollback_failed'

try:
    with target.with_name('upgrade.lock').open('a') as guard:
        try:
            fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print('busy')
        else:
            print(guarded_upgrade())
except (OSError, ValueError, KeyError, SyntaxError, subprocess.SubprocessError):
    print('unsafe')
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
    _session = null;
    _keychain = null;
    try {
      final result = await _stdin(healthCommand, 'user = "rc:$_password"\n');
      if (result.exitCode != 0) return (null, null);
      final split = result.stdout.lastIndexOf('\n');
      if (split < 0) return (null, null);
      final status = int.tryParse(result.stdout.substring(split + 1).trim());
      if (status != 200) return (null, status);
      final json = bridgeObject(jsonDecode(result.stdout.substring(0, split)));
      final info = BridgeInfo.fromJson(json);
      _session = json['session'] is String ? json['session'] as String : null;
      _keychain = json['keychain'] is bool ? json['keychain'] as bool : null;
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
    // Stopping allows 15s for the daemon plus 3s for its children.
    final stopped = await _bind(
      executor.exec(stopListenerCommand, timeout: const Duration(seconds: 30)),
    );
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
    final interpreterStale =
        (await _exec(launchAgentCheckCommand)).exitCode != 0;
    final script = await loadScript();
    final bundledVersion = RegExp(
      r'^VERSION = "(\d+\.\d+\.\d+)"$',
      multiLine: true,
    ).firstMatch(script)?.group(1);
    if (bundledVersion != null && !forceRestart) {
      _password = await _bind(_ensurePassword());
      var running = await _health();
      if (running.$2 == 401) running = await _registerAndRetry();
      if (running.$2 == 401) {
        throw const RcBridgeException(
          'unauthorized',
          'Không xác thực được bridge đang chạy để cập nhật.',
        );
      }
      if (running.$1 == null && await _hasVerifiedListener()) {
        running = await _waitForListener();
      }
      final existing = running.$1;
      if (existing != null && !interpreterStale) {
        return _upgradeIfNewer(existing, bundledVersion, script);
      }
    }
    final managed = bundledVersion != null;
    final uploaded = await _stdin(
      managed ? uploadManagedCommand : uploadCommand,
      script,
    );
    if (uploaded.exitCode == 75 && uploaded.stdout.trim() == 'busy') {
      _password ??= await _bind(_ensurePassword());
      var running = await _waitForListener();
      if (running.$2 == 401) running = await _registerAndRetry();
      if (running.$1 != null) return running.$1!;
      throw const RcBridgeException(
        'unauthorized',
        'Không xác thực được bridge sau khi cập nhật.',
      );
    }
    final upload = RegExp(r'^(?:changed|unchanged) ([0-9a-f]{64})$')
        .firstMatch(uploaded.stdout.trim());
    if (uploaded.exitCode != 0 || upload == null) {
      throw const RcBridgeException(
        'upload_failed',
        'Không tải được rc-bridge lên server.',
      );
    }
    _password = await _bind(_ensurePassword());
    var health = await _health();
    if (health.$1 == null &&
        health.$2 != 401 &&
        !forceRestart &&
        await _hasVerifiedListener()) {
      // A listener that answers slowly is not a dead bridge: wait, never restart.
      health = await _waitForListener();
    }
    if (health.$2 == 401 && !forceRestart) {
      health = await _registerAndRetry();
      if (health.$1 == null) {
        throw const RcBridgeException(
          'unauthorized',
          'rc-bridge từ chối mật khẩu của thiết bị này dù đã đăng ký. '
              'Bridge không được khởi động lại để tránh cắt các lượt đang chạy; '
              'hãy thử lại hoặc chọn khởi động lại bridge thủ công.',
        );
      }
    }
    final initial = health;
    if (managed && !forceRestart && !interpreterStale && initial.$1 != null) {
      return _upgradeIfNewer(initial.$1!, bundledVersion, script);
    }
    if (initial.$1 != null &&
        compareSemver(initial.$1!.version, '1.3.0') >= 0 &&
        !forceRestart &&
        !interpreterStale &&
        // Compare the running code, not the file: an interrupted update leaves
        // the new file on disk with the old process still serving.
        initial.$1!.scriptSha256 == upload[1]) {
      // Migrate only legacy daemons without session metadata. A known fallback
      // stays alive across reconnects until the user explicitly restarts it.
      final needsAqua =
          _session == null &&
          (await _exec(platformCommand)).stdout.trim() == 'Darwin';
      if (!needsAqua) return initial.$1!;
    }
    // Restart only for a code update or an explicit request; without a
    // listener there is nothing to stop. The bridge keeps registered hashes.
    if (initial.$1 != null || forceRestart) {
      await restartSafely();
    }
    final started = await _stdin(
      managed ? startManagedCommand : startCommand,
      '$_password\n',
    );
    if (started.exitCode != 0) {
      throw const RcBridgeException(
        'start_failed',
        'Không khởi động được rc-bridge trên server. Xem log tại '
            '~/.local/state/remote-cli/bridge.log trên server để biết nguyên nhân.',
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
      'rc-bridge không phản hồi /info trên cổng 4097. Bridge có thể đã thoát '
          'ngay sau khi khởi động; xem log tại '
          '~/.local/state/remote-cli/bridge.log trên server để biết nguyên nhân.',
    );
  }

  Future<(BridgeInfo?, int?)> _waitForListener() async {
    final deadline = DateTime.now().add(startTimeout);
    while (true) {
      cancellation?.check();
      if (DateTime.now().isAfter(deadline)) {
        throw const RcBridgeException(
          'health_timeout',
          'rc-bridge đang chạy nhưng không phản hồi /info trên cổng 4097. '
              'Bridge không bị khởi động lại; hãy thử kết nối lại sau.',
        );
      }
      await _bind(Future<void>.delayed(pollInterval));
      final health = await _health();
      if (health.$1 != null || health.$2 == 401) return health;
    }
  }

  Future<ExecResult> _registerPassword() async {
    try {
      return await _stdin(registerPasswordCommand, '$_password\n');
    } on ConnectionCancelled {
      rethrow;
    } catch (_) {
      return ExecResult(exitCode: 255, stdout: '', stderr: '');
    }
  }

  // Shared by the initial bootstrap and a 401 during a live connection. Only one
  // registration runs per server at a time; concurrent 401s await the same call.
  Future<bool> reauthenticate() async {
    final blocked = _authBlockedUntil;
    if (blocked != null && DateTime.now().isBefore(blocked)) return false;
    var accepted = false;
    try {
      accepted = await (_reauth ??= _reauthenticateOnce().whenComplete(() {
        _reauth = null;
      }));
      return accepted;
    } finally {
      // A registration that throws still starts the 60 s backoff.
      _authBlockedUntil = accepted
          ? null
          : DateTime.now().add(const Duration(seconds: 60));
    }
  }

  Future<bool> _reauthenticateOnce() async {
    final registered = await _registerPassword();
    if (registered.exitCode != 0) return false;
    var health = await _health();
    for (var i = 0; i < 3 && health.$1 == null && health.$2 == 401; i++) {
      await _bind(Future<void>.delayed(registerRetryDelay));
      health = await _health();
    }
    return health.$1 != null;
  }

  Future<(BridgeInfo?, int?)> _registerAndRetry() async {
    final registered = await _registerPassword();
    if (registered.exitCode != 0) {
      throw const RcBridgeException(
        'register_failed',
        'Không đăng ký được mật khẩu thiết bị với rc-bridge trên server.',
      );
    }
    var health = await _health();
    for (var i = 0; i < 3 && health.$1 == null && health.$2 == 401; i++) {
      await _bind(Future<void>.delayed(registerRetryDelay));
      health = await _health();
    }
    return health;
  }

  Future<bool> _hasVerifiedListener() async =>
      (await _exec(checkListenerCommand)).exitCode == 0;

  Future<BridgeInfo> _upgradeIfNewer(
    BridgeInfo existing,
    String bundledVersion,
    String script, {
    bool migrateLegacy = false,
  }) async {
    _upgradeDeferred = false;
    _upgradeNotice = null;
    _legacyUpgrade = false;
    final comparison = compareSemver(bundledVersion, existing.version);
    if (comparison < 0) {
      return existing;
    }
    // Equal versions can contain different releases. The guarded helper hashes
    // the bundle with Python and compares the verified /info bootstrap identity
    // under the upgrade lock; equal bytes never prepare or stop the listener.
    final upgrade = await _bind(
      executor.execStreaming(
        guardedUpgradeCommand,
        stdin: utf8.encode(
          jsonEncode({
            'password': _password,
            'source': script,
            if (migrateLegacy) 'migrateLegacy': true,
          }),
        ),
        onOutput: (_) {},
        timeout: const Duration(seconds: 135),
      ),
    );
    final status = upgrade.stdout.trim();
    if (status == 'updated' || status == 'unchanged') {
      return (await _health()).$1 ?? existing;
    }
    _upgradeDeferred = status == 'busy';
    _legacyUpgrade =
        status == 'legacy' || (migrateLegacy && status != 'updated');
    _upgradeNotice = switch (status) {
      'busy' => 'Bridge đang bận hoặc còn yêu cầu chờ duyệt. Sẽ thử cập nhật lại khi an toàn; hãy duyệt tay các yêu cầu đang chờ.',
      'runtime_sha_unknown' => 'Cần cập nhật bridge nhưng chưa xác minh được SHA của mã đang chạy. Không tự thay mã hoặc khôi phục; hãy kiểm tra bridge trước khi cập nhật thủ công.',
      'legacy' => 'Bridge cũ cần khởi động lại thủ công. Hãy kết thúc các lượt đang chạy trước khi cập nhật.',
      'rollback_missing' => 'File bridge trên server đã bị thay đổi. Cần bản khôi phục rc_bridge_rollback.py khớp với bridge đang chạy. Bridge hiện tại vẫn hoạt động.',
      'rolled_back' => 'Bridge mới không khởi động được. Đã phục hồi bản cũ.',
      'rollback_failed' => 'Không khởi động được bridge sau khi cập nhật.',
      _ => 'Chưa xác minh được điều kiện cập nhật bridge trên server.',
    };
    if (status == 'rollback_failed' || migrateLegacy) {
      throw RcBridgeException(
        status == 'rollback_missing'
            ? 'bridge_rollback_missing'
            : 'upgrade_failed',
        _upgradeNotice!,
      );
    }
    return existing;
  }

  Future<void> _migrateLegacyBridge() async {
    if (!_legacyUpgrade) return;
    final current = (await _health()).$1;
    if (current == null) {
      throw const RcBridgeException(
        'upgrade_failed',
        'Không xác thực được bridge đang chạy để cập nhật.',
      );
    }
    final script = await loadScript();
    final version = RegExp(
      r'^VERSION = "(\d+\.\d+\.\d+)"$',
      multiLine: true,
    ).firstMatch(script)!.group(1)!;
    await _upgradeIfNewer(current, version, script, migrateLegacy: true);
  }

  static BridgeOpenStage stageFor(String? code) => switch (code) {
    'python_missing' || 'disconnected' => BridgeOpenStage.ssh,
    'upload_failed' => BridgeOpenStage.bootstrap,
    'register_failed' || 'unauthorized' => BridgeOpenStage.register,
    'port_occupied' || 'start_failed' => BridgeOpenStage.tunnel,
    'health_timeout' || 'protocol_mismatch' => BridgeOpenStage.info,
    _ => BridgeOpenStage.bootstrap,
  };

  Future<RcBridgeConnection> connect({PortForwarder? forwarder}) async {
    try {
      await ensureServer();
    } on RcBridgeException catch (error) {
      throw BridgeOpenException(
        stageFor(error.code),
        error.code,
        status: error.status,
      );
    }
    // Never fails the connection: a missing rcc only disables terminal input.
    final rcc = await _bind(
      RccInstaller(executor, loadScript: loadRccScript).install(),
    );
    final tunnel = forwarder ?? LocalForwarder(executor as SshConnection);
    RcBridgeClient? client;
    try {
      final port = await _bind(tunnel.start(rcBridgeRemotePort));
      client = RcBridgeClient(
        baseUrl: Uri.parse('http://127.0.0.1:$port'),
        password: _password!,
        upgradeNotice: () => _upgradeNotice,
        upgradePending: () => _upgradeDeferred,
        legacyUpgradeRequired: () => _legacyUpgrade,
        migrateLegacyBridge: _migrateLegacyBridge,
        onUnauthorized: reauthenticate,
        onAuthRejected: onAuthRejected,
      );
      final info = await _bind(client.info());
      var retrying = false;
      final timer = _upgradeDeferred
          ? Timer.periodic(const Duration(seconds: 15), (timer) async {
              if (retrying) return;
              retrying = true;
              try {
                await ensureServer();
                if (!_upgradeDeferred) timer.cancel();
              } on Exception {
                // Keep the current connection and retry once it is reachable.
              } finally {
                retrying = false;
              }
            })
          : null;
      return RcBridgeConnection(
        client,
        tunnel,
        info,
        session: _session,
        keychain: _keychain,
        rcc: rcc,
        upgradeTimer: timer,
      );
    } on RcBridgeException catch (error) {
      await client?.close();
      await tunnel.close();
      throw BridgeOpenException(
        stageFor(error.code),
        error.code,
        status: error.status,
      );
    } catch (error) {
      final stage = client == null
          ? BridgeOpenStage.tunnel
          : BridgeOpenStage.info;
      await client?.close();
      await tunnel.close();
      if (error is BridgeOpenException) rethrow;
      throw BridgeOpenException(stage, 'tunnel');
    }
  }
}
