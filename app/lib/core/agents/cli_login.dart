import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../bridge/bootstrap.dart';
import '../bridge/models.dart';
import '../opencode/bootstrap.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';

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

class CliLoginState {
  const CliLoginState({
    this.phase = CliLoginPhase.checking,
    this.output = '',
    this.url,
    this.awaitingCode = false,
    this.error,
    this.detail,
    this.apiKey = false,
    this.rechecking = false,
  });

  final CliLoginPhase phase;
  final String output;
  final Uri? url;
  final bool awaitingCode;
  final String? error;
  final String? detail;
  final bool apiKey;
  final bool rechecking;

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
      ? 'Chưa xác định trạng thái đăng nhập'
      : 'Chưa đăng nhập';
}

/// A streaming terminal parser: OSC/CSI sequences may span SSH packets. Raw
/// output never leaves this short-lived buffer and is never a diagnostic log.
class LoginOutput {
  LoginOutput({this.onTerminalQuery});
  final void Function(String response)? onTerminalQuery;
  String _escape = '';
  String _plain = '';
  final _known = <String>[];
  Uri? url;
  bool awaitingCode = false;
  bool succeeded = false;
  bool failed = false;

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
            if (_escape.startsWith('\x1b]11;?')) {
              onTerminalQuery?.call('\x1b]11;rgb:0000/0000/0000\x07');
            }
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
        if (_escape.length > 8192) _escape = '';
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
      } else if (c == '\r' || c == '\n' || c == '\t' || rune >= 32) {
        _plain += c == '\r' ? '\n' : c;
      }
    }
    if (_plain.length > 32768) _plain = _plain.substring(_plain.length - 32768);
    // Wait for a delimiter so a URL split across packets is never opened early.
    final matches = RegExp(r'''https://[^\s<>"\x1b]+(?=[\s<>"\x1b])''')
        .allMatches(_plain);
    for (final match in matches) {
      final candidate = Uri.tryParse(
        match.group(0)!.replaceFirst(RegExp(r'[).,;]+$'), ''),
      );
      if (candidate == null ||
          candidate.userInfo.isNotEmpty ||
          candidate.port != 443) {
        continue;
      }
      final host = candidate.host.toLowerCase();
      if (host == 'claude.ai' ||
          host.endsWith('.claude.ai') ||
          host == 'console.anthropic.com' ||
          host == 'platform.claude.com' ||
          host == 'accounts.google.com' ||
          host == 'antigravity.google' ||
          host.endsWith('.antigravity.google') ||
          host == 'auth.openai.com') {
        url = candidate;
      }
    }
    awaitingCode = RegExp(
      r'(?:paste|enter|dán|nhập)[^\n]{0,80}(?:code|mã|url)|(?:code|mã)[^\n]{0,40}:',
      caseSensitive: false,
    ).hasMatch(_plain);
    succeeded = RegExp(
      r'login successful|successfully (?:logged|signed) in|logged in as|signed in as|authentication (?:successful|complete)|[\w.%+-]+@[\w.-]+\.[a-z]{2,}\s*\((?:Google AI |Free|Personal|Business|Enterprise)[^)]*\)',
      caseSensitive: false,
    ).hasMatch(_plain);
    failed = RegExp(
      r'login failed|authentication failed|invalid (?:code|api key)|access denied|authorization failed|token exchange failed|expired code',
      caseSensitive: false,
    ).hasMatch(_plain);
  }

  String get display {
    var safe = _plain;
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
        .where((line) => line.trim().isNotEmpty)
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
    _known.clear();
    url = null;
  }
}

class CliLoginService {
  CliLoginService(
    this.ssh, {
    Future<String> Function()? loadScript,
    this.configDir,
  }) : loadScript = loadScript ?? (() => rootBundle.loadString(rcBridgeAsset));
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
      RcBridgeBootstrap.uploadCommand,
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

  String command(
    AgentBackendId id,
    String action,
    String binary,
  ) => OpencodeBootstrap.loginShellCommand(
    '${action == 'login' ? 'stty -echo; exec ' : ''}'
    'python3 "\$HOME/.local/share/remote-cli/bridge/rc_bridge.py" '
    '--auth-action $action --auth-backend ${id.name} '
    '--auth-binary ${shellQuote(binary)}'
    '${configDir == null ? '' : ' --auth-config-dir ${shellQuote(configDir!)}'}',
  );

  Future<(AgentLoginStatus, bool)> status(
    AgentBackendId id,
    String binary,
  ) async {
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
    await prepare();
    return ssh.openInteractive(command(id, 'login', binary));
  }

  Future<void> saveKey(AgentBackendId id, String binary, String key) async {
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
    this.timeout = const Duration(minutes: 5),
    bool previouslyLoggedIn = false,
  }) : state = CliLoginState(
         phase: previouslyLoggedIn
             ? CliLoginPhase.loggedIn
             : CliLoginPhase.checking,
       );
  final AgentBackendId id;
  final String binary;
  final CliLoginService service;
  final Duration timeout;
  CliLoginState state;
  LoginOutput _output = LoginOutput();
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
              phase: CliLoginPhase.loggedIn,
              apiKey: state.apiKey,
              rechecking: true,
            )
          : const CliLoginState(),
    );
    try {
      final result = await service
          .status(id, binary)
          .timeout(const Duration(seconds: 35));
      if (_disposed || generation != _generation) return;
      _publish(
        CliLoginState(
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
        _publish(const CliLoginState(phase: CliLoginPhase.unknown));
      }
    }
  }

  void chooseLogin() {
    ++_generation;
    _verifying = false;
    unawaited(_stop());
    _output.clear();
    _publish(const CliLoginState(phase: CliLoginPhase.choosing));
  }

  Future<void> start() async {
    if (state.busy && state.phase != CliLoginPhase.checking) return;
    await _stop();
    final generation = ++_generation;
    _output.clear();
    _output = LoginOutput(
      onTerminalQuery: (response) {
        final pty = _pty;
        if (pty != null && generation == _generation && !_verifying) {
          unawaited(pty.write(utf8.encode(response)).catchError((Object _) {}));
        }
      },
    );
    _publish(const CliLoginState(phase: CliLoginPhase.running));
    _deadline = Timer(timeout, () {
      if (generation == _generation) {
        _fail('Đăng nhập quá thời gian chờ (5 phút). Hãy thử lại.');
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
                  phase: CliLoginPhase.running,
                  output: _output.display,
                  url: _output.url,
                  awaitingCode: _output.awaitingCode,
                ),
              );
              if (_output.failed) {
                _fail('CLI từ chối đăng nhập hoặc mã đã hết hạn. Hãy thử lại.');
              } else if (_output.succeeded) {
                unawaited(_verify(generation));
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
          'Không mở được PTY đăng nhập. Kiểm tra SSH và Python 3.8 trở lên rồi thử lại.',
        );
      }
    }
  }

  Future<void> submitCode(String code) async {
    if (state.phase != CliLoginPhase.running || _pty == null || _verifying) {
      return;
    }
    final value = code.trim();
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
    _publish(const CliLoginState(phase: CliLoginPhase.verifying));
    try {
      await _stop();
      final result = await service
          .status(id, binary)
          .timeout(const Duration(seconds: 35));
      if (_disposed || generation != _generation) return;
      if (result.$1 == AgentLoginStatus.unknown) {
        _publish(const CliLoginState(phase: CliLoginPhase.unknown));
        return;
      }
      if (result.$1 == AgentLoginStatus.loggedOut) {
        _fail('CLI chưa lưu đăng nhập trên server. Hãy thử lại.');
        return;
      }
      _output.clear();
      _publish(CliLoginState(phase: CliLoginPhase.loggedIn, apiKey: result.$2));
    } catch (_) {
      if (!_disposed && generation == _generation) {
        _publish(const CliLoginState(phase: CliLoginPhase.unknown));
      }
    } finally {
      if (generation == _generation) _verifying = false;
    }
  }

  Future<void> saveKey(String key) async {
    if (state.busy) return;
    await _stop();
    final generation = ++_generation;
    _publish(const CliLoginState(phase: CliLoginPhase.verifying));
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
    _publish(const CliLoginState(phase: CliLoginPhase.skipped));
  }

  void _fail(String message) {
    ++_generation;
    _verifying = false;
    unawaited(_stop());
    _output.clear();
    // Details are deliberately categorical, never raw PTY or exception text.
    _publish(
      CliLoginState(
        phase: CliLoginPhase.failed,
        error: message,
        detail:
            'Đăng nhập ${id.label} chưa hoàn tất. Thông tin xác thực đã được ẩn.',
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
