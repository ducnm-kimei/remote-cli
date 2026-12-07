import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/backend_capabilities.dart';
import '../../core/bridge/models.dart';
import '../../core/notify/local_notifier.dart';
import '../../core/notify/notification_banner.dart';
import '../../core/notify/notification_intent.dart';
import '../../core/storage/secure_store.dart';
import '../chat/session_automation.dart' show automationForegroundProvider;
import '../lanes/lanes_controller.dart';
import '../settings/settings_controller.dart';
import 'handoff_service.dart';

final _notifyingHandoffs = <String>{};

Future<void> _notifyOnce(Ref ref, String key, NotificationIntent intent) async {
  if (!_notifyingHandoffs.add(key)) return;
  try {
    final store = ref.read(secureStoreProvider);
    if (await store.read(key) != null || !ref.mounted) return;
    final settings = await ref.read(settingsControllerProvider.future);
    if (!ref.mounted ||
        settings.disabledFor(intent.serverId).contains(intent.kind)) {
      return;
    }
    await store.write(key, '1');
    if (!ref.mounted) return;
    if (ref.read(automationForegroundProvider)) {
      ref
          .read(notificationBannerProvider.notifier)
          .show(InAppNotice.fromIntent(intent));
    } else {
      await ref.read(notificationGatewayProvider).show(intent);
    }
  } catch (_) {
    // Notification availability cannot roll back an accepted handoff.
  } finally {
    _notifyingHandoffs.remove(key);
  }
}

Future<void> notifyUsageLimit(
  Ref ref,
  String serverId,
  String id,
  BridgeEvent event,
) {
  final title =
      ref.read(lanesControllerProvider(serverId)).lanes[id]?.title ?? id;
  return _notifyOnce(
    ref,
    'handoff.limit.v1.$serverId.$id.${event.data['resetsAt'] ?? 'unknown'}',
    NotificationIntent(
      kind: NotificationKind.handoff,
      target: NotificationPayload(
        serverId: serverId,
        sessionId: id,
        backend: backendForSession(id),
      ),
      title: 'Session $title hết limit — chọn tài khoản để tiếp tục',
      body: 'Mở chat để chọn tài khoản/CLI khác hoặc chờ reset.',
    ),
  );
}

Future<void> notifyAccountHandoff(Ref ref, LaneLink link) => _notifyOnce(
  ref,
  'handoff.accepted.v1.${link.serverId}.${link.messageId}',
  NotificationIntent(
    kind: NotificationKind.handoff,
    target: NotificationPayload(
      serverId: link.serverId,
      sessionId: link.newId,
      backend: link.targetBackend,
    ),
    title:
        'Đã chuyển từ ${link.sourceAccount ?? link.sourceBackend.label} sang '
        '${link.targetAccount ?? link.targetBackend.label} và đang chạy tiếp',
    body: 'Mở phiên mới để xem XÁC NHẬN HIỂU hoặc dừng agent.',
  ),
);
