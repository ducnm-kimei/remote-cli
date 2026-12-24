import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';

import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';

class _Harness {
  _Harness(this.backend);
  final AgentBackendId backend;
  final prompts = <Map<String, dynamic>>[];
  final sftp = FakeRemoteSftp();
  late HttpServer server;
  late RcBridgeClient bridge;
  late BridgeSessionClient selected;
  late MultiAgentClient client;
  late ProviderContainer container;
  late Directory files;
  late File file;
  int promptStatus = 202;
  String attachmentError = 'Định dạng ảnh không khớp nội dung.';

  String get id => '${backend.name}:session';
  ChatKey get key => (serverId: 'server', sessionId: id);
  Lane get lane => Lane(
    id: id,
    backend: backend,
    title: backend.label,
    directory: '/project',
    projectId: 'p',
    updatedAt: DateTime.utc(2026, 12, 6),
  );
  Map<String, dynamic> get session => {
    'id': 'session',
    'backend': backend.name,
    'title': backend.label,
    'directory': '/project',
    'createdAt': '2026-12-06T00:00:00Z',
    'updatedAt': '2026-12-06T00:00:00Z',
    'status': 'idle',
  };
  ChatImageAttachment get image => ChatImageAttachment(
    localPath: file.path,
    filename: 'screen.png',
    mimeType: 'image/png',
    sizeBytes: 8,
  );

  Future<void> start({Map<String, dynamic>? capabilities}) async {
    files = await Directory('test/fixtures').createTemp('bridge-images-');
    file = File('${files.path}/screen.png');
    await file.writeAsBytes([137, 80, 78, 71, 13, 10, 26, 10]);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      Object result = [];
      if (request.uri.path.endsWith('/prompt')) {
        final body = jsonDecode(raw) as Map<String, dynamic>;
        prompts.add(body);
        request.response.statusCode = promptStatus;
        result = promptStatus == 202
            ? {'id': body['id'], 'accepted': true, 'duplicate': false}
            : {
                'error': {
                  'code': 'invalid_attachment',
                  'message': attachmentError,
                },
              };
      } else if (request.uri.path == '/sessions') {
        result = [session];
      } else if (request.uri.path == '/sessions/session') {
        result = session;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(result));
      await request.response.close();
    });
    bridge = RcBridgeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      password: 'test',
    );
    selected = BridgeSessionClient(
      bridge,
      backend,
      BridgeBackendInfo.fromJson({
        'id': backend.name,
        'installed': true,
        'capabilities': ?capabilities,
      }),
    );
    client = MultiAgentClient(
      opencode: null,
      backends: {backend: selected},
      bridge: bridge,
    );
    final ssh = FakeSshConnection()..sftp = sftp;
    final manager = FakeConnectionManager()
      ..clients['server'] = client
      ..sshConnections['server'] = ssh;
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('server').overrideWith(
          () => FakeLanesController('server', LaneState(lanes: {id: lane})),
        ),
        outboxTimerProvider.overrideWithValue((_, _) => _NoTimer()),
        outboxLogProvider.overrideWithValue((_) {}),
        progressPromptProvider.overrideWith((ref) async => ''),
      ],
    );
  }

  Future<void> close() async {
    container.dispose();
    await bridge.close();
    await server.close(force: true);
    await files.delete(recursive: true);
  }
}

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

class _CapabilityClient extends BridgeSessionClient {
  _CapabilityClient(super.bridge, super.backend, super.info, this.snapshot);
  final BridgeSession snapshot;

  @override
  Future<BridgeSession> refreshSession(String id) async => snapshot;
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async => MessagePage(messages: const [], limit: null);
  @override
  Future<List<PermissionRequest>> permissionRequests({
    required String directory,
  }) async => [];
  @override
  Future<List<QuestionRequest>> questionRequests({
    required String directory,
  }) async => [];
}

class _CapabilityBridgeWire extends RcBridgeClient {
  _CapabilityBridgeWire(this.snapshot)
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'test');
  final Map<String, dynamic> snapshot;
  @override
  Stream<BridgeEvent> get events => const Stream.empty();
  @override
  Future<BridgeSession> session(String id) async =>
      BridgeSession.fromJson(snapshot);
  @override
  Future<Map<String, dynamic>?> resumeStatus(String id) async => null;
  @override
  Future<BridgeInfo> info({bool checkAuth = false}) async =>
      BridgeInfo.fromJson({'version': 'fixture', 'pid': 1, 'backends': []});
  @override
  Future<List<BridgeAccount>> accounts({
    bool includeHidden = false,
    bool refresh = false,
  }) async => [];
}

const _capabilities = {'prompt': true, 'history': true, 'sessions': true};

void main() {
  // Widget binding installs a blanket HTTP 400 override. The protocol/outbox
  // cases in this isolate exercise a real authenticated loopback HTTP server.
  setUp(() => HttpOverrides.global = null);
  for (final backend in [AgentBackendId.claude, AgentBackendId.antigravity]) {
    for (final imageInput in [null, false, true]) {
      testWidgets(
        '${backend.name} attachment button follows imageInput=$imageInput',
        (tester) async {
          final harness = _Harness(backend);
          harness.bridge = _CapabilityBridgeWire(harness.session);
          harness.selected = _CapabilityClient(
            harness.bridge,
            backend,
            BridgeBackendInfo.fromJson({
              'id': backend.name,
              'installed': true,
              if (imageInput != null)
                'capabilities': {
                  ..._capabilities,
                  'imageInput': imageInput,
                  if (!imageInput)
                    'imageInputReason': 'CLI chưa báo nhận ảnh qua ACP.',
                },
            }),
            BridgeSession.fromJson(harness.session),
          );
          harness.client = MultiAgentClient(
            opencode: null,
            backends: {backend: harness.selected},
            bridge: harness.bridge,
          );
          harness.container = ProviderContainer(
            overrides: [
              secureStoreProvider.overrideWithValue(FakeSecureStore()),
              laneClientProvider('server').overrideWithValue(harness.client),
              lanesControllerProvider('server').overrideWith(
                () => FakeLanesController(
                  'server',
                  LaneState(lanes: {harness.id: harness.lane}),
                ),
              ),
              outboxTimerProvider.overrideWithValue((_, _) => _NoTimer()),
            ],
          );
          addTearDown(() async {
            harness.container.dispose();
            await harness.bridge.close();
          });
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: harness.container,
              child: MaterialApp(
                home: ChatScreen(serverId: 'server', lane: harness.lane),
              ),
            ),
          );
          await tester.pump();
          await tester.tap(find.byTooltip('Thêm nội dung'));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('chat-attach-image')),
            imageInput == true ? findsOneWidget : findsNothing,
          );
          expect(find.text('Dán văn bản'), findsOneWidget);
          expect(harness.selected.supportsImageInput, imageInput == true);
          expect(
            capabilitiesFor(harness.client, harness.id).imageInput,
            imageInput == true,
          );
          if (imageInput == null) {
            final old = BridgeSessionClient(
              harness.bridge,
              backend,
              BridgeBackendInfo.fromJson({
                'id': backend.name,
                'installed': true,
                'capabilities': _capabilities,
              }),
            );
            expect(old.supportsImageInput, isFalse);
          }
          if (imageInput == false) {
            expect(find.text('CLI chưa báo nhận ảnh qua ACP.'), findsOneWidget);
          }
          await tester.pumpWidget(const SizedBox());
        },
      );
    }

    test(
      '${backend.name} sends uploaded metadata and image-only prompts over HTTP',
      () async {
        final harness = _Harness(backend);
        await harness.start(
          capabilities: {..._capabilities, 'imageInput': true},
        );
        addTearDown(harness.close);
        final image = harness.image.copyWith(
          remotePath: '/project/.remotecli-attachments/session/screen.png',
        );
        await harness.client.promptWithAttachments(
          harness.id,
          directory: '/project',
          text: '',
          attachments: [image],
          messageId: 'stable-id',
        );
        expect(harness.prompts.single, {
          'id': 'stable-id',
          'text': '',
          'attachments': [
            {
              'path': image.remotePath,
              'mime': 'image/png',
              'name': 'screen.png',
            },
          ],
        });
        await expectLater(
          harness.selected.promptWithAttachments(
            harness.id,
            directory: '/project',
            text: 'Ảnh chưa tải',
            attachments: [harness.image],
          ),
          throwsA(isA<BridgePromptException>()),
        );
        expect(harness.prompts, hasLength(1));
        if (backend == AgentBackendId.claude) {
          harness.selected.normalizeSession(
            BridgeSession.fromJson({...harness.session, 'status': 'active'}),
          );
          harness.selected.confirmActiveSend = (_) async => true;
          await harness.selected.promptWithAttachments(
            harness.id,
            directory: '/project',
            text: 'Mô tả ảnh',
            attachments: [image],
            messageId: 'active-image',
          );
          expect(harness.prompts.last['confirmActive'], isTrue);
          expect(
            harness.prompts.last['attachments'],
            harness.prompts.first['attachments'],
          );
        }
      },
    );

    test(
      '${backend.name} HTTP 400 keeps text/images and retry uploads only once',
      () async {
        final harness = _Harness(backend);
        await harness.start(
          capabilities: {..._capabilities, 'imageInput': true},
        );
        addTearDown(harness.close);
        final subscription = harness.container.listen(
          chatControllerProvider(harness.key),
          (_, _) {},
        );
        addTearDown(subscription.close);
        final controller = harness.container.read(
          chatControllerProvider(harness.key).notifier,
        );
        harness.promptStatus = 400;
        expect(
          await controller.send('Giữ nội dung', attachments: [harness.image]),
          isFalse,
        );
        final failed = harness.container
            .read(outboxControllerProvider('server'))
            .items
            .single;
        expect(failed.status, OutboxStatus.failed);
        expect(failed.text, 'Giữ nội dung');
        expect(failed.attachments.single.localPath, harness.file.path);
        expect(failed.lastError, contains('HTTP 400'));
        expect(await harness.file.exists(), isTrue);
        final token = base64Url
            .encode(utf8.encode(harness.id))
            .replaceAll('=', '');
        expect(
          failed.attachments.single.remotePath,
          startsWith('/project/.remotecli-attachments/$token/'),
        );
        harness.promptStatus = 202;
        expect(await controller.retry(failed.messageId), isTrue);
        expect(harness.sftp.byteWrites, hasLength(1));
        expect(harness.prompts.map((prompt) => prompt['id']), [
          failed.messageId,
          failed.messageId,
        ]);
        expect(
          harness.prompts.first['attachments'],
          harness.prompts.last['attachments'],
        );
        expect(
          harness.container
              .read(outboxControllerProvider('server'))
              .items
              .single
              .status,
          OutboxStatus.accepted,
        );
      },
    );

    test(
      '${backend.name} editing an invalid attachment restores the composer draft',
      () async {
        final harness = _Harness(backend);
        await harness.start(
          capabilities: {..._capabilities, 'imageInput': true},
        );
        addTearDown(harness.close);
        final subscription = harness.container.listen(
          chatControllerProvider(harness.key),
          (_, _) {},
        );
        addTearDown(subscription.close);
        final controller = harness.container.read(
          chatControllerProvider(harness.key).notifier,
        );
        harness.promptStatus = 400;
        expect(
          await controller.send('Bản nháp', attachments: [harness.image]),
          isFalse,
        );
        final failed = harness.container
            .read(outboxControllerProvider('server'))
            .items
            .single;
        await controller.editFailed(failed.messageId);
        final preferences = harness.container.read(
          chatPreferencesProvider(harness.key),
        );
        expect(preferences.draft, 'Bản nháp');
        expect(
          preferences.attachments.single.remotePath,
          failed.attachments.single.remotePath,
        );
        expect(await harness.file.exists(), isTrue);
      },
    );
  }

  test(
    'Claude reports the 5 MB limit before HTTP and preserves its server error',
    () async {
      final harness = _Harness(AgentBackendId.claude);
      await harness.start(capabilities: {..._capabilities, 'imageInput': true});
      addTearDown(harness.close);
      final large = ChatImageAttachment(
        localPath: harness.file.path,
        remotePath: '/project/image.png',
        filename: 'image.png',
        mimeType: 'image/png',
        sizeBytes: maxClaudeImageBytes + 1,
      );
      await expectLater(
        harness.selected.promptWithAttachments(
          harness.id,
          directory: '/project',
          text: '',
          attachments: [large],
        ),
        throwsA(
          isA<BridgePromptException>().having(
            (error) => error.userMessage,
            'message',
            contains('5 MB'),
          ),
        ),
      );
      expect(harness.prompts, isEmpty);
      harness.promptStatus = 400;
      harness.attachmentError = 'Claude Code chỉ nhận ảnh tối đa 5 MB mỗi ảnh.';
      await expectLater(
        harness.selected.promptWithAttachments(
          harness.id,
          directory: '/project',
          text: '',
          attachments: [
            harness.image.copyWith(remotePath: '/project/image.png'),
          ],
        ),
        throwsA(
          isA<BridgePromptException>().having(
            (error) => error.userMessage,
            'message',
            contains('5 MB'),
          ),
        ),
      );
    },
  );
}
