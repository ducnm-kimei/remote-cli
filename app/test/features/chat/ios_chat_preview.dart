// Simulator fixture: flutter run -t test/features/chat/ios_chat_preview.dart.
// GET http://127.0.0.1:18909/{chat,permission,models,login,progress} to select a shot.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart' as reducer;
import 'package:remote_cli/features/chat/model_picker.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/onboarding/model_provider_screen.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';
import 'package:remote_cli/ui/widgets/widgets.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_onboarding.dart';
import '../../support/fake_secure_store.dart';

const _decision = HandoffDecision(contextTokens: 48000, contextLimit: 200000);
const _models = [
  chatModel,
  ChatModel(providerId: 'opencode', modelId: 'deepseek-v4.1-flash'),
  ChatModel(providerId: 'opencode', modelId: 'big-pickle'),
];

class _PreviewClient extends FakeChatClient {
  @override
  Future<ProviderCatalog> providerCatalog() async => ProviderCatalog.fromJson({
    'connected': ['xingchi', 'opencode'],
    'all': [
      {
        'id': 'xingchi',
        'name': 'Xingchi · provider riêng',
        'models': {
          'gpt-6.1-sol': {'name': 'gpt-6.1-sol'},
        },
      },
      {
        'id': 'opencode',
        'name': 'OpenCode Zen',
        'models': {
          for (final model in _models.skip(1))
            model.modelId: {
              'cost': {'input': 0, 'output': 0},
            },
        },
      },
    ],
  });
}

class _PreviewChat extends ChatController {
  _PreviewChat() : super(chatKey);
  @override
  ChatState build() => _state(false);

  void showPermission(bool permission) => state = _state(permission);

  void showProgress() {
    final todos = [
      {'content': 'Khảo sát yêu cầu', 'status': 'completed'},
      {'content': 'Viết model', 'status': 'in_progress'},
      {'content': 'Viết test', 'status': 'pending'},
      {'content': 'Kết nối giao diện', 'status': 'pending'},
      {'content': 'Kiểm tra thông báo', 'status': 'pending'},
      {'content': 'Chạy smoke', 'status': 'pending'},
      {'content': 'Tổng kết', 'status': 'pending'},
      {'content': 'Thêm dependency', 'status': 'cancelled'},
    ];
    state = reducer.apply(
      ChatState(
        sessionId: chatKey.sessionId,
        connected: true,
        status: 'busy',
        options: _state(false).options,
        todos: todos,
        messages: [
          textMessage(
            'u',
            'Thêm tiến độ từng bước cho agent, kèm checklist và thông báo.',
            role: 'user',
          ),
          textMessage(
            'a',
            'Mình đã hoàn thành model và kết nối sự kiện todo. Tiếp theo sẽ viết test cho tiến độ và thông báo.',
            created: 2,
          ),
        ],
      ),
      chatEvent('todo.updated', {
        'todos': [
          todos[0],
          {...todos[1], 'status': 'completed'},
          {...todos[2], 'status': 'in_progress'},
          ...todos.skip(3),
        ],
      }),
    );
  }

  ChatState _state(bool permission) => ChatState(
    sessionId: chatKey.sessionId,
    connected: true,
    status: 'busy',
    options: const ChatOptions(
      models: _models,
      agents: [
        ChatAgent(name: 'build'),
        ChatAgent(name: 'plan'),
      ],
      defaultModel: chatModel,
      defaultAgent: 'build',
    ),
    messages: [
      textMessage(
        'user',
        permission ? 'Xem 5 dòng đầu của /etc/hosts giúp mình.' : 'Thêm rate limit 5 lần/phút cho POST /login, trả về 429 khi vượt.',
        role: 'user',
      ),
      textMessage(
        'agent',
        permission
            ? 'File này nằm ngoài thư mục project nên mình cần bạn cho phép.'
            : 'Mình sẽ thêm một middleware giới hạn theo IP. Trước khi viết cần chọn nơi lưu bộ đếm.',
      ).copyWith(
        parts: [
          ...textMessage(
            'agent',
            permission
                ? 'File này nằm ngoài thư mục project nên mình cần bạn cho phép.'
                : 'Mình sẽ thêm một middleware giới hạn theo IP. Trước khi viết cần chọn nơi lưu bộ đếm.',
          ).parts,
          if (!permission)
            for (final entry in [
              ('read', 'src/auth/login.ts'),
              ('grep', '"rateLimit" · 0 kết quả'),
            ])
              ChatPart({
                'id': entry.$1,
                'type': 'tool',
                'tool': entry.$1,
                'state': {'status': 'completed', 'title': entry.$2},
              }),
        ],
      ),
    ],
    requests: [
      if (permission)
        PermissionRequest(
          id: 'permission',
          sessionId: chatKey.sessionId,
          permission: 'external_directory',
          patterns: ['/etc/*'],
          always: ['/etc/*'],
          metadata: {'command': 'cat /etc/hosts | head -5'},
        )
      else
        QuestionRequest(
          id: 'question',
          sessionId: chatKey.sessionId,
          questions: const [
            QuestionInfo(
              question: 'Lưu bộ đếm rate limit ở đâu?',
              custom: true,
              options: [
                QuestionOption(
                  label: 'In-memory',
                  description: 'Đơn giản, mất khi restart, chỉ một instance',
                ),
                QuestionOption(
                  label: 'Redis',
                  description: 'Dùng chung nhiều instance, cần thêm Redis',
                ),
                QuestionOption(
                  label: 'SQLite',
                  description: 'Bền vững, không cần dịch vụ ngoài',
                ),
              ],
            ),
          ],
        ),
    ],
  );
}

class _PreviewHandoff extends HandoffController {
  _PreviewHandoff() : super('server');
  @override
  Map<String, LaneHandoffState> build() => {
    chatKey.sessionId: const LaneHandoffState(decision: _decision),
  };
  @override
  Future<HandoffDecision> inspect(
    String id, {
    ChatModel? selectedModel,
  }) async => _decision;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final display = ValueNotifier('chat');
  final navigator = GlobalKey<NavigatorState>();
  final oauth = FakeOnboardingClient()
    ..authorization = const OAuthAuthorization(
      url: 'https://github.com/login/device',
      method: 'auto',
      instructions: 'Enter code: 8F3K-QW7D',
    )
    ..callbackGate = Completer<void>();
  final manager = FakeConnectionManager()..clients['server'] = oauth;
  final store = FakeSecureStore();
  store.values[ServerRepository.profilesKey] = jsonEncode([
    ServerProfile(
      id: 'server',
      name: 'Mac mini',
      host: '127.0.0.1',
      username: 'demo',
      authType: ServerAuthType.privateKey,
      createdAt: DateTime.utc(2026),
    ).toJson(),
  ]);
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(store),
      connectionManagerProvider.overrideWith(() => manager),
      laneClientProvider('server').overrideWithValue(_PreviewClient()),
      lanesControllerProvider('server').overrideWith(
        () => FakeLanesController(
          'server',
          LaneState(lanes: {chatLane.id: chatLane}),
        ),
      ),
      chatControllerProvider(chatKey).overrideWith(_PreviewChat.new),
      handoffControllerProvider('server').overrideWith(_PreviewHandoff.new),
    ],
  );
  runApp(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: IosTheme.material(Brightness.light),
        navigatorKey: navigator,
        home: ValueListenableBuilder(
          valueListenable: display,
          builder: (context, mode, _) => ChatScreen(
            serverId: 'server',
            lane: chatLane.copyWith(
              directory: '/demo-project',
              title: mode == 'progress'
                  ? 'Agent tự báo tiến độ'
                  : mode == 'permission'
                  ? 'Kiểm tra cấu hình hosts'
                  : 'Thêm rate limit cho /login',
            ),
            onBack: () {},
          ),
        ),
      ),
    ),
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 18909);
  unawaited(() async {
    await for (final request in server) {
      final mode = request.uri.path.substring(1);
      navigator.currentState!.popUntil((route) => route.isFirst);
      display.value = mode;
      (container.read(chatControllerProvider(chatKey).notifier) as _PreviewChat)
          .showPermission(mode == 'permission');
      if (mode == 'progress') {
        (container.read(
          chatControllerProvider(chatKey).notifier,
        ) as _PreviewChat).showProgress();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          void expand(Element element) {
            final widget = element.widget;
            if (widget.key == const ValueKey('progress-checklist-toggle') &&
                widget is CupertinoButton) {
              widget.onPressed?.call();
            }
            element.visitChildren(expand);
          }

          WidgetsBinding.instance.rootElement?.visitChildren(expand);
        });
      } else if (mode == 'models') {
        unawaited(
          showChatModelPicker(
            context: navigator.currentContext!,
            serverId: 'server',
            models: _models,
            selected: chatModel,
          ),
        );
      } else if (mode == 'login') {
        unawaited(
          navigator.currentState!.push<void>(
            CupertinoPageRoute(
              builder: (_) => OAuthSetupScreen(
                serverId: 'server',
                providerId: 'github-copilot',
                providerName: 'GitHub Copilot',
                methods: [
                  ProviderAuthMethod(type: 'oauth', label: 'Device code login'),
                ],
                onDone: () async {},
              ),
            ),
          ),
        );
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final root = navigator.currentContext! as Element;
          void visit(Element element) {
            if (element.widget is RadioGroup<int>) {
              (element.widget as RadioGroup<int>).onChanged(0);
            }
            element.visitChildren(visit);
          }

          root.visitChildren(visit);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            void continueLogin(Element element) {
              if (element.widget is PrimaryButton) {
                (element.widget as PrimaryButton).onPressed?.call();
              }
              element.visitChildren(continueLogin);
            }

            root.visitChildren(continueLogin);
          });
        });
      }
      request.response.write(mode);
      await request.response.close();
    }
  }());
}
