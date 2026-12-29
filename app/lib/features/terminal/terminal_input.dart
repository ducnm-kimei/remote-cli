import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:xterm/xterm.dart';

/// The renderer remains xterm; this input client explicitly disables keyboard
/// transformations and keeps IME composition local until it is committed.
class TerminalInput extends StatefulWidget {
  const TerminalInput({
    super.key,
    required this.child,
    required this.onText,
    required this.onKey,
    required this.focusNode,
    required this.enabled,
  });
  final Widget child;
  final ValueChanged<String> onText;
  final ValueChanged<TerminalKey> onKey;
  final FocusNode focusNode;
  final bool enabled;

  @override
  State<TerminalInput> createState() => TerminalInputState();
}

class TerminalInputState extends State<TerminalInput> with TextInputClient {
  static const _initial = TextEditingValue(
    text: '\u200b',
    selection: TextSelection.collapsed(offset: 1),
  );
  TextInputConnection? _connection;
  TextEditingValue _editing = _initial;
  String _committed = _initial.text;

  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(TerminalInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) closeKeyboard();
  }

  void _focusChanged() {
    if (!widget.focusNode.hasFocus) closeKeyboard();
  }

  void requestKeyboard() {
    if (!widget.enabled) return;
    widget.focusNode.requestFocus();
    if (_connection?.attached != true) {
      resetContext();
      _connection = TextInput.attach(
        this,
        const TextInputConfiguration(
          inputType: TextInputType.text,
          inputAction: TextInputAction.done,
          keyboardAppearance: Brightness.dark,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          textCapitalization: TextCapitalization.none,
          smartQuotesType: SmartQuotesType.disabled,
          smartDashesType: SmartDashesType.disabled,
        ),
      );
      _connection!.setEditingState(_editing);
    }
    _connection!.show();
  }

  void closeKeyboard() {
    _connection?.close();
    _connection = null;
    resetContext();
  }

  void resetContext() {
    _editing = _initial;
    _committed = _initial.text;
    _connection?.setEditingState(_editing);
  }

  @override
  TextEditingValue get currentTextEditingValue => _editing;
  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    if (!widget.enabled || value == _editing) return;
    _editing = value;
    if (value.composing.isValid && !value.composing.isCollapsed) return;
    // Keep committed context so iOS can replace a preceding Vietnamese vowel
    // without re-sending an entire word. Duplicate IME updates are idempotent.
    final old = _committed.runes.toList();
    final next = value.text.runes.toList();
    var prefix = 0;
    while (prefix < old.length &&
        prefix < next.length &&
        old[prefix] == next[prefix]) {
      prefix++;
    }
    // The remote cursor is at the end, so replace the entire tail, including
    // any unchanged suffix (e.g. an accent applied to a preceding vowel).
    final deleted = old.length - prefix;
    if (deleted > 0) widget.onText('\x7f' * deleted);
    final inserted = String.fromCharCodes(next.sublist(prefix));
    if (inserted.isNotEmpty) widget.onText(inserted.replaceAll('\n', '\r'));
    _committed = value.text;
    if (value.text.isEmpty || inserted.contains('\n')) resetContext();
  }

  @override
  void performAction(TextInputAction action) {
    if (!widget.enabled) return;
    if (action == TextInputAction.done || action == TextInputAction.newline) {
      widget.onKey(TerminalKey.enter);
      resetContext();
    }
  }

  KeyEventResult _keyEvent(FocusNode node, KeyEvent event) {
    if (!widget.enabled || event is KeyUpEvent) return KeyEventResult.ignored;
    if (_editing.composing.isValid && !_editing.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final hardware = HardwareKeyboard.instance;
    final label = event.logicalKey.keyLabel;
    if (hardware.isControlPressed && label.length == 1) {
      final code = label.toUpperCase().codeUnitAt(0);
      if (code >= 0x40 && code <= 0x5f) {
        widget.onText(String.fromCharCode(code & 0x1f));
        resetContext();
        return KeyEventResult.handled;
      }
    }
    final key = switch (event.logicalKey) {
      LogicalKeyboardKey.escape => TerminalKey.escape,
      LogicalKeyboardKey.tab => TerminalKey.tab,
      LogicalKeyboardKey.enter ||
      LogicalKeyboardKey.numpadEnter => TerminalKey.enter,
      LogicalKeyboardKey.backspace => TerminalKey.backspace,
      LogicalKeyboardKey.delete => TerminalKey.delete,
      LogicalKeyboardKey.insert => TerminalKey.insert,
      LogicalKeyboardKey.arrowUp => TerminalKey.arrowUp,
      LogicalKeyboardKey.arrowDown => TerminalKey.arrowDown,
      LogicalKeyboardKey.arrowLeft => TerminalKey.arrowLeft,
      LogicalKeyboardKey.arrowRight => TerminalKey.arrowRight,
      LogicalKeyboardKey.home => TerminalKey.home,
      LogicalKeyboardKey.end => TerminalKey.end,
      LogicalKeyboardKey.pageUp => TerminalKey.pageUp,
      LogicalKeyboardKey.pageDown => TerminalKey.pageDown,
      LogicalKeyboardKey.f1 => TerminalKey.f1,
      LogicalKeyboardKey.f2 => TerminalKey.f2,
      LogicalKeyboardKey.f3 => TerminalKey.f3,
      LogicalKeyboardKey.f4 => TerminalKey.f4,
      LogicalKeyboardKey.f5 => TerminalKey.f5,
      LogicalKeyboardKey.f6 => TerminalKey.f6,
      LogicalKeyboardKey.f7 => TerminalKey.f7,
      LogicalKeyboardKey.f8 => TerminalKey.f8,
      LogicalKeyboardKey.f9 => TerminalKey.f9,
      LogicalKeyboardKey.f10 => TerminalKey.f10,
      LogicalKeyboardKey.f11 => TerminalKey.f11,
      LogicalKeyboardKey.f12 => TerminalKey.f12,
      _ => null,
    };
    if (key != null) {
      widget.onKey(key);
      resetContext();
      return KeyEventResult.handled;
    }
    if (_connection?.attached != true && event.character != null) {
      widget.onText(event.character!);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: widget.focusNode,
    onKeyEvent: _keyEvent,
    child: widget.child,
  );

  @override
  void connectionClosed() {
    _connection = null;
    resetContext();
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}
  @override
  void showAutocorrectionPromptRect(int start, int end) {}
  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}
  @override
  void insertTextPlaceholder(Size size) {}
  @override
  void removeTextPlaceholder() {}
  @override
  void showToolbar() {}

  @override
  void dispose() {
    widget.focusNode.removeListener(_focusChanged);
    closeKeyboard();
    super.dispose();
  }
}
