import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/multi_agent_client.dart';
import '../../ui/theme/ios_theme.dart';
import '../lanes/bridge_connection_provider.dart';
import '../lanes/lanes_controller.dart';
import 'chat_state.dart';
import 'session_automation.dart';

class SessionAutomationControls extends ConsumerWidget {
  const SessionAutomationControls({super.key, required this.chatKey});
  final ChatKey chatKey;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(sessionAutomationProvider(chatKey));
    final supported = capabilitiesFor(
      ref.watch(laneClientProvider(chatKey.serverId)),
      chatKey.sessionId,
    ).permissions;
    if (ref.watch(bypassPermissionsProvider(chatKey.serverId)).value == true) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        child: Text(
          'Đang bỏ qua quyền (cài đặt server)',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 15,
            color: IosColors.resolve(IosColors.secondaryLabel, context),
          ),
        ),
      );
    }
    final controller = ref.read(sessionAutomationProvider(chatKey).notifier);
    Widget toggle(
      String name,
      String id,
      bool value,
      Future<void> Function(bool) change, {
      required bool follows,
    }) => Semantics(
      label: name,
      toggled: value,
      enabled: supported && state.loaded && !state.saving,
      child: CupertinoButton(
        key: ValueKey(id),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        onPressed: supported && state.loaded && !state.saving
            ? () => change(!value)
            : null,
        child: Text(
          '$name: ${value ? 'Bật' : 'Tắt'}${follows ? ' · theo phiên cha' : ''}',
          style: TextStyle(
            fontSize: 15,
            color: supported && value
                ? IosColors.resolve(IosColors.success, context)
                : null,
            fontWeight: value ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            alignment: WrapAlignment.center,
            children: [
              toggle(
                'Auto access',
                'auto-access',
                state.policy.autoAccess,
                controller.setAutoAccess,
                follows: state.followsAccess,
              ),
              toggle(
                'Auto merge',
                'auto-merge',
                state.policy.autoMerge,
                controller.setAutoMerge,
                follows: state.followsMerge,
              ),
            ],
          ),
          Text(
            !supported
                ? 'CLI này chưa hỗ trợ yêu cầu quyền'
                : state.enabled
                ? state.activity
                : state.bridgeManaged
                ? 'Bridge đang tắt tự duyệt'
                : 'Tự duyệt cần bridge hỗ trợ',
            style: TextStyle(
              fontSize: 12,
              color: IosColors.resolve(IosColors.secondaryLabel, context),
            ),
          ),
          if (supported && !state.bridgeManaged && state.enabled)
            Text(
              'Bridge chưa hỗ trợ tự duyệt; bạn vẫn có thể duyệt tay',
              style: TextStyle(
                fontSize: 12,
                color: IosColors.resolve(IosColors.secondaryLabel, context),
              ),
            ),
          if (state.error case final error?)
            Text(error, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}
