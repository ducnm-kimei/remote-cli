import '../../core/storage/pending_reply_store.dart';

import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../core/opencode/chat_models.dart';
import '../../core/opencode/models.dart';
import '../../core/opencode/opencode_v2_adapter.dart';
import '../../core/opencode/orphan_question.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/widgets.dart';
import 'permission_automation_policy.dart';
import 'session_automation.dart';

/// Task 187: where the answer of a question card goes when no server holds it.
class _OrphanNote extends StatelessWidget {
  const _OrphanNote(this.note);
  final String note;

  @override
  Widget build(BuildContext context) => Padding(
    key: const ValueKey('orphan-question-note'),
    padding: const EdgeInsets.only(top: 8, bottom: 8),
    child: Text(
      note,
      style: TextStyle(
        fontSize: 12,
        height: 1.4,
        color: IosColors.resolve(IosColors.secondaryLabel, context),
      ),
    ),
  );
}

class _AutomationReason extends StatelessWidget {
  const _AutomationReason(this.reason);
  final String? reason;

  @override
  Widget build(BuildContext context) => reason == null
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 8),
          child: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: IosColors.warning.withValues(alpha: .12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              'Chưa tự duyệt: $reason',
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: IosColors.resolve(IosColors.warningLabel, context),
              ),
            ),
          ),
        );
}

const permissionNames = <String, String>{
  'bash': 'Chạy lệnh',
  'edit': 'Sửa file',
  'write': 'Tạo/ghi file',
  'read': 'Đọc file',
  'external_directory': 'Truy cập thư mục ngoài project',
  'webfetch': 'Tải trang web',
  'websearch': 'Tìm trên web',
  'task': 'Chạy agent con',
  'doom_loop': 'Agent lặp lại cùng thao tác',
};

String permissionName(String id) => permissionNames[id.toLowerCase()] ?? id;

String _permissionPreview(String text, [int limit = 96]) {
  final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return line.length <= limit ? line : '${line.substring(0, limit)}…';
}

class _PermissionDetails extends StatefulWidget {
  const _PermissionDetails({
    super.key,
    required this.text,
    this.command = false,
  });
  final String text;
  final bool command;

  @override
  State<_PermissionDetails> createState() => _PermissionDetailsState();
}

class _PermissionDetailsState extends State<_PermissionDetails> {
  bool _expanded = false;

  @override
  void didUpdateWidget(_PermissionDetails oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _expanded = false;
  }

  @override
  Widget build(BuildContext context) {
    final text = '${widget.command ? '\$ ' : ''}${widget.text}';
    final lines = text.split('\n');
    var preview = lines.take(4).join('\n');
    if (preview.length > 300) preview = preview.substring(0, 300);
    if (preview.length < text.length) preview = '$preview…';
    final style = TextStyle(
      fontFamily: widget.command ? 'Menlo' : null,
      fontSize: 13,
      height: 1.4,
      color: widget.command ? const Color(0xFFF2F2F7) : null,
    );
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: widget.command
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 10)
          : EdgeInsets.zero,
      decoration: widget.command
          ? BoxDecoration(
              color: const Color(0xFF1C1C1E),
              borderRadius: BorderRadius.circular(10),
            )
          : null,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final painter = TextPainter(
            text: TextSpan(text: text, style: style),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            maxLines: 4,
          )..layout(maxWidth: constraints.maxWidth);
          final long = preview != text || painter.didExceedMaxLines;
          painter.dispose();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_expanded)
                SelectableText(text, style: style)
              else
                Text(
                  preview,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              if (long)
                CupertinoButton(
                  padding: const EdgeInsets.only(top: 6),
                  minimumSize: const Size(44, 32),
                  alignment: Alignment.centerLeft,
                  onPressed: () => setState(() => _expanded = !_expanded),
                  child: Text(
                    _expanded ? 'Thu gọn' : 'Xem đầy đủ',
                    style: TextStyle(
                      fontSize: 13,
                      color: widget.command ? CupertinoColors.activeBlue : null,
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// The panel overlays the transcript so card changes never resize its viewport.
class PendingPermissionPanel extends StatefulWidget {
  const PendingPermissionPanel({
    super.key,
    required this.requests,
    required this.replying,
    required this.enabled,
    required this.disabledReason,
    required this.onReply,
    this.notices = const [],
    this.pending = const {},
    this.onRetryPending,
  });
  final List<PermissionRequest> requests;
  final Map<String, PendingReply> pending;
  final void Function(String requestId)? onRetryPending;
  final Map<String, String> replying;
  final bool enabled;
  final String disabledReason;
  final void Function(PermissionRequest, PermissionReply) onReply;
  final List<String> notices;

  @override
  State<PendingPermissionPanel> createState() => _PendingPermissionPanelState();
}

class _PendingPermissionPanelState extends State<PendingPermissionPanel> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: constraints.maxHeight * .85),
        child: Container(
          decoration: BoxDecoration(
            color: IosColors.resolve(IosColors.groupedBackground, context),
            boxShadow: const [
              BoxShadow(color: Color(0x18000000), blurRadius: 8),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final notice in widget.notices)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Text(notice),
                ),
              TextButton(
                key: const ValueKey('chat-pending-permission'),
                onPressed: () => setState(() => _expanded = !_expanded),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Flexible(
                      child: Text(
                        'Đang chờ duyệt quyền (${widget.requests.length})',
                      ),
                    ),
                    Icon(_expanded ? Icons.expand_less : Icons.expand_more),
                  ],
                ),
              ),
              if (_expanded)
                Flexible(
                  child: SingleChildScrollView(
                    key: const ValueKey('pending-permission-cards'),
                    primary: false,
                    child: Column(
                      children: [
                        for (final request in widget.requests)
                          PermissionCard(
                            key: ValueKey(request.id),
                            request: request,
                            replying:
                                widget.replying[request.id] ??
                                widget.pending[request.id]?.label,
                            pending: widget.pending[request.id],
                            onRetryPending: widget.onRetryPending == null
                                ? null
                                : () => widget.onRetryPending!(request.id),
                            enabled: widget.enabled,
                            disabledReason: widget.disabledReason,
                            onReply: (reply) => widget.onReply(request, reply),
                          ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Inline requests can scroll out of the transcript while still awaiting a
/// reply. Retain selections and custom answers until the request is resolved.
class RequestTimelineView extends StatefulWidget {
  const RequestTimelineView({super.key, required this.child});
  final Widget child;

  @override
  State<RequestTimelineView> createState() => _RequestTimelineViewState();
}

class _RequestTimelineViewState extends State<RequestTimelineView>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

class RequestFrame extends StatelessWidget {
  const RequestFrame({super.key, required this.child, required this.hint});
  final Widget child;
  final String hint;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: IosColors.resolve(IosColors.cell, context),
            borderRadius: BorderRadius.circular(16),
            boxShadow: const [
              BoxShadow(
                color: Color(0x10000000),
                blurRadius: 20,
                offset: Offset(0, 6),
              ),
            ],
          ),
          child: child,
        ),
        const SizedBox(height: 8),
        Text(
          hint,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12,
            color: IosColors.resolve(IosColors.secondaryLabel, context),
          ),
        ),
      ],
    ),
  );
}

class _RequestHeading extends StatelessWidget {
  const _RequestHeading(this.label, this.icon);
  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Row(
      children: [
        Container(
          width: 26,
          height: 26,
          decoration: const BoxDecoration(
            color: IosColors.warning,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 16, color: CupertinoColors.black),
        ),
        const SizedBox(width: 8),
        Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            letterSpacing: .3,
            color: IosColors.resolve(IosColors.warningLabel, context),
          ),
        ),
      ],
    ),
  );
}

class PermissionCard extends StatelessWidget {
  const PermissionCard({
    super.key,
    required this.request,
    required this.onReply,
    this.onAlwaysAllowCommand,
    this.replying,
    this.pending,
    this.onRetryPending,
    this.enabled = true,
    this.disabledReason = 'Mất kết nối — không thể duyệt. Đang kết nối lại…',
  });
  final PermissionRequest request;
  final String? replying;

  /// A reply stored for retry; the buttons stay locked until it is delivered.
  final PendingReply? pending;
  final VoidCallback? onRetryPending;
  final bool enabled;
  final String disabledReason;
  final void Function(PermissionReply) onReply;
  final Future<void> Function(String pattern)? onAlwaysAllowCommand;

  @override
  Widget build(BuildContext context) {
    final description = permissionName(request.permission);
    final input = {
      ...request.metadata,
      ...jsonObject(request.metadata['input']),
    };
    final command = [
      for (final key in [
        'command',
        'cmd',
        'command_line',
        'CommandLine',
        'commandLine',
      ])
        ?jsonString(input[key]),
    ].firstOrNull;
    final path =
        jsonString(input['file_path']) ??
        jsonString(input['filePath']) ??
        jsonString(input['path']);
    final scope = request.patterns.join(', ');
    final alwaysScope =
        (request.always.isEmpty ? request.patterns : request.always).join(', ');
    final automationReason = switch (request) {
      ExplainedPermissionRequest(:final reason) => reason,
      _ => null,
    };
    final suggestedPattern =
        onAlwaysAllowCommand != null &&
            canOfferAlwaysAllowRule(
              command: command,
              automationReason: automationReason,
            )
        ? suggestedAllowPatternForCommand(command)
        : null;
    return RequestFrame(
      hint: enabled ? 'Chạm một nút là gửi luôn' : disabledReason,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _RequestHeading('AGENT XIN QUYỀN', Icons.shield_outlined),
          CupertinoButton(
            padding: EdgeInsets.zero,
            alignment: Alignment.centerLeft,
            onPressed: () => showCupertinoDialog<void>(
              context: context,
              builder: (context) => CupertinoAlertDialog(
                title: Text(description),
                content: SingleChildScrollView(
                  child: SelectableText(
                    '${request.permission}\n$scope${command == null ? '' : '\n$command'}',
                    style: const TextStyle(fontFamily: 'Menlo'),
                  ),
                ),
                actions: [
                  CupertinoDialogAction(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Đóng'),
                  ),
                ],
              ),
            ),
            child: Text(
              description,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: IosColors.resolve(IosColors.label, context),
              ),
            ),
          ),
          if (command != null)
            _PermissionDetails(
              key: ValueKey('${request.id}-command'),
              text: command,
              command: true,
            ),
          if (path != null)
            _PermissionDetails(key: ValueKey('${request.id}-path'), text: path),
          if (jsonString(input['grantRoot']) case final String root)
            _PermissionDetails(
              key: ValueKey('${request.id}-root'),
              text: 'Gốc được yêu cầu: $root',
            ),
          if (jsonString(input['environmentId']) case final String environment)
            _PermissionDetails(
              key: ValueKey('${request.id}-environment'),
              text: 'Môi trường: $environment',
            ),
          if (input['permissions'] is Map)
            _PermissionDetails(
              key: ValueKey('${request.id}-permissions'),
              text: const JsonEncoder.withIndent('  ')
                  .convert(input['permissions']),
            ),
          if (jsonString(input['reason']) case final String reason)
            _PermissionDetails(
              key: ValueKey('${request.id}-reason'),
              text: reason,
            ),
          if (scope.isNotEmpty && scope != command && scope != path)
            _PermissionDetails(
              key: ValueKey('${request.id}-scope'),
              text: 'Phạm vi: $scope',
            ),
          const SizedBox(height: 10),
          if (request case ExplainedPermissionRequest(:final reason))
            _AutomationReason(reason),
          PrimaryButton(
            key: ValueKey('${request.id}-once'),
            busy: enabled && replying == PermissionReply.once.name,
            onPressed:
                !enabled ||
                    replying != null ||
                    !request.allowsReply(PermissionReply.once)
                ? null
                : () => onReply(PermissionReply.once),
            child: const Text(
              'Cho phép lần này',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              for (final (reply, label) in [
                if (request.allowsReply(PermissionReply.always))
                  (PermissionReply.always, 'Luôn cho phép'),
                (PermissionReply.reject, 'Từ chối'),
              ]) ...[
                if (reply == PermissionReply.reject &&
                    request.allowsReply(PermissionReply.always))
                  const SizedBox(width: 8),
                Expanded(
                  child: SecondaryButton(
                    key: ValueKey('${request.id}-${reply.name}'),
                    onPressed: !enabled || replying != null
                        ? null
                        : () => onReply(reply),
                    child: enabled && replying == reply.name
                        ? const CupertinoActivityIndicator()
                        : Text(
                            label,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: IosColors.resolve(
                                reply == PermissionReply.reject
                                    ? IosColors.destructive
                                    : IosColors.accent,
                                context,
                              ),
                            ),
                          ),
                  ),
                ),
              ],
            ],
          ),
          if (suggestedPattern != null) ...[
            const SizedBox(height: 8),
            SecondaryButton(
              key: ValueKey('${request.id}-always-allow-rule'),
              onPressed: !enabled || replying != null
                  ? null
                  : () => _showAlwaysAllowDialog(context, suggestedPattern),
              child: Text(
                'Luôn cho phép lệnh kiểu này',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: IosColors.resolve(IosColors.accent, context),
                ),
              ),
            ),
          ],
          if (pending?.waiting == true)
            PendingReplyNote(
              key: ValueKey('${request.id}-pending-reply'),
              pending: pending!,
              onRetry: onRetryPending,
            ),
          const SizedBox(height: 10),
          Text(
            request.allowsReply(PermissionReply.always)
                ? '“Luôn cho phép” áp dụng cho ${alwaysScope.isEmpty ? 'quyền này' : _permissionPreview(alwaysScope)} đến khi server khởi động lại.'
                : jsonString(input['approvalScopeReason']) ??
                      'CLI chỉ hỗ trợ duyệt từng yêu cầu.',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showAlwaysAllowDialog(
    BuildContext context,
    String initialPattern,
  ) async {
    final controller = TextEditingController(text: initialPattern);
    final savedPattern = await showCupertinoDialog<String>(
      context: context,
      builder: (dialogContext) => CupertinoAlertDialog(
        title: const Text('Luôn cho phép lệnh kiểu này'),
        content: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Sửa mẫu tiền tố lệnh trước khi lưu. Luật sẽ áp dụng khi Auto access tắt và duyệt luôn yêu cầu này một lần.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 10),
              CupertinoTextField(
                key: const ValueKey('always-allow-pattern-input'),
                controller: controller,
                autofocus: true,
                placeholder: 'Ví dụ: npm test',
              ),
            ],
          ),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            key: const ValueKey('always-allow-pattern-save'),
            isDefaultAction: true,
            onPressed: () {
              final value = controller.text.trim();
              if (value.isEmpty) return;
              Navigator.pop(dialogContext, value);
            },
            child: const Text('Lưu & duyệt'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (savedPattern == null || savedPattern.isEmpty) return;
    await onAlwaysAllowCommand?.call(savedPattern);
  }
}

class QuestionCard extends StatefulWidget {
  const QuestionCard({
    super.key,
    required this.request,
    required this.onReply,
    required this.onReject,
    this.replying,
    this.pending,
    this.onRetryPending,
  });
  final QuestionRequest request;
  final String? replying;

  /// A reply stored for retry; the card stays locked until it is delivered.
  final PendingReply? pending;
  final VoidCallback? onRetryPending;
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
  List<List<String>> get _values => [
    for (var i = 0; i < widget.request.questions.length; i++) [...?_answers[i]],
  ];
  bool _visible(int index) =>
      widget.request.questions[index].v2Field.isEmpty ||
      v2FieldVisible(widget.request.questions, _values, index);
  bool get _valid =>
      widget.request.questions.isNotEmpty &&
      List.generate(widget.request.questions.length, (index) => index).every(
        (index) =>
            !_visible(index) ||
            (widget.request.questions[index].v2Field.isNotEmpty &&
                widget.request.questions[index].v2Field['required'] != true) ||
            _answers[index]?.isNotEmpty == true,
      );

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
        [...?_answers[index]],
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

  Widget _skipButton() => CupertinoButton(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    onPressed: _disabled ? null : widget.onReject,
    child: Text(
      'Bỏ qua',
      style: TextStyle(
        fontSize: 15,
        color: IosColors.resolve(IosColors.secondaryLabel, context),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => RequestFrame(
    hint: widget.request.immediate
        ? 'Chạm một lựa chọn là gửi luôn'
        : 'Chọn câu trả lời rồi chạm Gửi',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _RequestHeading('AGENT HỎI', Icons.question_mark_rounded),
        if (widget.request case ExplainedQuestionRequest(:final reason))
          _AutomationReason(reason),
        if (widget.request case OrphanQuestionRequest(:final note))
          _OrphanNote(note),
        for (var index = 0; index < widget.request.questions.length; index++)
          if (_visible(index)) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.request.questions.length > 1 &&
                      widget.request.questions[index].header.isNotEmpty)
                    Text(
                      widget.request.questions[index].header,
                      style: TextStyle(
                        fontSize: 13,
                        color: IosColors.resolve(
                          IosColors.secondaryLabel,
                          context,
                        ),
                      ),
                    ),
                  Text(
                    widget.request.questions[index].question,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                ],
              ),
            ),
            for (final option in widget.request.questions[index].options)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: CupertinoButton(
                  key: ValueKey('${widget.request.id}-$index-${option.label}'),
                  minimumSize: const Size(double.infinity, 44),
                  color: _answers[index]?.contains(option.label) == true
                      ? IosColors.resolve(IosColors.separator, context)
                      : IosColors.resolve(IosColors.groupedBackground, context),
                  borderRadius: BorderRadius.circular(12),
                  alignment: Alignment.centerLeft,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 11,
                  ),
                  onPressed: _disabled
                      ? null
                      : () => _choose(index, option.label),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        option.label,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: IosColors.resolve(IosColors.accent, context),
                        ),
                      ),
                      if (option.description.isNotEmpty)
                        Text(
                          option.description,
                          style: TextStyle(
                            fontSize: 13,
                            color: IosColors.resolve(IosColors.label, context),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            if (widget.request.questions[index].custom) ...[
              Row(
                children: [
                  Expanded(
                    child: CupertinoButton(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      alignment: Alignment.centerLeft,
                      color:
                          _customAnswers[index] != null &&
                              _answers[index]?.contains(
                                    _customAnswers[index],
                                  ) ==
                                  true
                          ? IosColors.resolve(
                              IosColors.groupedBackground,
                              context,
                            )
                          : null,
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
                        style: const TextStyle(fontSize: 15),
                      ),
                    ),
                  ),
                  if (widget.request.immediate) _skipButton(),
                ],
              ),
              if (_customAnswers[index] != null)
                CupertinoButton(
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
        if (widget.pending?.waiting == true)
          PendingReplyNote(
            key: ValueKey('${widget.request.id}-pending-reply'),
            pending: widget.pending!,
            onRetry: widget.onRetryPending,
          ),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (!widget.request.immediate ||
                !widget.request.questions.single.custom)
              _skipButton(),
            if (widget.replying != null) ...[
              const SizedBox(width: 12),
              const CupertinoActivityIndicator(),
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

/// Shown on a card whose reply is stored locally: waiting for a retry, or
/// stalled after the automatic retries ran out.
class PendingReplyNote extends StatelessWidget {
  const PendingReplyNote({super.key, required this.pending, this.onRetry});
  final PendingReply pending;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      children: [
        if (!pending.stalled) ...[
          const CupertinoActivityIndicator(radius: 8),
          const SizedBox(width: 8),
        ],
        Expanded(
          child: Text(
            pending.stalled
                ? 'Chưa gửi được câu trả lời. Chạm Thử lại để gửi.'
                : 'Đang chờ gửi — app sẽ tự thử lại.',
            key: const ValueKey('pending-reply-text'),
            style: TextStyle(
              fontSize: 13,
              color: IosColors.resolve(
                pending.stalled
                    ? IosColors.warningLabel
                    : IosColors.secondaryLabel,
                context,
              ),
            ),
          ),
        ),
        if (pending.stalled && onRetry != null)
          CupertinoButton(
            key: const ValueKey('pending-reply-retry'),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(44, 44),
            onPressed: onRetry,
            child: const Text('Thử lại'),
          ),
      ],
    ),
  );
}
