import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/chat/permission_automation_policy.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import 'automation_test_support.dart';

void main() {
  const oc = AgentBackendId.opencode;
  for (final backend in AgentBackendId.values) {
    test(
      '${backend.name}: Auto merge adds guidance only to subsequent enabled sends',
      () async {
        final h = AutomationHarness();
        addTearDown(h.dispose);
        await h.open(backend);
        List<String> prompts() => backend == oc
            ? h.opencode.prompts.map((p) => p['text'] as String).toList()
            : (backend == AgentBackendId.claude ? h.claude : h.antigravity)
                  .prompts;
        await h.automation(backend).setAutoAccess(true);
        expect(await h.chat(backend).send('Lượt đầu'), isTrue);
        expect(prompts().single, 'Lượt đầu');
        await h.automation(backend).setAutoMerge(true);
        expect(prompts(), hasLength(1));
        expect(await h.chat(backend).send('Làm tiếp'), isTrue);
        expect(prompts().last, 'Làm tiếp\n\n$autoMergeInstruction');
        await h.automation(backend).setAutoMerge(false);
        expect(await h.chat(backend).send('Lượt sau'), isTrue);
        expect(prompts().last, 'Lượt sau');
      },
    );
  }
  for (final backend in AgentBackendId.values) {
    for (final access in [false, true]) {
      for (final merge in [false, true]) {
        test(
          '${backend.name}: access=$access merge=$merge only approves its own permission kinds once',
          () async {
            final h = AutomationHarness();
            addTearDown(h.dispose);
            await h.open(backend);
            await h.automation(backend).setAutoAccess(access);
            await h.automation(backend).setAutoMerge(merge);
            final read = h.request(backend, 'access');
            final ship = h.request(backend, 'merge', merge: true);
            h.ask(read);
            h.ask(ship);
            h.lanes.emitEvent(
              OpencodeEvent(
                type: 'question.asked',
                properties: {
                  'sessionID': AutomationHarness.session(backend),
                  'id': h.requestId(backend, 'question'),
                  'questions': [
                    {'question': 'Bạn chọn cách nào?', 'options': []},
                  ],
                },
              ),
            );
            await flushAutomation();
            final expected = [if (access) read.id, if (merge) ship.id];
            expect(
              h.replies(backend).map((reply) => reply['id']),
              unorderedEquals(expected),
            );
            expect(
              h
                  .replies(backend)
                  .every(
                    (reply) =>
                        reply['reply'] == 'once' &&
                        reply['directory'] == '/project',
                  ),
              isTrue,
            );
            expect(
              h.state(backend).requests.whereType<QuestionRequest>(),
              hasLength(1),
            );
            expect(
              h
                  .state(backend)
                  .requests
                  .whereType<PermissionRequest>()
                  .map((r) => r.id),
              [if (!access) read.id, if (!merge) ship.id],
            );
            expect(
              h
                  .state(backend)
                  .progressEntries
                  .where((e) => e.text.startsWith('Đã tự duyệt:')),
              hasLength(expected.length),
            );
            for (var index = 0; index < 3; index++) {
              h.ask(read);
              h.ask(ship);
            }
            if (backend == oc) {
              h.opencode.permissionList = [read, ship];
            } else {
              (backend == AgentBackendId.claude ? h.claude : h.antigravity)
                  .pending = [
                read,
                ship,
              ];
            }
            await h.chat(backend).refresh();
            h.lanes.emitEvent(
              const OpencodeEvent(type: 'reconnecting', properties: {}),
            );
            h.lanes.emitEvent(
              const OpencodeEvent(type: 'reconnected', properties: {}),
            );
            await flushAutomation();
            expect(
              h.replies(backend).map((reply) => reply['id']),
              unorderedEquals(expected),
            );
            expect(
              h.state(backend).progressEntries,
              hasLength(expected.length),
            );
          },
        );
      }
    }
  }

  test('enabling an existing pending request hides its card throughout POST and replies once', () async {
    final h = AutomationHarness();
    addTearDown(h.dispose);
    await h.open(oc);
    final request = h.request(oc, 'waiting');
    h.ask(request);
    expect(h.state(oc).requests.single.id, request.id);
    h.opencode.replyGate = Completer<void>();
    await h.automation(oc).setAutoAccess(true);
    await flushAutomation();
    expect(h.state(oc).requests, isEmpty);
    h.ask(request);
    h.opencode.permissionList = [request];
    await h.chat(oc).refresh();
    expect(h.opencode.replies, hasLength(1));
    expect(h.state(oc).requests, isEmpty);
    h.opencode.replyGate!.complete();
    await h.automation(oc).settled(request.id);
    expect(h.state(oc).progressEntries.single.text, 'Đã tự duyệt: Read');
    expect(
      h.state(oc).progressEntries.single.text,
      isNot(contains('private-input')),
    );
  });

  test(
    'POST failure restores manual card, reports error and never auto retries',
    () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(oc);
      await h.automation(oc).setAutoAccess(true);
      h.opencode.failReply = true;
      final request = h.request(oc, 'failure');
      h.ask(request);
      await h.automation(oc).settled(request.id);
      expect(h.state(oc).requests.single.id, request.id);
      expect(
        h.container
            .read(sessionAutomationProvider(AutomationHarness.key(oc)))
            .error,
        contains('duyệt quyền bằng tay'),
      );
      expect(h.state(oc).progressEntries, isEmpty);
      h.ask(request);
      await h.automation(oc).setAutoMerge(true);
      h.lanes.emitEvent(
        const OpencodeEvent(type: 'reconnected', properties: {}),
      );
      await flushAutomation();
      expect(h.opencode.replies, hasLength(1));
      h.opencode.failReply = false;
      await h.chat(oc).replyPermission(request, PermissionReply.reject);
      expect(h.opencode.replies.last['reply'], 'reject');
    },
  );

  test('background and disconnected requests wait for foreground and a fresh pending snapshot', () async {
    final h = AutomationHarness();
    addTearDown(h.dispose);
    await h.open(oc);
    await h.automation(oc).setAutoAccess(true);
    h.container.read(automationForegroundProvider.notifier).set(false);
    final request = h.request(oc, 'background');
    h.ask(request);
    await flushAutomation();
    expect(h.opencode.replies, isEmpty);
    h.automation(oc).setConnected(false);
    h.container.read(automationForegroundProvider.notifier).set(true);
    await flushAutomation();
    expect(h.opencode.replies, isEmpty);
    h.automation(oc).setConnected(true);
    await flushAutomation();
    expect(h.opencode.replies, isEmpty);
    h.automation(oc).snapshot([request], '/project');
    await h.automation(oc).settled(request.id);
    expect(h.opencode.replies.single['id'], request.id);
  });

  test('auto replies continue away from chat and approved journal survives restart', () async {
    final storage = FakeSecureStore();
    final h = AutomationHarness(storage: storage);
    final subscription = await h.open(oc);
    await h.automation(oc).setAutoAccess(true);
    subscription.close();
    await h.container.pump();
    final request = h.request(oc, 'offscreen');
    h.ask(request);
    await h.automation(oc).settled(request.id);
    expect(h.opencode.replies, hasLength(1));
    await h.dispose();
    final restarted = AutomationHarness(storage: storage);
    addTearDown(restarted.dispose);
    restarted.opencode.permissionList = [request];
    await restarted.open(oc);
    restarted.ask(request);
    await flushAutomation();
    expect(restarted.opencode.replies, isEmpty);
    expect(restarted.state(oc).requests, isEmpty);
    expect(
      restarted.state(oc).progressEntries.single.text,
      'Đã tự duyệt: Read',
    );
  });

  test('all backends with colliding raw request IDs remain isolated', () async {
    final h = AutomationHarness();
    addTearDown(h.dispose);
    for (final backend in AgentBackendId.values) {
      await h.open(backend);
      await h.automation(backend).setAutoAccess(true);
    }
    for (final backend in AgentBackendId.values) {
      h.ask(h.request(backend, 'same'));
    }
    await flushAutomation();
    for (final backend in AgentBackendId.values) {
      expect(h.replies(backend).single['id'], h.requestId(backend, 'same'));
    }
  });

  test(
    'server/session mismatch and unsupported backend never auto reply',
    () async {
      final storage = FakeSecureStore();
      final a = FakeChatClient(), b = FakeChatClient();
      final noPermissions = AutomationBridgeClient(
        AgentBackendId.antigravity,
        permissions: false,
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(storage),
          laneClientProvider('a').overrideWithValue(a),
          laneClientProvider('b').overrideWithValue(b),
          laneClientProvider('limited').overrideWithValue(noPermissions),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(noPermissions.bridge.close);
      const key = (serverId: 'a', sessionId: 'same');
      final automation = container.read(
        sessionAutomationProvider(key).notifier,
      );
      await automation.setAutoAccess(true);
      automation.observe(
        PermissionRequest(id: 'wrong', sessionId: 'other', permission: 'read'),
        '/project',
      );
      automation.observe(
        PermissionRequest(
          id: 'claude:wrong',
          sessionId: 'same',
          permission: 'read',
        ),
        '/project',
      );
      final other = container.read(
        sessionAutomationProvider((serverId: 'b', sessionId: 'same')).notifier,
      );
      await other.restored;
      other.observe(
        PermissionRequest(id: 'same-id', sessionId: 'same', permission: 'read'),
        '/project',
      );
      const limitedKey = (serverId: 'limited', sessionId: 'antigravity:same');
      final limited = container.read(
        sessionAutomationProvider(limitedKey).notifier,
      );
      await limited.setAutoAccess(true);
      limited.observe(
        PermissionRequest(
          id: 'antigravity:p',
          sessionId: limitedKey.sessionId,
          permission: 'read',
        ),
        '/project',
      );
      await flushAutomation();
      expect(a.replies, isEmpty);
      expect(b.replies, isEmpty);
      expect(noPermissions.replies, isEmpty);
    },
  );

  test('journal failure leaves a manual request without posting', () async {
    final h = AutomationHarness();
    addTearDown(h.dispose);
    await h.open(oc);
    await h.automation(oc).setAutoAccess(true);
    h.storage.failNextWriteForKey = SessionPolicyStore.key(
      sessionPolicyKey(AutomationHarness.key(oc)),
    );
    final request = h.request(oc, 'storage-failure');
    h.ask(request);
    await h.automation(oc).settled(request.id);
    expect(h.opencode.replies, isEmpty);
    expect(h.state(oc).requests.single.id, request.id);
    expect(
      h.container
          .read(sessionAutomationProvider(AutomationHarness.key(oc)))
          .error,
      contains('Không lưu được'),
    );
  });

  test(
    'a manual reply in flight cannot also be automatically approved',
    () async {
      final h = AutomationHarness();
      addTearDown(h.dispose);
      await h.open(oc);
      final request = h.request(oc, 'manual');
      h.ask(request);
      h.opencode.replyGate = Completer<void>();
      final reply = h.chat(oc).replyPermission(request, PermissionReply.reject);
      await h.automation(oc).setAutoAccess(true);
      await flushAutomation();
      expect(h.opencode.replies.single['reply'], 'reject');
      h.opencode.replyGate!.complete();
      await reply;
    },
  );

  test(
    'pending snapshot is automatically handled without opening any chat',
    () async {
      final storage = FakeSecureStore();
      const key = (serverId: 'server', sessionId: 'ses_chat');
      await SessionPolicyStore(storage).write(
        sessionPolicyKey(key),
        const SessionPolicyRecord(
          policy: SessionPermissionPolicy(autoAccess: true),
        ),
      );
      final client = FakeChatClient();
      final lanes = FakeLanesController(
        'server',
        LaneState(
          hasSnapshot: true,
          lanes: {chatLane.id: chatLane},
          permissions: {'snapshot': key.sessionId},
          permissionDetails: {
            'snapshot': {
              'id': 'snapshot',
              'sessionID': key.sessionId,
              'permission': 'read',
            },
          },
        ),
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(storage),
          laneClientProvider('server').overrideWithValue(client),
          lanesControllerProvider('server').overrideWith(() => lanes),
        ],
      );
      addTearDown(container.dispose);
      container.read(sessionAutomationHubProvider).attachServer('server');
      await flushAutomation();
      expect(client.replies.single['id'], 'snapshot');
      lanes.emit(lanes.initial);
      await flushAutomation();
      expect(client.replies, hasLength(1));
    },
  );
}
