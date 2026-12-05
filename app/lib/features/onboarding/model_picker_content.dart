import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Icons;

import '../../core/opencode/chat_models.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/widgets.dart';

enum ModelSetupAction { chatgpt, copilot, apiKey, custom }

class ModelPickerItem {
  const ModelPickerItem({
    required this.model,
    required this.providerName,
    this.free = false,
  });

  final ChatModel model;
  final String providerName;
  final bool free;
}

/// Shared presentation for the lane picker and the server's default model.
class ModelPickerContent extends StatelessWidget {
  const ModelPickerContent({
    super.key,
    required this.models,
    required this.selectedId,
    required this.onSelect,
    required this.onSetup,
    this.enabled = true,
    this.footer,
    this.providerLogin = true,
  });

  final List<ModelPickerItem> models;
  final String? selectedId;
  final ValueChanged<ChatModel> onSelect;
  final ValueChanged<ModelSetupAction> onSetup;
  final bool enabled;
  final Widget? footer;
  final bool providerLogin;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.only(bottom: 24),
    children: [
      GroupedSection(
        title: 'Đã kết nối',
        children: [
          if (models.isEmpty)
            const GroupedRow(title: Text('Chưa có model kết nối.')),
          for (final item in models)
            Semantics(
              selected: item.model.id == selectedId,
              child: GroupedRow(
                key: ValueKey('model-${item.model.id}'),
                title: Text(item.model.name ?? item.model.modelId),
                subtitle: Text(item.providerName),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (item.free)
                      const Pill(
                        label: 'Miễn phí',
                        foregroundColor: IosColors.success,
                        backgroundColor: CupertinoDynamicColor.withBrightness(
                          color: Color(0xFFE3F4E6),
                          darkColor: Color(0xFF142B1B),
                        ),
                      ),
                    if (item.model.id == selectedId) ...[
                      const SizedBox(width: 8),
                      Icon(
                        Icons.check_rounded,
                        size: 20,
                        color: IosColors.resolve(IosColors.accent, context),
                        semanticLabel: 'Đang chọn',
                      ),
                    ],
                  ],
                ),
                onTap: enabled ? () => onSelect(item.model) : null,
              ),
            ),
        ],
      ),
      if (!providerLogin)
        const GroupedSection(
          children: [
            GroupedRow(
              title: Text(
                'Cấu hình provider bằng CLI trên server: `opencode auth`',
              ),
            ),
          ],
        ),
      if (providerLogin)
        GroupedSection(
          title: 'Thêm model',
          separatorInset: 58,
          footer: const Text(
            'Token đăng nhập chỉ lưu trên server. API key không bao giờ được gửi cho model miễn phí.',
          ),
          children: [
            for (final entry in const [
              (
                ModelSetupAction.chatgpt,
                'Đăng nhập ChatGPT Plus/Pro',
                'Dùng gói ChatGPT bạn đang có',
                Icons.person_outline_rounded,
                Color(0xFF10A37F),
              ),
              (
                ModelSetupAction.copilot,
                'Đăng nhập GitHub Copilot',
                'Dùng gói Copilot bạn đang có',
                Icons.code_rounded,
                Color(0xFF24292F),
              ),
              (
                ModelSetupAction.apiKey,
                'Nhập API key',
                'Anthropic, OpenAI, Gemini…',
                Icons.key_rounded,
                Color(0xFF636366),
              ),
              (
                ModelSetupAction.custom,
                'Provider riêng (relay)',
                'Dán config, trợ lý AI tự cấu hình',
                Icons.auto_awesome_rounded,
                Color(0xFF5856D6),
              ),
            ])
              GroupedRow(
                key: ValueKey('setup-${entry.$1.name}'),
                title: Text(entry.$2),
                subtitle: Text(entry.$3),
                icon: entry.$4,
                iconColor: entry.$5,
                chevron: true,
                onTap: enabled ? () => onSetup(entry.$1) : null,
              ),
          ],
        ),
      ?footer,
    ],
  );
}
