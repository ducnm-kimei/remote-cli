import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';

import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../ui/theme/ios_theme.dart';
import 'agent_timeline.dart';
import 'message_time.dart';

class MessageView extends StatelessWidget {
  const MessageView({
    super.key,
    required this.message,
    required this.busy,
    this.onRetry,
    this.onEdit,
    this.onDiscard,
    this.showTime = true,
    this.streaming = false,
    this.now,
    this.timeZoneOffset,
  });
  final ChatMessage message;
  final bool busy;
  final VoidCallback? onRetry;
  final VoidCallback? onEdit;
  final VoidCallback? onDiscard;
  final bool showTime;
  final bool streaming;
  final DateTime? now;
  final Duration? timeZoneOffset;

  @override
  Widget build(BuildContext context) {
    final user = message.info.role == 'user';
    final label = formatChatTimestamp(
      message.info.createdAt,
      now: now,
      timeZoneOffset: timeZoneOffset,
    );
    final timestamp = showTime ? label : null;
    // Only the live row reserves a clock slot, so the label appearing later
    // cannot shift the scroll position and finished rows add no blank space.
    final reserveClock = streaming && label != null;
    if (!user) {
      final timeline = AgentTimeline.build([message]);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in timeline.items)
            switch (item) {
              SpeechBlock() => SpeechBlockView(
                key: ValueKey(item.id),
                block: item,
              ),
              ActivityBlock() => ActivityBlockView(
                key: PageStorageKey(item.id),
                block: item,
              ),
              ErrorTimelineItem() => Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: ErrorBox(message: item.error),
              ),
              TurnFooter() => TurnFooterView(footer: item, busy: busy),
              _ => const SizedBox.shrink(),
            },
          if (timestamp != null || reserveClock)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: SizedBox(
                height: 16,
                child: timestamp == null
                    ? null
                    : Align(
                        alignment: Alignment.centerRight,
                        child: ChatTimestamp(label: timestamp),
                      ),
              ),
            ),
        ],
      );
    }
    // A delta received before its part has no authoritative type or prefix yet;
    // it may be reasoning. Wait for a typed part update or history snapshot.
    final parts = message.parts.where(
      (part) => switch (part.type) {
        'text' => part.text.isNotEmpty && !part.partialFields.contains('text'),
        'tool' || 'retry' || 'file' => true,
        _ => false,
      },
    );
    if (!user && parts.isEmpty && message.info.error == null) {
      return const SizedBox.shrink();
    }
    final bubbleColor = IosColors.resolve(IosColors.accent, context);
    final bubbleText = CupertinoTheme.brightnessOf(context) == Brightness.dark
        ? Colors.black
        : Colors.white;
    final actionStyle = TextButton.styleFrom(
      foregroundColor: bubbleText,
      disabledForegroundColor: bubbleText.withValues(alpha: .5),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final part in parts)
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
            'tool' => ToolCard(key: ValueKey(part.id), part: part),
            'file' => _ImageAttachmentView(part: part),
            'retry' => Text(
              'Đang thử lại… ${opencodeError(part.data['error']) ?? ''}',
            ),
            _ => const SizedBox.shrink(),
          },
        if (message.info.error case final error?) ErrorBox(message: error),
        if (user && message.delivery != MessageDelivery.confirmed)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child:
                message.delivery == MessageDelivery.failed ||
                    message.delivery == MessageDelivery.uncertain
                ? Wrap(
                    spacing: 4,
                    children: [
                      TextButton.icon(
                        style: actionStyle,
                        onPressed: onRetry,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Gửi lại'),
                      ),
                      if (message.delivery == MessageDelivery.failed) ...[
                        TextButton(
                          style: actionStyle,
                          onPressed: onEdit,
                          child: const Text('Sửa'),
                        ),
                        TextButton(
                          style: actionStyle,
                          onPressed: onDiscard,
                          child: const Text('Xoá'),
                        ),
                      ],
                    ],
                  )
                : Text(switch (message.delivery) {
                    MessageDelivery.sending => 'Đang gửi…',
                    MessageDelivery.uploading => 'Đang tải ảnh lên…',
                    _ => 'Đã gửi',
                  }, style: TextStyle(fontSize: 12, color: bubbleText)),
          ),
        if (user && message.delivery == MessageDelivery.uncertain)
          Text(
            'Chưa rõ đã gửi chưa',
            style: TextStyle(fontSize: 12, color: bubbleText),
          ),
        if (user && message.delivery == MessageDelivery.failed)
          Text('Gửi lỗi', style: TextStyle(fontSize: 12, color: bubbleText)),
        if (timestamp != null || reserveClock)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: SizedBox(
              height: 16,
              child: timestamp == null
                  ? null
                  : Align(
                      alignment: Alignment.centerRight,
                      child: ChatTimestamp(
                        label: timestamp,
                        color: bubbleText.withValues(alpha: .85),
                      ),
                    ),
            ),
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

class _ImageAttachmentView extends StatelessWidget {
  const _ImageAttachmentView({required this.part});
  final ChatPart part;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 5),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.image_outlined, size: 17),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            jsonString(part.data['filename']) ?? 'Ảnh đính kèm',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14),
          ),
        ),
      ],
    ),
  );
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

class SpeechBlockView extends StatelessWidget {
  const SpeechBlockView({super.key, required this.block});
  final SpeechBlock block;

  @override
  Widget build(BuildContext context) => block.part.text.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: ChatMarkdown(text: block.part.text),
        );
}

class TurnFooterView extends StatelessWidget {
  const TurnFooterView({
    super.key,
    required this.footer,
    required this.busy,
    this.thinking = false,
    this.timeLabel,
  });
  final TurnFooter footer;
  final bool busy;
  final bool thinking;
  final String? timeLabel;

  String _formatTokens(int tokens) {
    if (tokens >= 1000000) {
      return '${(tokens / 1000000).toStringAsFixed(1).replaceAll('.', ',')}M';
    }
    if (tokens >= 1000) {
      return '${(tokens / 1000).toStringAsFixed(1).replaceAll('.', ',')}K';
    }
    return '$tokens';
  }

  String? _turnDurationLabel() {
    final first = footer.messages.firstOrNull;
    final last = footer.messages.lastOrNull;
    if (first == null || last == null) return null;
    final start = first.createdAt;
    final end = last.completedAt;
    if (start == null || end == null) return null;
    final diff = end.difference(start);
    if (diff.inSeconds < 1 || diff.inHours >= 24) return null;
    if (diff.inMinutes < 1) return '${diff.inSeconds}s';
    if (diff.inHours < 1) {
      final secs = diff.inSeconds % 60;
      return '${diff.inMinutes}m ${secs.toString().padLeft(2, '0')}s';
    }
    final mins = diff.inMinutes % 60;
    return '${diff.inHours}g ${mins.toString().padLeft(2, '0')}m';
  }

  @override
  Widget build(BuildContext context) {
    final showUsage =
        !busy && footer.completed && (footer.tokens > 0 || footer.cost > 0);
    final durationLabel = !busy && footer.completed
        ? _turnDurationLabel()
        : null;
    final usageParts = <String>[
      if (showUsage && footer.tokens > 0)
        '${_formatTokens(footer.tokens)} token',
      if (showUsage && footer.cost > 0) '\$${footer.cost.toStringAsFixed(5)}',
      ?durationLabel,
    ];
    final usageLabel = usageParts.isEmpty ? null : usageParts.join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (thinking) const ActivityIndicatorRow(),
        if (usageLabel != null || timeLabel != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Row(
              children: [
                if (usageLabel != null)
                  Expanded(
                    child: Text(
                      usageLabel,
                      key: ValueKey('usage-${footer.messages.last.id}'),
                      style: TextStyle(
                        fontSize: 12,
                        color: IosColors.resolve(
                          IosColors.secondaryLabel,
                          context,
                        ),
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (usageLabel != null && timeLabel != null)
                  const SizedBox(width: 8),
                if (timeLabel != null) ChatTimestamp(label: timeLabel!),
              ],
            ),
          ),
      ],
    );
  }
}

class ActivityIndicatorRow extends StatelessWidget {
  const ActivityIndicatorRow({super.key});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    child: _ActivityLabel(label: 'Đang suy nghĩ…', active: true),
  );
}

class _ActivityLabel extends StatelessWidget {
  const _ActivityLabel({
    required this.label,
    this.failures = '',
    this.active = false,
    this.timeLabel,
  });
  final String label;
  final String failures;
  final bool active;
  final String? timeLabel;

  @override
  Widget build(BuildContext context) => Semantics(
    key: active ? const ValueKey('chat-thinking') : null,
    liveRegion: active,
    child: Row(
      children: [
        Icon(
          Icons.format_list_bulleted_rounded,
          size: 18,
          color: IosColors.resolve(IosColors.secondaryLabel, context),
        ),
        const SizedBox(width: 9),
        if (active) ...[
          CupertinoActivityIndicator(
            radius: 8,
            color: IosColors.resolve(IosColors.accent, context),
          ),
          const SizedBox(width: 8),
        ],
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          ),
        ),
        if (failures.isNotEmpty)
          Flexible(
            child: Text(
              ' · $failures',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                color: IosColors.resolve(IosColors.destructive, context),
              ),
            ),
          ),
        if (timeLabel != null) ...[
          const SizedBox(width: 6),
          ChatTimestamp(label: timeLabel!),
        ],
      ],
    ),
  );
}

class ActivityBlockView extends StatelessWidget {
  const ActivityBlockView({
    super.key,
    required this.block,
    this.active = false,
    this.timeLabel,
  });
  final ActivityBlock block;
  final bool active;
  final String? timeLabel;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
    child: _ActivityDisclosure(
      key: PageStorageKey('disclosure-${block.id}'),
      label: _ActivityLabel(
        label: active
            ? currentActivityLabel(block.current)
            : block.summary.label,
        failures: block.summary.failureLabel,
        active: active,
        timeLabel: timeLabel,
      ),
      details: () => Padding(
        padding: const EdgeInsets.only(left: 8, bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final part in block.parts)
              ActivityStep(key: PageStorageKey('step-${part.id}'), part: part),
          ],
        ),
      ),
    ),
  );
}

/// Expansion state lives in the route's PageStorage bucket. Closed disclosures
/// never invoke details, including nested steps with large tool outputs.
class _ActivityDisclosure extends StatefulWidget {
  const _ActivityDisclosure({
    super.key,
    required this.label,
    required this.details,
  });
  final Widget label;
  final Widget Function() details;

  @override
  State<_ActivityDisclosure> createState() => _ActivityDisclosureState();
}

class _ActivityDisclosureState extends State<_ActivityDisclosure> {
  bool _expanded = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _expanded =
        PageStorage.maybeOf(context)?.readState(context, identifier: widget.key)
            as bool? ??
        false;
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Semantics(
        button: true,
        expanded: _expanded,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () {
              setState(() => _expanded = !_expanded);
              PageStorage.maybeOf(context)
                  ?.writeState(context, _expanded, identifier: widget.key);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 40),
              child: Row(
                children: [
                  Expanded(child: widget.label),
                  const SizedBox(width: 6),
                  AnimatedRotation(
                    turns: _expanded ? .25 : 0,
                    duration: const Duration(milliseconds: 160),
                    child: Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: IosColors.resolve(
                        IosColors.secondaryLabel,
                        context,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      AnimatedSize(
        duration: const Duration(milliseconds: 160),
        alignment: Alignment.topCenter,
        curve: Curves.easeOut,
        child: _expanded ? widget.details() : const SizedBox.shrink(),
      ),
    ],
  );
}

class ActivityStep extends StatelessWidget {
  const ActivityStep({super.key, required this.part});
  final ChatPart part;

  @override
  Widget build(BuildContext context) {
    if (part.type == 'tool') return ToolCard(part: part);
    final reasoning = part.type == 'reasoning';
    return _ActivityDisclosure(
      key: PageStorageKey('detail-${part.id}'),
      label: Row(
        children: [
          Icon(
            reasoning ? Icons.psychology_outlined : Icons.refresh_rounded,
            size: 16,
            color: IosColors.resolve(IosColors.secondaryLabel, context),
          ),
          const SizedBox(width: 9),
          Text(
            reasoning ? 'Suy nghĩ' : 'Thử lại',
            style: const TextStyle(fontSize: 13),
          ),
        ],
      ),
      details: () => Padding(
        padding: const EdgeInsets.fromLTRB(25, 0, 4, 8),
        child: SelectableText(
          reasoning
              ? (part.partialFields.contains('text')
                    ? 'Đang chờ nội dung…'
                    : part.text)
              : opencodeError(part.data['error']) ?? 'Đang thử lại…',
          style: TextStyle(
            fontSize: 13,
            height: 1.35,
            color: IosColors.resolve(IosColors.secondaryLabel, context),
          ),
        ),
      ),
    );
  }
}

class ToolCard extends StatelessWidget {
  const ToolCard({super.key, required this.part});
  final ChatPart part;

  @override
  Widget build(BuildContext context) {
    final state = part.toolState;
    final input = part.input;
    final failure = toolFailureKind(part);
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
    return _ActivityDisclosure(
      key: PageStorageKey('tool-${part.id}'),
      label: Row(
        children: [
          switch (part.toolStatus) {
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
            _ => Icon(
              Icons.schedule_rounded,
              size: 16,
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          },
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              '${activityVerb(part)}  ${activityTitle(part)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: 'Menlo',
                fontSize: 13,
                color: IosColors.resolve(IosColors.label, context),
              ),
            ),
          ),
          if (failure != null) ...[
            const SizedBox(width: 6),
            Text(
              failure.label,
              style: TextStyle(
                fontSize: 12,
                color: IosColors.resolve(
                  failure == ToolFailureKind.error
                      ? IosColors.destructive
                      : IosColors.warningLabel,
                  context,
                ),
              ),
            ),
          ],
        ],
      ),
      details: () => Padding(
        padding: const EdgeInsets.only(left: 25, bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Đầu vào'),
            ),
            LimitedCode(
              text: const JsonEncoder.withIndent('  ').convert(input),
            ),
            if (state['output'] is String) ...[
              const Align(
                alignment: Alignment.centerLeft,
                child: Text('Kết quả'),
              ),
              LimitedCode(text: state['output'] as String),
            ],
            if (state['error'] case final String error)
              ErrorBox(message: error),
            if (editing && diff.isNotEmpty) ...[
              const Align(
                alignment: Alignment.centerLeft,
                child: Text('Thay đổi'),
              ),
              LimitedCode(text: diff, diff: true),
            ],
          ],
        ),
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
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 260),
          child: SingleChildScrollView(
            primary: false,
            child: CodeBlock(text: text, diff: widget.diff),
          ),
        ),
        if (truncated)
          TextButton(
            onPressed: () => setState(() => _all = !_all),
            child: Text(_all ? 'Thu gọn' : 'Xem thêm'),
          ),
      ],
    );
  }
}
