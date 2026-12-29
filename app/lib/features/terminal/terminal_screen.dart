import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart';

import 'terminal_controller.dart';
import 'terminal_input.dart';
import 'terminal_key_bar.dart';

class TerminalScreen extends ConsumerStatefulWidget {
  const TerminalScreen({super.key, required this.serverId, this.directory});
  final String serverId;
  final String? directory;

  @override
  ConsumerState<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends ConsumerState<TerminalScreen> {
  final _selection = TerminalController();
  final _focus = FocusNode();
  final _input = GlobalKey<TerminalInputState>();
  final _scroll = ScrollController();
  bool _ctrl = false;
  TerminalSessionKey get _key =>
      (serverId: widget.serverId, directory: widget.directory);
  TerminalSessionController get _controller =>
      ref.read(terminalControllerProvider(_key).notifier);
  Terminal get _terminal => ref.read(terminalControllerProvider(_key)).terminal;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _controller.ensureOpen();
    });
  }

  void _text(String text) {
    _scrollToCursor();
    if (_ctrl && text.isNotEmpty) {
      setState(() => _ctrl = false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _input.currentState?.resetContext();
      });
      final code = text.codeUnitAt(0);
      final upper = String.fromCharCode(code).toUpperCase().codeUnitAt(0);
      if (upper >= 0x40 && upper <= 0x5f) {
        _terminal.textInput(String.fromCharCode(upper & 0x1f));
        if (text.length > 1) _terminal.textInput(text.substring(1));
        return;
      }
    }
    _terminal.textInput(text);
  }

  void _keyInput(TerminalKey key) {
    _scrollToCursor();
    _terminal.keyInput(key, ctrl: _ctrl);
    if (_ctrl) setState(() => _ctrl = false);
    _input.currentState?.resetContext();
  }

  Future<void> _paste() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted ||
          ref.read(terminalControllerProvider(_key)).phase !=
              TerminalPhase.running) {
        return;
      }
      _input.currentState?.resetContext();
      if (_ctrl) setState(() => _ctrl = false);
      if (data?.text case final text?) _terminal.paste(text);
      _scrollToCursor();
    } catch (_) {
      // Clipboard access errors must not expose its contents.
    }
  }

  Future<void> _copy() async {
    final selection = _selection.selection;
    if (selection == null) return;
    try {
      await Clipboard.setData(
        ClipboardData(text: _terminal.buffer.getText(selection)),
      );
    } catch (_) {
      // Only the explicit copy action may export terminal text.
    }
  }

  void _scrollToCursor() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(terminalControllerProvider(_key));
    final running = state.phase == TerminalPhase.running;
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Theme(
      data: ThemeData.dark(),
      child: Scaffold(
        resizeToAvoidBottomInset: true,
        appBar: AppBar(
          title: const Text('Terminal'),
          actions: [
            IconButton(
              tooltip: 'Sao chép vùng chọn',
              onPressed: _copy,
              icon: const Icon(Icons.copy),
            ),
            IconButton(
              tooltip: 'Đóng terminal',
              onPressed: () {
                _input.currentState?.closeKeyboard();
                _controller.close();
                Navigator.of(context).pop();
              },
              icon: const Icon(Icons.close),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        state.message,
                        key: const ValueKey('terminal-status'),
                      ),
                    ),
                    if (!running && state.phase != TerminalPhase.opening)
                      TextButton(
                        onPressed: () {
                          _selection.clearSelection();
                          _input.currentState?.resetContext();
                          setState(() => _ctrl = false);
                          _controller.openNew();
                        },
                        child: const Text('Mở phiên mới'),
                      ),
                  ],
                ),
              ),
              Expanded(
                child: TerminalInput(
                  key: _input,
                  enabled: running,
                  focusNode: _focus,
                  onText: _text,
                  onKey: _keyInput,
                  child: TerminalView(
                    state.terminal,
                    controller: _selection,
                    scrollController: _scroll,
                    focusNode: _focus,
                    // Input is handled above to control IME and smart punctuation.
                    readOnly: true,
                    hardwareKeyboardOnly: true,
                    textStyle: const TerminalStyle(fontSize: 14),
                    onTapUp: (_, _) => _input.currentState?.requestKeyboard(),
                  ),
                ),
              ),
              TerminalKeyBar(
                enabled: running,
                ctrl: _ctrl,
                onCtrl: () => setState(() => _ctrl = !_ctrl),
                onKey: _keyInput,
                onText: _text,
                onPaste: _paste,
                keyboardVisible: keyboardVisible,
                onKeyboard: () {
                  if (keyboardVisible) {
                    _input.currentState?.closeKeyboard();
                  } else {
                    _input.currentState?.requestKeyboard();
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _selection.dispose();
    _scroll.dispose();
    _focus.dispose();
    // The provider, not the route, owns the PTY and scrollback.
    super.dispose();
  }
}
