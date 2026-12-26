import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import '../../core/connection/connection_manager.dart';
import '../../core/opencode/bootstrap.dart' show shellQuote;
import '../../core/ssh/ssh_connector.dart';
import '../servers/server_repository.dart';

typedef TerminalSessionKey = ({String serverId, String? directory});

String terminalLocation(String serverId, [String? directory]) =>
    Uri.parse('/servers/${Uri.encodeComponent(serverId)}/terminal')
        .replace(
          queryParameters: directory == null ? null : {'directory': directory},
        )
        .toString();

String terminalCommand(String? directory) {
  final script = [
    'cd "\$HOME" 2>/dev/null || :',
    if (directory != null && directory.isNotEmpty)
      'cd ${shellQuote(directory)} 2>/dev/null || :',
    r'exec "${SHELL:-/bin/sh}" -l',
  ].join('; ');
  // The user's SSH login shell may be fish; only this wrapper parses POSIX sh.
  return '/bin/sh -c ${shellQuote(script)}';
}

enum TerminalPhase { opening, running, exited, disconnected, openError, closed }

class TerminalSessionState {
  const TerminalSessionState(this.terminal, this.phase, {this.exitCode});
  final Terminal terminal;
  final TerminalPhase phase;
  final int? exitCode;

  String get message => switch (phase) {
    TerminalPhase.opening => 'Đang mở terminal…',
    TerminalPhase.running => 'Đang chạy',
    TerminalPhase.exited => 'Phiên đã kết thúc (mã thoát: $exitCode).',
    TerminalPhase.disconnected => 'Terminal đã mất kết nối.',
    TerminalPhase.openError => 'Không mở được terminal. Kiểm tra kết nối SSH.',
    TerminalPhase.closed => 'Đã đóng terminal.',
  };
}

// Deliberately not autoDispose: leaving a route never terminates its shell.
final terminalControllerProvider =
    NotifierProvider.family<
      TerminalSessionController,
      TerminalSessionState,
      TerminalSessionKey
    >(TerminalSessionController.new);

class TerminalSessionController extends Notifier<TerminalSessionState> {
  TerminalSessionController(this.key);
  final TerminalSessionKey key;
  SshConnection? _connection;
  SshPtySession? _session;
  StreamSubscription<String>? _output;
  Future<void> _writes = Future.value();
  int _generation = 0;
  int _width = 80;
  int _height = 24;
  bool _started = false;
  bool _disposed = false;

  Terminal _newTerminal() => Terminal(
    maxLines: 5000,
    inputHandler: const CascadeInputHandler([
      _CursorKeysInputHandler(),
      defaultInputHandler,
    ]),
    onOutput: send,
    onResize: (width, height, _, _) => resize(width, height),
  );

  @override
  TerminalSessionState build() {
    ref.listen(connectionManagerProvider, (_, _) {
      if (!_started || _disposed) return;
      final current = ref
          .read(connectionManagerProvider.notifier)
          .sshFor(key.serverId);
      if (!identical(current, _connection)) {
        _lost();
      }
    });
    ref.listen(serverRepositoryProvider, (previous, next) {
      final existed = previous?.asData?.value.any(
        (profile) => profile.id == key.serverId,
      );
      final profiles = next.asData?.value;
      if (existed == true &&
          profiles != null &&
          !profiles.any((profile) => profile.id == key.serverId)) {
        _stop(TerminalPhase.disconnected, clearBuffer: true);
      }
    });
    ref.onDispose(() {
      _disposed = true;
      _generation++;
      unawaited(_release());
    });
    return TerminalSessionState(_newTerminal(), TerminalPhase.opening);
  }

  Future<void> ensureOpen() async {
    if (_started) return;
    await openNew();
  }

  Future<void> openNew() async {
    if (_disposed) return;
    _started = true;
    final generation = ++_generation;
    await _release();
    if (!_valid(generation)) return;
    state = TerminalSessionState(_newTerminal(), TerminalPhase.opening);
    final connection = ref
        .read(connectionManagerProvider.notifier)
        .sshFor(key.serverId);
    _connection = connection;
    if (connection == null ||
        ref.read(connectionManagerProvider)[key.serverId]?.status !=
            ConnectionStatus.ready) {
      _stop(TerminalPhase.openError);
      return;
    }
    unawaited(
      connection.done.then<void>(
        (_) {
          if (_valid(generation)) _lost();
        },
        onError: (Object _) {
          if (_valid(generation)) _lost();
        },
      ),
    );
    try {
      var timedOut = false;
      final session = await connection
          .openInteractive(
            terminalCommand(key.directory),
            width: _width,
            height: _height,
            term: 'xterm-256color',
          )
          .then((session) {
            // Future.timeout does not cancel the underlying channel request.
            if (timedOut) unawaited(_safeClose(session));
            return session;
          })
          .timeout(
            const Duration(seconds: 15),
            onTimeout: () {
              timedOut = true;
              throw TimeoutException('Hết thời gian mở terminal.');
            },
          );
      if (!_valid(generation)) {
        await _safeClose(session);
        return;
      }
      _session = session;
      state = TerminalSessionState(state.terminal, TerminalPhase.running);
      if (session is SshPtyTransport) {
        unawaited(
          (session as SshPtyTransport).transportDone.then<void>(
            (_) {
              if (_valid(generation)) _lost();
            },
            onError: (Object _) {
              if (_valid(generation)) _lost();
            },
          ),
        );
      }
      final drained = Completer<void>();
      _output = session.output
          .transform(const Utf8Decoder(allowMalformed: true))
          .listen(
            (text) {
              if (_valid(generation)) state.terminal.write(text);
            },
            onError: (Object _) {
              if (_valid(generation)) _lost();
              if (!drained.isCompleted) drained.complete();
            },
            onDone: () {
              if (!drained.isCompleted) drained.complete();
            },
          );
      // Observe errors immediately, even while the last output is draining.
      unawaited(() async {
        try {
          final code = await session.exitCode;
          if (code < 0) {
            if (_valid(generation)) _lost();
            return;
          }
          await drained.future;
          if (_valid(generation)) _stop(TerminalPhase.exited, exitCode: code);
        } catch (_) {
          if (_valid(generation)) _lost();
        }
      }());
      // Layout may have changed while the PTY request was in flight.
      resize(_width, _height);
    } catch (_) {
      if (_valid(generation)) _stop(TerminalPhase.openError);
    }
  }

  bool _valid(int generation) => !_disposed && generation == _generation;

  void send(String text) {
    final session = _session;
    final generation = _generation;
    if (session == null || state.phase != TerminalPhase.running) return;
    final bytes = utf8.encode(text);
    _writes = _writes.then((_) async {
      if (!_valid(generation)) return;
      try {
        await session.write(bytes);
      } catch (_) {
        if (_valid(generation)) _lost();
      }
    });
  }

  void resize(int width, int height) {
    _width = width.clamp(1, 1000);
    _height = height.clamp(1, 1000);
    final session = _session;
    final generation = _generation;
    if (session is! SshResizablePtySession) return;
    _writes = _writes.then((_) async {
      if (!_valid(generation)) return;
      try {
        await session.resize(_width, _height);
      } catch (_) {
        if (_valid(generation)) _lost();
      }
    });
  }

  void _lost() {
    if (state.phase == TerminalPhase.opening ||
        state.phase == TerminalPhase.running) {
      _stop(TerminalPhase.disconnected);
    }
  }

  void close() => _stop(TerminalPhase.closed, clearBuffer: true);

  void _stop(TerminalPhase phase, {int? exitCode, bool clearBuffer = false}) {
    if (_disposed) return;
    _generation++;
    unawaited(_release());
    state = TerminalSessionState(
      clearBuffer ? _newTerminal() : state.terminal,
      phase,
      exitCode: exitCode,
    );
  }

  Future<void> _release() async {
    final output = _output;
    final session = _session;
    _output = null;
    _session = null;
    _writes = Future.value();
    final cancelled = output?.cancel();
    if (session != null) await _safeClose(session);
    await cancelled;
  }

  Future<void> _safeClose(SshPtySession session) async {
    try {
      await session.close();
    } catch (_) {
      // Never report library errors: they can contain terminal data.
    }
  }
}

/// xterm 4's keytab checks appKeypadMode for application cursor keys. They are
/// separate DEC modes: vim may enable DECCKM without enabling the keypad.
class _CursorKeysInputHandler implements TerminalInputHandler {
  const _CursorKeysInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    if (event.ctrl || event.alt || event.shift) return null;
    final suffix = switch (event.key) {
      TerminalKey.arrowUp => 'A',
      TerminalKey.arrowDown => 'B',
      TerminalKey.arrowRight => 'C',
      TerminalKey.arrowLeft => 'D',
      _ => null,
    };
    if (suffix == null) return null;
    return '\x1b${event.state.cursorKeysMode ? 'O' : '['}$suffix';
  }
}
