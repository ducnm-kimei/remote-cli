import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';

class TerminalKeyBar extends StatelessWidget {
  const TerminalKeyBar({
    super.key,
    required this.enabled,
    required this.ctrl,
    required this.onCtrl,
    required this.onKey,
    required this.onText,
    required this.onPaste,
    required this.onKeyboard,
    required this.keyboardVisible,
  });
  final bool enabled;
  final bool ctrl;
  final VoidCallback onCtrl;
  final ValueChanged<TerminalKey> onKey;
  final ValueChanged<String> onText;
  final VoidCallback onPaste;
  final VoidCallback onKeyboard;
  final bool keyboardVisible;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    descendantsAreFocusable: false,
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final entry in [
            ('Esc', TerminalKey.escape),
            ('Tab', TerminalKey.tab),
          ])
            _button(entry.$1, () => onKey(entry.$2)),
          TextButton(
            key: const ValueKey('terminal-key-Ctrl'),
            onPressed: enabled ? onCtrl : null,
            style: TextButton.styleFrom(
              backgroundColor: ctrl ? Colors.blue.shade800 : null,
            ),
            child: Text(ctrl ? 'Ctrl ●' : 'Ctrl'),
          ),
          for (final entry in [
            ('↑', TerminalKey.arrowUp),
            ('↓', TerminalKey.arrowDown),
            ('←', TerminalKey.arrowLeft),
            ('→', TerminalKey.arrowRight),
          ])
            _button(entry.$1, () => onKey(entry.$2)),
          for (final text in ['|', '/', '-', '~'])
            _button(text, () => onText(text)),
          _button('Dán', onPaste),
          _button(
            keyboardVisible ? 'Ẩn bàn phím' : 'Hiện bàn phím',
            onKeyboard,
          ),
        ],
      ),
    ),
  );

  Widget _button(String label, VoidCallback callback) => TextButton(
    key: ValueKey('terminal-key-$label'),
    onPressed: enabled ? callback : null,
    child: Text(label),
  );
}
