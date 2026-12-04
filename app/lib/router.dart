import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'features/servers/server_form_screen.dart';
import 'features/servers/server_list_screen.dart';
import 'features/servers/connection_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/servers/provider_profiles_screen.dart';
import 'features/onboarding/model_provider_screen.dart';

final routerProvider = Provider<GoRouter>((ref) {
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (context, state) => const ServerListScreen(),
        routes: [
          GoRoute(
            path: 'settings',
            builder: (context, state) => const SettingsScreen(),
          ),
          GoRoute(
            path: 'servers/new',
            builder: (context, state) => const ServerFormScreen(),
          ),
          GoRoute(
            path: 'providers',
            builder: (context, state) => ProviderProfilesScreen(
              serverId: state.uri.queryParameters['serverId'],
              action: state.uri.queryParameters['action'],
            ),
          ),
          GoRoute(
            path: 'servers/:id/models',
            builder: (context, state) => ModelProviderScreen(
              key: ValueKey('models-${state.pathParameters['id']}'),
              serverId: state.pathParameters['id']!,
            ),
          ),
          GoRoute(
            path: 'servers/:id/edit',
            builder: (context, state) => ServerFormScreen(
              key: ValueKey(state.pathParameters['id']),
              serverId: state.pathParameters['id']!,
            ),
          ),
          GoRoute(
            path: 'servers/:id',
            builder: (context, state) => ConnectionScreen(
              key: ValueKey(state.pathParameters['id']),
              serverId: state.pathParameters['id']!,
            ),
            routes: [
              GoRoute(
                path: 'lanes/:sessionId',
                builder: (context, state) => ConnectionScreen(
                  key: ValueKey(
                    '${state.pathParameters['id']}/${state.pathParameters['sessionId']}',
                  ),
                  serverId: state.pathParameters['id']!,
                  selectedSessionId: state.pathParameters['sessionId'],
                ),
              ),
            ],
          ),
        ],
      ),
    ],
    errorBuilder: (context, state) => Scaffold(
      appBar: AppBar(title: const Text('Không tìm thấy trang')),
      body: Center(
        child: TextButton(
          onPressed: () => context.go('/'),
          child: const Text('Về danh sách server'),
        ),
      ),
    ),
  );
  ref.onDispose(router.dispose);
  return router;
});
