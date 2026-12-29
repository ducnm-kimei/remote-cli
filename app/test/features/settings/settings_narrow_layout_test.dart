import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/ui/widgets/widgets.dart';

import '../../support/fake_bypass_bridge.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';

void main() {
  for (final (width, scale) in [(390.0, 1.0), (320.0, 1.0), (320.0, 2.0)]) {
    testWidgets('settings fit width $width at text scale $scale', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final server = testServer();
      final store = FakeSecureStore();
      store.values[ServerRepository.profilesKey] = jsonEncode([
        server.toJson(),
      ]);
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(store),
          bridgeTransportProvider(
            server.id,
          ).overrideWith((ref) async => BypassBridgeClient(false).connection),
        ],
      );
      addTearDown(container.dispose);
      await pumpTestApp(
        tester,
        container,
        location: '/settings',
        size: Size(width, 844),
      );

      // The list is lazy: scroll through it so every row gets laid out.
      final list = find.byType(Scrollable).last;
      final position = tester.state<ScrollableState>(list).position;
      final seen = <Key>{};
      while (true) {
        for (final element in find.byType(GroupedRow).evaluate()) {
          final row = element.widget as GroupedRow;
          if (row.detail == null) continue;
          seen.add(row.key!);
          // The value must leave the title a usable share of the row.
          final title = find.descendant(
            of: find.byWidget(row),
            matching: find.byWidget(row.title),
          );
          expect(
            tester.getSize(title).width,
            greaterThan(width * .25),
            reason: '${row.key}',
          );
        }
        expect(tester.takeException(), isNull);
        if (position.pixels >= position.maxScrollExtent) break;
        position.jumpTo(
          (position.pixels + 300).clamp(0, position.maxScrollExtent),
        );
        await tester.pumpAndSettle();
      }
      expect(seen, contains(const ValueKey('context-meter-mode')));
    });
  }
}
