import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/model_picker.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/widgets/picker_sheet.dart';

import '../../support/fake_chat.dart';
import '../../support/sheet_test_support.dart';

class _PickerResult {
  bool completed = false;
  ChatModel? value;
}

Future<_PickerResult> _openPicker(
  WidgetTester tester, {
  bool chat = false,
  int count = 60,
}) async {
  usePhoneViewport(tester);
  final result = _PickerResult();
  final models = sixtyModels.take(count).toList();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        laneClientProvider('server').overrideWithValue(FakeChatClient()),
      ],
      child: SheetTestApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: CupertinoButton(
                onPressed: () async {
                  result.value = chat
                      ? await showChatModelPicker(
                          context: context,
                          serverId: 'server',
                          models: models,
                          selected: models.first,
                        )
                      : await showPickerSheet<ChatModel>(
                          context: context,
                          title: 'Chọn model',
                          selectedId: models.first.id,
                          items: [
                            for (final model in models)
                              PickerSheetItem(
                                id: model.id,
                                title: model.name!,
                                subtitle: model.id,
                                group: model.providerId,
                                value: model,
                              ),
                          ],
                        );
                  result.completed = true;
                },
                child: const Text('Mở picker'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Mở picker'));
  await tester.pumpAndSettle();
  return result;
}

void main() {
  setUpAll(loadSheetTestFonts);

  for (final chat in [false, true]) {
    final kind = chat ? 'chat' : 'shared';
    final prefix = chat ? 'model-' : 'picker-option-';

    testWidgets(
      '$kind: 60 models are lazy, bounded and selectable at the end',
      (tester) async {
        final result = await _openPicker(tester, chat: chat);
        final header = tester.getRect(find.text('Chọn model'));
        expect(
          tester.getSize(find.byType(AppSheet)).height,
          lessThanOrEqualTo(844 * .7),
        );
        expect(find.byKey(const ValueKey('picker-search')), findsOneWidget);
        expect(find.text('opencode'), findsOneWidget);
        expect(
          find.byKey(ValueKey('picker-selected-${sixtyModels.first.id}')),
          findsOneWidget,
        );
        final last = find.byKey(ValueKey('$prefix${sixtyModels.last.id}'));
        expect(last, findsNothing);
        expect(tester.takeException(), isNull);
        if (!chat) {
          await expectLater(
            find.byKey(const ValueKey('sheet-test-capture')),
            matchesGoldenFile('goldens/picker_60_models.png'),
          );
        }
        await tester.scrollUntilVisible(
          last,
          400,
          scrollable: find.descendant(
            of: find.byKey(const ValueKey('picker-list')),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.getRect(find.text('Chọn model')), header);
        expect(
          find.byKey(const ValueKey('sheet-cancel')).hitTestable(),
          findsOneWidget,
        );
        await tester.tap(last);
        await tester.pumpAndSettle();
        expect(result.completed, isTrue);
        expect(result.value?.id, sixtyModels.last.id);
        expect(find.text('Chọn model'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    for (final gesture in ['cancel', 'barrier', 'drag']) {
      testWidgets('$kind: $gesture dismisses with null', (tester) async {
        final result = await _openPicker(tester, chat: chat);
        switch (gesture) {
          case 'cancel':
            await tester.tap(find.byKey(const ValueKey('sheet-cancel')));
          case 'barrier':
            await tester.tapAt(const Offset(12, 120));
          case 'drag':
            await tester.drag(
              find.byKey(const ValueKey('sheet-drag-handle')),
              const Offset(0, 650),
            );
        }
        await tester.pumpAndSettle();
        expect(result.completed, isTrue);
        expect(result.value, isNull);
        expect(find.byType(AppSheet), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('$kind: search matches name and id regardless of case', (
      tester,
    ) async {
      final result = await _openPicker(tester, chat: chat);
      final search = find.byKey(const ValueKey('picker-search'));
      await tester.enterText(search, 'mOdEl 42');
      await tester.pumpAndSettle();
      expect(find.text('Model 42'), findsOneWidget);
      expect(find.text('private-provider'), findsOneWidget);
      expect(find.text('Model 41'), findsNothing);
      expect(find.text('opencode'), findsNothing);
      if (!chat) {
        await expectLater(
          find.byKey(const ValueKey('sheet-test-capture')),
          matchesGoldenFile('goldens/picker_search.png'),
        );
      }
      await tester.enterText(search, 'no matches');
      await tester.pumpAndSettle();
      expect(find.text('Không tìm thấy lựa chọn.'), findsOneWidget);
      await tester.enterText(search, 'PRIVATE-PROVIDER/MODEL-59');
      setSheetKeyboard(tester, 336);
      await tester.pumpAndSettle();
      final last = find.byKey(ValueKey('$prefix${sixtyModels.last.id}'));
      expect(tester.getRect(last).bottom, lessThanOrEqualTo(844 - 336));
      expect(
        find.byKey(const ValueKey('sheet-cancel')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(result.value?.id, sixtyModels.last.id);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('12 options fit without a search field', (tester) async {
    await _openPicker(tester, count: 12);
    expect(find.byKey(const ValueKey('picker-search')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('groupModelsByBase separates model and effort level cleanly', () {
    const models = [
      ChatModel(
        providerId: 'antigravity',
        modelId: 'gemini-4-neon-high',
        name: 'Gemini 4 Neon (High)',
      ),
      ChatModel(
        providerId: 'antigravity',
        modelId: 'gemini-4-neon-xhigh',
        name: 'Gemini 4 Neon (XHigh)',
      ),
      ChatModel(
        providerId: 'antigravity',
        modelId: 'gemini-4-neon-low',
        name: 'Gemini 4 Neon (Low)',
      ),
      ChatModel(
        providerId: 'antigravity',
        modelId: 'gemini-4-neon-medium',
        name: 'Gemini 4 Neon (Medium)',
      ),
      ChatModel(
        providerId: 'antigravity',
        modelId: 'claude-opus-5-5-high',
        name: 'Claude Opus 5.5 (High)',
      ),
      ChatModel(
        providerId: 'antigravity',
        modelId: 'claude-opus-5-5-low',
        name: 'Claude Opus 5.5 (Low)',
      ),
      ChatModel(
        providerId: 'opencode',
        modelId: 'solo-model',
        name: 'Solo Model',
      ),
    ];

    final groups = groupModelsByBase(models);
    expect(groups.length, 2);
    expect(groups[0].baseName, 'Gemini 4 Neon');
    expect(groups[0].levels.map((e) => e.level).toList(), [
      'Low',
      'Medium',
      'High',
      'XHigh',
    ]);
    expect(groups[1].baseName, 'Claude Opus 5.5');
    expect(
      groups[1].pickVariant(preferredLevel: 'High').modelId,
      'claude-opus-5-5-high',
    );
    expect(
      groups[1].pickVariant(preferredLevel: 'XHigh').modelId,
      'claude-opus-5-5-high',
    );
    expect(findModelVariantGroup(models, models.last), isNull);
    expect(
      findModelVariantGroup(models, models.first)?.levelOf(models.first),
      'High',
    );
  });

  testWidgets('showModelLevelPicker returns the selected effort variant', (
    tester,
  ) async {
    const models = [
      ChatModel(
        providerId: 'antigravity',
        modelId: 'gemini-4-neon-low',
        name: 'Gemini 4 Neon (Low)',
      ),
      ChatModel(
        providerId: 'antigravity',
        modelId: 'gemini-4-neon-high',
        name: 'Gemini 4 Neon (High)',
      ),
    ];
    final group = groupModelsByBase(models).single;
    ChatModel? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => CupertinoButton(
            onPressed: () async {
              picked = await showModelLevelPicker(
                context: context,
                group: group,
                selected: models.first,
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Chọn mức độ'), findsOneWidget);
    expect(find.text('Low'), findsOneWidget);
    expect(find.text('High'), findsOneWidget);
    await tester.tap(find.text('High'));
    await tester.pumpAndSettle();
    expect(picked?.modelId, 'gemini-4-neon-high');
  });
}
