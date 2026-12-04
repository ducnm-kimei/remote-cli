import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../ui/theme/ios_theme.dart';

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
    final bubbleColor = IosColors.resolve(IosColors.accent, context);
    final bubbleText = CupertinoTheme.brightnessOf(context) == Brightness.dark
        ? Colors.black
        : Colors.white;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final part in message.parts)
          switch (part.type) {
            'text' =>
              user
                  ? SelectableText(
                      part.text,
                      style: TextStyle(
                        fontSize: 16,
                        height: 1.32,
                        color: bubbleText,
                      ),
                    )
                  : ChatMarkdown(text: part.text),
            'reasoning' => Material(
              type: MaterialType.transparency,
              child: ExpansionTile(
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
            ),
            'tool' => ToolCard(key: ValueKey(part.id), part: part),
            'retry' => Text(
              'Đang thử lại… ${opencodeError(part.data['error']) ?? ''}',
            ),
            _ => const SizedBox.shrink(),
          },
        if (message.info.error case final error?) ErrorBox(message: error),
        if (!user &&
            !busy &&
            message.info.completedAt != null &&
            message.info.cost > 0)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '${message.info.totalTokens} token · \$${message.info.cost.toStringAsFixed(5)}',
              key: ValueKey('usage-${message.info.id}'),
              style: TextStyle(
                fontSize: 12,
                color: IosColors.resolve(IosColors.secondaryLabel, context),
              ),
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
                    style: TextStyle(fontSize: 12, color: bubbleText),
                  ),
          ),
        if (user && message.delivery == MessageDelivery.uncertain)
          Text(
            'Chưa rõ đã gửi chưa',
            style: TextStyle(fontSize: 12, color: bubbleText),
          ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
      child: user
          ? Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * .8,
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: bubbleColor,
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(18),
                      topRight: Radius.circular(18),
                      bottomLeft: Radius.circular(18),
                      bottomRight: Radius.circular(4),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 9,
                    ),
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
    styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
      p: TextStyle(
        fontSize: 16,
        height: 1.38,
        color: IosColors.resolve(IosColors.label, context),
      ),
      code: const TextStyle(fontFamily: 'Menlo', fontSize: 13),
    ),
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
                  style: const TextStyle(fontFamily: 'Menlo', fontSize: 13),
                )
              : SelectableText(
                  text,
                  key: PageStorageKey('code-text-${text.hashCode}'),
                  style: const TextStyle(fontFamily: 'Menlo', fontSize: 13),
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
        jsonString(input['filePath']) ??
        jsonString(input['path']) ??
        jsonString(input['command']) ??
        jsonString(input['pattern']) ??
        jsonString(input['query']) ??
        jsonString(state['title']) ??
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
    final verb = switch (part.tool) {
      'read' => 'Đọc',
      'edit' || 'write' || 'patch' || 'apply_patch' => 'Sửa',
      'bash' || 'task' => 'Chạy',
      'grep' || 'glob' || 'websearch' => 'Tìm',
      'webfetch' => 'Tải',
      _ => part.tool,
    };
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3),
      decoration: BoxDecoration(
        color: IosColors.resolve(IosColors.cell, context),
        borderRadius: BorderRadius.circular(12),
      ),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        key: PageStorageKey('tool-${part.id}'),
        tilePadding: const EdgeInsets.symmetric(horizontal: 12),
        minTileHeight: 44,
        shape: const Border(),
        collapsedShape: const Border(),
        leading: switch (part.toolStatus) {
          'completed' => Icon(
            Icons.check_rounded,
            size: 16,
            color: IosColors.resolve(IosColors.success, context),
          ),
          'error' => Icon(
            Icons.close_rounded,
            size: 16,
            color: IosColors.resolve(IosColors.destructive, context),
          ),
          _ => const CupertinoActivityIndicator(radius: 8),
        },
        title: Text(
          '$verb  $title',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: 'Menlo',
            fontSize: 13,
            color: IosColors.resolve(IosColors.label, context),
          ),
        ),
        trailing: Icon(
          Icons.expand_more_rounded,
          size: 12,
          color: IosColors.resolve(IosColors.secondaryLabel, context),
        ),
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
