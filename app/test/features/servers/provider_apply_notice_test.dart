import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/provider_activity.dart';
import 'package:remote_cli/features/servers/provider_apply.dart';
import 'package:remote_cli/features/servers/provider_apply_notice.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_provider_client.dart';

const change = ProviderChange(providerKey: 'fixture', shouldExist: true);

void main() {
  for (final unknown in [false, true]) {
    testWidgets(
      'Apply asks for explicit interruption consent (${unknown ? 'unknown' : 'busy'})',
      (tester) async {
        final client = FakeProviderClient()
          ..failDiscovery = unknown
          ..statuses[null] = {
            'attached': const OpencodeSessionStatus(type: 'busy'),
          };
        client.onDispose = () => client.providers['fixture'] = {'model'};
        final manager = FakeConnectionManager()..clients['s'] = client;
        final container = ProviderContainer(
          overrides: [connectionManagerProvider.overrideWith(() => manager)],
        );
        addTearDown(container.dispose);
        container
            .read(pendingProviderApplicationsProvider.notifier)
            .record(
              's',
              ProviderApplyResult(
                changes: const [change],
                activity: ProviderActivity(
                  sessionIds: {'attached'},
                  complete: !unknown,
                ),
                applied: false,
              ),
            );
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              home: Scaffold(body: ProviderApplyNotice(serverId: 's')),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('provider-apply-pending')));
        await tester.pumpAndSettle();
        expect(find.text('Áp dụng và ngắt session?'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.textContaining(
              unknown ? 'ít nhất 1' : 'sẽ ngắt 1 session',
            ),
          ),
          findsOneWidget,
        );
        expect(client.disposeCalls, 0);
        await tester.tap(find.text('Để sau'));
        await tester.pumpAndSettle();
        expect(client.disposeCalls, 0);
        expect(
          container.read(pendingProviderApplicationsProvider)['s'],
          isNotNull,
        );
        await tester.tap(find.byKey(const ValueKey('provider-apply-pending')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('provider-confirm-interruption')),
        );
        await tester.pumpAndSettle();
        expect(client.disposeCalls, 1);
        expect(
          container.read(pendingProviderApplicationsProvider)['s'],
          isNull,
        );
        expect(
          find.byKey(const ValueKey('provider-pending-application')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('Apply rechecks a pending change and proceeds once idle', (
    tester,
  ) async {
    final client = FakeProviderClient();
    client.onDispose = () => client.providers['fixture'] = {'model'};
    final manager = FakeConnectionManager()..clients['s'] = client;
    final container = ProviderContainer(
      overrides: [connectionManagerProvider.overrideWith(() => manager)],
    );
    addTearDown(container.dispose);
    container
        .read(pendingProviderApplicationsProvider.notifier)
        .record(
          's',
          ProviderApplyResult(
            changes: const [change],
            activity: ProviderActivity(
              sessionIds: {'previously-busy'},
              complete: true,
            ),
            applied: false,
          ),
        );
    var refreshed = false;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: ProviderApplyNotice(
              serverId: 's',
              onApplied: () async => refreshed = true,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('provider-apply-pending')));
    await tester.pumpAndSettle();
    expect(client.disposeCalls, 1);
    expect(refreshed, isTrue);
    expect(find.byType(AlertDialog), findsNothing);
    expect(container.read(pendingProviderApplicationsProvider), isEmpty);
    expect(tester.takeException(), isNull);
  });

  test(
    'pending changes use latest intent per provider and keep server isolation',
    () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(
        pendingProviderApplicationsProvider.notifier,
      );
      ProviderApplyResult pending(List<ProviderChange> changes) =>
          ProviderApplyResult(
            changes: changes,
            activity: ProviderActivity(sessionIds: {'busy'}, complete: true),
            applied: false,
          );
      notifier.record('s', pending(const [change]));
      notifier.record('other', pending(const [change]));
      notifier.record(
        's',
        pending(const [
          ProviderChange(providerKey: 'fixture', shouldExist: false),
        ]),
      );
      final state = container.read(pendingProviderApplicationsProvider);
      expect(state['s']!.changes.single.shouldExist, isFalse);
      expect(state['other']!.changes.single.shouldExist, isTrue);
    },
  );
}
