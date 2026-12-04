import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'features/servers/server_form_screen.dart';
import 'features/servers/server_list_screen.dart';
import 'features/servers/connection_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/servers/provider_profiles_screen.dart';
import 'features/onboarding/model_provider_screen.dart';
import 'features/lanes/global_lanes_screen.dart';
import 'ui/shell/app_shell.dart';

Page<void> _page(GoRouterState state, Widget child) =>
    CupertinoPage<void>(key: state.pageKey, child: child);

final routerProvider = Provider<GoRouter>((ref) {
  final root = GlobalKey<NavigatorState>(debugLabel: 'root');
  final router = GoRouter(
    navigatorKey: root,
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
      return null;
    },
    routes: [
      StatefulShellRoute.indexedStack(
        builder: (context, state, shell) => AppShell(navigationShell: shell),
        branches: [
          StatefulShellBranch(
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
                      ConnectionScreen(
                        key: ValueKey(
                          '${state.pathParameters['serverId']}/${state.pathParameters['sessionId']}',
                        ),
                        serverId: state.pathParameters['serverId']!,
                        selectedSessionId: state.pathParameters['sessionId'],
                      ),
                    ),
                  ),
                ],
              ),
              GoRoute(
                path: '/servers/:id',
                pageBuilder: (context, state) => _page(
                  state,
                  state.extra == true
                      ? GlobalLanesScreen(
                          initialServerId: state.pathParameters['id'],
                        )
                      : ConnectionScreen(
                          key: ValueKey(state.pathParameters['id']),
                          serverId: state.pathParameters['id']!,
                        ),
                ),
                routes: [
                  GoRoute(
                    path: 'lanes/:sessionId',
                    parentNavigatorKey: root,
                    pageBuilder: (context, state) => _page(
                      state,
                      ConnectionScreen(
                        key: ValueKey(
                          '${state.pathParameters['id']}/${state.pathParameters['sessionId']}',
                        ),
                        serverId: state.pathParameters['id']!,
                        selectedSessionId: state.pathParameters['sessionId'],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/usage',
                pageBuilder: (context, state) =>
                    _page(state, const UsagePlaceholder()),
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
