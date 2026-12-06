import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'bridge_connection_provider.dart';

final autoArchiveMinutesProvider = Provider.family<int?, String>(
  (ref, serverId) => ref
      .watch(bridgeBackendsProvider(serverId))
      .asData
      ?.value
      ?.connection
      .info
      .autoArchiveMinutes,
);

class AutoArchiveServerInfo extends ConsumerWidget {
  const AutoArchiveServerInfo({super.key, required this.serverId});

  final String serverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final minutes = ref.watch(autoArchiveMinutesProvider(serverId));
    if (minutes == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Text(
        minutes == 0
            ? 'Tự lưu trữ đang tắt'
            : 'Tự lưu trữ sau $minutes phút không hoạt động',
      ),
    );
  }
}
