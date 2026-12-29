import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/background/background_keeper.dart';
import '../../core/notify/apns_service.dart';
import '../../core/notify/local_notifier.dart';
import '../../core/live_status/live_status_summary.dart';
import '../../core/notify/notification_intent.dart';
import '../../core/notify/notification_permission.dart';
import '../../ui/theme/ios_theme.dart';
import '../../ui/widgets/grouped_page.dart';
import '../../ui/widgets/widgets.dart';
import '../handoff/handoff_policy.dart';
import '../handoff/handoff_repository.dart';
import '../lanes/bridge_connection_provider.dart';
import '../servers/provider_profile.dart';
import '../servers/provider_repository.dart';
import '../servers/server_repository.dart';
import '../servers/server_cli_settings.dart';
import '../servers/server_profile.dart';
import 'app_settings.dart';
import 'permission_rules_screen.dart';
import 'settings_controller.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});
  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  String? _serverId;
  String? _bypassServerId;
  bool _saving = false;
  bool _enablingNotifications = false;

  @override
  void initState() {
    super.initState();
    // A chat below this screen may still hold an older answer.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.invalidate(bypassPermissionsProvider);
    });
  }

  Future<void> _enableNotifications() async {
    setState(() => _enablingNotifications = true);
    String? issue;
    try {
      final actual = await ref
          .read(notificationPermissionProvider.notifier)
          .enable();
      if (actual == NotificationPermissionState.unknown) {
        issue = 'Chưa xin được quyền thông báo. Hãy thử lại khi app đang mở.';
      }
    } catch (_) {
      issue = 'Không bật được thông báo. Hãy thử lại hoặc mở Cài đặt của điện thoại → Remote CLI.';
    } finally {
      if (mounted) setState(() => _enablingNotifications = false);
    }
    if (mounted && issue != null) await _message(issue);
  }

  Future<void> _save(Future<void> Function() operation) async {
    setState(() => _saving = true);
    try {
      await operation();
    } catch (_) {
      if (mounted) await _message('Không lưu được cài đặt. Hãy thử lại.');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _message(String text) => showCupertinoDialog<void>(
    context: context,
    builder: (context) => CupertinoAlertDialog(
      content: Text(text),
      actions: [
        CupertinoDialogAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Đóng'),
        ),
      ],
    ),
  );

  Future<void> _setBypass(String serverId, bool enabled) async {
    if (enabled) {
      final confirmed = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: const Text('Bỏ qua quyền?'),
          content: const Text(
            'Agent sẽ chạy lệnh, sửa/xoá file, merge trên server mà không hỏi. Codex chạy không sandbox. Luật duyệt và Auto merge không còn tác dụng.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Huỷ'),
            ),
            CupertinoDialogAction(
              key: const ValueKey('bypass-permissions-confirm'),
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Bật'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    if (!mounted) return;
    final client = ref
        .read(bridgeTransportProvider(serverId))
        .asData
        ?.value
        ?.client;
    if (client == null) throw StateError('Bridge disconnected');
    try {
      await client.setBypassPermissions(enabled);
    } finally {
      // Show what the bridge says now, including after a lost reply.
      if (mounted) {
        ref.invalidate(bypassPermissionsProvider(serverId));
        await ref
            .read(bypassPermissionsProvider(serverId).future)
            .then<void>((_) {}, onError: (_) {});
      }
    }
  }

  Widget _bypassSection(List<ServerProfile> servers) {
    final server =
        servers.where((s) => s.id == _bypassServerId).firstOrNull ??
        servers.first;
    final connected =
        ref.watch(bridgeTransportProvider(server.id)).asData?.value != null;
    final state = ref.watch(bypassPermissionsProvider(server.id));
    final value = connected ? state.value : null;
    final String subtitle;
    if (!connected || (state.hasError && value == null)) {
      subtitle = 'Chưa kết nối';
    } else if (value == null && !state.isLoading) {
      subtitle = 'Cần cập nhật bridge';
    } else {
      subtitle = 'Claude, OpenCode, Antigravity, Codex và phiên con không hỏi xin quyền';
    }
    return GroupedSection(
      title: 'Quyền của agent',
      children: [
        _value('bypass-server', 'Server', server.name, () async {
          final id = await showCupertinoModalPopup<String>(
            context: context,
            builder: (context) => CupertinoActionSheet(
              title: const Text('Server'),
              actions: [
                for (final server in servers)
                  CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(context, server.id),
                    child: Text(server.name),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () => Navigator.pop(context),
                child: const Text('Huỷ'),
              ),
            ),
          );
          if (!mounted || id == null) return;
          ref.invalidate(bypassPermissionsProvider(id));
          setState(() => _bypassServerId = id);
        }),
        _switch(
          'bypass-permissions',
          'Bỏ qua quyền',
          value == true,
          (enabled) => _setBypass(server.id, enabled),
          subtitle: subtitle,
          enabled: value != null,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => GroupedPage(
    title: 'Cài đặt',
    scrollKey: const PageStorageKey('settings-scroll'),
    children: ref
        .watch(settingsControllerProvider)
        .when(
          loading: () => [
            const Padding(
              padding: EdgeInsets.all(32),
              child: CupertinoActivityIndicator(),
            ),
          ],
          error: (_, _) => [
            CupertinoButton(
              onPressed: () => ref.invalidate(settingsControllerProvider),
              child: const Text('Không tải được cài đặt. Thử lại'),
            ),
          ],
          data: _content,
        ),
  );

  Widget _switch(
    String key,
    String title,
    bool value,
    Future<void> Function(bool) change, {
    String? subtitle,
    bool enabled = true,
  }) => GroupedRow(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    title: Text(title),
    subtitle: subtitle == null ? null : Text(subtitle),
    trailing: SizedBox(
      height: 44,
      child: CupertinoSwitch(
        key: ValueKey(key),
        value: value,
        onChanged: _saving || !enabled
            ? null
            : (value) => _save(() => change(value)),
      ),
    ),
  );

  Widget _value(String key, String title, String value, VoidCallback? onTap) =>
      GroupedRow(
        key: ValueKey(key),
        title: Text(title),
        detail: Text(
          value,
          textAlign: TextAlign.end,
          style: TextStyle(
            fontSize: 17,
            color: IosColors.resolve(IosColors.secondaryLabel, context),
          ),
        ),
        chevron: onTap != null,
        onTap: _saving ? null : onTap,
      );

  List<Widget> _content(AppSettings settings) {
    final permission = ref.watch(notificationPermissionProvider);
    final permissionState = permission.asData?.value;
    final servers = ref.watch(serverRepositoryProvider).asData?.value ?? [];
    final selected = servers.any((server) => server.id == _serverId)
        ? _serverId
        : null;
    final disabled = selected == null
        ? settings.disabledKinds
        : settings.disabledFor(selected);
    final controller = ref.read(settingsControllerProvider.notifier);
    final handoff = ref.watch(handoffRepositoryProvider);
    final data = handoff.asData?.value;
    final summary = data?.settings ?? const HandoffSettings();
    final repository = ref.read(handoffRepositoryProvider.notifier);
    final profiles =
        ref.watch(providerRepositoryProvider).asData?.value ??
        <ProviderProfile>[];
    final known = <String, int>{
      for (final profile in profiles)
        if (profile.maxTurns != null) profile.providerKey: profile.maxTurns!,
      ...?data?.limits,
    };
    return [
      if (servers.isNotEmpty)
        GroupedSection(
          title: 'CLI trên server',
          children: [
            for (final server in servers)
              GroupedRow(
                key: ValueKey('settings-cli-${server.id}'),
                title: Text(server.name),
                subtitle: Text(
                  server.enabledBackends.map((id) => id.label).join(', '),
                ),
                chevron: true,
                onTap: () => Navigator.of(context).push(
                  CupertinoPageRoute<void>(
                    builder: (_) => ServerCliSettings(serverId: server.id),
                  ),
                ),
              ),
          ],
        ),
      if (servers.isNotEmpty)
        GroupedSection(
          title: 'Luật duyệt quyền',
          footer: const Text(
            'Tự cho phép lệnh an toàn khi Auto access tắt, và luôn hỏi với lệnh nguy hiểm kể cả khi Auto access bật.',
          ),
          children: [
            for (final server in servers)
              GroupedRow(
                key: ValueKey('settings-rules-${server.id}'),
                title: Text(server.name),
                subtitle: const Text(
                  'Quản lý bộ mẫu, luật lệnh/đường dẫn và thử lệnh',
                ),
                chevron: true,
                onTap: () => Navigator.of(context).push(
                  CupertinoPageRoute<void>(
                    builder: (_) => PermissionRulesScreen(serverId: server.id),
                  ),
                ),
              ),
          ],
        ),
      if (servers.isNotEmpty) _bypassSection(servers),
      GroupedSection(
        title: 'Chạy nền',
        footer: const Text('App không lưu và không gửi vị trí của bạn đi đâu.'),
        children: [
          _switch(
            'keep-background-connection',
            'Giữ kết nối khi chạy nền',
            settings.keepBackgroundConnection,
            controller.setKeepBackground,
            subtitle: 'Dùng định vị để iOS không dừng app',
          ),
        ],
      ),
      GroupedSection(
        title: 'Live Activity',
        footer: const Text(
          'Hiện số lane đang chạy, chờ duyệt và lỗi trên màn hình khoá / Dynamic Island (Android dùng thông báo chạy nền). Không hiện nội dung tin nhắn.',
        ),
        children: [
          _value(
            'live-activity-mode',
            'Live Activity',
            switch (settings.liveActivityMode) {
              LiveActivityMode.auto => 'Tự động',
              LiveActivityMode.always => 'Luôn hiện khi có kết nối',
              LiveActivityMode.off => 'Tắt',
            },
            () async {
              final value = await showCupertinoModalPopup<LiveActivityMode>(
                context: context,
                builder: (context) => CupertinoActionSheet(
                  title: const Text('Live Activity'),
                  actions: [
                    CupertinoActionSheetAction(
                      onPressed: () =>
                          Navigator.pop(context, LiveActivityMode.auto),
                      child: const Text('Tự động'),
                    ),
                    CupertinoActionSheetAction(
                      onPressed: () =>
                          Navigator.pop(context, LiveActivityMode.always),
                      child: const Text('Luôn hiện khi có kết nối'),
                    ),
                    CupertinoActionSheetAction(
                      onPressed: () =>
                          Navigator.pop(context, LiveActivityMode.off),
                      child: const Text('Tắt'),
                    ),
                  ],
                  cancelButton: CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Huỷ'),
                  ),
                ),
              );
              if (mounted && value != null) {
                await _save(() => controller.setLiveActivityMode(value));
              }
            },
          ),
          _switch(
            'hide-live-activity-titles',
            'Ẩn tiêu đề trên màn hình khoá',
            settings.hideLiveActivityTitles,
            controller.setHideLiveActivityTitles,
            subtitle: 'Thay tiêu đề phiên bằng tên project',
          ),
        ],
      ),
      GroupedSection(
        title: 'Nhập giọng nói',
        footer: const Text(
          'Nhận dạng giọng nói trực tiếp trên máy (Apple Speech / Android SpeechRecognizer), không lưu hay gửi âm thanh qua server.',
        ),
        children: [
          _value(
            'speech-locale',
            'Ngôn ngữ nhận dạng',
            settings.speechLocale == 'en-US'
                ? 'English (en-US)'
                : 'Tiếng Việt (vi-VN)',
            () async {
              final value = await showCupertinoModalPopup<String>(
                context: context,
                builder: (context) => CupertinoActionSheet(
                  title: const Text('Ngôn ngữ nhận dạng'),
                  actions: [
                    CupertinoActionSheetAction(
                      onPressed: () => Navigator.pop(context, 'vi-VN'),
                      child: const Text('Tiếng Việt (vi-VN)'),
                    ),
                    CupertinoActionSheetAction(
                      onPressed: () => Navigator.pop(context, 'en-US'),
                      child: const Text('English (en-US)'),
                    ),
                  ],
                  cancelButton: CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Huỷ'),
                  ),
                ),
              );
              if (mounted && value != null) {
                await _save(() => controller.setSpeechLocale(value));
              }
            },
          ),
          _value(
            'speech-silence-seconds',
            'Tự dừng sau im lặng',
            '${settings.speechSilenceSeconds} giây',
            () async {
              final value = await showCupertinoModalPopup<int>(
                context: context,
                builder: (context) => CupertinoActionSheet(
                  title: const Text('Tự dừng sau im lặng'),
                  actions: [
                    for (var sec = 2; sec <= 10; sec++)
                      CupertinoActionSheetAction(
                        onPressed: () => Navigator.pop(context, sec),
                        child: Text('$sec giây'),
                      ),
                  ],
                  cancelButton: CupertinoActionSheetAction(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Huỷ'),
                  ),
                ),
              );
              if (mounted && value != null) {
                await _save(() => controller.setSpeechSilenceSeconds(value));
              }
            },
          ),
        ],
      ),
      GroupedSection(
        title: 'Thông báo',
        footer: const Text(
          'Mặc định báo khi có lane mới, agent cần bạn, xong việc hoặc chuyển lane. Nếu bật tiến độ, mỗi lane có một thông báo im lặng, cập nhật tối đa mỗi 30 giây.',
        ),
        children: [
          GroupedRow(
            key: const ValueKey('notification-permission-status'),
            title: const Text('Quyền thông báo'),
            subtitle: Text(
              permission.when(
                loading: () => 'Đang kiểm tra quyền…',
                error: (_, _) => 'Không đọc được quyền thông báo',
                data: (value) => switch (value) {
                  NotificationPermissionState.unknown => 'Chưa được cấp quyền',
                  NotificationPermissionState.granted => 'Đã được cấp quyền',
                  NotificationPermissionState.denied =>
                    'Đã từ chối — bật trong Cài đặt của điện thoại',
                  NotificationPermissionState.unsupported =>
                    'Thiết bị này không hỗ trợ thông báo',
                },
              ),
            ),
            trailing: permission.isLoading || _enablingNotifications
                ? const CupertinoActivityIndicator()
                : null,
          ),
          if (permissionState == NotificationPermissionState.unknown ||
              permissionState == NotificationPermissionState.denied)
            GroupedRow(
              key: const ValueKey('notification-permission-enable'),
              title: Text(
                permissionState == NotificationPermissionState.denied
                    ? 'Mở Cài đặt thông báo'
                    : 'Bật thông báo',
              ),
              chevron: true,
              onTap: _enablingNotifications ? null : _enableNotifications,
            ),
          if (permission.hasError)
            GroupedRow(
              key: const ValueKey('notification-permission-retry'),
              title: const Text('Thử lại kiểm tra quyền thông báo'),
              onTap: () async {
                try {
                  await ref
                      .read(notificationPermissionProvider.notifier)
                      .refresh();
                } catch (_) {
                  // Keep the status and retry row visible on another read error.
                }
              },
            ),
          if (servers.isNotEmpty)
            _value(
              'notification-server',
              'Áp dụng cho',
              servers.where((s) => s.id == selected).firstOrNull?.name ??
                  'Mọi server',
              () async {
                final value = await showCupertinoModalPopup<String>(
                  context: context,
                  builder: (context) => CupertinoActionSheet(
                    title: const Text('Áp dụng cho'),
                    actions: [
                      CupertinoActionSheetAction(
                        onPressed: () => Navigator.pop(context, ''),
                        child: const Text('Mặc định cho mọi server'),
                      ),
                      for (final server in servers)
                        CupertinoActionSheetAction(
                          onPressed: () => Navigator.pop(context, server.id),
                          child: Text(server.name),
                        ),
                    ],
                    cancelButton: CupertinoActionSheetAction(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Huỷ'),
                    ),
                  ),
                );
                if (mounted && value != null) {
                  setState(() => _serverId = value.isEmpty ? null : value);
                }
              },
            ),
          if (selected != null &&
              settings.serverDisabledKinds.containsKey(selected))
            GroupedRow(
              title: const Text('Dùng cài đặt mặc định'),
              onTap: _saving
                  ? null
                  : () => _save(() => controller.useDefaults(selected)),
            ),
          _switch(
            'notification-question',
            'Agent hỏi / xin quyền',
            !disabled.contains(NotificationKind.question) &&
                !disabled.contains(NotificationKind.permission),
            (enabled) async {
              await controller.setKind(
                NotificationKind.question,
                enabled,
                serverId: selected,
              );
              await controller.setKind(
                NotificationKind.permission,
                enabled,
                serverId: selected,
              );
            },
            subtitle:
                disabled.contains(NotificationKind.question) !=
                    disabled.contains(NotificationKind.permission)
                ? 'Đang bật riêng một loại thông báo'
                : null,
          ),
          for (final entry in const {
            NotificationKind.idle: 'Agent xong việc',
            NotificationKind.progress: 'Tiến độ từng bước',
            NotificationKind.created: 'Lane mới',
            NotificationKind.error: 'Lỗi',
            NotificationKind.handoff: 'Tóm tắt và chuyển lane',
            NotificationKind.stale: 'Lane tự dừng vì không phản hồi',
          }.entries)
            _switch(
              'notification-${entry.key.name}',
              entry.value,
              !disabled.contains(entry.key),
              (enabled) =>
                  controller.setKind(entry.key, enabled, serverId: selected),
            ),
        ],
      ),
      GroupedSection(
        title: 'Lane treo',
        footer: const Text(
          'Lane đang chờ bạn sẽ không tự dừng. Cảnh báo không phản hồi vẫn hiện khi tắt tự dừng.',
        ),
        children: [
          _switch(
            'auto-stop-stale-lanes',
            'Tự dừng lane không phản hồi',
            settings.autoStopStaleLanes,
            controller.setAutoStopStaleLanes,
            subtitle: 'Chỉ dừng lượt đang chạy; giữ nguyên lịch sử lane.',
          ),
          _value(
            'stale-lane-threshold',
            'Ngưỡng tự dừng',
            '${settings.staleLaneThresholdMinutes} phút',
            () => _chooseStaleThreshold(settings.staleLaneThresholdMinutes),
          ),
        ],
      ),
      GroupedSection(
        title: 'Tiến độ của agent',
        footer: const Text(
          'Nhắc agent lập checklist cho yêu cầu có từ 2 bước. Tiến độ cập nhật trong chat; thông báo tiến độ có công tắc riêng ở trên.',
        ),
        children: [
          _switch(
            'agent-step-progress',
            'Agent báo tiến độ từng bước',
            settings.agentStepProgress,
            controller.setAgentStepProgress,
          ),
        ],
      ),
      GroupedSection(
        title: 'Tự tóm tắt lane',
        footer: const Text(
          'Lane được tóm tắt rồi tiếp tục ở lane mới để tiết kiệm token.',
        ),
        children: [
          if (handoff.isLoading)
            const Padding(
              padding: EdgeInsets.all(12),
              child: CupertinoActivityIndicator(),
            ),
          if (handoff.hasError)
            GroupedRow(
              title: const Text('Không tải được cài đặt tóm tắt. Thử lại'),
              onTap: () => ref.invalidate(handoffRepositoryProvider),
            ),
          _switch(
            'handoff-enabled',
            'Tự tóm tắt khi context lớn',
            summary.enabled,
            (value) => repository.settings(summary.copyWith(enabled: value)),
            enabled: data != null,
          ),
          _value(
            'handoff-ratio',
            'Ngưỡng theo context model',
            '${(summary.ratio * 100).round()}%',
            data == null ? null : () => _chooseRatio(summary),
          ),
          _value(
            'context-meter-mode',
            'Hiển thị % context',
            settings.contextMeterMode == ContextMeterMode.fixedBudget
                ? 'Cố định (${tokenLabel(summary.budget)})'
                : 'Theo /context (PC)',
            () => _chooseContextMeterMode(settings, summary),
          ),
          _value(
            'handoff-budget',
            'Ngân sách context',
            tokenLabel(summary.budget),
            data == null
                ? null
                : () => _editNumber(
                    title: 'Ngân sách context (token)',
                    initial: summary.budget,
                    min: 0,
                    max: 100000000,
                    save: (value) =>
                        repository.settings(summary.copyWith(budget: value)),
                  ),
          ),
          _value(
            'handoff-limits',
            'Giới hạn lượt đã biết',
            known.isEmpty
                ? 'Chưa có'
                : known.entries.map((e) => '${e.key} · ${e.value}').join(', '),
            data == null ? null : () => _showLimits(known, profiles),
          ),
        ],
      ),
      GroupedSection(
        title: 'Tuỳ chọn nâng cao',
        footer: const Text(
          'Khi app đang mở, chỉ hiện banner cho câu hỏi, xin quyền hoặc lỗi của lane khác lane đang xem.',
        ),
        children: [
          _switch(
            'auto-connect-on-launch',
            'Tự kết nối các server khi mở app',
            settings.autoConnectOnLaunch,
            controller.setAutoConnectOnLaunch,
            subtitle: 'Chỉ áp dụng cho server đã từng kết nối thành công.',
          ),
          _switch(
            'handoff-price-tier',
            'Tránh bậc giá context cao',
            summary.priceTier,
            (value) => repository.settings(summary.copyWith(priceTier: value)),
            enabled: data != null,
          ),
          _switch(
            'hide-transferred-lanes',
            'Ẩn lane đã chuyển',
            summary.hideTransferred,
            (value) =>
                repository.settings(summary.copyWith(hideTransferred: value)),
            enabled: data != null,
          ),
          GroupedRow(
            title: const Text('APNs Push Relay'),
            subtitle: Text(
              settings.pushRelayUrl.isNotEmpty
                  ? settings.pushRelayUrl
                  : (kDefaultPushRelayUrl.isNotEmpty
                        ? kDefaultPushRelayUrl
                        : 'Chưa cấu hình (nhận thông báo khi tắt app)'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            chevron: true,
            onTap: () => _editPushRelay(settings, controller),
          ),
          GroupedRow(
            title: const Text('Mở Cài đặt của điện thoại'),
            chevron: true,
            onTap: () async {
              try {
                await ref.read(backgroundKeeperProvider).openSettings();
              } catch (_) {
                if (mounted) {
                  await _message('Hãy mở Cài đặt của điện thoại → Remote CLI.');
                }
              }
            },
          ),
        ],
      ),
    ];
  }

  Future<void> _chooseContextMeterMode(
    AppSettings settings,
    HandoffSettings summary,
  ) async {
    final chosen = await showCupertinoModalPopup<ContextMeterMode>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Cách tính % context cạnh model'),
        message: const Text(
          'Chọn xem % theo cửa sổ model giống lệnh /context trên PC, hoặc theo mức token cố định ở mục Ngân sách context.',
        ),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.pop(context, ContextMeterMode.modelWindow),
            child: Text(
              'Theo /context của PC (cửa sổ model)${settings.contextMeterMode == ContextMeterMode.modelWindow ? ' ✓' : ''}',
            ),
          ),
          CupertinoActionSheetAction(
            onPressed: () =>
                Navigator.pop(context, ContextMeterMode.fixedBudget),
            child: Text(
              'Theo mức cố định (${tokenLabel(summary.budget)})${settings.contextMeterMode == ContextMeterMode.fixedBudget ? ' ✓' : ''}',
            ),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    await _save(
      () => ref
          .read(settingsControllerProvider.notifier)
          .setContextMeterMode(chosen),
    );
  }

  Future<void> _chooseRatio(HandoffSettings settings) async {
    final ratios = <int>{
      10,
      20,
      30,
      40,
      50,
      60,
      70,
      80,
      90,
      100,
      (settings.ratio * 100).round(),
    }.toList()..sort();
    var value = (settings.ratio * 100).round();
    final selected = await showCupertinoModalPopup<int>(
      context: context,
      builder: (context) => Container(
        height: 300,
        color: IosColors.resolve(IosColors.cell, context),
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  CupertinoButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Huỷ'),
                  ),
                  CupertinoButton(
                    onPressed: () => Navigator.pop(context, value),
                    child: const Text('Xong'),
                  ),
                ],
              ),
              Expanded(
                child: CupertinoPicker(
                  scrollController: FixedExtentScrollController(
                    initialItem: ratios.indexOf(value),
                  ),
                  itemExtent: 44,
                  onSelectedItemChanged: (index) => value = ratios[index],
                  children: [
                    for (final ratio in ratios) Center(child: Text('$ratio%')),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (selected != null && mounted) {
      await _save(
        () => ref
            .read(handoffRepositoryProvider.notifier)
            .settings(settings.copyWith(ratio: selected / 100)),
      );
    }
  }

  Future<void> _chooseStaleThreshold(int current) async {
    final selected = await showCupertinoModalPopup<int>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Ngưỡng tự dừng lane treo'),
        actions: [
          for (final minutes in const [15, 30, 60, 120])
            CupertinoActionSheetAction(
              isDefaultAction: minutes == current,
              onPressed: () => Navigator.pop(context, minutes),
              child: Text('$minutes phút'),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Huỷ'),
        ),
      ),
    );
    if (selected != null && mounted) {
      await _save(
        () => ref
            .read(settingsControllerProvider.notifier)
            .setStaleLaneThresholdMinutes(selected),
      );
    }
  }

  Future<void> _editPushRelay(
    AppSettings settings,
    SettingsController controller,
  ) async {
    var draft = settings.pushRelayUrl;
    String? error;
    final selected = await showCupertinoDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => CupertinoAlertDialog(
          title: const Text('APNs Push Relay'),
          content: Column(
            children: [
              const SizedBox(height: 8),
              const Text(
                'Nhập URL HTTPS của Push Relay (Cloudflare Worker) để nhận thông báo đẩy khi tắt app. Để trống để tắt.',
              ),
              const SizedBox(height: 12),
              CupertinoTextField(
                autofocus: true,
                controller: TextEditingController(text: draft)
                  ..selection = TextSelection.collapsed(offset: draft.length),
                placeholder: 'https://remote-cli-push.workers.dev',
                keyboardType: TextInputType.url,
                autocorrect: false,
                onChanged: (value) => draft = value,
              ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    error!,
                    style: const TextStyle(
                      color: CupertinoColors.destructiveRed,
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context),
              child: const Text('Huỷ'),
            ),
            CupertinoDialogAction(
              isDefaultAction: true,
              onPressed: () {
                final trimmed = draft.trim();
                if (trimmed.isNotEmpty) {
                  final uri = Uri.tryParse(trimmed);
                  if (uri == null ||
                      uri.scheme != 'https' ||
                      uri.host.isEmpty) {
                    setDialogState(
                      () => error = 'Cần URL bắt đầu bằng https://',
                    );
                    return;
                  }
                }
                Navigator.pop(context, trimmed);
              },
              child: const Text('Lưu'),
            ),
          ],
        ),
      ),
    );
    if (selected != null && mounted) {
      await _save(() => controller.setPushRelayUrl(selected));
    }
  }

  Future<void> _editNumber({
    required String title,
    required int initial,
    required int min,
    int max = 100000000,
    required Future<void> Function(int) save,
  }) async {
    var draft = '$initial';
    String? error;
    final selected = await showCupertinoDialog<int>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => CupertinoAlertDialog(
          title: Text(title),
          content: Column(
            children: [
              const SizedBox(height: 12),
              CupertinoTextField(
                autofocus: true,
                placeholder: '$initial',
                keyboardType: TextInputType.number,
                onChanged: (value) => draft = value,
              ),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(
                    color: IosColors.resolve(IosColors.destructive, context),
                  ),
                ),
            ],
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context),
              child: const Text('Huỷ'),
            ),
            CupertinoDialogAction(
              onPressed: () {
                final value = int.tryParse(draft);
                if (value == null || value < min || value > max) {
                  setDialogState(() => error = 'Nhập số từ $min đến $max.');
                } else {
                  Navigator.pop(context, value);
                }
              },
              child: const Text('Lưu'),
            ),
          ],
        ),
      ),
    );
    if (selected != null && mounted) await _save(() => save(selected));
  }

  Future<void> _showLimits(
    Map<String, int> known,
    List<ProviderProfile> profiles,
  ) async {
    final provider = await showCupertinoModalPopup<String>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: const Text('Giới hạn lượt đã biết'),
        message: const Text(
          'Dự phòng 10 lượt. App tự học khi provider báo lỗi có số lượt.',
        ),
        actions: [
          for (final id in {
            ...known.keys,
            ...profiles.map((p) => p.providerKey),
          })
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, id),
              child: Text('$id · ${known[id] ?? 'Chưa có'}'),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: const Text('Đóng'),
        ),
      ),
    );
    if (provider == null || !mounted) return;
    await _editNumber(
      title: 'Giới hạn lượt: $provider (0 = xoá)',
      initial: known[provider] ?? 100,
      min: 0,
      save: (value) async {
        for (final profile in profiles.where(
          (p) => p.providerKey == provider,
        )) {
          await ref
              .read(providerRepositoryProvider.notifier)
              .save(
                ProviderProfile.fromJson({
                  ...profile.toJson(),
                  'maxTurns': value == 0 ? null : value,
                }),
              );
        }
        await ref
            .read(handoffRepositoryProvider.notifier)
            .limit(provider, value == 0 ? null : value);
      },
    );
  }
}
