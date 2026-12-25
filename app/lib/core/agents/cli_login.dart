import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../bridge/bootstrap.dart';
import '../bridge/models.dart';
import '../opencode/bootstrap.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';
import 'codex_backend.dart';

enum CliLoginPhase {
  checking,
  unknown,
  choosing,
  running,
  verifying,
  loggedIn,
  failed,
  skipped,
}

const truncatedLoginLinkError = 'Liên kết đăng nhập bị cắt, hãy thử lại';
const _maxLoginUrlLength = 4096;

bool _allowedLoginUri(Uri uri, AgentBackendId backendId) {
  if (uri.scheme != 'https' || uri.toString().length > _maxLoginUrlLength) {
    return false;
  }
  if (backendId == AgentBackendId.codex) {
    return uri.host == 'auth.openai.com' &&
        uri.path == '/codex/device' &&
        uri.userInfo.isEmpty &&
        uri.port == 443 &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }
  if (backendId == AgentBackendId.claude) return true;
  if (uri.userInfo.isNotEmpty || uri.port != 443) return false;
  final host = uri.host.toLowerCase();
  return host == 'claude.ai' ||
      host.endsWith('.claude.ai') ||
      host == 'console.anthropic.com' ||
      host == 'platform.claude.com' ||
      (host == 'claude.com' && uri.path == '/cai/oauth/authorize') ||
      host == 'accounts.google.com' ||
      host == 'antigravity.google' ||
      host.endsWith('.antigravity.google') ||
      host == 'auth.openai.com';
}

/// Claude trusts CLI-provided HTTPS links; other backends keep OAuth validation.
bool isCompleteLoginUrl(Uri uri, {required AgentBackendId backendId}) {
  if (!_allowedLoginUri(uri, backendId)) return false;
  if (backendId == AgentBackendId.codex) return true;
  if (backendId == AgentBackendId.claude) return true;
  if (uri.hasFragment) return false;
  if (uri.host == 'auth.openai.com' &&
      uri.path == '/codex/device' &&
      !uri.hasQuery) {
    return true;
  }
  try {
    final parameters = uri.queryParametersAll;
    for (final name in ['client_id', 'response_type', 'redirect_uri']) {
      final values = parameters[name];
      if (values == null ||
          values.length != 1 ||
          values.single.trim().isEmpty) {
        return false;
      }
    }
    return Uri.tryParse(parameters['redirect_uri']!.single)?.hasScheme == true;
  } on FormatException {
    return false;
  }
}

class CliLoginState {
  const CliLoginState({
    required this.backendId,
    this.phase = CliLoginPhase.checking,
    this.output = '',
    this.url,
    this.awaitingCode = false,
    this.error,
    this.detail,
    this.apiKey = false,
    this.rechecking = false,
    this.deviceCode,
  });

  final AgentBackendId backendId;
  final CliLoginPhase phase;
  final String output;
  final Uri? url;
  final bool awaitingCode;
  final String? error;
  final String? detail;
  final bool apiKey;
  final bool rechecking;
  // Short-lived UI data. Never copy this into operation logs or diagnostics.
  final String? deviceCode;

  bool get canOpenUrl =>
      url != null && isCompleteLoginUrl(url!, backendId: backendId);
  String? get urlError =>
      url != null && !canOpenUrl ? truncatedLoginLinkError : null;

  bool get busy =>
      rechecking ||
      phase == CliLoginPhase.checking ||
      phase == CliLoginPhase.running ||
      phase == CliLoginPhase.verifying;
  bool get canContinue =>
      phase == CliLoginPhase.loggedIn ||
      phase == CliLoginPhase.unknown ||
      phase == CliLoginPhase.skipped;
  String get label => phase == CliLoginPhase.loggedIn
      ? apiKey
            ? 'Đã lưu API key trên server'
            : 'Đã đăng nhập'
      : phase == CliLoginPhase.checking
      ? 'Đang kiểm tra đăng nhập…'
      : phase == CliLoginPhase.unknown
      ? backendId == AgentBackendId.codex
            ? 'Không nhận ra trạng thái đăng nhập Codex. Hãy kiểm tra phiên bản CLI.'
            : 'Chưa xác định trạng thái đăng nhập'
      : 'Chưa đăng nhập';
}

/// A streaming terminal parser: OSC/CSI sequences may span SSH packets. Raw
/// output never leaves this short-lived buffer and is never a diagnostic log.
class LoginOutput {
  LoginOutput({
    required this.backendId,
    this.onTerminalQuery,
    this.ptyWidth = 120,
  });
  final AgentBackendId backendId;
  final void Function(String response)? onTerminalQuery;
  final int ptyWidth;
  String _escape = '';
  bool _discardOsc = false;
  String _plain = '';
  bool _afterCr = false;
  bool _hasHyperlink = false;
  Uri? _hyperlinkUrl;
  final _urlSpans = <(int, int)>[];
  static final _urlToken = RegExp(r'''https://[^\s<>"\x1b]+''');
  static final _urlFragment = RegExp(
    r"^[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+$",
  );
  final _known = <String>[];
  Uri? url;
  bool awaitingCode = false;
  bool succeeded = false;
  bool failed = false;

  String? get deviceCode =>
      backendId == AgentBackendId.codex &&
          url?.toString() == codexDeviceLoginUrl
      ? RegExp(
          r'(?:^|\n)2\. Enter this one-time code \(expires in 15 minutes\)\n[ \t]*([A-Z0-9-]{8,32})[ \t]*\n',
        ).firstMatch(_plain)?.group(1)
      : null;

  void hide(String value) {
    if (value.isNotEmpty) _known.add(value);
  }

  void add(String chunk) {
    for (final rune in chunk.runes) {
      final c = String.fromCharCode(rune);
      if (_escape.isNotEmpty) {
        _escape += c;
        if (_escape == '\x1b[' || _escape == '\x1b]') continue;
        if (_escape.startsWith('\x1b]')) {
          if (c == '\x07' || _escape.endsWith('\x1b\\')) {
            if (!_discardOsc) _finishOsc();
            _discardOsc = false;
            _escape = '';
          }
        } else if (_escape.startsWith('\x1b[')) {
          if (rune >= 0x40 && rune <= 0x7e && _escape.length > 2) {
            if (_escape == '\x1b[6n') onTerminalQuery?.call('\x1b[1;1R');
            if (_escape == '\x1b[c' || _escape == '\x1b[0c') {
              onTerminalQuery?.call('\x1b[?1;2c');
            }
            _escape = '';
          }
        } else {
          _escape = '';
        }
        if (_escape.length > 8192) {
          if (_escape.startsWith('\x1b]8;')) {
            _hasHyperlink = true;
            _hyperlinkUrl = null;
          }
          // Keep consuming oversized OSC payloads until their terminator.
          _discardOsc = _escape.startsWith('\x1b]');
          _escape = _discardOsc ? '\x1b]${c == '\x1b' ? c : ''}' : '';
        }
        continue;
      }
      if (rune == 27 || rune == 0x9b || rune == 0x9d) {
        _escape = rune == 27
            ? c
            : rune == 0x9b
            ? '\x1b['
            : '\x1b]';
      } else if (c == '\b' || rune == 127) {
        if (_plain.isNotEmpty) _plain = _plain.substring(0, _plain.length - 1);
      } else if (c == '\r' || c == '\n') {
        // A PTY normally emits CRLF. It is one boundary, not a blank line.
        if (c != '\n' || !_afterCr) _plain += '\n';
        _afterCr = c == '\r';
      } else if (c == '\t' || (rune >= 32 && (rune < 0x80 || rune > 0x9f))) {
        _afterCr = false;
        _plain += c;
      }
    }
    if (_plain.length > 32768) _plain = _plain.substring(_plain.length - 32768);
    _findUrls();
    if (_hasHyperlink) url = _hyperlinkUrl;
    if (backendId == AgentBackendId.codex) {
      awaitingCode = false; // The user enters the code on ChatGPT, never stdin.
      succeeded = RegExp(r'(?:^|\n)Successfully logged in(?:\n|$)')
          .hasMatch(_plain);
      failed = RegExp(
        r'error logging in with device code|device auth timed out|device auth failed|device code request failed|expired code',
        caseSensitive: false,
      ).hasMatch(_plain);
      return;
    }
    awaitingCode = RegExp(
      r'(?:paste|enter|dán|nhập)[^\n]{0,80}(?:code|mã|url)|(?:code|mã)[^\n]{0,40}:',
      caseSensitive: false,
    ).hasMatch(_plain);
    succeeded = RegExp(
      r'login (?:successful|complete)|successfully (?:logged|signed) in|logged in as|signed in as|authentication (?:successful|complete)|[\w.%+-]+@[\w.-]+\.[a-z]{2,}\s*\((?:Google AI |Google OAuth|Free|Personal|Business|Enterprise)[^)]*\)',
      caseSensitive: false,
    ).hasMatch(_plain);
    failed = RegExp(
      r'login failed|authentication failed|invalid (?:code|api key|oauth callback)|oauth callback state mismatch|missing authorization code|failed to save|invalid_grant|access denied|authorization failed|token exchange failed|expired code',
      caseSensitive: false,
    ).hasMatch(_plain);
  }

  void _finishOsc() {
    if (_escape.startsWith('\x1b]8;')) {
      final end = _escape.length - (_escape.endsWith('\x07') ? 1 : 2);
      final separator = _escape.indexOf(';', 4);
      if (separator >= 0 && separator + 1 < end) {
        _hasHyperlink = true;
        _hyperlinkUrl = _parseLoginUri(_escape.substring(separator + 1, end));
      }
    } else if (_escape.startsWith('\x1b]11;?')) {
      onTerminalQuery?.call('\x1b]11;rgb:0000/0000/0000\x07');
    }
  }

  Uri? _parseLoginUri(String text) {
    if (text.length > _maxLoginUrlLength) return null;
    final candidate = Uri.tryParse(text);
    return candidate != null && _allowedLoginUri(candidate, backendId)
        ? candidate
        : null;
  }

  void _findUrls() {
    url = null;
    _urlSpans.clear();
    final lines = _plain.split('\n');
    var offset = 0;
    var covered = 0;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      for (final match in _urlToken.allMatches(line)) {
        final start = offset + match.start;
        if (start < covered) continue;
        var text = match.group(0)!;
        var end = offset + match.end;
        var row = i;
        var rowEnd = offset + line.length;
        var width = line.trimRight().length;
        var complete = match.end < line.trimRight().length;
        while (!complete && row < lines.length - 1) {
          final next = lines[row + 1].trim();
          final rowLength = lines[row].trimRight().length;
          final nearEdge = rowLength >= ptyWidth - 3 && rowLength <= ptyWidth;
          final midToken = !RegExp(r'[).,;!]$').hasMatch(text);
          if ((!nearEdge && !midToken) ||
              (next.isEmpty && row + 1 < lines.length - 1) ||
              (next.isNotEmpty &&
                  (!_urlFragment.hasMatch(next) ||
                      next.startsWith('https://')))) {
            complete = true;
            break;
          }
          // An empty last row or an unfinished fragment may just be the end of
          // this SSH packet. Do not publish a prefix, even if it has OAuth keys.
          if (next.isEmpty) break;
          row++;
          rowEnd += 1 + lines[row].length;
          end = rowEnd;
          text += next;
          if (row == lines.length - 1) break;
          final rowWidth = lines[row].trimRight().length;
          if (rowWidth < width - 3) {
            complete = true;
          } else if (rowWidth > width) {
            width = rowWidth;
          }
        }
        _urlSpans.add((start, end));
        covered = end;
        if (!complete || text.length > _maxLoginUrlLength) continue;
        // Strip a closing prose wrapper only when it has no opening partner.
        // Dots, commas and semicolons can be part of an OAuth parameter value.
        final suffix = RegExp(r'\)[).,;]*$').firstMatch(text);
        if (suffix != null &&
            ')'.allMatches(text).length > '('.allMatches(text).length) {
          text = text.substring(0, suffix.start);
        }
        if (!_urlFragment.hasMatch(text) ||
            RegExp(r'%(?![A-Fa-f0-9]{2})').hasMatch(text)) {
          continue;
        }
        final candidate = _parseLoginUri(text);
        if (candidate != null) url = candidate;
      }
      offset += line.length + 1;
    }
  }

  String get display {
    if (backendId == AgentBackendId.codex) {
      return deviceCode == null
          ? 'Đang chờ mã thiết bị từ Codex…'
          : 'Nhập mã thiết bị trên trang ChatGPT. Mã hết hạn sau 15 phút.';
    }
    var safe = _plain;
    // Hide every fragment, including an incomplete URL or an untrusted host.
    for (final (start, end) in _urlSpans.reversed) {
      safe = safe.replaceRange(start, end, '[Liên kết đăng nhập]');
    }
    // Do not publish partial echoed values, including short authorization codes.
    for (final value in _known) {
      safe = safe.replaceAll(value, '[đã ẩn]');
      for (var length = value.length - 1; length > 0; length--) {
        if (safe.endsWith(value.substring(0, length))) {
          safe = '${safe.substring(0, safe.length - length)}[đã ẩn]';
          break;
        }
      }
    }
    safe = safe.replaceAll(RegExp(r'https?://\S+'), '[Liên kết đăng nhập]');
    safe = safe.replaceAll(
      RegExp(
        r'(?:token|secret|api[_ -]?key|password|code|mã)\s*[:=]\s*[^\n]+',
        caseSensitive: false,
      ),
      '[thông tin nhạy cảm đã ẩn]',
    );
    safe = safe.replaceAll(
      RegExp(r'(?:sk-|AIza|ya29\.)[A-Za-z0-9_.-]*'),
      '[đã ẩn]',
    );
    safe = safe.replaceAll(RegExp(r'[A-Za-z0-9_./+~#=-]{20,}'), '[đã ẩn]');
    return safe
        .split('\n')
        .map((line) => line.trimRight())
        .where((line) => line.trim().isNotEmpty)
        .map((line) => line.length > 240 ? '${line.substring(0, 240)}…' : line)
        .toList()
        .reversed
        .take(16)
        .toList()
        .reversed
        .join('\n');
  }

  void clear() {
    _plain = '';
    _escape = '';
    _discardOsc = false;
    _afterCr = false;
    _hasHyperlink = false;
    _hyperlinkUrl = null;
    _urlSpans.clear();
    _known.clear();
    url = null;
    awaitingCode = false;
    succeeded = false;
    failed = false;
  }
}

class CliLoginService {
  static const ptyWidth = 1000;

  CliLoginService(
    this.ssh, {
    Future<String> Function()? loadScript,
    this.configDir,
  }) : loadScript = loadScript ?? loadRcBridgeScript;
  final SshConnection ssh;
  final String? configDir;
  final Future<String> Function() loadScript;
  Future<void>? _prepared;

  CliLoginService forConfigDir(String directory) =>
      CliLoginService(ssh, loadScript: loadScript, configDir: directory);

  Future<void> prepare() => _prepared ??= _upload().catchError((Object error) {
    _prepared = null;
    throw error;
  });

  Future<void> _upload() async {
    final result = await ssh.execStreaming(
      RcBridgeBootstrap.uploadAuthCommand,
      stdin: utf8.encode(await loadScript()),
      timeout: const Duration(seconds: 20),
      onOutput: (_) {},
    );
    if (result.exitCode != 0) {
      throw StateError(
        'Cần Python 3.8 trở lên và quyền ghi cấu hình trên server.',
      );
    }
  }

  String command(AgentBackendId id, String action, String binary) {
    if (id == AgentBackendId.codex) {
      final invocation = switch (action) {
        'status' => '${shellQuote(binary)} login status',
        'login' =>
          'stty -echo; exec env BROWSER=false NO_COLOR=1 '
              '${shellQuote(binary)} login --device-auth',
        _ => throw UnsupportedError('Codex chỉ hỗ trợ tài khoản ChatGPT.'),
      };
      return OpencodeBootstrap.loginShellCommand(invocation);
    }
    return OpencodeBootstrap.loginShellCommand(
      '${action == 'login' ? 'stty -echo; exec ' : ''}'
      'python3 "${RcBridgeBootstrap.authHelperPath}" '
      '--auth-action $action --auth-backend ${id.name} '
      '--auth-binary ${shellQuote(binary)}'
      '${configDir == null ? '' : ' --auth-config-dir ${shellQuote(configDir!)}'}',
    );
  }

  Future<(AgentLoginStatus, bool)> status(
    AgentBackendId id,
    String binary,
  ) async {
    if (id == AgentBackendId.codex) {
      final result = await ssh.exec(
        command(id, 'status', binary),
        timeout: const Duration(seconds: 20),
      );
      return (parseCodexLoginStatus(result), false);
    }
    await prepare();
    final result = await ssh.exec(
      command(id, 'status', binary),
      timeout: const Duration(seconds: 25),
    );
    if (result.exitCode != 0) {
      throw StateError('Không kiểm tra được đăng nhập.');
    }
    final decoded = jsonDecode(result.stdout);
    if (decoded is! Map) {
      throw const FormatException('Trạng thái không hợp lệ.');
    }
    return (
      switch (decoded['loggedIn']) {
        true => AgentLoginStatus.loggedIn,
        false => AgentLoginStatus.loggedOut,
        _ => AgentLoginStatus.unknown,
      },
      decoded['method'] == 'apiKey',
    );
  }

  Future<List<BridgeAccount>> accounts(String binary) async {
    await prepare();
    final result = await ssh.exec(
      command(AgentBackendId.claude, 'accounts', binary),
      timeout: const Duration(seconds: 30),
    );
    if (result.exitCode != 0) {
      throw StateError('Không kiểm tra được tài khoản Claude.');
    }
    return bridgeList(jsonDecode(result.stdout), BridgeAccount.fromJson);
  }

  Future<SshPtySession> open(AgentBackendId id, String binary) async {
    if (id != AgentBackendId.codex) await prepare();
    return ssh.openInteractive(command(id, 'login', binary), width: ptyWidth);
  }

  Future<void> saveKey(AgentBackendId id, String binary, String key) async {
    if (id == AgentBackendId.codex) {
      throw UnsupportedError(
        'Codex chỉ hỗ trợ đăng nhập bằng tài khoản ChatGPT.',
      );
    }
    if (key.isEmpty ||
        key.length > 8192 ||
        RegExp(r'[\s\x00-\x1f\x7f]').hasMatch(key)) {
      throw const FormatException('API key không hợp lệ.');
    }
    await prepare();
    final result = await ssh.execStreaming(
      command(id, 'save', binary),
      stdin: utf8.encode(key),
      onOutput: (_) {},
    );
    if (result.exitCode != 0) {
      throw StateError('Không lưu được API key trên server.');
    }
  }
}

class CliLoginFlow extends ChangeNotifier {
  CliLoginFlow(
    this.id,
    this.binary,
    this.service, {
    Duration? timeout,
    bool previouslyLoggedIn = false,
  }) : timeout =
           timeout ?? Duration(minutes: id == AgentBackendId.codex ? 15 : 5),
       state = CliLoginState(
         backendId: id,
         phase: previouslyLoggedIn
             ? CliLoginPhase.loggedIn
             : CliLoginPhase.checking,
       ),
       _output = LoginOutput(backendId: id);
  final AgentBackendId id;
  final String binary;
  final CliLoginService service;
  final Duration timeout;
  CliLoginState state;
  LoginOutput _output;
  SshPtySession? _pty;
  StreamSubscription<String>? _subscription;
  Timer? _deadline;
  int _generation = 0;
  bool _disposed = false;
  bool _verifying = false;

  void _publish(CliLoginState value) {
    if (_disposed) return;
    state = value;
    notifyListeners();
  }

  Future<void> check() async {
    final generation = ++_generation;
    _verifying = false;
    await _stop();
    if (_disposed || generation != _generation) return;
    _publish(
      state.phase == CliLoginPhase.loggedIn
          ? CliLoginState(
              backendId: id,
              phase: CliLoginPhase.loggedIn,
              apiKey: state.apiKey,
              rechecking: true,
            )
          : CliLoginState(backendId: id),
    );
    try {
      final result = await service
          .status(id, binary)
          .timeout(const Duration(seconds: 35));
      if (_disposed || generation != _generation) return;
      _publish(
        CliLoginState(
          backendId: id,
          phase: switch (result.$1) {
            AgentLoginStatus.loggedIn ||
            AgentLoginStatus.notRequired => CliLoginPhase.loggedIn,
            AgentLoginStatus.loggedOut => CliLoginPhase.choosing,
            AgentLoginStatus.unknown => CliLoginPhase.unknown,
          },
          apiKey: result.$2,
        ),
      );
    } catch (_) {
      if (!_disposed && generation == _generation) {
        _publish(CliLoginState(backendId: id, phase: CliLoginPhase.unknown));
      }
    }
  }

  void chooseLogin() {
    ++_generation;
    _verifying = false;
    unawaited(_stop());
    _output.clear();
    _publish(CliLoginState(backendId: id, phase: CliLoginPhase.choosing));
  }

  void markLoggedIn() {
    if (state.phase == CliLoginPhase.loggedIn && !state.rechecking) return;
    ++_generation;
    _verifying = false;
    unawaited(_stop());
    _output.clear();
    _publish(CliLoginState(backendId: id, phase: CliLoginPhase.loggedIn));
  }

  Future<void> start() async {
    if (state.busy && state.phase != CliLoginPhase.checking) return;
    await _stop();
    final generation = ++_generation;
    _output.clear();
    _output = LoginOutput(
      backendId: id,
      ptyWidth: CliLoginService.ptyWidth,
      onTerminalQuery: (response) {
        final pty = _pty;
        if (pty != null && generation == _generation && !_verifying) {
          unawaited(pty.write(utf8.encode(response)).catchError((Object _) {}));
        }
      },
    );
    _publish(CliLoginState(backendId: id, phase: CliLoginPhase.running));
    _deadline = Timer(timeout, () {
      if (generation == _generation) {
        _fail(
          id == AgentBackendId.codex
              ? 'Mã thiết bị đã hết hạn (15 phút). Hãy thử lại.'
              : 'Đăng nhập quá thời gian chờ (5 phút). Hãy thử lại.',
        );
      }
    });
    try {
      final pty = await service.open(id, binary);
      if (_disposed || generation != _generation) {
        await pty.close();
        return;
      }
      _pty = pty;
      _subscription = pty.output
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(
            (chunk) {
              if (_disposed || generation != _generation || _verifying) return;
              _output.add(chunk);
              _publish(
                CliLoginState(
                  backendId: id,
                  phase: CliLoginPhase.running,
                  output: _output.display,
                  url: _output.url,
                  awaitingCode: _output.awaitingCode,
                  deviceCode: _output.deviceCode,
                ),
              );
              if (_output.failed) {
                _fail(
                  'CLI từ chối đăng nhập hoặc mã không hợp lệ/đã hết hạn. Hãy thử lại.',
                  detail: _output.display,
                );
              } else if (_output.succeeded) {
                if (id == AgentBackendId.antigravity) {
                  // Allow agy login --no-browser to finish writing its token file before stopping PTY.
                  Future<void>.delayed(const Duration(seconds: 2), () {
                    if (!_disposed &&
                        generation == _generation &&
                        !_verifying) {
                      unawaited(_verify(generation));
                    }
                  });
                } else {
                  unawaited(_verify(generation));
                }
              }
            },
            onError: (Object _) {
              if (generation == _generation) {
                _fail('Mất phiên đăng nhập SSH. Hãy kết nối lại và thử lại.');
              }
            },
            onDone: () {
              if (generation == _generation && !_verifying) {
                unawaited(_verify(generation));
              }
            },
          );
      unawaited(
        pty.exitCode.then(
          (code) {
            // stdout must be drained first; onDone performs the final status check.
          },
          onError: (Object _) {
            if (generation == _generation) {
              _fail('CLI đã ngắt phiên đăng nhập. Hãy thử lại.');
            }
          },
        ),
      );
    } catch (_) {
      if (!_disposed && generation == _generation) {
        _fail(
          id == AgentBackendId.codex
              ? 'Không mở được đăng nhập thiết bị Codex. Kiểm tra SSH và phiên bản CLI rồi thử lại.'
              : 'Không mở được PTY đăng nhập. Kiểm tra SSH và Python 3.8 trở lên rồi thử lại.',
        );
      }
    }
  }

  Future<void> submitCode(String code) async {
    if (id == AgentBackendId.codex) return;
    if (state.phase != CliLoginPhase.running || _pty == null || _verifying) {
      return;
    }
    final value = code.replaceAll(RegExp(r'[\r\n]+'), '').trim();
    if (value.isEmpty ||
        value.length > 8192 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      return;
    }
    _output.hide(value);
    try {
      await _pty!.write(utf8.encode('$value\r'));
    } catch (_) {
      _fail('Không gửi được mã đăng nhập. Hãy thử lại.');
    }
  }

  Future<void> sendControl(String value) async {
    if (id == AgentBackendId.codex) return;
    if (state.phase != CliLoginPhase.running || _pty == null) return;
    // Allow only the controls needed by first-run trust/theme/auth selectors.
    if (!['\r', '\x1b[A', '\x1b[B'].contains(value)) return;
    try {
      await _pty!.write(utf8.encode(value));
    } catch (_) {
      _fail('Mất phiên đăng nhập SSH. Hãy thử lại.');
    }
  }

  Future<void> verify() => _verify(_generation);

  Future<void> _verify(int generation) async {
    if (_disposed || _verifying || generation != _generation) return;
    _verifying = true;
    _publish(CliLoginState(backendId: id, phase: CliLoginPhase.verifying));
    try {
      await _stop();
      final result = await service
          .status(id, binary)
          .timeout(const Duration(seconds: 35));
      if (_disposed || generation != _generation) return;
      if (result.$1 == AgentLoginStatus.unknown) {
        _publish(CliLoginState(backendId: id, phase: CliLoginPhase.unknown));
        return;
      }
      if (result.$1 == AgentLoginStatus.loggedOut) {
        final redacted = _output.display.trim();
        _fail(
          'CLI chưa lưu đăng nhập trên server. Hãy thử lại.',
          detail: redacted.isEmpty ? null : redacted,
        );
        return;
      }
      _output.clear();
      _publish(
        CliLoginState(
          backendId: id,
          phase: CliLoginPhase.loggedIn,
          apiKey: result.$2,
        ),
      );
    } catch (_) {
      if (!_disposed && generation == _generation) {
        _publish(CliLoginState(backendId: id, phase: CliLoginPhase.unknown));
      }
    } finally {
      if (generation == _generation) _verifying = false;
    }
  }

  Future<void> saveKey(String key) async {
    if (id == AgentBackendId.codex) {
      _fail(
        'Codex chỉ hỗ trợ đăng nhập bằng tài khoản ChatGPT qua mã thiết bị.',
      );
      return;
    }
    if (state.busy) return;
    await _stop();
    final generation = ++_generation;
    _publish(CliLoginState(backendId: id, phase: CliLoginPhase.verifying));
    try {
      await service
          .saveKey(id, binary, key.trim())
          .timeout(const Duration(seconds: 35));
      if (_disposed || generation != _generation) return;
      await _verify(generation);
    } catch (_) {
      if (!_disposed && generation == _generation) {
        _fail(
          'Không lưu được API key. Kiểm tra key, quyền ghi cấu hình và thử lại.',
        );
      }
    }
  }

  void skip() {
    ++_generation;
    _verifying = false;
    unawaited(_stop());
    _output.clear();
    _publish(CliLoginState(backendId: id, phase: CliLoginPhase.skipped));
  }

  void _fail(String message, {String? detail}) {
    final safeDetail = detail?.trim();
    ++_generation;
    _verifying = false;
    unawaited(_stop());
    _output.clear();
    // Details are deliberately categorical or already redacted by LoginOutput.display.
    _publish(
      CliLoginState(
        backendId: id,
        phase: CliLoginPhase.failed,
        error: message,
        detail: (safeDetail != null && safeDetail.isNotEmpty)
            ? safeDetail
            : 'Đăng nhập ${id.label} chưa hoàn tất. Thông tin xác thực đã được ẩn.',
      ),
    );
  }

  Future<void> _stop() async {
    _deadline?.cancel();
    final subscription = _subscription;
    final pty = _pty;
    _subscription = null;
    _pty = null;
    // A transformed stream may wait for channel shutdown to finish cancelling.
    // Close the PTY immediately instead of waiting on cancellation first.
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
    try {
      await pty?.close().timeout(const Duration(seconds: 3));
    } catch (_) {
      /* The transport may be gone. */
    }
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    _output.clear();
    unawaited(_stop());
    super.dispose();
  }
}
