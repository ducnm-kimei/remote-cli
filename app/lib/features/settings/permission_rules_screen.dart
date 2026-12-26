import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/bridge/rc_bridge_client.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_page.dart';
import '../../ui/widgets/widgets.dart';
import '../lanes/bridge_connection_provider.dart';

/// Per-server permission rules management screen (Task 168).
///
/// Displays built-in preset toggles, a live "Thử lệnh" preview tester, and
/// full CRUD over allow/always-ask rules. When connected to an older bridge
/// without the `automationRules` capability, hides the feature and shows
/// "Cần cập nhật bridge".
class PermissionRulesScreen extends ConsumerStatefulWidget {
  const PermissionRulesScreen({
    super.key,
    required this.serverId,
    this.bridgeClientOverride,
    this.supportsAutomationRulesOverride,
  });

  final String serverId;
  final RcBridgeClient? bridgeClientOverride;
  final bool? supportsAutomationRulesOverride;

  @override
  ConsumerState<PermissionRulesScreen> createState() =>
      _PermissionRulesScreenState();
}

class _PermissionRulesScreenState extends ConsumerState<PermissionRulesScreen> {
  BridgeAutomationRulesSnapshot? _snapshot;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  final _testController = TextEditingController();
  bool _testing = false;
  BridgeRulePreviewResult? _previewResult;
  String? _previewError;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _testController.dispose();
    super.dispose();
  }

  RcBridgeClient? get _client {
    if (widget.bridgeClientOverride != null) return widget.bridgeClientOverride;
    return ref
        .read(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value
        ?.client;
  }

  bool get _supportsRules {
    if (widget.supportsAutomationRulesOverride != null) {
      return widget.supportsAutomationRulesOverride!;
    }
    final conn = ref
        .read(bridgeTransportProvider(widget.serverId))
        .asData
        ?.value;
    if (conn == null) return false;
    return conn.info.automationRules ||
        conn.info.backends.any((b) => b.capabilities?.automationRules == true);
  }

  Future<void> _load() async {
    final client = _client;
    if (client == null || !_supportsRules) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = null;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final data = await client.automationRules();
      if (!mounted) return;
      setState(() {
        _snapshot = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Không tải được luật duyệt quyền: $e';
        _loading = false;
      });
    }
  }

  Future<void> _togglePreset(
    BridgeAutomationPreset preset,
    bool enabled,
  ) async {
    final client = _client;
    if (client == null || _busy) return;
    setState(() => _busy = true);
    try {
      final data = await client.setAutomationPreset(
        preset.id,
        enabled: enabled,
      );
      if (!mounted) return;
      setState(() => _snapshot = data);
    } catch (_) {
      _showToast('Không cập nhật được bộ mẫu.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleRule(BridgeAutomationRule rule, bool enabled) async {
    final client = _client;
    if (client == null || _busy) return;
    setState(() => _busy = true);
    try {
      await client.updateAutomationRule(rule.id, enabled: enabled);
      await _load();
    } catch (_) {
      _showToast('Không cập nhật được luật.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteRule(BridgeAutomationRule rule) async {
    final client = _client;
    if (client == null || _busy) return;
    setState(() => _busy = true);
    try {
      await client.deleteAutomationRule(rule.id);
      await _load();
    } catch (_) {
      _showToast('Không xoá được luật.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runPreview() async {
    final client = _client;
    final raw = _testController.text.trim();
    if (client == null || raw.isEmpty || _testing) return;
    setState(() {
      _testing = true;
      _previewError = null;
    });
    try {
      final isPath = raw.startsWith('/') || raw.startsWith('~/');
      final result = await client.previewAutomationRules(
        tool: isPath ? 'Edit' : 'Bash',
        input: isPath ? {'file_path': raw} : {'command': raw},
      );
      if (!mounted) return;
      setState(() {
        _previewResult = result;
        _testing = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _previewError = 'Không thử được lệnh. Hãy kiểm tra kết nối bridge.';
        _testing = false;
      });
    }
  }

  Future<void> _openRuleEditor({BridgeAutomationRule? existing}) async {
    final client = _client;
    if (client == null) return;
    var kind = existing?.kind ?? 'allow';
    var target = existing?.target ?? 'command';
    var scope = existing?.scope ?? 'server';
    final patternCtrl = TextEditingController(text: existing?.pattern ?? '');
    final dirCtrl = TextEditingController(text: existing?.directory ?? '');

    final saved = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => CupertinoAlertDialog(
          title: Text(existing == null ? 'Thêm luật duyệt quyền' : 'Sửa luật'),
          content: Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CupertinoSegmentedControl<String>(
                  groupValue: kind,
                  onValueChanged: (v) => setDialogState(() => kind = v),
                  children: const {
                    'allow': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('Cho phép'),
                    ),
                    'ask': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('Luôn hỏi'),
                    ),
                  },
                ),
                const SizedBox(height: 8),
                CupertinoSegmentedControl<String>(
                  groupValue: target,
                  onValueChanged: (v) => setDialogState(() => target = v),
                  children: const {
                    'command': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: Text('Lệnh'),
                    ),
                    'path': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: Text('Đường dẫn'),
                    ),
                    'tool': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 6),
                      child: Text('Công cụ'),
                    ),
                  },
                ),
                const SizedBox(height: 8),
                CupertinoTextField(
                  key: const ValueKey('rule-editor-pattern'),
                  controller: patternCtrl,
                  placeholder: switch (target) {
                    'path' => 'Ví dụ: **/.env* hoặc <project>/**',
                    'tool' => 'Ví dụ: WebFetch hoặc mcp__github__*',
                    _ => 'Ví dụ: git status hoặc npm test',
                  },
                ),
                const SizedBox(height: 8),
                CupertinoSegmentedControl<String>(
                  groupValue: scope,
                  onValueChanged: (v) => setDialogState(() => scope = v),
                  children: const {
                    'server': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('Toàn server'),
                    ),
                    'project': Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8),
                      child: Text('Dự án'),
                    ),
                  },
                ),
                if (scope == 'project') ...[
                  const SizedBox(height: 8),
                  CupertinoTextField(
                    key: const ValueKey('rule-editor-directory'),
                    controller: dirCtrl,
                    placeholder: '/đường/dẫn/thư/mục/dự/án',
                  ),
                ],
              ],
            ),
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Huỷ'),
            ),
            CupertinoDialogAction(
              key: const ValueKey('rule-editor-save'),
              isDefaultAction: true,
              onPressed: () {
                if (patternCtrl.text.trim().isEmpty) return;
                if (scope == 'project' &&
                    !dirCtrl.text.trim().startsWith('/')) {
                  return;
                }
                Navigator.pop(dialogContext, true);
              },
              child: const Text('Lưu'),
            ),
          ],
        ),
      ),
    );

    final pattern = patternCtrl.text.trim();
    final directory = scope == 'project' ? dirCtrl.text.trim() : null;
    patternCtrl.dispose();
    dirCtrl.dispose();

    if (saved != true || !mounted) return;
    setState(() => _busy = true);
    try {
      if (existing == null) {
        await client.createAutomationRule(
          kind: kind,
          target: target,
          pattern: pattern,
          scope: scope,
          directory: directory,
        );
      } else {
        await client.updateAutomationRule(
          existing.id,
          kind: kind,
          target: target,
          pattern: pattern,
          scope: scope,
          directory: directory,
        );
      }
      await _load();
    } catch (_) {
      _showToast('Không lưu được luật duyệt quyền.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showToast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    if (widget.bridgeClientOverride == null) {
      // Rebuild if bridge connection changes.
      ref.watch(bridgeTransportProvider(widget.serverId));
    }
    final client = _client;
    final supported = _supportsRules;

    return GroupedPage(
      title: 'Luật duyệt quyền',
      trailing: client != null && supported
          ? CupertinoButton(
              key: const ValueKey('add-permission-rule'),
              padding: EdgeInsets.zero,
              onPressed: _busy ? null : () => _openRuleEditor(),
              child: const Icon(CupertinoIcons.add),
            )
          : null,
      children: [
        if (client == null)
          const GroupedSection(
            children: [
              GroupedRow(
                key: ValueKey('rules-server-disconnected'),
                title: Text('Chưa kết nối tới bridge của server'),
                subtitle: Text(
                  'Hãy kết nối server trước khi xem hoặc sửa luật.',
                ),
              ),
            ],
          )
        else if (!supported)
          const GroupedSection(
            children: [
              GroupedRow(
                key: ValueKey('rules-bridge-upgrade-required'),
                title: Text('Cần cập nhật bridge'),
                subtitle: Text(
                  'Bridge trên server chưa hỗ trợ Luật duyệt quyền (automationRules). Hãy cập nhật bridge rồi thử lại.',
                ),
              ),
            ],
          )
        else if (_loading)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Center(child: CupertinoActivityIndicator()),
          )
        else if (_error != null)
          GroupedSection(
            children: [
              GroupedRow(
                title: Text(_error!),
                trailing: CupertinoButton(
                  padding: EdgeInsets.zero,
                  onPressed: _load,
                  child: const Text('Thử lại'),
                ),
              ),
            ],
          )
        else ...[
          GroupedSection(
            title: 'Bộ mẫu dựng sẵn',
            footer: const Text(
              'Luật Luôn hỏi áp dụng kể cả khi Auto access đang bật. Luật Cho phép chỉ tự duyệt khi Auto access tắt và không bao giờ duyệt lệnh merge.',
            ),
            children: [
              for (final preset
                  in _snapshot?.presets ?? const <BridgeAutomationPreset>[])
                GroupedRow(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  title: Text(preset.name),
                  subtitle: Text(
                    '${preset.enabledCount}/${preset.count} luật đang bật · ${preset.kind == 'ask' ? 'Luôn hỏi' : 'Cho phép'}',
                  ),
                  trailing: CupertinoSwitch(
                    key: ValueKey('preset-toggle-${preset.id}'),
                    value: preset.enabled,
                    onChanged: _busy
                        ? null
                        : (v) => unawaited(_togglePreset(preset, v)),
                  ),
                ),
            ],
          ),
          GroupedSection(
            title: 'Thử lệnh',
            children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: CupertinoTextField(
                            key: const ValueKey('rule-preview-input'),
                            controller: _testController,
                            placeholder: 'Nhập lệnh hoặc đường dẫn để thử…',
                            onSubmitted: (_) => unawaited(_runPreview()),
                          ),
                        ),
                        const SizedBox(width: 8),
                        CupertinoButton.filled(
                          key: const ValueKey('rule-preview-run'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          minimumSize: const Size(0, 34),
                          onPressed: _testing ? null : _runPreview,
                          child: _testing
                              ? const CupertinoActivityIndicator(
                                  color: Colors.white,
                                )
                              : const Text('Thử'),
                        ),
                      ],
                    ),
                    if (_previewError != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        _previewError!,
                        style: TextStyle(
                          fontSize: 13,
                          color: IosColors.resolve(
                            IosColors.destructive,
                            context,
                          ),
                        ),
                      ),
                    ] else if (_previewResult case final res?) ...[
                      const SizedBox(height: 8),
                      Text(
                        res.isOnce ? 'Kết quả: Tự duyệt' : 'Kết quả: Sẽ hỏi',
                        key: const ValueKey('rule-preview-decision'),
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: IosColors.resolve(
                            res.isOnce
                                ? IosColors.accent
                                : IosColors.destructive,
                            context,
                          ),
                        ),
                      ),
                      if (res.reason != null)
                        Text(
                          res.reason!,
                          style: TextStyle(
                            fontSize: 13,
                            color: IosColors.resolve(
                              IosColors.secondaryLabel,
                              context,
                            ),
                          ),
                        ),
                      if (res.matchedRule case final rule?)
                        Text(
                          'Luật khớp: ${rule.kind == 'ask' ? 'Luôn hỏi' : 'Cho phép'} · ${rule.pattern}',
                          key: const ValueKey('rule-preview-matched'),
                          style: TextStyle(
                            fontSize: 13,
                            color: IosColors.resolve(
                              IosColors.secondaryLabel,
                              context,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          GroupedSection(
            title: 'Danh sách luật (${_snapshot?.rules.length ?? 0})',
            children: [
              if ((_snapshot?.rules ?? const []).isEmpty)
                const GroupedRow(
                  key: ValueKey('rules-empty'),
                  title: Text('Chưa có luật nào'),
                  subtitle: Text(
                    'Bật một bộ mẫu ở trên hoặc bấm dấu + để thêm luật riêng.',
                  ),
                )
              else
                for (final rule in _snapshot!.rules)
                  GroupedRow(
                    key: ValueKey('rule-row-${rule.id}'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 6,
                    ),
                    title: Text(
                      rule.pattern,
                      style: const TextStyle(fontFamily: 'Menlo', fontSize: 14),
                    ),
                    subtitle: Text(
                      '${rule.isAsk ? 'Luôn hỏi' : 'Cho phép'} · ${_targetLabel(rule.target)}'
                      '${rule.scope == 'project' && rule.directory != null ? ' · ${rule.directory}' : ''}',
                    ),
                    onTap: _busy ? null : () => _openRuleEditor(existing: rule),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CupertinoSwitch(
                          key: ValueKey('rule-toggle-${rule.id}'),
                          value: rule.enabled,
                          onChanged: _busy
                              ? null
                              : (v) => unawaited(_toggleRule(rule, v)),
                        ),
                        CupertinoButton(
                          key: ValueKey('rule-delete-${rule.id}'),
                          padding: const EdgeInsets.only(left: 4),
                          minimumSize: const Size(30, 30),
                          onPressed: _busy
                              ? null
                              : () => unawaited(_deleteRule(rule)),
                          child: Icon(
                            CupertinoIcons.trash,
                            size: 18,
                            color: IosColors.resolve(
                              IosColors.destructive,
                              context,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
        ],
      ],
    );
  }

  String _targetLabel(String target) => switch (target) {
    'path' => 'Đường dẫn',
    'tool' => 'Công cụ',
    _ => 'Lệnh shell',
  };
}
