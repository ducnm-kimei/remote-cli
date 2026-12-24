import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/agents/agent_backend_id.dart';
import '../../core/connection/connection_manager.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/rc_bridge_client.dart';
import '../../router.dart';
import 'lanes_controller.dart';
import 'bridge_connection_provider.dart';
import 'session_preferences.dart';

final recentClaudeAccountProvider =
    AsyncNotifierProvider<RecentClaudeAccountController, Map<String, String>>(
      RecentClaudeAccountController.new,
      retry: (count, error) => null,
    );

class RecentClaudeAccountController extends RecentProjectController {
  @override
  String get preferenceKey => 'ui.claude-accounts.v1';
}

final claudeAccountsProvider = Provider.family<List<BridgeAccount>, String>((
  ref,
  serverId,
) {
  final checked = ref.watch(claudeAccountInfoProvider(serverId));
  final current = checked.asData?.value;
  if (current != null) {
    return current.where((a) => !a.hidden && a.loggedIn == true).toList();
  }
  if (checked.hasError) return const [];
  final client = ref.watch(laneClientProvider(serverId));
  final cached =
      (client is MultiAgentClient
              ? client.backends[AgentBackendId.claude]
              : client is BridgeSessionClient &&
                    client.backend == AgentBackendId.claude
              ? client
              : null)
          ?.accounts ??
      const <BridgeAccount>[];
  return cached
      .where((account) => !account.hidden && account.loggedIn == true)
      .toList();
});

final claudeHasMoreProvider = Provider.family<bool, String>((ref, serverId) {
  ref.watch(visibleLanesProvider(serverId));
  final client = ref.watch(laneClientProvider(serverId));
  return (client is MultiAgentClient
              ? client.backends[AgentBackendId.claude]
              : client is BridgeSessionClient &&
                    client.backend == AgentBackendId.claude
              ? client
              : null)
          ?.hasMore ??
      false;
});

// A callback keeps the transport usable in tests and gives background sends a
// fail-closed default when there is no navigator available for consent.
final activeSessionConfirmationProvider =
    Provider<Future<bool> Function(String)>((ref) {
      return (_) async {
        final context = ref
            .read(routerProvider)
            .routerDelegate
            .navigatorKey
            .currentContext;
        if (context == null ||
            !context.mounted ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.paused) {
          return false;
        }
        return confirmTerminalSessionSend(context);
      };
    });

final workflowSessionConfirmationProvider =
    Provider<Future<bool> Function(String)>((ref) {
      return (_) async {
        final context = ref
            .read(routerProvider)
            .routerDelegate
            .navigatorKey
            .currentContext;
        if (context == null ||
            !context.mounted ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.paused) {
          return false;
        }
        return confirmExternalSessionSend(context, headless: true);
      };
    });

Future<bool> confirmTerminalSessionSend(BuildContext context) async {
  return confirmExternalSessionSend(context);
}

Future<bool> confirmExternalSessionSend(
  BuildContext context, {
  bool headless = false,
}) async {
  Timer? deadline;
  final result = await showCupertinoDialog<bool>(
    context: context,
    builder: (context) {
      deadline ??= Timer(const Duration(seconds: 20), () {
        if (context.mounted) Navigator.of(context).pop(false);
      });
      return CupertinoAlertDialog(
        title: Text(
          headless
              ? 'Phiên đang do workflow điều khiển — vẫn gửi?'
              : 'Session đang chạy ở terminal — vẫn gửi?',
        ),
        content: Text(
          headless
              ? 'Gửi có thể ghi chồng transcript. Hãy chờ workflow hoặc tiến trình cũ tự thoát trước khi gửi.'
              : 'Gửi đồng thời có thể làm gián đoạn công việc đang mở trên server.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Huỷ'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Vẫn gửi'),
          ),
        ],
      );
    },
  );
  deadline?.cancel();
  return result == true;
}

final claudeAccountApiProvider = FutureProvider.family<RcBridgeClient?, String>(
  (ref, serverId) async {
    final connection = ref.watch(
      connectionManagerProvider.select((states) => states[serverId]),
    );
    if (connection?.enabledBackends.contains(AgentBackendId.claude) != true ||
        connection?.status != ConnectionStatus.ready) {
      return null;
    }
    return (await ref.watch(bridgeTransportProvider(serverId).future))?.client;
  },
  retry: (count, error) => null,
);

final claudeAccountInfoProvider =
    FutureProvider.family<List<BridgeAccount>, String>((ref, serverId) async {
      final api = claudeAccountApiProvider(serverId);
      // The picker and Connect both retry by invalidating this provider. Repair
      // a failed dependency too, while keeping a successful shared tunnel alive.
      if (ref.read(api).hasError) {
        final transport = bridgeTransportProvider(serverId);
        if (ref.read(transport).hasError) {
          ref.invalidate(transport);
        }
        ref.invalidate(api);
      }
      RcBridgeClient? client;
      try {
        client = await ref.watch(api.future);
      } on BridgeOpenException catch (error) {
        throw BridgeAccountLoadException(error.stage.name, code: error.code);
      } catch (error) {
        final code = error is RcBridgeException ? error.code : null;
        throw BridgeAccountLoadException(
          code == 'bridge_auth_rejected' ? 'auth' : 'bridge',
          code: code,
        );
      }
      if (client == null) return const [];
      try {
        return await client.accounts(includeHidden: true, refresh: true);
      } catch (error) {
        final code = error is RcBridgeException ? error.code : null;
        throw BridgeAccountLoadException(
          code == 'bridge_auth_rejected' ? 'auth' : 'accounts',
          code: code,
        );
      }
    }, retry: (count, error) => null);
