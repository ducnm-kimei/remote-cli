import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/chat/message_view.dart';
import 'package:remote_cli/features/chat/model_picker.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';

class _CatalogClient extends FakeChatClient {
  @override
  Future<ProviderCatalog> providerCatalog() async => ProviderCatalog.fromJson({
    'connected': ['xingchi', 'opencode'],
    'all': [
      {
        'id': 'xingchi',
        'name': 'Xingchi',
        'models': {
          'gpt-6.1-sol': {'name': 'gpt-6.1-sol'},
        },
      },
      {
        'id': 'opencode',
        'name': 'OpenCode Zen',
        'models': {
          'big-pickle': {
            'cost': {'input': 0, 'output': 0},
          },
          'unknown': {},
        },
      },
    ],
  });
}

Future<void> _pump(WidgetTester tester, Widget child, Brightness brightness) =>
    tester.pumpWidget(
      MaterialApp(
        theme: IosTheme.material(brightness),
        home: Scaffold(body: SingleChildScrollView(child: child)),
      ),
    );

void main() {
  testWidgets('friendly permission names and unknown IDs are displayed', (
    tester,
  ) async {
    const names = {
      'bash': 'Chạy lệnh',
      'edit': 'Sửa file',
      'write': 'Tạo/ghi file',
      'read': 'Đọc file',
      'external_directory': 'Truy cập thư mục ngoài project',
      'webfetch': 'Tải trang web',
      'websearch': 'Tìm trên web',
      'task': 'Chạy agent con',
      'doom_loop': 'Agent lặp lại cùng thao tác',
      'future_permission': 'future_permission',
    };
    for (final entry in names.entries) {
      await _pump(
        tester,
        PermissionCard(
          request: PermissionRequest(
            id: 'p',
            sessionId: 's',
            permission: entry.key,
          ),
          onReply: (_) {},
        ),
        Brightness.light,
      );
      expect(find.text(entry.value), findsOneWidget);
    }
  });

  testWidgets(
    'forty-line commands start at four lines and expand only on demand',
    (tester) async {
      final command = List.generate(40, (i) => 'echo line-$i').join('\n');
      await _pump(
        tester,
        PermissionCard(
          request: PermissionRequest(
            id: 'long',
            sessionId: 's',
            permission: 'Bash',
            patterns: [command],
            always: [command],
            metadata: {'command': command},
          ),
          onReply: (_) {},
        ),
        Brightness.light,
      );
      final preview = tester.widget<Text>(
        find.textContaining(r'$ echo line-0'),
      );
      expect(preview.maxLines, 4);
      expect(preview.data!.split('\n'), hasLength(4));
      expect(preview.data!.length, lessThanOrEqualTo(301));
      expect(find.textContaining('line-39'), findsNothing);
      final hint = tester.widget<Text>(
        find.textContaining('“Luôn cho phép” áp dụng cho'),
      );
      expect(hint.maxLines, 1);
      expect(hint.data!.contains('\n'), isFalse);
      expect(hint.data!.length, lessThan(200));
      await tester.tap(find.text('Xem đầy đủ'));
      await tester.pumpAndSettle();
      expect(find.text('\$ $command'), findsOneWidget);
      final toggle = find.text('Thu gọn');
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.textContaining('line-39'), findsNothing);
      expect(find.text('Xem đầy đủ'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets('permission layout, scope and direct replies in $brightness', (
      tester,
    ) async {
      PermissionReply? sent;
      for (final reply in PermissionReply.values) {
        await _pump(
          tester,
          PermissionCard(
            request: PermissionRequest(
              id: 'p',
              sessionId: 's',
              permission: 'external_directory',
              patterns: ['/etc/hosts'],
              always: ['/etc/*'],
              metadata: {'command': 'cat /etc/hosts'},
            ),
            onReply: (value) => sent = value,
          ),
          brightness,
        );
        expect(find.text('AGENT XIN QUYỀN'), findsOneWidget);
        expect(find.text('\$ cat /etc/hosts'), findsOneWidget);
        expect(find.text('Phạm vi: /etc/hosts'), findsOneWidget);
        expect(find.textContaining('áp dụng cho /etc/*'), findsOneWidget);
        final once = find.byKey(const ValueKey('p-once'));
        final always = find.byKey(const ValueKey('p-always'));
        expect(
          tester.getSize(once).width,
          greaterThan(tester.getSize(always).width),
        );
        expect(
          tester.getTopLeft(once).dy,
          lessThan(tester.getTopLeft(always).dy),
        );
        await tester.tap(find.byKey(ValueKey('p-${reply.name}')));
        expect(sent, reply);
        expect(find.byType(CupertinoAlertDialog), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'usage appears once on completed replies while idle in $brightness',
      (tester) async {
        for (final scenario in [
          (busy: true, completed: true, cost: .01, visible: false),
          (busy: false, completed: true, cost: 0.0, visible: true),
          (busy: false, completed: false, cost: .01, visible: false),
          (busy: false, completed: true, cost: .01, visible: true),
        ]) {
          await _pump(
            tester,
            MessageView(
              message: ChatMessage(
                info: MessageInfo(
                  id: 'a',
                  sessionId: 's',
                  role: 'assistant',
                  tokens: {'total': 12},
                  cost: scenario.cost,
                  completedAt: scenario.completed ? DateTime.utc(2026) : null,
                ),
                parts: [
                  ChatPart({'type': 'text', 'text': 'Kết quả'}),
                ],
              ),
              busy: scenario.busy,
            ),
            brightness,
          );
          expect(
            find.byKey(const ValueKey('usage-a')),
            scenario.visible ? findsOneWidget : findsNothing,
          );
        }
      },
    );

    testWidgets(
      'model sheet shows selection, known free prices and four setup actions in $brightness',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        ChatModel? chosen;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              laneClientProvider('server').overrideWithValue(_CatalogClient()),
            ],
            child: MaterialApp(
              theme: IosTheme.material(brightness),
              home: Scaffold(
                body: Builder(
                  builder: (context) => CupertinoButton(
                    onPressed: () async => chosen = await showChatModelPicker(
                      context: context,
                      serverId: 'server',
                      models: [chatModel],
                      selected: chatModel,
                    ),
                    child: const Text('Mở model'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Mở model'));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('xingchi'), findsOneWidget);
        expect(find.text('opencode'), findsOneWidget);
        expect(find.text('THÊM MODEL'), findsOneWidget);
        expect(find.text('Miễn phí'), findsOneWidget);
        expect(find.byIcon(Icons.check_rounded), findsOneWidget);
        for (final action in ['chatgpt', 'copilot', 'apiKey', 'custom']) {
          expect(find.byKey(ValueKey('setup-$action')), findsOneWidget);
        }
        await tester.tap(
          find.byKey(const ValueKey('model-opencode/big-pickle')),
        );
        await tester.pumpAndSettle();
        expect(chosen?.id, 'opencode/big-pickle');
        expect(find.byType(BottomSheet), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('tool calls use Vietnamese verbs and preserve details', (
    tester,
  ) async {
    for (final entry in {
      'read': 'Đọc',
      'edit': 'Sửa',
      'bash': 'Chạy',
      'grep': 'Tìm',
    }.entries) {
      await _pump(
        tester,
        ToolCard(
          part: ChatPart({
            'id': entry.key,
            'type': 'tool',
            'tool': entry.key,
            'state': {
              'status': 'completed',
              'input': {'path': 'src/auth.ts'},
              'output': 'ok',
            },
          }),
        ),
        Brightness.light,
      );
      expect(find.text('${entry.value}  src/auth.ts'), findsOneWidget);
      await tester.tap(find.text('${entry.value}  src/auth.ts'));
      await tester.pumpAndSettle();
      expect(find.text('Kết quả'), findsOneWidget);
    }
  });

  testWidgets('reasoning-only messages show a closed activity row', (
    tester,
  ) async {
    for (final busy in [true, false]) {
      await _pump(
        tester,
        MessageView(
          key: const ValueKey('reasoning-only'),
          message: ChatMessage.fromJson({
            'info': {
              'id': 'reasoning',
              'role': 'assistant',
              'cost': .01,
              'time': {'completed': 10},
            },
            'parts': [
              {'id': 'r1', 'type': 'reasoning', 'text': 'Private reasoning'},
              {'id': 'r2', 'type': 'reasoning', 'text': 'More reasoning'},
              {'id': 'finish', 'type': 'step-finish', 'reason': 'stop'},
            ],
          }),
          busy: busy,
        ),
        Brightness.light,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('reasoning-only'))).height,
        greaterThan(0),
      );
      expect(find.byType(ExpansionTile), findsNothing);
      expect(find.byType(ChatMarkdown), findsNothing);
      expect(find.text('Đã suy nghĩ'), findsOneWidget);
      expect(find.textContaining('Private reasoning'), findsNothing);
      expect(find.text('Đang suy nghĩ…'), findsNothing);
      expect(find.text('Suy nghĩ của agent'), findsNothing);
    }
  });
}
