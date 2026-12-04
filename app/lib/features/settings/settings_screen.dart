import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/background/background_keeper.dart';
import '../../core/notify/notification_intent.dart';
import '../servers/server_repository.dart';
import '../handoff/handoff_settings_panel.dart';
import 'app_settings.dart';
import 'settings_controller.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  String? _serverId;
  bool _saving = false;

  Future<void> _save(Future<void> Function() operation) async {
    setState(() => _saving = true);
    try {
      await operation();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Không lưu được cài đặt. Hãy thử lại.')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Cài đặt')),
    body: SafeArea(
      child: ref
          .watch(settingsControllerProvider)
          .when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (_, _) => Center(
              child: TextButton(
                onPressed: () => ref.invalidate(settingsControllerProvider),
                child: const Text('Không tải được cài đặt. Thử lại'),
              ),
            ),
            data: _content,
          ),
    ),
  );

  Widget _content(AppSettings settings) {
    final servers = ref.watch(serverRepositoryProvider).asData?.value ?? [];
    final selected = servers.any((server) => server.id == _serverId)
        ? _serverId
        : null;
    final disabled = selected == null
        ? settings.disabledKinds
        : settings.disabledFor(selected);
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('Thông báo', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              isExpanded: true,
              key: ValueKey(selected),
              initialValue: selected ?? '',
              decoration: const InputDecoration(labelText: 'Áp dụng cho'),
              items: [
                const DropdownMenuItem(
                  value: '',
                  child: Text(
                    'Mặc định cho mọi server',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                for (final server in servers)
                  DropdownMenuItem(
                    value: server.id,
                    child: Text(server.name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: _saving
                  ? null
                  : (id) => setState(() => _serverId = id == '' ? null : id),
            ),
            if (selected != null)
              TextButton(
                onPressed:
                    _saving ||
                        !settings.serverDisabledKinds.containsKey(selected)
                    ? null
                    : () => _save(
                        () => ref
                            .read(settingsControllerProvider.notifier)
                            .useDefaults(selected),
                      ),
                child: const Text('Dùng cài đặt mặc định'),
              ),
            for (final kind in NotificationKind.values)
              SwitchListTile(
                key: ValueKey('notification-${kind.name}'),
                contentPadding: EdgeInsets.zero,
                title: Text(switch (kind) {
                  NotificationKind.created => 'Lane mới mở',
                  NotificationKind.idle => 'Agent hoàn tất',
                  NotificationKind.permission => 'Agent xin quyền',
                  NotificationKind.question => 'Agent hỏi',
                  NotificationKind.error => 'Lỗi',
                  NotificationKind.handoff => 'Tóm tắt và chuyển lane',
                }),
                value: !disabled.contains(kind),
                onChanged: _saving
                    ? null
                    : (enabled) => _save(
                        () => ref
                            .read(settingsControllerProvider.notifier)
                            .setKind(kind, enabled, serverId: selected),
                      ),
              ),
            const Divider(height: 32),
            SwitchListTile(
              key: const ValueKey('keep-background-connection'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Giữ kết nối khi chạy nền'),
              subtitle: const Text(
                'Áp dụng cho mọi server đang kết nối. Có thể làm tăng mức dùng pin.',
              ),
              value: settings.keepBackgroundConnection,
              onChanged: _saving
                  ? null
                  : (enabled) => _save(
                      () => ref
                          .read(settingsControllerProvider.notifier)
                          .setKeepBackground(enabled),
                    ),
            ),
            SwitchListTile(
              key: const ValueKey('auto-connect-on-launch'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Tự kết nối các server khi mở app'),
              subtitle: const Text(
                'Chỉ áp dụng cho server đã từng kết nối thành công.',
              ),
              value: settings.autoConnectOnLaunch,
              onChanged: _saving
                  ? null
                  : (enabled) => _save(
                      () => ref
                          .read(settingsControllerProvider.notifier)
                          .setAutoConnectOnLaunch(enabled),
                    ),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text(
                'Trên iPhone, chọn Vị trí → Luôn luôn. Dùng để giữ kết nối tới server khi app chạy nền, không lưu hay gửi vị trí của bạn. Nếu đã từ chối quyền vị trí hoặc thông báo, hãy bật lại trong Cài đặt của điện thoại.',
              ),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                try {
                  await ref.read(backgroundKeeperProvider).openSettings();
                } catch (_) {
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Hãy mở Cài đặt của điện thoại → Remote CLI.',
                        ),
                      ),
                    );
                  }
                }
              },
              icon: const Icon(Icons.settings_outlined),
              label: const Text('Mở Cài đặt của điện thoại'),
            ),
            const SizedBox(height: 16),
            const HandoffSettingsPanel(),
            const Text(
              'Khi app đang mở, thông báo hiện bằng banner trong app. Lane đang xem sẽ không hiện banner.',
            ),
          ],
        ),
      ),
    );
  }
}
