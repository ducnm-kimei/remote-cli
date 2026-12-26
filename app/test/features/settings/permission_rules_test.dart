import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/features/chat/permission_automation_policy.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/settings/permission_rules_screen.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

class _FakeRulesBridgeClient extends RcBridgeClient {
  _FakeRulesBridgeClient()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: '');

  List<BridgeAutomationRule> rules = [];
  List<BridgeAutomationPreset> presets = [
    const BridgeAutomationPreset(
      id: 'readonly',
      name: 'Lệnh chỉ đọc',
      kind: 'allow',
      count: 13,
      enabledCount: 0,
      enabled: false,
    ),
    const BridgeAutomationPreset(
      id: 'dangerous',
      name: 'Lệnh nguy hiểm (Luôn hỏi)',
      kind: 'ask',
      count: 17,
      enabledCount: 0,
      enabled: false,
    ),
  ];
  final presetToggles = <(String, bool)>[];
  String? lastPreviewCommand;
  BridgeRulePreviewResult previewReply = const BridgeRulePreviewResult(
    decision: 'once',
    matchedRule: BridgeAutomationRule(
      id: 'preset:readonly:8',
      kind: 'allow',
      target: 'command',
      pattern: 'git status',
      scope: 'server',
      enabled: true,
      preset: 'readonly',
      createdAt: '2026-12-18T00:00:00Z',
    ),
  );

  @override
  Future<BridgeAutomationRulesSnapshot> automationRules() async =>
      BridgeAutomationRulesSnapshot(rules: rules, presets: presets);

  @override
  Future<BridgeAutomationRulesSnapshot> setAutomationPreset(
    String presetId, {
    required bool enabled,
  }) async {
    presetToggles.add((presetId, enabled));
    presets = [
      for (final p in presets)
        if (p.id == presetId)
          BridgeAutomationPreset(
            id: p.id,
            name: p.name,
            kind: p.kind,
            count: p.count,
            enabledCount: enabled ? p.count : 0,
            enabled: enabled,
          )
        else
          p,
    ];
    if (enabled && presetId == 'readonly') {
      rules = [
        const BridgeAutomationRule(
          id: 'preset:readonly:8',
          kind: 'allow',
          target: 'command',
          pattern: 'git status',
          scope: 'server',
          enabled: true,
          preset: 'readonly',
          createdAt: '2026-12-18T00:00:00Z',
        ),
      ];
    }
    return BridgeAutomationRulesSnapshot(rules: rules, presets: presets);
  }

  @override
  Future<BridgeRulePreviewResult> previewAutomationRules({
    required String tool,
    required Map<String, dynamic> input,
    String? session,
    String? directory,
    bool autoAccess = false,
    bool autoMerge = false,
  }) async {
    lastPreviewCommand = input['command'] as String?;
    return previewReply;
  }
}

void main() {
  group('permission_automation_policy helpers', () {
    test('suggests first two words and strips env/sudo wrappers', () {
      expect(
        suggestedAllowPatternForCommand('npm test -- --watch'),
        'npm test',
      );
      expect(suggestedAllowPatternForCommand('git status -s'), 'git status');
      expect(
        suggestedAllowPatternForCommand('CI=1 env sudo pytest -q'),
        'pytest',
      );
      expect(
        suggestedAllowPatternForCommand('flutter test test/a.dart'),
        'flutter test',
      );
    });

    test(
      'hides always-allow rule for merge commands and always-ask matches',
      () {
        expect(
          canOfferAlwaysAllowRule(
            command: 'npm test',
            automationReason:
                'yêu cầu truy cập — Auto access đang tắt cho session này',
          ),
          isTrue,
        );
        expect(
          canOfferAlwaysAllowRule(
            command: 'git merge feature',
            automationReason: 'lệnh merge — Auto merge đang tắt',
          ),
          isFalse,
        );
        expect(
          canOfferAlwaysAllowRule(
            command: 'git push -f origin main',
            automationReason: 'khớp luật Luôn hỏi: git push -f',
          ),
          isFalse,
        );
      },
    );
  });

  group('PermissionRulesScreen widget', () {
    testWidgets(
      'shows upgrade notice when bridge lacks automationRules capability',
      (tester) async {
        final client = _FakeRulesBridgeClient();
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: IosTheme.material(Brightness.light),
              home: PermissionRulesScreen(
                serverId: 'srv1',
                bridgeClientOverride: client,
                supportsAutomationRulesOverride: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('rules-bridge-upgrade-required')),
          findsOneWidget,
        );
        expect(find.text('Cần cập nhật bridge'), findsOneWidget);
        expect(find.byKey(const ValueKey('add-permission-rule')), findsNothing);
      },
    );

    testWidgets('renders presets, toggles preset, and runs preview tester', (
      tester,
    ) async {
      final client = _FakeRulesBridgeClient();
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: PermissionRulesScreen(
              serverId: 'srv1',
              bridgeClientOverride: client,
              supportsAutomationRulesOverride: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Lệnh chỉ đọc'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('preset-toggle-readonly')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('preset-toggle-readonly')));
      await tester.pumpAndSettle();
      expect(client.presetToggles, [('readonly', true)]);
      expect(find.text('git status'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('rule-preview-input')),
        'git status -s',
      );
      await tester.tap(find.byKey(const ValueKey('rule-preview-run')));
      await tester.pumpAndSettle();

      expect(client.lastPreviewCommand, 'git status -s');
      expect(find.text('Kết quả: Tự duyệt'), findsOneWidget);
    });
  });

  group('PermissionCard always-allow rule button', () {
    testWidgets(
      'offers always-allow button with suggested pattern and saves edited pattern',
      (tester) async {
        String? savedPattern;
        final req = ExplainedPermissionRequest(
          PermissionRequest(
            id: 'p1',
            sessionId: 's1',
            permission: 'Bash',
            patterns: const ['npm test -- --watch'],
            metadata: const {'command': 'npm test -- --watch'},
            always: const [],
          ),
          'yêu cầu truy cập — Auto access đang tắt cho session này',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: Scaffold(
              body: SingleChildScrollView(
                child: PermissionCard(
                  request: req,
                  onReply: (_) {},
                  onAlwaysAllowCommand: (pattern) async {
                    savedPattern = pattern;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final btn = find.byKey(const ValueKey('p1-always-allow-rule'));
        expect(btn, findsOneWidget);
        await tester.tap(btn);
        await tester.pumpAndSettle();

        expect(find.text('npm test'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('always-allow-pattern-save')),
        );
        await tester.pumpAndSettle();
        expect(savedPattern, 'npm test');
      },
    );

    testWidgets(
      'hides always-allow button for merge commands and when capability is absent',
      (tester) async {
        final mergeReq = ExplainedPermissionRequest(
          PermissionRequest(
            id: 'p2',
            sessionId: 's1',
            permission: 'Bash',
            patterns: const ['git merge feature'],
            metadata: const {'command': 'git merge feature'},
            always: const [],
          ),
          'lệnh merge — Auto merge đang tắt',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: Scaffold(
              body: SingleChildScrollView(
                child: PermissionCard(
                  request: mergeReq,
                  onReply: (_) {},
                  onAlwaysAllowCommand: (_) async {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('p2-always-allow-rule')),
          findsNothing,
        );

        final normalReq = PermissionRequest(
          id: 'p3',
          sessionId: 's1',
          permission: 'Bash',
          patterns: const ['npm test'],
          metadata: const {'command': 'npm test'},
          always: const [],
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: IosTheme.material(Brightness.light),
            home: Scaffold(
              body: SingleChildScrollView(
                child: PermissionCard(
                  request: normalReq,
                  onReply: (_) {},
                  onAlwaysAllowCommand: null,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('p3-always-allow-rule')),
          findsNothing,
        );
      },
    );
  });
}
