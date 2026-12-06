import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:remote_cli/features/lanes/session_polling.dart';

void main() {
  testWidgets(
    '15 second polling pauses in background, other tabs and offstage',
    (tester) async {
      var calls = 0;
      final router = GoRouter(
        initialLocation: '/chat',
        routes: [
          ShellRoute(
            builder: (_, _, child) => SessionPolling(
              interval: const Duration(seconds: 15),
              onPoll: () async {
                calls++;
                return true;
              },
              child: child,
            ),
            routes: [
              GoRoute(path: '/chat', builder: (_, _) => const SizedBox()),
              GoRoute(path: '/usage', builder: (_, _) => const SizedBox()),
            ],
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      await tester.pump(const Duration(seconds: 14));
      expect(calls, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 45));
      expect(calls, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 15));
      expect(calls, 2);
      router.go('/usage');
      await tester.pump();
      await tester.pump(const Duration(seconds: 45));
      expect(calls, 2);
      router.go('/chat');
      await tester.pump();
      await tester.pump(const Duration(seconds: 15));
      expect(calls, 3);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
      expect(calls, 3);
    },
  );

  testWidgets(
    'slow requests never overlap, errors back off, success resets delay',
    (tester) async {
      var calls = 0;
      var gate = Completer<bool>();
      Future<bool> poll() {
        calls++;
        return gate.future;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: SessionPolling(
            interval: const Duration(seconds: 15),
            onPoll: poll,
            child: const SizedBox(),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 15));
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 60));
      expect(calls, 1);
      gate.complete(false);
      await tester.pump();
      gate = Completer<bool>();
      await tester.pump(const Duration(seconds: 29));
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 2);
      gate.completeError(StateError('fixture'));
      await tester.pump();
      gate = Completer<bool>();
      await tester.pump(const Duration(seconds: 59));
      expect(calls, 2);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 3);
      gate.complete(true);
      await tester.pump();
      gate = Completer<bool>();
      await tester.pump(const Duration(seconds: 15));
      expect(calls, 4);
      gate.complete(true);
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'live polling runs at 4 seconds and stops on idle/hidden/dispose',
    (tester) async {
      var calls = 0;
      Future<void> show({bool enabled = true, bool visible = true}) =>
          tester.pumpWidget(
            MaterialApp(
              home: TickerMode(
                enabled: visible,
                child: SessionPolling(
                  interval: const Duration(seconds: 4),
                  enabled: enabled,
                  onPoll: () async {
                    calls++;
                    return true;
                  },
                  child: const SizedBox(),
                ),
              ),
            ),
          );
      await show();
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 1);
      await show(visible: false);
      await tester.pump(const Duration(seconds: 20));
      expect(calls, 1);
      await show();
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 2);
      await show(enabled: false);
      await tester.pump(const Duration(seconds: 20));
      expect(calls, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
