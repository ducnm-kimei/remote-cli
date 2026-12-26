import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart' show shellQuote;
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/terminal/terminal_controller.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_terminal.dart';
import '../../support/server_fixtures.dart';

void main() {
  const key = (
    serverId: 'server',
    directory: r"/my project/it's $(touch nope)",
  );
  late ProviderContainer container;
  late FakeConnectionManager manager;
  late FakeTerminalSsh ssh;
  late TerminalSessionController controller;

  setUp(() async {
    ssh = FakeTerminalSsh();
    manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    })..sshConnections['server'] = ssh;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
      ],
    );
    await container.read(serverRepositoryProvider.future);
    controller = container.read(terminalControllerProvider(key).notifier);
    addTearDown(container.dispose);
    addTearDown(ssh.close);
  });

  TerminalSessionState state() =>
      container.read(terminalControllerProvider(key));

  test('quotes directory and POSIX wrapper, opens sized xterm PTY', () async {
    controller.resize(93, 31);
    await controller.ensureOpen();
    final script =
        'cd "\$HOME" 2>/dev/null || :; '
        'cd ${shellQuote(key.directory)} 2>/dev/null || :; '
        r'exec "${SHELL:-/bin/sh}" -l';
    expect(ssh.commands.single, '/bin/sh -c ${shellQuote(script)}');
    expect(terminalCommand(null), isNot(contains('cd \'\'')));
    expect(ssh.sizes.single, (93, 31));
    expect(ssh.terms.single, 'xterm-256color');
    expect(state().phase, TerminalPhase.running);
    expect(state().terminal.maxLines, 5000);
  });

  test('serializes writes and resizes without replaying keys', () async {
    await controller.ensureOpen();
    await flushTerminal();
    final pty = ssh.ptys.single..writeGate = Completer<void>();
    controller.send('a');
    controller.send('ế');
    controller.resize(100, 35);
    controller.send('\r');
    await flushTerminal();
    expect(pty.writes, [utf8.encode('a')]);
    pty.writeGate!.complete();
    await flushTerminal();
    expect(pty.writes, [
      utf8.encode('a'),
      utf8.encode('ế'),
      [13],
    ]);
    expect(pty.sizes.last, (100, 35));
  });

  test('streaming UTF-8 retains split multibyte characters and ANSI', () async {
    await controller.ensureOpen();
    final bytes = utf8.encode('Tiếng Việt 😀');
    for (final byte in bytes) {
      ssh.ptys.single.controller.add([byte]);
    }
    await flushTerminal();
    expect(state().terminal.buffer.getText(), contains('Tiếng Việt 😀'));
    expect(state().terminal.buffer.getText(), isNot(contains('�')));
    ssh.ptys.single.emit('\x1b[?1049hTUI\x1b[?1049l');
    await flushTerminal();
    expect(state().terminal.isUsingAltBuffer, isFalse);
    expect(state().terminal.buffer.getText(), contains('Tiếng Việt'));
  });

  test(
    'provider survives route unsubscribe and retains shell/output',
    () async {
      final subscription = container.listen(
        terminalControllerProvider(key),
        (_, _) {},
      );
      await controller.ensureOpen();
      ssh.ptys.single.emit('before navigation\r\n');
      await flushTerminal();
      subscription.close();
      await container.pump();
      ssh.ptys.single.emit('while away\r\n');
      await flushTerminal();
      expect(
        container.read(terminalControllerProvider(key).notifier),
        same(controller),
      );
      await controller.ensureOpen();
      expect(ssh.commands, hasLength(1));
      expect(state().terminal.buffer.getText(), contains('while away'));
      expect(ssh.ptys.single.closed, isFalse);
    },
  );

  test('exit drains output, shows code, never opens another shell', () async {
    await controller.ensureOpen();
    final pty = ssh.ptys.single;
    pty.emit('last output');
    pty.finish(42);
    await flushTerminal();
    expect(state().phase, TerminalPhase.exited);
    expect(state().exitCode, 42);
    expect(state().message, contains('42'));
    expect(state().terminal.buffer.getText(), contains('last output'));
    controller.send('never');
    await controller.ensureOpen();
    expect(pty.writes, isEmpty);
    expect(ssh.commands, hasLength(1));
    await controller.openNew();
    expect(ssh.commands, hasLength(2));
    expect(state().terminal.buffer.getText(), isNot(contains('last output')));
  });

  for (final withError in [false, true]) {
    test(
      'transport loss (error=$withError) closes PTY without reconnect',
      () async {
        await controller.ensureOpen();
        if (withError) {
          ssh.ended.completeError(StateError('private terminal contents'));
        } else {
          ssh.ended.complete();
        }
        await flushTerminal();
        expect(state().phase, TerminalPhase.disconnected);
        expect(ssh.ptys.single.closed, isTrue);
        await controller.ensureOpen();
        expect(ssh.commands, hasLength(1));
        expect(state().message, isNot(contains('private')));
      },
    );
  }

  test(
    'backend reconnecting with the same SSH keeps the PTY running and writable',
    () async {
      await controller.ensureOpen();
      final pty = ssh.ptys.single;
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.reconnecting),
      );
      await flushTerminal();
      expect(state().phase, TerminalPhase.running);
      expect(pty.closed, isFalse);
      controller.send('during reconnect\r');
      await flushTerminal();
      expect(pty.writes, [utf8.encode('during reconnect\r')]);
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await flushTerminal();
      expect(state().phase, TerminalPhase.running);
      expect(pty.closed, isFalse);
      controller.send('after reconnect\r');
      await flushTerminal();
      expect(pty.writes, [
        utf8.encode('during reconnect\r'),
        utf8.encode('after reconnect\r'),
      ]);
      expect(ssh.commands, hasLength(1));
    },
  );

  test(
    'new SSH identity during backend reconnecting disconnects the old PTY',
    () async {
      await controller.ensureOpen();
      final fresh = FakeTerminalSsh();
      addTearDown(fresh.close);
      manager.sshConnections['server'] = fresh;
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.reconnecting),
      );
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      expect(ssh.ptys.single.closed, isTrue);
      controller.send('must not replay');
      await flushTerminal();
      expect(ssh.ptys.single.writes, isEmpty);
      expect(fresh.commands, isEmpty);
    },
  );

  test(
    'new SSH identity retires old session even when status stays ready',
    () async {
      await controller.ensureOpen();
      final fresh = FakeTerminalSsh();
      addTearDown(fresh.close);
      manager.sshConnections['server'] = fresh;
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      expect(ssh.ptys.single.closed, isTrue);
      expect(fresh.commands, isEmpty);
      await controller.openNew();
      expect(fresh.commands, hasLength(1));
    },
  );

  test('manual disconnect closes running PTY and blocks new session', () async {
    await controller.ensureOpen();
    manager.sshConnections.remove('server');
    await manager.disconnect('server');
    await flushTerminal();
    expect(state().phase, TerminalPhase.disconnected);
    expect(ssh.ptys.single.closed, isTrue);
    await controller.openNew();
    expect(state().phase, TerminalPhase.openError);
    expect(ssh.commands, hasLength(1));
  });

  test('deleting server closes PTY and releases its scrollback', () async {
    final repository = container.read(serverRepositoryProvider.notifier);
    final profile = testServer();
    await repository.save(profile, secret: testPasswordSecret);
    final deletedKey = (serverId: profile.id, directory: null);
    manager.sshConnections[profile.id] = ssh;
    manager.emit(
      profile.id,
      const ServerConnection(status: ConnectionStatus.ready),
    );
    final deleted = container.read(
      terminalControllerProvider(deletedKey).notifier,
    );
    await deleted.ensureOpen();
    ssh.ptys.single.emit('private buffer');
    await flushTerminal();
    await repository.delete(profile.id);
    await flushTerminal();
    final result = container.read(terminalControllerProvider(deletedKey));
    expect(result.phase, TerminalPhase.disconnected);
    expect(result.terminal.buffer.getText(), isNot(contains('private buffer')));
    expect(ssh.ptys.single.closed, isTrue);
  });

  test(
    'missing SSH disconnects the PTY even when backend status stays ready',
    () async {
      await controller.ensureOpen();
      manager.sshConnections.remove('server');
      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      expect(ssh.ptys.single.closed, isTrue);
    },
  );

  testWidgets(
    'opening times out at 15 seconds and closes a late PTY without restarting',
    (tester) async {
      final gate = Completer<SshPtySession>();
      ssh.openGate = gate;
      final opening = controller.ensureOpen();
      await tester.pump();
      expect(state().phase, TerminalPhase.opening);
      await tester.pump(const Duration(seconds: 14));
      expect(state().phase, TerminalPhase.opening);
      await tester.pump(const Duration(seconds: 1));
      await opening;
      expect(state().phase, TerminalPhase.openError);
      await controller.ensureOpen();
      expect(ssh.commands, hasLength(1));
      final latePty = FakeTerminalPty();
      gate.complete(latePty);
      await tester.pump();
      expect(latePty.closed, isTrue);
      expect(state().phase, TerminalPhase.openError);
      expect(ssh.commands, hasLength(1));
    },
  );

  testWidgets(
    'retry after timeout keeps its own PTY when the expired request completes',
    (tester) async {
      final gate = Completer<SshPtySession>();
      ssh.openGate = gate;
      final opening = controller.ensureOpen();
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      await opening;
      expect(state().phase, TerminalPhase.openError);
      ssh.openGate = null;
      await controller.openNew();
      await tester.pump();
      final currentPty = ssh.ptys.single;
      expect(state().phase, TerminalPhase.running);
      final latePty = FakeTerminalPty();
      gate.complete(latePty);
      await tester.pump();
      expect(latePty.closed, isTrue);
      expect(currentPty.closed, isFalse);
      expect(state().phase, TerminalPhase.running);
      controller.send('new session\r');
      await tester.pump();
      expect(currentPty.writes, [utf8.encode('new session\r')]);
      expect(latePty.writes, isEmpty);
      expect(ssh.commands, hasLength(2));
    },
  );

  testWidgets(
    'late open failure after timeout does not replace a successful retry',
    (tester) async {
      final gate = Completer<SshPtySession>();
      ssh.openGate = gate;
      final opening = controller.ensureOpen();
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      await opening;
      expect(state().phase, TerminalPhase.openError);
      ssh.openGate = null;
      await controller.openNew();
      gate.completeError(StateError('private terminal contents'));
      await tester.pump();
      expect(state().phase, TerminalPhase.running);
      expect(ssh.ptys.single.closed, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'close while opening disposes late PTY; no accidental restart',
    () async {
      ssh.openGate = Completer<SshPtySession>();
      final opening = controller.ensureOpen();
      await flushTerminal();
      controller.close();
      final latePty = FakeTerminalPty();
      ssh.openGate!.complete(latePty);
      await opening;
      expect(latePty.closed, isTrue);
      expect(state().phase, TerminalPhase.closed);
      await controller.ensureOpen();
      expect(ssh.commands, hasLength(1));
    },
  );

  test('queued writes cannot leak into a replacement session', () async {
    await controller.ensureOpen();
    await flushTerminal();
    final old = ssh.ptys.single..writeGate = Completer<void>();
    controller.send('first');
    controller.send('must not replay');
    await flushTerminal();
    controller.close();
    await controller.openNew();
    old.writeGate!.complete();
    await flushTerminal();
    expect(old.writes, [utf8.encode('first')]);
    expect(ssh.ptys.last.writes, isEmpty);
  });

  test(
    'open, output, write and resize failures never reveal exception text',
    () async {
      ssh.failOpen = true;
      await controller.ensureOpen();
      expect(state().phase, TerminalPhase.openError);
      expect(state().message, isNot(contains('private')));
      ssh.failOpen = false;
      await controller.openNew();
      ssh.ptys.last.controller.addError(
        StateError('private terminal contents'),
      );
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      await controller.openNew();
      await flushTerminal();
      ssh.ptys.last.failWrite = true;
      controller.send('sensitive');
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      await controller.openNew();
      await flushTerminal();
      ssh.ptys.last.failResize = true;
      controller.resize(90, 30);
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      expect(state().message, isNot(contains('private')));
    },
  );

  test('independent keys do not share shells', () async {
    await controller.ensureOpen();
    final home = container.read(
      terminalControllerProvider((serverId: 'server', directory: null))
          .notifier,
    );
    await home.ensureOpen();
    expect(ssh.commands, hasLength(2));
    controller.close();
    expect(ssh.ptys.last.closed, isFalse);
  });

  test(
    'DualSshConnection forwards dimensions, TERM and resizable session',
    () async {
      final dual = DualSshConnection(
        initial: ssh,
        connect: (_) async => FakeTerminalSsh(),
        onChange: () {},
        onEvent: (_) {},
      );
      final pty = await dual.openInteractive(
        'fixture',
        width: 99,
        height: 29,
        term: 'xterm-256color',
      );
      expect(ssh.commands.single, 'fixture');
      expect(ssh.sizes.single, (99, 29));
      expect(ssh.terms.single, 'xterm-256color');
      expect(pty, isA<SshResizablePtySession>());
      await pty.close();
      await dual.close();
    },
  );

  test('terminal URL preserves special characters', () {
    final uri = Uri.parse(terminalLocation('a/b %', key.directory));
    expect(uri.pathSegments, ['servers', 'a/b %', 'terminal']);
    expect(uri.queryParameters['directory'], key.directory);
  });

  test(
    'loss of actual dual-SSH transport retires PTY while facade stays alive',
    () async {
      final dual = DualSshConnection(
        initial: ssh,
        connect: (_) async => FakeTerminalSsh(),
        onChange: () {},
        onEvent: (_) {},
      );
      manager.sshConnections['server'] = dual;
      await controller.ensureOpen();
      var facadeClosed = false;
      unawaited(dual.done.then((_) => facadeClosed = true));
      await ssh.close();
      await flushTerminal();
      expect(state().phase, TerminalPhase.disconnected);
      expect(ssh.ptys.single.closed, isTrue);
      expect(facadeClosed, isFalse);
      expect(ssh.commands, hasLength(1));
      await dual.close();
    },
  );

  test('scrollback is bounded under sustained output', () async {
    await controller.ensureOpen();
    ssh.ptys.single.emit(List.generate(6000, (i) => 'line-$i\r\n').join());
    await flushTerminal();
    expect(state().terminal.lines.length, lessThanOrEqualTo(5000));
    expect(state().terminal.buffer.getText(), isNot(contains('line-0\n')));
    expect(state().terminal.buffer.getText(), contains('line-5999'));
  });
}
