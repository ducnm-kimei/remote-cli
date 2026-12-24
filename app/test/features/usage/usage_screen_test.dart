import 'package:flutter/cupertino.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/usage/usage_repository.dart';
import 'package:remote_cli/features/usage/usage_screen.dart';
import 'package:remote_cli/features/usage/usage_summary.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import '../../support/widget_helpers.dart';
import '../../support/widget_text_style_expectations.dart';
import 'usage_fixtures.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets(
      'Usage ranges, chart semantics and saved price at $brightness',
      (tester) async {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        final store = FakeSecureStore();
        final repository = PreviewUsageRepository();
        final container = ProviderContainer(
          overrides: [
            secureStoreProvider.overrideWithValue(store),
            connectionManagerProvider.overrideWith(FakeConnectionManager.new),
            usageRepositoryProvider.overrideWith(() => repository),
          ],
        );
        addTearDown(container.dispose);
        for (final (id, name) in [('mac', 'Mac mini'), ('vps', 'vps-prod')]) {
          await container
              .read(serverRepositoryProvider.notifier)
              .save(
                testServer(id: id, name: name),
                secret: testPasswordSecret,
              );
        }
        await pumpTestApp(tester, container, location: '/usage');
        expectHealthyTextStyles(tester, find.byType(UsageScreen));
        expect(find.text('THEO MÁY'), findsOneWidget);
        expect(find.text('THEO MODEL'), findsOneWidget);
        expect(find.text('Mac mini'), findsOneWidget);
        expect(
          tester.widget<UsageBarChart>(find.byType(UsageBarChart)).days.length,
          7,
        );
        final chart = tester.widget<Semantics>(
          find.byKey(const ValueKey('usage-chart')),
        );
        expect(chart.properties.label, contains('Cao nhất'));
        expect(
          CupertinoTheme.brightnessOf(tester.element(find.byType(UsageScreen))),
          brightness,
        );
        expect(
          IosColors.resolve(
            IosColors.cell,
            tester.element(find.byType(UsageScreen)),
          ),
          predicate<Color>(
            (value) =>
                value.toARGB32() ==
                (brightness == Brightness.dark ? 0xFF1C1C1E : 0xFFFFFFFF),
          ),
        );

        for (final (label, count) in [
          ('Hôm nay', 1),
          ('30 ngày', 30),
          ('7 ngày', 7),
        ]) {
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<UsageBarChart>(find.byType(UsageBarChart))
                .days
                .length,
            count,
          );
        }
        final edit = find.byKey(
          ValueKey('usage-price-${usagePriceKey(previewUsageModel)}'),
        );
        await tester.ensureVisible(edit);
        await tester.pumpAndSettle();
        await tester.tap(edit);
        await tester.pumpAndSettle();
        expectHealthyTextStyles(
          tester,
          find.byKey(const ValueKey('usage-price-sheet')),
        );
        await tester.tap(find.text('Lưu'));
        await tester.pumpAndSettle();
        expect(
          find.text('Nhập đủ bốn mức giá là số không âm.'),
          findsOneWidget,
        );
        for (var i = 0; i < 4; i++) {
          await tester.enterText(
            find.byKey(ValueKey('usage-price-field-$i')),
            ['2,5', '10', '0,25', '1'][i],
          );
        }
        await tester.tap(find.text('Lưu'));
        await tester.pumpAndSettle();
        expect(find.text('Sửa giá'), findsOneWidget);
        expect(
          container
              .read(usagePricesProvider)
              .requireValue[usagePriceKey(previewUsageModel)]!
              .input,
          2.5,
        );
        expect(store.values[UsagePrices.storageKey], isNotNull);
        await tester.scrollUntilVisible(
          find.text('Hôm nay'),
          -300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.drag(
          find.byType(CustomScrollView).first,
          const Offset(0, 400),
        );
        await tester.pumpAndSettle();
        expect(repository.refreshes, greaterThanOrEqualTo(2));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
