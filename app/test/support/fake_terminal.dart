import 'dart:async';
import 'dart:convert';

import 'package:remote_cli/core/ssh/ssh_connector.dart';

import 'fake_ssh.dart';

class FakeTerminalPty implements SshResizablePtySession, SshPtyTransport {
  FakeTerminalPty({Future<void>? transportDone})
    : transportDone = transportDone ?? Completer<void>().future;

  @override
  final Future<void> transportDone;
  final controller = StreamController<List<int>>();
  final exited = Completer<int>();
  final writes = <List<int>>[];
  final sizes = <(int, int)>[];
  Completer<void>? writeGate;
  bool closed = false;
  bool failWrite = false;
  bool failResize = false;

  void emit(String value) => controller.add(utf8.encode(value));
  void finish(int code) {
    exited.complete(code);
    unawaited(controller.close());
  }

  @override
  Stream<List<int>> get output => controller.stream;
  @override
  Future<int> get exitCode => exited.future;
  @override
  Future<void> write(List<int> bytes) async {
    if (failWrite) throw StateError('private terminal contents');
    writes.add(List.of(bytes));
    await writeGate?.future;
  }

  @override
  Future<void> resize(int width, int height) async {
    if (failResize) throw StateError('private terminal contents');
    sizes.add((width, height));
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!exited.isCompleted) exited.complete(-1);
    unawaited(controller.close());
  }
}

class FakeTerminalSsh extends FakeSshConnection implements SshPtyConnection {
  final commands = <String>[];
  final sizes = <(int, int)>[];
  final terms = <String>[];
  final ptys = <FakeTerminalPty>[];
  Completer<SshPtySession>? openGate;
  bool failOpen = false;

  @override
  Future<SshPtySession> openPty(
    String command, {
    int width = 120,
    int height = 40,
    String term = 'xterm-256color',
  }) async {
    commands.add(command);
    sizes.add((width, height));
    terms.add(term);
    if (failOpen) throw StateError('private terminal contents');
    if (openGate case final gate?) return gate.future;
    final pty = FakeTerminalPty(transportDone: done);
    ptys.add(pty);
    return pty;
  }
}

Future<void> flushTerminal() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
