// Simulator fixture: flutter run -t test/features/usage/ios_usage_preview.dart.
// Add --dart-define=PREVIEW_IPAD=true for the landscape iPad shot.
// GET http://127.0.0.1:18911/{usage,ipad} to select a preview.
import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show MaterialApp;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/usage/usage_repository.dart';
import 'package:remote_cli/features/usage/usage_summary.dart';
import 'package:remote_cli/router.dart';
import 'package:remote_cli/ui/shell/session_selection.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';
import 'usage_fixtures.dart';

const _key = (serverId: 'mac', sessionId: 'question');
const _decision = HandoffDecision(contextTokens: 48000, contextLimit: 200000);

class _ChatPreview extends ChatController {
  _ChatPreview() : super(_key);
  @override
  ChatState build() => ChatState(
    sessionId: _key.sessionId,
    connected: true,
    status: 'busy',
    options: const ChatOptions(
      models: [chatModel],
      agents: [ChatAgent(name: 'build')],
      defaultModel: chatModel,
      defaultAgent: 'build',
    ),
    messages: [
      textMessage(
        'user',
        'Thêm rate limit 5 lần/phút cho POST /login, trả về 429 khi vượt.',
        role: 'user',
      ),
      textMessage(
        'agent',
        'Mình sẽ thêm một middleware giới hạn theo IP. Trước khi viết cần chọn nơi lưu bộ đếm.',
      ).copyWith(
        parts: [
          ...textMessage(
            'agent',
            'Mình sẽ thêm một middleware giới hạn theo IP. Trước khi viết cần chọn nơi lưu bộ đếm.',
          ).parts,
          for (final (tool, title) in [
            ('read', 'src/auth/login.ts'),
            ('grep', '"rateLimit" · 0 kết quả'),
          ])
            ChatPart({
              'id': tool,
              'type': 'tool',
              'tool': tool,
              'state': {'status': 'completed', 'title': title},
            }),
        ],
      ),
    ],
    requests: [
      QuestionRequest(
        id: 'question',
        sessionId: _key.sessionId,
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

class _HandoffPreview extends HandoffController {
  _HandoffPreview() : super('mac');
  @override
  Map<String, LaneHandoffState> build() => {
    'question': const LaneHandoffState(decision: _decision),
  };
  @override
  Future<HandoffDecision> inspect(
    String id, {
    ChatModel? selectedModel,
  }) async => _decision;
}

class _PreviewApp extends ConsumerWidget {
  const _PreviewApp();
  @override
  Widget build(BuildContext context, WidgetRef ref) => MaterialApp.router(
    debugShowCheckedModeBanner: false,
    theme: IosTheme.material(Brightness.light),
    routerConfig: ref.watch(routerProvider),
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  const ipad = bool.fromEnvironment('PREVIEW_IPAD');
  if (ipad) {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
    ]);
  }
  final now = DateTime.now();
  Lane lane(
    String id,
    String title, {
    int minutes = 0,
    bool question = false,
    bool permission = false,
    bool busy = false,
    String project = 'demo-project',
  }) => Lane(
    id: id,
    title: title,
    directory: '/$project',
    projectId: project,
    updatedAt: now.subtract(Duration(minutes: minutes)),
    pendingQuestion: question ? 1 : 0,
    pendingPermission: permission ? 1 : 0,
    status: busy ? LaneStatus.busy : LaneStatus.idle,
    activity: busy ? 'Đang chạy · sửa src/auth.ts' : null,
  );
  final rows = [
    lane('question', 'Thêm rate limit cho /login', question: true),
    lane('permission', 'Kiểm tra cấu hình hosts', minutes: 1, permission: true),
    lane('running', 'Refactor auth middleware', minutes: 3, busy: true),
    lane(
      'continued',
      'Màn hình chat (tiếp 2)',
      minutes: 32,
      project: 'remote-cli',
    ),
  ];
  final manager = FakeConnectionManager({
    'mac': const ServerConnection(status: ConnectionStatus.ready),
    'vps': const ServerConnection(status: ConnectionStatus.reconnecting),
  })..clients['mac'] = FakeChatClient();
  final container = ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(FakeSecureStore()),
      connectionManagerProvider.overrideWith(() => manager),
      usageRepositoryProvider.overrideWith(PreviewUsageRepository.new),
      usageSavingsProvider.overrideWithValue([
        UsageSaving(at: now, tokens: 1900000),
      ]),
      lanesControllerProvider('mac').overrideWith(
        () => FakeLanesController(
          'mac',
          LaneState(
            projects: [
              OpencodeProject(id: 'demo-project', worktree: '/demo-project'),
              OpencodeProject(id: 'remote-cli', worktree: '/remote-cli'),
            ],
            lanes: {for (final row in rows) row.id: row},
          ),
        ),
      ),
      lanesControllerProvider('vps').overrideWith(
        () => FakeLanesController(
          'vps',
          LaneState(
            lanes: {
              'deploy': lane(
                'deploy',
                'Deploy script cho staging',
                minutes: 90,
                project: 'api',
              ),
            },
          ),
        ),
      ),
      chatControllerProvider(_key).overrideWith(_ChatPreview.new),
      handoffControllerProvider('mac').overrideWith(_HandoffPreview.new),
    ],
  );
  for (final (id, name) in [('mac', 'Mac mini'), ('vps', 'vps-prod')]) {
    await container
        .read(serverRepositoryProvider.notifier)
        .save(
          testServer(id: id, name: name),
          secret: testPasswordSecret,
        );
  }
  container.read(routerProvider).go(ipad ? '/chat' : '/usage');
  if (ipad) container.read(selectedSessionProvider.notifier).select(_key);
  runApp(
    UncontrolledProviderScope(container: container, child: const _PreviewApp()),
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 18911);
  unawaited(() async {
    await for (final request in server) {
      final mode = request.uri.pathSegments.lastOrNull;
      container.read(routerProvider).go(mode == 'ipad' ? '/chat' : '/usage');
      if (mode == 'ipad') {
        container.read(selectedSessionProvider.notifier).select(_key);
      }
      request.response.write(mode);
      await request.response.close();
    }
  }());
}
