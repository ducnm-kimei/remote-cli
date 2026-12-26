import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/terminal/terminal_controller.dart';
import 'package:remote_cli/features/terminal/terminal_input.dart';
import 'package:remote_cli/features/terminal/terminal_key_bar.dart';
import 'package:remote_cli/features/terminal/terminal_screen.dart';
import 'package:xterm/xterm.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_terminal.dart';

void main() {
  const key = (serverId: 'server', directory: '/project');
  late ProviderContainer container;
  late FakeTerminalSsh ssh;

  setUp(() {
    ssh = FakeTerminalSsh();
    final manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    })..sshConnections['server'] = ssh;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(ssh.close);
  });

  Future<void> showTerminal(WidgetTester tester, {double width = 1400}) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: TerminalScreen(serverId: 'server', directory: '/project'),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump();
    }
    expect(find.text('Đang chạy'), findsOneWidget);
  }

  Future<void> tapKey(WidgetTester tester, String label) async {
    final finder = find.byKey(ValueKey('terminal-key-$label'));
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pump();
  }

  String written() =>
      utf8.decode(ssh.ptys.single.writes.expand((v) => v).toList());

  TerminalInputState input(WidgetTester tester) =>
      tester.state<TerminalInputState>(find.byType(TerminalInput));

  testWidgets('auxiliary keys, one-shot Ctrl+C and arrows send PTY bytes', (
    tester,
  ) async {
    await showTerminal(tester);
    await tapKey(tester, 'Esc');
    await tapKey(tester, 'Tab');
    await tapKey(tester, 'Ctrl');
    expect(
      tester.widget<TerminalKeyBar>(find.byType(TerminalKeyBar)).ctrl,
      isTrue,
    );
    input(tester).requestKeyboard();
    await tester.pump();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '\u200bc',
        selection: TextSelection.collapsed(offset: 2),
      ),
    );
    await tester.pump();
    expect(
      tester.widget<TerminalKeyBar>(find.byType(TerminalKeyBar)).ctrl,
      isFalse,
    );
    for (final key in ['↑', '↓', '←', '→', '|', '/', '-', '~']) {
      await tapKey(tester, key);
    }
    expect(written(), '\x1b\t\x03\x1b[A\x1b[B\x1b[D\x1b[C|/-~');
    // Application cursor mode is required by vim/top, not hard-coded CSI arrows.
    ssh.ptys.single.emit('\x1b[?1h');
    await tester.pump();
    await tapKey(tester, '↑');
    expect(written(), endsWith('\x1bOA'));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Vietnamese IME commits once, replaces vowels, disables transformations',
    (tester) async {
      await showTerminal(tester);
      input(tester).requestKeyboard();
      await tester.pump();
      final config = tester.testTextInput.setClientArgs!;
      expect(config['autocorrect'], isFalse);
      expect(config['enableSuggestions'], isFalse);
      expect(config['enableIMEPersonalizedLearning'], isFalse);
      expect(config['textCapitalization'], 'TextCapitalization.none');
      expect(config['smartDashesType'], '0');
      expect(config['smartQuotesType'], '0');
      for (final text in ['t', 'ti', 'tie', 'tiế', 'tiếng']) {
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: '\u200b$text',
            selection: TextSelection.collapsed(offset: text.length + 1),
            composing: TextRange(start: 1, end: text.length + 1),
          ),
        );
        await tester.pump();
      }
      expect(written(), isEmpty);
      const committed = TextEditingValue(
        text: '\u200btiếng',
        selection: TextSelection.collapsed(offset: 6),
      );
      tester.testTextInput.updateEditingValue(committed);
      tester.testTextInput.updateEditingValue(committed);
      await tester.pump();
      expect(written(), 'tiếng');
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '\u200btiểng',
          selection: TextSelection.collapsed(offset: 6),
        ),
      );
      await tester.pump();
      expect(written(), 'tiếng\x7f\x7f\x7fểng');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(written(), endsWith('\r'));
    },
  );

  testWidgets(
    'paste respects bracketed mode, copy exports only explicit selection',
    (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') return {'text': 'echo hi\n'};
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await showTerminal(tester);
      ssh.ptys.single.emit('hello\x1b[?2004h');
      await tester.pump();
      expect(copied, isNull);
      await tapKey(tester, 'Dán');
      expect(written(), '\x1b[200~echo hi\n\x1b[201~');
      final view = tester.state<TerminalViewState>(find.byType(TerminalView));
      view.renderTerminal.selectWord(const Offset(12, 8));
      await tester.tap(find.byTooltip('Sao chép vùng chọn'));
      await tester.pump();
      expect(copied, 'hello');
    },
  );

  testWidgets('narrow bar scrolls; keyboard and rotation resize PTY', (
    tester,
  ) async {
    await showTerminal(tester, width: 390);
    final original = ssh.ptys.single.sizes.last;
    expect(find.byType(TerminalKeyBar), findsOneWidget);
    await tapKey(tester, 'Hiện bàn phím');
    expect(tester.testTextInput.isVisible, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    await tester.pump();
    final keyboard = ssh.ptys.single.sizes.last;
    expect(keyboard.$2, lessThan(original.$2));
    final viewRect = tester.getRect(find.byType(TerminalView));
    expect(viewRect.bottom, lessThanOrEqualTo(600));
    await tapKey(tester, 'Ẩn bàn phím');
    tester.view.viewInsets = const FakeViewPadding();
    tester.view.physicalSize = const Size(900, 390);
    await tester.pump();
    await tester.pump();
    expect(ssh.ptys.single.sizes.last.$1, greaterThan(original.$1));
    expect(tester.takeException(), isNull);
    addTearDown(tester.view.resetViewInsets);
  });

  testWidgets('exit disables input and requires explicit new-session action', (
    tester,
  ) async {
    await showTerminal(tester);
    ssh.ptys.single.finish(7);
    for (var i = 0; i < 6; i++) {
      await tester.pump();
    }
    expect(find.text('Phiên đã kết thúc (mã thoát: 7).'), findsOneWidget);
    expect(find.text('Mở phiên mới'), findsOneWidget);
    expect(
      tester.widget<TerminalKeyBar>(find.byType(TerminalKeyBar)).enabled,
      isFalse,
    );
    expect(ssh.commands, hasLength(1));
    await tester.tap(find.text('Mở phiên mới'));
    for (var i = 0; i < 6; i++) {
      await tester.pump();
    }
    expect(ssh.commands, hasLength(2));
    expect(find.text('Đang chạy'), findsOneWidget);
  });

  testWidgets('remounting route preserves shell and output', (tester) async {
    await showTerminal(tester);
    ssh.ptys.single.emit('still here');
    await tester.pump();
    final terminal = container.read(terminalControllerProvider(key)).terminal;
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(ssh.ptys.single.closed, isFalse);
    await showTerminal(tester);
    expect(
      container.read(terminalControllerProvider(key)).terminal,
      same(terminal),
    );
    expect(terminal.buffer.getText(), contains('still here'));
    expect(ssh.commands, hasLength(1));
    expect(tester.takeException(), isNull);
  });
}
