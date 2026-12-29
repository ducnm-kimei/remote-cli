import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'features/servers/server_form_screen.dart';
import 'features/servers/server_list_screen.dart';
import 'features/servers/connection_screen.dart';
import 'features/settings/permission_rules_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/servers/provider_profiles_screen.dart';
import 'features/onboarding/model_provider_screen.dart';
import 'features/preview/port_preview_screen.dart';
import 'features/preview/ports_screen.dart';
import 'features/lanes/global_lanes_screen.dart';
import 'features/lanes/lanes_screen.dart';
import 'core/connection/connection_manager.dart';
import 'features/system/system_screen.dart';
import 'features/usage/usage_screen.dart';
import 'features/terminal/terminal_screen.dart';
import 'ui/shell/app_shell.dart';
import 'ui/shell/session_selection.dart';

Page<void> _page(GoRouterState state, Widget child) =>
    CupertinoPage<void>(key: state.pageKey, child: child);

class _UnfocusOnNavigationObserver extends NavigatorObserver {
  _UnfocusOnNavigationObserver(this.shouldKeepFocus);

  final bool Function() shouldKeepFocus;

  void _unfocus() {
    if (!shouldKeepFocus()) FocusManager.instance.primaryFocus?.unfocus();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    _unfocus();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    _unfocus();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    _unfocus();
  }
}

final routerProvider = Provider<GoRouter>((ref) {
  final root = GlobalKey<NavigatorState>(debugLabel: 'root');
  _UnfocusOnNavigationObserver unfocusObserver() =>
      _UnfocusOnNavigationObserver(
        () => ref.read(autoFocusSessionProvider) != null,
      );
  final router = GoRouter(
    navigatorKey: root,
    observers: [unfocusObserver()],
    redirect: (context, state) {
      final uri = state.uri;
      // Also accept the public notification URL described in PLAN.md.
      final segments = [
        if (uri.host == 'server') 'server',
        ...uri.pathSegments,
      ];
      if (uri.scheme == 'remotecli' &&
          segments.length == 4 &&
          segments[0] == 'server' &&
          segments[2] == 'session') {
        return '/servers/${Uri.encodeComponent(segments[1])}/lanes/${Uri.encodeComponent(segments[3])}';
      }
      if (usesSplitLayout(context)) {
        final path = uri.pathSegments;
        if (path.length == 4 &&
            ((path[0] == 'servers' && path[2] == 'lanes') ||
                (path[0] == 'chat' && path[1] == 'session'))) {
          final selection = (
            serverId: path[0] == 'servers' ? path[1] : path[2],
            sessionId: path[3],
          );
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (ref.mounted) {
              ref.read(selectedSessionProvider.notifier).select(selection);
              if (uri.queryParameters['focus'] == '1') {
                ref.read(autoFocusSessionProvider.notifier).request(selection);
              }
            }
          });
          return '/chat';
        }
      }
      return null;
    },
    routes: [
      GoRoute(
        path: '/servers/:id/terminal',
        pageBuilder: (context, state) => _page(
          state,
          TerminalScreen(
            key: state.pageKey,
            serverId: state.pathParameters['id']!,
            directory: state.uri.queryParameters['directory'],
          ),
        ),
      ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => AppShell(navigationShell: shell),
        branches: [
          StatefulShellBranch(
            observers: [unfocusObserver()],
            routes: [
              GoRoute(
                path: '/',
                pageBuilder: (context, state) =>
                    _page(state, const ServerListScreen()),
                routes: [
                  GoRoute(
                    path: 'settings',
                    pageBuilder: (context, state) =>
                        _page(state, const SettingsScreen()),
                  ),
                  GoRoute(
                    path: 'servers/new',
                    pageBuilder: (context, state) =>
                        _page(state, const ServerFormScreen()),
                  ),
                  GoRoute(
                    path: 'providers',
                    pageBuilder: (context, state) => _page(
                      state,
                      ProviderProfilesScreen(
                        serverId: state.uri.queryParameters['serverId'],
                        action: state.uri.queryParameters['action'],
                      ),
                    ),
                  ),
                  GoRoute(
                    path: 'servers/:id/ports',
                    parentNavigatorKey: root,
                    pageBuilder: (context, state) => _page(
                      state,
                      PortsScreen(
                        key: ValueKey('ports-${state.pathParameters['id']}'),
                        serverId: state.pathParameters['id']!,
                        sessionId: state.uri.queryParameters['sessionId'],
                      ),
                    ),
                  ),
                  GoRoute(
                    path: 'servers/:id/permission-rules',
                    parentNavigatorKey: root,
                    pageBuilder: (context, state) => _page(
                      state,
                      PermissionRulesScreen(
                        key: ValueKey(
                          'permission-rules-${state.pathParameters['id']}',
                        ),
                        serverId: state.pathParameters['id']!,
                      ),
                    ),
                  ),
                  GoRoute(
                    path: 'servers/:id/ports/:port',
                    parentNavigatorKey: root,
                    pageBuilder: (context, state) {
                      final port =
                          int.tryParse(state.pathParameters['port'] ?? '') ?? 0;
                      return _page(
                        state,
                        PortPreviewScreen(
                          key: ValueKey(
                            'preview-${state.pathParameters['id']}-$port',
                          ),
                          serverId: state.pathParameters['id']!,
                          remotePort: port,
                          sessionId: state.uri.queryParameters['sessionId'],
                        ),
                      );
                    },
                  ),
                  GoRoute(
                    path: 'servers/:id/models',
                    pageBuilder: (context, state) => _page(
                      state,
                      ModelProviderScreen(
                        key: ValueKey('models-${state.pathParameters['id']}'),
                        serverId: state.pathParameters['id']!,
                      ),
                    ),
                  ),
                  GoRoute(
                    path: 'servers/:id/edit',
                    pageBuilder: (context, state) => _page(
                      state,
                      ServerFormScreen(
                        key: ValueKey(state.pathParameters['id']),
                        serverId: state.pathParameters['id']!,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            observers: [unfocusObserver()],
            routes: [
              GoRoute(
                path: '/chat',
                pageBuilder: (context, state) => _page(
                  state,
                  GlobalLanesScreen(
                    initialServerId: state.uri.queryParameters['serverId'],
                  ),
                ),
                routes: [
                  GoRoute(
                    path: 'session/:serverId/:sessionId',
                    parentNavigatorKey: root,
                    pageBuilder: (context, state) => _page(
                      state,
                      _SessionRoute(
                        key: ValueKey(
                          '${state.pathParameters['serverId']}/${state.pathParameters['sessionId']}',
                        ),
                        serverId: state.pathParameters['serverId']!,
                        selectedSessionId: state.pathParameters['sessionId'],
                        autoFocusInput:
                            state.uri.queryParameters['focus'] == '1',
                      ),
                    ),
                  ),
                ],
              ),
              GoRoute(
                path: '/servers/:id',
                pageBuilder: (context, state) => _page(
                  state,
                  state.uri.pathSegments.length > 2
                      ? GlobalLanesScreen(
                          initialServerId: state.pathParameters['id'],
                        )
                      : ConnectionScreen(
                          key: ValueKey(state.pathParameters['id']),
                          serverId: state.pathParameters['id']!,
                          autoLeaveOnReady:
                              state.uri.queryParameters['details'] != '1',
                        ),
                ),
                routes: [
                  GoRoute(
                    path: 'lanes/:sessionId',
                    parentNavigatorKey: root,
                    pageBuilder: (context, state) => _page(
                      state,
                      _SessionRoute(
                        key: ValueKey(
                          '${state.pathParameters['id']}/${state.pathParameters['sessionId']}',
                        ),
                        serverId: state.pathParameters['id']!,
                        selectedSessionId: state.pathParameters['sessionId'],
                        autoFocusInput:
                            state.uri.queryParameters['focus'] == '1',
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            observers: [unfocusObserver()],
            routes: [
              GoRoute(
                path: '/usage',
                pageBuilder: (context, state) =>
                    _page(state, const UsageScreen()),
              ),
            ],
          ),
          StatefulShellBranch(
            observers: [unfocusObserver()],
            routes: [
              GoRoute(
                path: '/system',
                pageBuilder: (context, state) =>
                    _page(state, const SystemScreen()),
              ),
            ],
          ),
        ],
      ),
    ],
    errorBuilder: (context, state) => CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(
        middle: Text('Không tìm thấy trang'),
      ),
      child: Center(
        child: CupertinoButton(
          onPressed: () => context.go('/'),
          child: const Text('Về danh sách server'),
        ),
      ),
    ),
  );
  ref.onDispose(router.dispose);
  return router;
});

// Re-evaluate the layout when rotating a phone session into a wide viewport.
class _SessionRoute extends ConsumerWidget {
  const _SessionRoute({
    super.key,
    required this.serverId,
    this.selectedSessionId,
    this.autoFocusInput = false,
  });
  final String serverId;
  final String? selectedSessionId;
  final bool autoFocusInput;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (usesSplitLayout(context) && selectedSessionId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted) return;
        ref.read(selectedSessionProvider.notifier).select((
          serverId: serverId,
          sessionId: selectedSessionId!,
        ));
        GoRouter.of(context).go('/chat');
      });
      return const SizedBox.shrink();
    }
    final status = ref.watch(
      connectionManagerProvider.select(
        (connections) => connections[serverId]?.status,
      ),
    );
    if (status == ConnectionStatus.ready ||
        status == ConnectionStatus.reconnecting) {
      return LanesScreen(
        serverId: serverId,
        selectedSessionId: selectedSessionId,
        autoFocusInput: autoFocusInput,
      );
    }
    return ConnectionScreen(
      serverId: serverId,
      selectedSessionId: selectedSessionId,
      autoFocusInput: autoFocusInput,
    );
  }
}
