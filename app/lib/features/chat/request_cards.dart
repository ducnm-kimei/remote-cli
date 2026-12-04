import 'package:flutter/material.dart';

import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';

class RequestFrame extends StatelessWidget {
  const RequestFrame({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.fromLTRB(10, 6, 10, 4),
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainer,
      border: Border.all(color: Colors.orange.shade700, width: 2),
      borderRadius: BorderRadius.circular(12),
    ),
    child: child,
  );
}

class PermissionCard extends StatelessWidget {
  const PermissionCard({
    super.key,
    required this.request,
    required this.onReply,
    this.replying,
  });
  final PermissionRequest request;
  final String? replying;
  final void Function(PermissionReply) onReply;

  @override
  Widget build(BuildContext context) {
    final command =
        jsonString(request.metadata['command']) ??
        jsonString(jsonObject(request.metadata['input'])['command']);
    final description = '${request.permission}: ${request.patterns.join(', ')}';
    return RequestFrame(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '⚠️ Agent xin quyền',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          InkWell(
            onTap: () => showDialog<void>(
              context: context,
              builder: (context) => AlertDialog(
                title: const Text('Chi tiết quyền'),
                content: SingleChildScrollView(
                  child: SelectableText(
                    '$description${command == null ? '' : '\n$command'}',
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Đóng'),
                  ),
                ],
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                '$description${command == null ? '' : '\n$command'}',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
          ),
          Row(
            children: [
              for (final (reply, label) in [
                (PermissionReply.reject, 'Từ chối'),
                (PermissionReply.once, 'Cho phép lần này'),
                (PermissionReply.always, 'Luôn cho phép'),
              ])
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: FilledButton.tonal(
                      key: ValueKey('${request.id}-${reply.name}'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 56),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 8,
                        ),
                      ),
                      onPressed: replying != null ? null : () => onReply(reply),
                      child: replying == reply.name
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(
                              label,
                              textAlign: TextAlign.center,
                              style: const TextStyle(fontSize: 12),
                            ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class QuestionCard extends StatefulWidget {
  const QuestionCard({
    super.key,
    required this.request,
    required this.onReply,
    required this.onReject,
    this.replying,
  });
  final QuestionRequest request;
  final String? replying;
  final void Function(List<List<String>>) onReply;
  final VoidCallback onReject;
  @override
  State<QuestionCard> createState() => _QuestionCardState();
}

class _QuestionCardState extends State<QuestionCard> {
  final Map<int, List<String>> _answers = {};
  final Map<int, String> _customAnswers = {};
  final Set<int> _customOpen = {};
  bool get _disabled => widget.replying != null;
  bool get _valid =>
      widget.request.questions.isNotEmpty &&
      List.generate(
        widget.request.questions.length,
        (index) => index,
      ).every((index) => _answers[index]?.isNotEmpty == true);

  void _choose(int index, String label) {
    if (_disabled) return;
    final question = widget.request.questions[index];
    setState(() {
      final answers = [...?_answers[index]];
      if (question.multiple) {
        if (answers.contains(label)) {
          answers.remove(label);
        } else {
          answers.add(label);
        }
        _answers[index] = answers;
      } else {
        _answers[index] = [label];
      }
    });
    if (widget.request.immediate) _send();
  }

  void _send() {
    if (!_valid || _disabled) return;
    widget.onReply([
      for (var index = 0; index < widget.request.questions.length; index++)
        [..._answers[index]!],
    ]);
  }

  void _custom(int index, String text) {
    final value = text.trim();
    if (value.isEmpty || _disabled) return;
    final previous = _customAnswers[index];
    if (previous != null) _answers[index]?.remove(previous);
    _customAnswers[index] = value;
    setState(() => _customOpen.remove(index));
    _choose(index, value);
  }

  @override
  Widget build(BuildContext context) => RequestFrame(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('❓ Agent hỏi', style: Theme.of(context).textTheme.titleSmall),
        for (
          var index = 0;
          index < widget.request.questions.length;
          index++
        ) ...[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              '${widget.request.questions[index].header}\n${widget.request.questions[index].question}'
                  .trim(),
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          for (final option in widget.request.questions[index].options)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: OutlinedButton(
                key: ValueKey('${widget.request.id}-$index-${option.label}'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(double.infinity, 54),
                  backgroundColor:
                      _answers[index]?.contains(option.label) == true
                      ? Theme.of(context).colorScheme.secondaryContainer
                      : null,
                  alignment: Alignment.centerLeft,
                  padding: const EdgeInsets.all(10),
                ),
                onPressed: _disabled
                    ? null
                    : () => _choose(index, option.label),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(option.label),
                    if (option.description.isNotEmpty)
                      Text(
                        option.description,
                        style: const TextStyle(fontSize: 12),
                      ),
                  ],
                ),
              ),
            ),
          if (widget.request.questions[index].custom) ...[
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                backgroundColor:
                    _customAnswers[index] != null &&
                        _answers[index]?.contains(_customAnswers[index]) == true
                    ? Theme.of(context).colorScheme.secondaryContainer
                    : null,
              ),
              onPressed: _disabled
                  ? null
                  : () {
                      final custom = _customAnswers[index];
                      if (custom == null) {
                        setState(() => _customOpen.add(index));
                      } else {
                        _choose(index, custom);
                      }
                    },
              child: Text(
                _customAnswers[index] == null
                    ? 'Khác…'
                    : 'Khác: ${_customAnswers[index]}',
              ),
            ),
            if (_customAnswers[index] != null)
              TextButton(
                onPressed: _disabled
                    ? null
                    : () => setState(() => _customOpen.add(index)),
                child: const Text('Sửa câu trả lời khác'),
              ),
            if (_customOpen.contains(index))
              _CustomAnswer(
                key: ValueKey('${widget.request.id}-custom-$index'),
                disabled: _disabled,
                onSend: (text) => _custom(index, text),
              ),
          ],
        ],
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TextButton(
              onPressed: _disabled ? null : widget.onReject,
              child: const Text('Bỏ qua'),
            ),
            if (widget.replying != null) ...[
              const SizedBox(width: 12),
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ] else if (!widget.request.immediate)
              FilledButton(
                key: ValueKey('${widget.request.id}-send'),
                onPressed: _valid ? _send : null,
                child: const Text('Gửi'),
              ),
          ],
        ),
      ],
    ),
  );
}

class _CustomAnswer extends StatefulWidget {
  const _CustomAnswer({
    super.key,
    required this.disabled,
    required this.onSend,
  });
  final bool disabled;
  final void Function(String) onSend;
  @override
  State<_CustomAnswer> createState() => _CustomAnswerState();
}

class _CustomAnswerState extends State<_CustomAnswer> {
  final _text = TextEditingController();
  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            controller: _text,
            enabled: !widget.disabled,
            decoration: const InputDecoration(labelText: 'Câu trả lời khác'),
            onChanged: (_) => setState(() {}),
            onSubmitted: widget.disabled ? null : widget.onSend,
          ),
        ),
        IconButton(
          tooltip: 'Gửi câu trả lời khác',
          onPressed: widget.disabled || _text.text.trim().isEmpty
              ? null
              : () => widget.onSend(_text.text),
          icon: const Icon(Icons.send),
        ),
      ],
    ),
  );
}
