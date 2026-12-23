import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show MaterialApp;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/notification_policy.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_screen.dart';
import 'package:remote_cli/features/chat/request_cards.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/lanes/lane_reducer.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/lanes/session_actions.dart';

import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'codex_sessions_test.dart' show CodexWire;

const _key = (serverId: 'server', sessionId: 'codex:cdx:native');

class _ParityWire extends CodexWire {
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    if (path == '/automation/evaluate') {
      calls.add((method, path, body));
      expect(method, 'POST');
      expect(body!['session'], {'backend': 'codex', 'id': 'cdx:native'});
      expect(body.keys.toSet(), {'session', 'tool', 'input'});
      return {
        'handled': false,
        'reason': 'Codex fixture requires manual approval',
      };
    }
    return super.request(
      method,
      path,
      query: query,
      body: body,
      requestTimeout: requestTimeout,
      onResponse: onResponse,
    );
  }
}

void main() {
  late CodexWire wire;
  late BridgeSessionClient client;
  late ProviderContainer container;
  late FakeLanesController lanes;
  late SessionAutomationController automation;
  var sequence = 0;

  void expectNoAutomaticReply() {
    // Evaluation only explains bridge policy; every other POST (including any
    // permission reply endpoint) is forbidden until the explicit manual action.
    expect(
      wire.calls.where((call) => call.$1 == 'POST').map((call) => call.$2),
      everyElement('/automation/evaluate'),
    );
  }

  List<OpencodeEvent> events(String type, Map<String, dynamic> data) => client
      .normalizeEvent(
        BridgeEvent.fromJson({
          'id': 'event-${++sequence}',
          'type': type,
          'backend': 'codex',
          'sessionId': 'cdx:native',
          'at': DateTime.now().toUtc().toIso8601String(),
          'data': data,
        }),
      )
      .toList();

  PermissionRequest ask(String id, Map<String, dynamic> input) {
    final request = {
      'id': id,
      'backend': 'codex',
      'sessionId': 'cdx:native',
      'tool': 'bash',
      'input': {
        'supportedReplies': ['once', 'reject'],
        ...input,
      },
    };
    wire.pending.add(request);
    final event = events('permission.requested', request).single;
    lanes.emitEvent(event);
    return PermissionRequest.fromJson(event.properties);
  }

  setUp(() async {
    wire = _ParityWire();
    client = BridgeSessionClient(
      wire,
      AgentBackendId.codex,
      BridgeBackendInfo.fromJson({
        'id': 'codex',
        'installed': true,
        'capabilities': {
          'protocol': 'app-server-v2-0.161.0',
          for (final key in [
            'sessions',
            'history',
            'prompt',
            'interrupt',
            'permissions',
            'models',
            'imageInput',
            'rename',
            'delete',
            'archive',
            'complete',
          ])
            key: true,
        },
      }),
    );
    final session = client.normalizeSession(
      BridgeSession.fromJson(wire.sessionRow('cdx:native')),
    );
    lanes = FakeLanesController(
      'server',
      laneSnapshot(
        projects: [],
        sessions: [session],
        statuses: {},
        permissions: [],
        questions: [],
        previous: LaneState(),
      ),
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(
          MultiAgentClient(
            opencode: null,
            backends: {AgentBackendId.codex: client},
            bridge: wire,
          ),
        ),
        lanesControllerProvider('server').overrideWith(() => lanes),
      ],
    );
    container.read(sessionAutomationHubProvider).attachServer('server');
    automation = container.read(sessionAutomationProvider(_key).notifier);
    await automation.restored;
    await container.pump();
  });

  tearDown(() async {
    container.dispose();
    await wire.close();
  });

  test('Codex automation is off by default; manual approval and rejection use scoped IDs', () async {
    expect(
      container.read(sessionAutomationProvider(_key)).policy.autoAccess,
      isFalse,
    );
    expect(
      container.read(sessionAutomationProvider(_key)).policy.autoMerge,
      isFalse,
    );
    for (final reply in [PermissionReply.once, PermissionReply.reject]) {
      final request = ask(reply.name, {'command': 'git status'});
      await automation.settled(request.id);
      expectNoAutomaticReply();
      expect(
        container
            .read(sessionAutomationProvider(_key))
            .visibleRequests
            .single
            .id,
        request.id,
      );
      expect(
        (await client.permissionRequests(directory: '/fixture')).single.id,
        request.id,
      );
      await client.replyPermission(request.id, reply, directory: '/fixture');
      expect(wire.calls.last.$1, 'POST');
      expect(wire.calls.last.$2, '/permissions/${reply.name}/reply');
      expect(wire.calls.last.$3, {'decision': reply.name});
      for (final event in events('permission.resolved', {
        'id': reply.name,
        'decision': reply.name,
      })) {
        lanes.emitEvent(event);
      }
      wire.calls.clear();
    }
  });

  for (final access in [false, true]) {
    for (final merge in [false, true]) {
      test(
        'Codex auto access=$access merge=$merge never replies from the app',
        () async {
          await automation.setAutoAccess(access);
          await automation.setAutoMerge(merge);
          final read = ask('read', {'command': 'git status'});
          final ship = ask('merge', {'command': 'git merge feature'});
          for (final request in [read, ship]) {
            await automation.settled(request.id);
          }
          expectNoAutomaticReply();
          expect(
            wire.calls.where((call) => call.$2 == '/automation/evaluate'),
            hasLength(2),
          );
          expect(
            container
                .read(sessionAutomationProvider(_key))
                .visibleRequests
                .map((request) => request.id),
            unorderedEquals([read.id, ship.id]),
          );
          for (final request in [read, ship]) {
            lanes.emitEvent(
              events('permission.requested', {
                'id': client.local(request.id),
                'backend': 'codex',
                'sessionId': 'cdx:native',
                'tool': request.permission,
                'input': request.metadata,
              }).single,
            );
            await automation.settled(request.id);
          }
          expectNoAutomaticReply();
          expect(
            container.read(sessionAutomationProvider(_key)).visibleRequests,
            hasLength(2),
          );
        },
      );
    }
  }

  test(
    'unparsed Codex operations remain available for manual approval',
    () async {
      await automation.setAutoAccess(true);
      await automation.setAutoMerge(true);
      final inputs = <Map<String, dynamic>>[
        {'requiresManualApproval': true},
        {
          'requiresManualApproval': true,
          'kind': 'writeStdin',
          'command': 'yes',
        },
        {'command': 'eval "\$UNKNOWN"'},
        {
          'permissions': {
            'network': {'enabled': true},
          },
          'requiresManualApproval': true,
        },
      ];
      for (final entry in inputs.indexed) {
        final request = ask('manual-${entry.$1}', entry.$2);
        await automation.settled(request.id);
      }
      expectNoAutomaticReply();
      expect(
        wire.calls.where((call) => call.$2 == '/automation/evaluate'),
        hasLength(4),
      );
      expect(
        container.read(sessionAutomationProvider(_key)).visibleRequests,
        hasLength(4),
      );
    },
  );

  test('Codex pauses automatic approval during bridge reconnect and drops expired IDs before resuming', () async {
    await automation.setAutoAccess(true);
    void connection(String type) => lanes.emitEvent(
      OpencodeEvent(type: type, properties: {'backend': 'rc-bridge'}),
    );
    connection('backend.disconnected');
    final expired = ask('expired', {'command': 'git status'});
    await automation.settled(expired.id);
    expectNoAutomaticReply();
    expect(container.read(sessionAutomationProvider(_key)).connected, isFalse);
    expect(
      container.read(sessionAutomationProvider(_key)).synchronizing,
      isTrue,
    );
    connection('backend.connected');
    wire.pending.clear();
    final fresh = ask('fresh', {'command': 'git status'});
    await automation.settled(fresh.id);
    expectNoAutomaticReply();
    expect(
      container.read(sessionAutomationProvider(_key)).synchronizing,
      isTrue,
    );
    final snapshot = apply(
      container.read(lanesControllerProvider('server')),
      OpencodeEvent(
        type: 'permission.asked',
        directory: '/fixture',
        properties: {
          'id': fresh.id,
          'sessionID': fresh.sessionId,
          'permission': fresh.permission,
          'metadata': fresh.metadata,
        },
      ),
    );
    lanes.emit(snapshot.copyWith(hasSnapshot: true));
    connection('backend.synchronized');
    await container.pump();
    await automation.settled(fresh.id);
    expectNoAutomaticReply();
    final synchronized = container.read(sessionAutomationProvider(_key));
    expect(synchronized.connected, isTrue);
    expect(synchronized.synchronizing, isFalse);
    expect(synchronized.pending.keys, [fresh.id]);
    expect(synchronized.visibleRequests.single.id, fresh.id);
  });

  test(
    'Codex ignores permission IDs from another backend or session',
    () async {
      for (final request in [
        PermissionRequest(
          id: 'claude:foreign',
          sessionId: _key.sessionId,
          permission: 'Read',
        ),
        PermissionRequest(
          id: 'codex:foreign',
          sessionId: 'codex:other',
          permission: 'Read',
        ),
      ]) {
        automation.observe(request, '/fixture');
        await automation.settled(request.id);
      }
      expect(wire.calls, isEmpty);
      expect(container.read(sessionAutomationProvider(_key)).pending, isEmpty);
      expectNoAutomaticReply();
    },
  );

  test('normalized Codex permission and completion events produce notifications for its own lane', () {
    var state = container.read(lanesControllerProvider('server'));
    final permission = events('permission.requested', {
      'id': 'request',
      'backend': 'codex',
      'sessionId': 'cdx:native',
      'tool': 'bash',
      'input': {
        'command': 'git status',
        'supportedReplies': ['once', 'reject'],
      },
    }).single;
    NotificationIntent? receive(OpencodeEvent event) {
      final before = state;
      state = apply(state, event);
      return const NotificationPolicy().evaluate(
        event: event,
        before: before,
        after: state,
        context: NotificationContext(
          serverId: 'server',
          foreground: false,
          now: DateTime.now(),
        ),
      );
    }

    final notice = receive(permission)!;
    expect(notice.kind, NotificationKind.permission);
    expect(notice.target.backend, AgentBackendId.codex);
    expect(notice.target.sessionId, _key.sessionId);
    expect(notice.requestId, 'codex:request');
    expect(notice.actions.map((action) => action.response.value), [
      'once',
      'reject',
    ]);
    receive(
      events('permission.resolved', {
        'id': 'request',
        'decision': 'once',
      }).single,
    );
    receive(
      events('session.status', {'status': 'busy', 'state': 'running'}).single,
    );
    final completed = receive(
      events('session.status', {'status': 'idle', 'state': 'finished'}).single,
    )!;
    expect(completed.kind, NotificationKind.idle);
    expect(completed.target.backend, AgentBackendId.codex);
    expect(
      receive(
        events('session.status', {
          'status': 'idle',
          'state': 'finished',
        }).single,
      ),
      isNull,
    );
    receive(
      events('session.status', {'status': 'busy', 'state': 'running'}).single,
    );
    expect(
      receive(
        events('session.status', {'status': 'idle', 'state': 'stopped'}).single,
      ),
      isNull,
    );
  });

  test('model catalog, image upload, rename and archive use native bridge operations', () async {
    final options = await client.chatOptions(directory: '/fixture');
    expect(options.models.map((model) => model.modelId), [
      'fixture-model',
      'fixture-text',
    ]);
    expect(options.defaultModel?.modelId, 'fixture-model');
    expect(options.models.map((model) => model.imageInput), [true, false]);
    expect(
      ChatModel.fromJson(options.models.last.toJson()).imageInput,
      isFalse,
    );
    await client.promptWithAttachments(
      _key.sessionId,
      directory: '/fixture',
      text: '',
      messageId: 'image',
      model: options.defaultModel,
      attachments: const [
        ChatImageAttachment(
          localPath: '/fixture/local.png',
          filename: 'fixture.png',
          mimeType: 'image/png',
          sizeBytes: 16,
          remotePath: '/fixture/.remotecli-attachments/fixture.png',
        ),
      ],
    );
    final prompt = wire.calls.last.$3!;
    expect(prompt['model'], 'fixture-model');
    expect(prompt['attachments'], [
      {
        'path': '/fixture/.remotecli-attachments/fixture.png',
        'mime': 'image/png',
        'name': 'fixture.png',
      },
    ]);
    expect(
      (await client.updateSession(
        _key.sessionId,
        directory: '/fixture',
        title: 'Tên mới',
      )).title,
      'Tên mới',
    );
    expect(
      (await client.updateSession(
        _key.sessionId,
        directory: '/fixture',
        archivedAt: DateTime.now(),
      )).archivedAt,
      isNotNull,
    );
    expect(
      (await client.updateSession(
        _key.sessionId,
        directory: '/fixture',
        restore: true,
      )).archivedAt,
      isNull,
    );
  });

  test('unverified Codex disables model, image, archive, rename, deletion and completion without local substitutes', () async {
    final disabled = BridgeSessionClient(
      wire,
      AgentBackendId.codex,
      BridgeBackendInfo.fromJson({
        'id': 'codex',
        'installed': true,
        'capabilities': {
          'permissions': true,
          'models': true,
          'imageInput': true,
          'archive': true,
          'complete': true,
          'rename': true,
          'delete': true,
        },
      }),
    );
    expect((await disabled.chatOptions(directory: '/fixture')).models, isEmpty);
    expect(await disabled.supportsSessionArchive(), isFalse);
    expect(disabled.serverCompletion, isFalse);
    expect(disabled.diskCleanup, isFalse);
    expect(disabled.capabilities.agents, isFalse);
    expect(disabled.capabilities.handoff, isFalse);
    await expectLater(
      disabled.updateSession(
        _key.sessionId,
        directory: '/fixture',
        title: 'new',
      ),
      throwsStateError,
    );
    await expectLater(
      disabled.updateSession(
        _key.sessionId,
        directory: '/fixture',
        archivedAt: DateTime.now(),
      ),
      throwsStateError,
    );
    await expectLater(
      disabled.deleteSession(_key.sessionId, directory: '/fixture'),
      throwsStateError,
    );
    await expectLater(
      disabled.replyPermission(
        'codex:p',
        PermissionReply.once,
        directory: '/fixture',
      ),
      throwsStateError,
    );
    await expectLater(
      disabled.promptWithAttachments(
        _key.sessionId,
        directory: '/fixture',
        text: '',
        attachments: const [
          ChatImageAttachment(
            localPath: '/fixture/img.png',
            filename: 'img.png',
            mimeType: 'image/png',
            sizeBytes: 16,
            remotePath: '/fixture/img.png',
          ),
        ],
      ),
      throwsA(isA<BridgePromptException>()),
    );
    expect(wire.calls, isEmpty);
  });

  testWidgets(
    'Codex text model disables image input with a reason and vision restores it',
    (tester) async {
      final lane = container
          .read(lanesControllerProvider('server'))
          .lanes[_key.sessionId]!;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: ChatScreen(serverId: 'server', lane: lane),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final option = find.byKey(const ValueKey('chat-attach-image'));
      final reason = find.text('Model Codex đã chọn không hỗ trợ nhận ảnh.');
      Future<void> openMenu() async {
        await tester.tap(find.byTooltip('Thêm nội dung'));
        await tester.pumpAndSettle();
      }

      Future<void> closeMenu() async {
        await tester.tap(find.text('Huỷ'));
        await tester.pumpAndSettle();
      }

      await openMenu();
      expect(option, findsOneWidget);
      expect(reason, findsNothing);
      await closeMenu();
      final options = await client.chatOptions(directory: '/fixture');
      await container
          .read(chatControllerProvider(_key).notifier)
          .selectModel(options.models.last);
      await tester.pumpAndSettle();
      await openMenu();
      expect(option, findsNothing);
      expect(reason, findsOneWidget);
      await closeMenu();
      await container
          .read(chatControllerProvider(_key).notifier)
          .selectModel(options.models.first);
      await tester.pumpAndSettle();
      await openMenu();
      expect(option, findsOneWidget);
      await closeMenu();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Codex permission card shows exact extra permissions and omits unsupported always',
    (tester) async {
      final request = ask('card', {
        'requiresManualApproval': true,
        'permissions': {
          'network': {'enabled': true},
        },
        'approvalScopeReason': 'Codex duyệt từng yêu cầu.',
      });
      final replies = <PermissionReply>[];
      await tester.pumpWidget(
        CupertinoApp(
          home: CupertinoPageScaffold(
            child: PermissionCard(request: request, onReply: replies.add),
          ),
        ),
      );
      expect(find.text('Luôn cho phép'), findsNothing);
      expect(find.textContaining('"network"'), findsOneWidget);
      expect(find.text('Codex duyệt từng yêu cầu.'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('codex:card-once')));
      expect(replies, [PermissionReply.once]);
    },
  );

  testWidgets(
    'permanent Codex deletion waits for confirmation and cancellation sends nothing',
    (tester) async {
      await tester.pumpWidget(
        CupertinoApp(
          home: Builder(
            builder: (context) => CupertinoPageScaffold(
              child: CupertinoButton(
                child: const Text('Thao tác'),
                onPressed: () async {
                  final action = await showSessionActions(
                    context,
                    title: 'Codex',
                    detail: '/fixture',
                    pinned: false,
                    archived: false,
                    canSummarize: false,
                    canRename: client.capabilities.rename,
                    canDelete: client.capabilities.delete,
                  );
                  if (context.mounted &&
                      action == SessionAction.delete &&
                      await confirmSessionDeletion(context, 1)) {
                    await client.deleteSession(
                      _key.sessionId,
                      directory: '/fixture',
                    );
                  }
                },
              ),
            ),
          ),
        ),
      );
      Future<void> selectDelete() async {
        await tester.tap(find.text('Thao tác'));
        await tester.pumpAndSettle();
        expect(find.text('Đổi tên'), findsOneWidget);
        expect(find.text('Lưu trữ'), findsOneWidget);
        expect(find.textContaining('Tóm tắt &'), findsNothing);
        await tester.tap(find.text('Xoá session'));
        await tester.pumpAndSettle();
        expect(find.text('Xoá session này?'), findsOneWidget);
        expect(wire.calls.where((call) => call.$1 == 'DELETE'), isEmpty);
      }

      await selectDelete();
      await tester.tap(find.text('Huỷ'));
      await tester.pumpAndSettle();
      expect(wire.calls.where((call) => call.$1 == 'DELETE'), isEmpty);
      await selectDelete();
      await tester.tap(find.text('Xoá session'));
      await tester.pumpAndSettle();
      expect(wire.calls.where((call) => call.$1 == 'DELETE'), hasLength(1));
    },
  );
}
