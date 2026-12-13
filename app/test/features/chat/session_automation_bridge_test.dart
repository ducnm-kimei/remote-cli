import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_secure_store.dart';
import 'automation_test_support.dart';

class _DelayedDiscovery extends RcBridgeClient {
  _DelayedDiscovery()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture');
  final discovery = Completer<Object?>();
  final started = Completer<void>();

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) {
    if (!started.isCompleted) started.complete();
    return discovery.future;
  }
}

void main() {
  test(
    'versioned native permission stays manual when the bridge asks',
    () async {
      final h = AutomationHarness(openCodeBridge: true);
      addTearDown(h.dispose);
      await h.open(AgentBackendId.opencode);
      h.lanes.emitEvent(
        OpencodeEvent.fromJson({
          'directory': '/project',
          'payload': {
            'type': 'permission.v2.asked',
            'properties': {
              'id': 'per_versioned',
              'sessionID': 'ses_chat',
              'permission': 'bash',
              'metadata': {'command': 'read -s password'},
            },
          },
        }),
      );
      await h.automation(AgentBackendId.opencode).settled('per_versioned');
      expect(h.processedOpenCodePermissions, ['per_versioned']);
      expect(
        h.state(AgentBackendId.opencode).requests.single.id,
        'per_versioned',
      );
      expect(h.replies(AgentBackendId.opencode), isEmpty);
    },
  );

  test(
    'disposing during capability discovery cancels pending native evaluation',
    () async {
      final bridge = _DelayedDiscovery();
      addTearDown(bridge.close);
      final client = MultiAgentClient(
        opencode: FakeChatClient(),
        backends: {},
        bridge: bridge,
      );
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(FakeSecureStore()),
          laneClientProvider('server').overrideWithValue(client),
        ],
      );
      final automation = container.read(
        sessionAutomationProvider(chatKey).notifier,
      );
      await automation.restored;
      await bridge.started.future;
      automation.observe(chatPermission(), '/project');
      final pending = automation.settled('per_1');
      await Future<void>.delayed(Duration.zero);
      container.dispose();
      bridge.discovery.complete({'opencodePermissionAutomation': true});
      await pending;
    },
  );

  for (final supported in [false, true]) {
    test(
      'bridge supported=$supported keeps manual replies available and never races the server',
      () async {
        const backend = AgentBackendId.claude;
        final h = AutomationHarness(bridgeAutomation: supported);
        addTearDown(h.dispose);
        await h.open(backend);
        final automation = h.automation(backend);
        await automation.setAutoAccess(true);
        h.ask(h.request(backend, 'pending'));
        await flushAutomation();
        expect(h.replies(backend), isEmpty);
        final state = h.container.read(
          sessionAutomationProvider(AutomationHarness.key(backend)),
        );
        expect(state.visibleRequests, hasLength(1));
        expect(
          state.reasons.values.single,
          contains(
            supported ? 'bridge chưa cung cấp lý do' : 'backend chưa hỗ trợ',
          ),
        );
        expect(automation.beginManual(h.requestId(backend, 'pending')), isTrue);
        expect(
          automation.beginManual(h.requestId(backend, 'pending')),
          isFalse,
        );
        automation.manualFailed(h.requestId(backend, 'pending'));
        expect(automation.beginManual(h.requestId(backend, 'pending')), isTrue);
      },
    );
  }

  test('no chat is needed to send session flags to the bridge', () async {
    const backend = AgentBackendId.antigravity;
    final h = AutomationHarness(bridgeAutomation: true);
    addTearDown(h.dispose);
    await h.automation(backend).restored;
    await h.automation(backend).setAutoAccess(true);
    await flushAutomation();
    expect(h.antigravity.automationWrites.last['autoAccess'], isTrue);
    expect(h.replies(backend), isEmpty);
  });
}
