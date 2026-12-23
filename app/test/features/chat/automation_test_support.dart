import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:remote_cli/core/bridge/bootstrap.dart';
import 'package:remote_cli/features/lanes/bridge_connection_provider.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';

// These fixtures exercise implemented session adapters; Codex is setup only.
const automationBackends = [
  AgentBackendId.opencode,
  AgentBackendId.claude,
  AgentBackendId.antigravity,
];

Future<void> flushAutomation() async {
  for (var index = 0; index < 12; index++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _AutomationBridgeWire extends RcBridgeClient {
  _AutomationBridgeWire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: '');
  bool opencodeAutomation = false;
  bool autoAccess = false;
  bool autoMerge = false;
  Completer<Map<String, dynamic>>? permissionGate;
  final processedPermissions = <String>[];
  final auditEvents = StreamController<BridgeEvent>.broadcast(sync: true);
  @override
  Stream<BridgeEvent> get events => auditEvents.stream;

  @override
  Future<void> close() async {
    await auditEvents.close();
    await super.close();
  }

  @override
  Future<Map<String, dynamic>> processOpenCodePermission({
    required String sessionId,
    required String requestId,
    required String directory,
    required String tool,
    required Map<String, dynamic> input,
  }) async {
    processedPermissions.add(requestId);
    return await permissionGate?.future ??
        {
          'handled': false,
          'reason': 'yêu cầu truy cập — Auto access đang tắt cho session này',
        };
  }

  @override
  Future<String?> permissionAutomationReason({
    required String backend,
    required String sessionId,
    required String tool,
    required Map<String, dynamic> input,
  }) async => null;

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
    if (path == '/info?auth=false') {
      return {'opencodePermissionAutomation': opencodeAutomation};
    }
    if (path.endsWith('/automation')) {
      autoAccess = body?['autoAccess'] as bool? ?? autoAccess;
      autoMerge = body?['autoMerge'] as bool? ?? autoMerge;
      return {
        'autoAccess': autoAccess,
        'autoMerge': autoMerge,
        'autoAccessSource': 'session',
        'autoMergeSource': 'session',
      };
    }
    return {};
  }
}

class AutomationBridgeClient extends BridgeSessionClient {
  AutomationBridgeClient(
    AgentBackendId backend, {
    bool permissions = true,
    bool automation = false,
  }) : super(
         _AutomationBridgeWire(),
         backend,
         BridgeBackendInfo.fromJson({
           'id': backend.name,
           'installed': true,
           'capabilities': {
             'permissions': permissions,
             'prompt': true,
             'history': true,
             'permissionAutomation': automation,
           },
         }),
       );
  final automationWrites = <Map<String, bool?>>[];
  BridgeAutomationState? automation;
  bool failAutomation = false;

  @override
  Future<BridgeAutomationState> automationState(String sessionId) async =>
      automation ??
      BridgeAutomationState.fromJson({
        'autoAccess': false,
        'autoMerge': false,
        'autoAccessSource': 'default',
        'autoMergeSource': 'default',
      });

  @override
  Future<BridgeAutomationState> setAutomation(
    String sessionId, {
    required bool? autoAccess,
    required bool? autoMerge,
  }) async {
    automationWrites.add({'autoAccess': autoAccess, 'autoMerge': autoMerge});
    if (failAutomation) throw StateError('automation failed');
    final before =
        automation ??
        BridgeAutomationState.fromJson({
          'autoAccess': false,
          'autoMerge': false,
          'autoAccessSource': 'default',
          'autoMergeSource': 'default',
        });
    automation = BridgeAutomationState.fromJson({
      'autoAccess': autoAccess ?? before.autoAccess,
      'autoMerge': autoMerge ?? before.autoMerge,
      'autoAccessSource': autoAccess == null
          ? before.autoAccessSource
          : 'session',
      'autoMergeSource': autoMerge == null ? before.autoMergeSource : 'session',
      'parentSessionId': before.parentSessionId,
      'autoAccessInheritedFrom': autoAccess == null
          ? before.autoAccessInheritedFrom
          : null,
      'autoMergeInheritedFrom': autoMerge == null
          ? before.autoMergeInheritedFrom
          : null,
    });
    return automation!;
  }

  List<PermissionRequest> pending = [];
  final replies = <Map<String, dynamic>>[];
  final prompts = <String>[];
  Completer<void>? replyGate;
  bool failReply = false;
  String status = 'idle';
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
  }) async => pending;
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {};
  @override
  Future<BridgeSession> refreshSession(String sessionId) async {
    final session = BridgeSession.fromJson({
      'id': local(sessionId),
      'backend': backend.name,
      'title': 'Chat',
      'directory': '/project',
      'createdAt': '2026-01-01T00:00:00Z',
      'updatedAt': '2026-01-01T00:00:00Z',
      'status': status,
    });
    normalizeSession(session);
    return session;
  }

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    replies.add({'id': requestId, 'reply': reply.name, 'directory': directory});
    await replyGate?.future;
    if (failReply) throw StateError('Reply failed');
  }

  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) async {
    prompts.add(text);
  }
}

class ClientAvailability extends Notifier<bool> {
  ClientAvailability(this.initial);
  final bool initial;

  @override
  bool build() => initial;

  void set(bool value) => state = value;
}

final clientAvailabilityProvider = NotifierProvider<ClientAvailability, bool>(
  () => ClientAvailability(true),
);

class AutomationHarness {
  AutomationHarness({
    FakeSecureStore? storage,
    void Function(OpencodeDiagnostic)? diagnostics,
    bool bridgeAutomation = false,
    bool openCodeBridge = false,
    bool clientAvailable = true,
    RcBridgeConnection? transport,
  }) : storage = storage ?? FakeSecureStore() {
    claude = AutomationBridgeClient(
      AgentBackendId.claude,
      automation: bridgeAutomation,
    );
    antigravity = AutomationBridgeClient(
      AgentBackendId.antigravity,
      automation: bridgeAutomation,
    );
    (claude.bridge as _AutomationBridgeWire).opencodeAutomation =
        openCodeBridge;
    lanes = FakeLanesController(
      'server',
      LaneState(
        lanes: {
          for (final backend in automationBackends)
            session(backend): lane(backend),
        },
      ),
    );
    client = MultiAgentClient(
      opencode: opencode,
      backends: {
        AgentBackendId.claude: claude,
        AgentBackendId.antigravity: antigravity,
      },
      bridge: claude.bridge,
    );
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(this.storage),
        if (transport != null)
          bridgeTransportProvider('server').overrideWith(
            (ref) async => transport,
          ),
        laneClientProvider('server').overrideWith(
          (ref) => ref.watch(clientAvailabilityProvider) ? client : null,
        ),
        lanesControllerProvider('server').overrideWith(() => lanes),
        if (diagnostics != null)
          opencodeDiagnosticsProvider.overrideWithValue(diagnostics),
      ],
    );
  }
  final FakeSecureStore storage;
  final opencode = FakeChatClient();
  late final AutomationBridgeClient claude;
  late final AutomationBridgeClient antigravity;
  late final MultiAgentClient client;
  late final FakeLanesController lanes;
  late final ProviderContainer container;

  Completer<Map<String, dynamic>> delayOpenCodePermission() {
    final gate = Completer<Map<String, dynamic>>();
    (claude.bridge as _AutomationBridgeWire).permissionGate = gate;
    return gate;
  }

  List<String> get processedOpenCodePermissions =>
      (claude.bridge as _AutomationBridgeWire).processedPermissions;

  void setClientAvailable(bool value) {
    container.read(clientAvailabilityProvider.notifier).set(value);
  }

  static String session(AgentBackendId backend) =>
      backend == AgentBackendId.opencode
      ? 'ses_chat'
      : '${backend.name}:ses_chat';
  static ChatKey key(AgentBackendId backend) =>
      (serverId: 'server', sessionId: session(backend));
  static Lane lane(AgentBackendId backend) => Lane(
    id: session(backend),
    title: 'Chat',
    directory: '/project',
    projectId: 'p',
    updatedAt: DateTime.utc(2026),
    backend: backend,
  );
  String requestId(AgentBackendId backend, String id) =>
      backend == AgentBackendId.opencode ? id : '${backend.name}:$id';
  PermissionRequest request(
    AgentBackendId backend,
    String id, {
    bool merge = false,
  }) => PermissionRequest(
    id: requestId(backend, id),
    sessionId: session(backend),
    permission: merge ? 'Bash' : 'Read',
    metadata: merge
        ? {'command': 'git merge feature'}
        : {'file_path': '/project/private-input'},
  );
  void ask(PermissionRequest request) => lanes.emitEvent(
    OpencodeEvent(
      type: 'permission.asked',
      directory: '/project',
      properties: {
        'id': request.id,
        'sessionID': request.sessionId,
        'permission': request.permission,
        'metadata': request.metadata,
        'patterns': request.patterns,
      },
    ),
  );

  // Emit a server audit, never a device reply. Native OpenCode audits reach the
  // hub directly; CLI audits pass through their real session adapter first.
  void automated(AgentBackendId backend, PermissionRequest request) {
    final prefix = '${backend.name}:';
    String local(String id) =>
        id.startsWith(prefix) ? id.substring(prefix.length) : id;
    final event = BridgeEvent.fromJson({
      'id': 'audit-${request.id}',
      'type': 'permission.automated',
      'backend': backend.name,
      'sessionId': local(request.sessionId),
      'at': '2026-12-08T00:00:00Z',
      'data': {
        'id': local(request.id),
        'decision': 'once',
        'label': request.permission,
      },
    });
    if (backend == AgentBackendId.opencode) {
      (claude.bridge as _AutomationBridgeWire).auditEvents.add(event);
    } else {
      final adapter = backend == AgentBackendId.claude ? claude : antigravity;
      for (final normalized in adapter.normalizeEvent(event)) {
        lanes.emitEvent(normalized);
      }
    }
  }

  void setStatus(AgentBackendId backend, String value) {
    if (backend == AgentBackendId.opencode) {
      opencode.statuses = {
        session(backend): OpencodeSessionStatus(type: value),
      };
    } else {
      final client = switch (backend) {
        AgentBackendId.claude => claude,
        AgentBackendId.antigravity => antigravity,
        AgentBackendId.opencode || AgentBackendId.codex =>
          throw UnsupportedError('No fixture session adapter'),
      };
      client.status = value;
    }
    lanes.emitEvent(
      OpencodeEvent(
        type: 'session.status',
        properties: {
          'sessionID': session(backend),
          'status': {'type': value},
        },
      ),
    );
  }

  List<Map<String, dynamic>> replies(AgentBackendId backend) =>
      switch (backend) {
        AgentBackendId.opencode => opencode.replies,
        AgentBackendId.claude => claude.replies,
        AgentBackendId.antigravity => antigravity.replies,
        AgentBackendId.codex => throw UnsupportedError('Codex is setup only'),
      };
  SessionAutomationController automation(AgentBackendId backend) =>
      container.read(sessionAutomationProvider(key(backend)).notifier);
  ChatController chat(AgentBackendId backend) =>
      container.read(chatControllerProvider(key(backend)).notifier);
  ChatState state(AgentBackendId backend) =>
      container.read(chatControllerProvider(key(backend)));
  Future<ProviderSubscription<ChatState>> open(AgentBackendId backend) async {
    final subscription = container.listen(
      chatControllerProvider(key(backend)),
      (_, _) {},
    );
    await flushAutomation();
    return subscription;
  }

  Future<void> dispose() async {
    container.dispose();
    await claude.bridge.close();
    await antigravity.bridge.close();
  }
}
