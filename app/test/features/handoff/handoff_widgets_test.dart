import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/handoff/handoff_repository.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/handoff/handoff_settings_panel.dart';
import 'package:remote_cli/features/handoff/handoff_widgets.dart';

import '../../support/fake_secure_store.dart';

const link = LaneLink(
  serverId: 's',
  oldId: 'old',
  newId: 'new',
  oldTitle: 'Task',
  newTitle: 'Task (tiếp 1)',
  directory: '/p',
  messageId: 'm',
  summary: 'summary',
  reason: 'budget',
);

void main() {
  testWidgets(
    'context meter displays ratios/budget with normal, amber and red colors',
    (tester) async {
      Future<Text> show(HandoffDecision d, {int budget = 150000}) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ContextMeter(decision: d, budget: budget),
            ),
          ),
        );
        return tester.widget<Text>(find.byKey(const ValueKey('context-meter')));
      }

      final normal = await show(
        const HandoffDecision(
          contextTokens: 224000,
          contextLimit: 1000000,
          threshold: 600000,
        ),
      );
      expect(normal.data, '224K / 1M · 22%');
      final warning = await show(
        const HandoffDecision(contextTokens: 120000, threshold: 150000),
      );
      expect(warning.data, '120K / ngân sách 150K');
      expect(warning.style?.color, Colors.amber.shade800);
      final red = await show(
        const HandoffDecision(
          contextTokens: 150000,
          trigger: HandoffTrigger.budget,
        ),
      );
      expect(red.style?.color, Colors.red);
      final busyRed = await show(
        const HandoffDecision(
          contextTokens: 150000,
          trigger: HandoffTrigger.budget,
          busy: true,
        ),
      );
      expect(busyRed.style?.color, Colors.red);
      expect(normal.style?.color, isNot(Colors.red));
    },
  );
  testWidgets('old and new lane banners navigate in opposite directions', (
    tester,
  ) async {
    var opened = '';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              LaneLinkBanner(
                link: link,
                outgoing: true,
                onOpen: () => opened = 'new',
              ),
              LaneLinkBanner(
                link: link,
                outgoing: false,
                onOpen: () => opened = 'old',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.text('Lane này đã chuyển sang › Task (tiếp 1)'));
    expect(opened, 'new');
    await tester.tap(find.text('← Tiếp nối từ Task'));
    expect(opened, 'old');
  });
  testWidgets('handoff context starts collapsed and expands on tap', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: HandoffContextCard(text: 'full handoff text')),
      ),
    );
    expect(find.text('full handoff text'), findsNothing);
    await tester.tap(find.text('📋 Ngữ cảnh từ lane trước'));
    await tester.pumpAndSettle();
    expect(find.text('full handoff text'), findsOneWidget);
  });
  testWidgets(
    'successor banner separates pending source archive from successful handoff',
    (tester) async {
      var opened = false;
      final pending = link.copyWith(sourceArchive: SourceArchiveStatus.failed);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LaneLinkBanner(
              link: pending,
              outgoing: false,
              onOpen: () => opened = true,
            ),
          ),
        ),
      );
      expect(find.text('← Tiếp nối từ Task'), findsOneWidget);
      expect(find.text(pending.archiveMessage!), findsOneWidget);
      await tester.tap(find.text('← Tiếp nối từ Task'));
      expect(opened, true);
    },
  );
  testWidgets('transfer shows progress', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: HandoffProgress())),
    );
    expect(find.text('Đang tóm tắt context…'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });
  testWidgets(
    'settings default enabled, edits ratio/budget and provider limits',
    (tester) async {
      final store = FakeSecureStore();
      final container = ProviderContainer(
        overrides: [secureStoreProvider.overrideWithValue(store)],
      );
      addTearDown(container.dispose);
      await container.read(handoffRepositoryProvider.future);
      await container
          .read(handoffRepositoryProvider.notifier)
          .limit('relay', 100);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(child: HandoffSettingsPanel()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Tự tóm tắt lane'), findsOneWidget);
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('handoff-enabled')),
            )
            .value,
        true,
      );
      await tester.tap(find.text('Tỉ lệ context'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '70');
      await tester.tap(find.text('Lưu'));
      await tester.pumpAndSettle();
      expect(
        container.read(handoffRepositoryProvider).asData!.value.settings.ratio,
        .7,
      );
      await tester.ensureVisible(find.text('Ngân sách context tuyệt đối'));
      await tester.tap(find.text('Ngân sách context tuyệt đối'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '0');
      await tester.tap(find.text('Lưu'));
      await tester.pumpAndSettle();
      expect(
        container.read(handoffRepositoryProvider).asData!.value.settings.budget,
        0,
      );
      await tester.ensureVisible(find.text('relay'));
      await tester.tap(find.text('relay'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '120');
      await tester.tap(find.text('Lưu'));
      await tester.pumpAndSettle();
      expect(
        container.read(handoffRepositoryProvider).asData!.value.limits['relay'],
        120,
      );
      await tester.ensureVisible(find.byTooltip('Xoá giới hạn relay'));
      await tester.tap(find.byTooltip('Xoá giới hạn relay'));
      await tester.pumpAndSettle();
      expect(
        container.read(handoffRepositoryProvider).asData!.value.limits,
        isEmpty,
      );
      expect(store.values, contains('provider_limits.v1'));
    },
  );
  test('secure settings, limits and bidirectional links survive restart and separate servers', () async {
    final store = FakeSecureStore();
    var container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    await container.read(handoffRepositoryProvider.future);
    final repo = container.read(handoffRepositoryProvider.notifier);
    await Future.wait([
      repo.settings(const HandoffSettings(ratio: .7)),
      repo.limit('relay', 100),
      repo.link(link),
    ]);
    container.dispose();
    container = ProviderContainer(
      overrides: [secureStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);
    final data = await container.read(handoffRepositoryProvider.future);
    expect(data.settings.ratio, .7);
    expect(data.limits['relay'], 100);
    expect(data.outgoing('s', 'old')?.newId, 'new');
    expect(data.incoming('s', 'new')?.oldId, 'old');
    expect(data.outgoing('other', 'old'), null);
  });
}
