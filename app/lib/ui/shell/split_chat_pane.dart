import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/connection/connection_manager.dart';
import '../../features/chat/chat_screen.dart';
import '../../features/handoff/handoff_controller.dart';
import '../../features/lanes/lanes_controller.dart';
import '../../features/servers/connection_screen.dart';
import '../theme/ios_theme.dart';
import 'session_selection.dart';

class SplitChatPane extends ConsumerWidget {
  const SplitChatPane({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selected = ref.watch(selectedSessionProvider);
    if (selected == null) {
      return const _EmptyChat('Chọn một session ở cột trái để trò chuyện.');
    }
    ref.listen(handoffControllerProvider(selected.serverId), (before, next) {
      final link = next[selected.sessionId]?.link;
      if (link != null && before?[selected.sessionId]?.link == null) {
        ref.read(selectedSessionProvider.notifier).select((
          serverId: selected.serverId,
          sessionId: link.newId,
        ));
      }
    });
    final connection = ref.watch(connectionManagerProvider)[selected.serverId];
    if (connection?.status != ConnectionStatus.ready &&
        connection?.status != ConnectionStatus.reconnecting) {
      return ConnectionScreen(
        key: ValueKey('split-connection-${selected.serverId}'),
        serverId: selected.serverId,
      );
    }
    final state = ref.watch(visibleLanesProvider(selected.serverId));
    final lane = state.lanes[selected.sessionId];
    if (lane == null) {
      return _EmptyChat(
        state.isLoading
            ? 'Đang tải session…'
            : 'Session không còn tồn tại hoặc chưa tải được.',
      );
    }
    return ChatScreen(
      key: ValueKey('split-chat-${selected.serverId}/${selected.sessionId}'),
      serverId: selected.serverId,
      lane: lane,
      autoFocusInput: ref.watch(autoFocusSessionProvider) == selected,
      onBack: () => ref.read(selectedSessionProvider.notifier).select(null),
    );
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat(this.message);
  final String message;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: IosColors.resolve(IosColors.groupedBackground, context),
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Text(message, textAlign: TextAlign.center),
      ),
    ),
  );
}
