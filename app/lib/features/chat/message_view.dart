import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';

class MessageView extends StatelessWidget {
  const MessageView({
    super.key,
    required this.message,
    required this.busy,
    this.onRetry,
  });
  final ChatMessage message;
  final bool busy;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final user = message.info.role == 'user';
    final colors = Theme.of(context).colorScheme;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final part in message.parts)
          switch (part.type) {
            'text' =>
              user ? SelectableText(part.text) : ChatMarkdown(text: part.text),
            'reasoning' => ExpansionTile(
              key: PageStorageKey('reasoning-${part.id}'),
              tilePadding: EdgeInsets.zero,
              title: Text(
                busy &&
                        message.info.completedAt == null &&
                        jsonObject(part.data['time'])['end'] == null
                    ? 'Đang suy nghĩ…'
                    : 'Suy nghĩ của agent',
              ),
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: ChatMarkdown(text: part.text),
                ),
              ],
            ),
            'tool' => ToolCard(key: ValueKey(part.id), part: part),
            'retry' => Text(
              'Đang thử lại… ${opencodeError(part.data['error']) ?? ''}',
            ),
            _ => const SizedBox.shrink(),
          },
        if (message.info.error case final error?) ErrorBox(message: error),
        if (!user && (message.info.tokens.isNotEmpty || message.info.cost > 0))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '${message.info.totalTokens} token · \$${message.info.cost.toStringAsFixed(5)}',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
        if (user && message.delivery != MessageDelivery.confirmed)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child:
                message.delivery == MessageDelivery.failed ||
                    message.delivery == MessageDelivery.uncertain
                ? TextButton.icon(
                    onPressed: onRetry,
                    icon: const Icon(Icons.refresh),
                    label: const Text('Gửi lại'),
                  )
                : Text(
                    message.delivery == MessageDelivery.sending
                        ? 'Đang gửi…'
                        : 'Đã gửi',
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
          ),
        if (user && message.delivery == MessageDelivery.uncertain)
          Text(
            'Chưa rõ đã gửi chưa',
            style: Theme.of(context).textTheme.labelSmall,
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: user
          ? Align(
              alignment: Alignment.centerRight,
              child: FractionallySizedBox(
                widthFactor: .86,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: content,
                  ),
                ),
              ),
            )
          : content,
    );
  }
}

class ErrorBox extends StatelessWidget {
  const ErrorBox({super.key, required this.message});
  final String message;
  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.symmetric(vertical: 6),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.errorContainer,
      border: Border.all(color: Theme.of(context).colorScheme.error),
      borderRadius: BorderRadius.circular(8),
    ),
    child: SelectableText(
      message,
      key: PageStorageKey('error-${message.hashCode}'),
    ),
  );
}

class ChatMarkdown extends StatelessWidget {
  const ChatMarkdown({super.key, required this.text});
  final String text;
  @override
  Widget build(BuildContext context) => MarkdownBody(
    key: PageStorageKey('markdown-${text.hashCode}'),
    data: text,
    selectable: true,
    styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context))
        .copyWith(code: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
    builders: {'pre': _CodeBuilder()},
  );
}

class _CodeBuilder extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;

  // The markdown widget exposes its AST through the builder interface. Keeping
  // this parameter broad avoids adding a direct dependency just for the AST type.
  @override
  Widget? visitElementAfter(dynamic element, TextStyle? preferredStyle) =>
      CodeBlock(text: element.textContent as String);
}

class CodeBlock extends StatefulWidget {
  const CodeBlock({super.key, required this.text, this.diff = false});
  final String text;
  final bool diff;

  @override
  State<CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<CodeBlock> {
  final _scroll = ScrollController(keepScrollOffset: false);
  String get text => widget.text;
  bool get diff => widget.diff;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    margin: const EdgeInsets.symmetric(vertical: 6),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: IconButton(
            tooltip: 'Sao chép mã',
            icon: const Icon(Icons.copy, size: 18),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (context.mounted) {
                ScaffoldMessenger.of(
                  context,
                ).showSnackBar(const SnackBar(content: Text('Đã sao chép.')));
              }
            },
          ),
        ),
        SingleChildScrollView(
          controller: _scroll,
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: diff
              ? SelectableText.rich(
                  key: PageStorageKey('code-text-${text.hashCode}'),
                  TextSpan(
                    children: [
                      for (final line in text.split('\n'))
                        TextSpan(
                          text: '$line\n',
                          style: TextStyle(
                            color: line.startsWith('+')
                                ? Colors.green.shade700
                                : line.startsWith('-')
                                ? Colors.red.shade700
                                : null,
                          ),
                        ),
                    ],
                  ),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                )
              : SelectableText(
                  text,
                  key: PageStorageKey('code-text-${text.hashCode}'),
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                ),
        ),
      ],
    ),
  );
}

class ToolCard extends StatelessWidget {
  const ToolCard({super.key, required this.part});
  final ChatPart part;

  @override
  Widget build(BuildContext context) {
    final state = part.toolState;
    final input = part.input;
    final title =
        jsonString(state['title']) ??
        jsonString(input['filePath']) ??
        jsonString(input['path']) ??
        jsonString(input['command']) ??
        '';
    final editing = {
      'edit',
      'write',
      'patch',
      'apply_patch',
    }.contains(part.tool);
    final metadata = part.metadata;
    final fileDiff = jsonObject(metadata['filediff']);
    final diff =
        jsonString(metadata['diff']) ??
        jsonString(fileDiff['diff']) ??
        jsonObjects(metadata['files'])
            .map((file) => jsonString(file['diff']) ?? '')
            .where((text) => text.isNotEmpty)
            .join('\n');
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 5),
      child: ExpansionTile(
        key: PageStorageKey('tool-${part.id}'),
        leading: Icon(switch (part.tool) {
          'bash' => Icons.terminal,
          'read' => Icons.description_outlined,
          'edit' || 'write' || 'patch' || 'apply_patch' => Icons.edit_note,
          _ => Icons.build_outlined,
        }, size: 20),
        title: Text(
          '${part.tool}  $title',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13),
        ),
        trailing: switch (part.toolStatus) {
          'completed' => const Icon(Icons.check, color: Colors.green),
          'error' => Icon(
            Icons.close,
            color: Theme.of(context).colorScheme.error,
          ),
          _ => const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        },
        childrenPadding: const EdgeInsets.symmetric(horizontal: 12),
        children: [
          const Align(alignment: Alignment.centerLeft, child: Text('Đầu vào')),
          LimitedCode(text: const JsonEncoder.withIndent('  ').convert(input)),
          if (state['output'] is String) ...[
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Kết quả'),
            ),
            LimitedCode(text: state['output'] as String),
          ],
          if (state['error'] case final String error) ErrorBox(message: error),
          if (editing && diff.isNotEmpty) ...[
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Thay đổi'),
            ),
            LimitedCode(text: diff, diff: true),
          ],
        ],
      ),
    );
  }
}

class LimitedCode extends StatefulWidget {
  const LimitedCode({super.key, required this.text, this.diff = false});
  final String text;
  final bool diff;
  @override
  State<LimitedCode> createState() => _LimitedCodeState();
}

class _LimitedCodeState extends State<LimitedCode> {
  bool _all = false;
  @override
  Widget build(BuildContext context) {
    final lines = widget.text.split('\n');
    final truncated = lines.length > 200 || widget.text.length > 40000;
    var text = _all ? widget.text : lines.take(200).join('\n');
    if (!_all && text.length > 40000) text = text.substring(0, 40000);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CodeBlock(text: text, diff: widget.diff),
        if (truncated)
          TextButton(
            onPressed: () => setState(() => _all = !_all),
            child: Text(_all ? 'Thu gọn' : 'Xem thêm'),
          ),
      ],
    );
  }
}
