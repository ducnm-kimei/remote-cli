import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../servers/provider_profile.dart';
import '../servers/provider_repository.dart';
import 'handoff_policy.dart';
import 'handoff_repository.dart';

class HandoffSettingsPanel extends ConsumerWidget {
  const HandoffSettingsPanel({super.key});
  Future<void> _save(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Không lưu được cài đặt tóm tắt.')),
        );
      }
    }
  }

  Future<void> _edit(
    BuildContext context,
    String title,
    String initial,
    Future<void> Function(String) save,
    bool Function(String) valid,
  ) async {
    var draft = initial;
    final form = GlobalKey<FormState>();
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Form(
          key: form,
          child: TextFormField(
            autofocus: true,
            initialValue: initial,
            onChanged: (value) => draft = value,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            validator: (v) => valid(v ?? '') ? null : 'Giá trị không hợp lệ.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Huỷ'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                Navigator.pop(context, draft);
              }
            },
            child: const Text('Lưu'),
          ),
        ],
      ),
    );
    if (value != null && context.mounted) {
      await _save(context, () => save(value));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final data = ref.watch(handoffRepositoryProvider).asData?.value;
    final settings = data?.settings ?? const HandoffSettings();
    final repository = ref.read(handoffRepositoryProvider.notifier);
    final profiles =
        ref.watch(providerRepositoryProvider).asData?.value ??
        <ProviderProfile>[];
    final known = <String, int>{
      for (final profile in profiles)
        if (profile.maxTurns != null) profile.providerKey: profile.maxTurns!,
      ...?data?.limits,
    };
    Future<void> setLimit(String provider, int? value) async {
      for (final profile in profiles.where((p) => p.providerKey == provider)) {
        await ref
            .read(providerRepositoryProvider.notifier)
            .save(
              ProviderProfile.fromJson({
                ...profile.toJson(),
                'maxTurns': value,
              }),
            );
      }
      await repository.limit(provider, value);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 32),
        Text('Tự tóm tắt lane', style: Theme.of(context).textTheme.titleLarge),
        SwitchListTile(
          key: const ValueKey('handoff-enabled'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Tự tóm tắt và chuyển lane'),
          value: settings.enabled,
          onChanged: data == null
              ? null
              : (v) => _save(
                  context,
                  () => repository.settings(settings.copyWith(enabled: v)),
                ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Tỉ lệ context'),
          subtitle: Text('${(settings.ratio * 100).round()}% cửa sổ context'),
          onTap: data == null
              ? null
              : () => _edit(
                  context,
                  'Tỉ lệ context (%)',
                  '${settings.ratio * 100}',
                  (v) => repository.settings(
                    settings.copyWith(ratio: double.parse(v) / 100),
                  ),
                  (v) =>
                      double.tryParse(v) != null &&
                      double.parse(v) >= 10 &&
                      double.parse(v) <= 100,
                ),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Ngân sách context tuyệt đối'),
          subtitle: Text('${settings.budget} token · 0 = tắt'),
          onTap: data == null
              ? null
              : () => _edit(
                  context,
                  'Ngân sách context (token)',
                  '${settings.budget}',
                  (v) => repository.settings(
                    settings.copyWith(budget: int.parse(v)),
                  ),
                  (v) => int.tryParse(v) != null && int.parse(v) >= 0,
                ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Tránh bậc giá context cao'),
          subtitle: const Text('Chuyển ở 90% ngưỡng bậc giá.'),
          value: settings.priceTier,
          onChanged: data == null
              ? null
              : (v) => _save(
                  context,
                  () => repository.settings(settings.copyWith(priceTier: v)),
                ),
        ),
        SwitchListTile(
          key: const ValueKey('hide-transferred-lanes'),
          contentPadding: EdgeInsets.zero,
          title: const Text('Ẩn lane đã chuyển'),
          value: settings.hideTransferred,
          onChanged: data == null
              ? null
              : (v) => _save(
                  context,
                  () => repository.settings(
                    settings.copyWith(hideTransferred: v),
                  ),
                ),
        ),
        const Text('Giới hạn lượt đã biết theo provider (dự phòng 10 lượt)'),
        if (known.isEmpty)
          const Text(
            'Chưa có giới hạn. App tự học khi provider báo lỗi có số lượt.',
          ),
        for (final entry in known.entries)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(entry.key),
            subtitle: Text('${entry.value} lượt'),
            onTap: () => _edit(
              context,
              'Giới hạn lượt: ${entry.key}',
              '${entry.value}',
              (v) => setLimit(entry.key, int.parse(v)),
              (v) => (int.tryParse(v) ?? 0) > 0,
            ),
            trailing: IconButton(
              tooltip: 'Xoá giới hạn ${entry.key}',
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _save(context, () => setLimit(entry.key, null)),
            ),
          ),
      ],
    );
  }
}
