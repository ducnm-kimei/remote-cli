import 'dart:async';
import 'dart:io';

import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';

const accountHandoffModel = ChatModel(
  providerId: 'paid',
  modelId: 'recent-model',
);

class AccountHandoffWire extends RcBridgeClient {
  AccountHandoffWire()
    : super(baseUrl: Uri.parse('http://unused'), password: 'fixture') {
    rows['source'] = sessionRow('source', 'claude', account: 'claude1');
  }
  final calls = <String>[];
  final bodies = <String, List<Map<String, dynamic>>>{};
  final rows = <String, Map<String, dynamic>>{};
  final received = <String, List<Map<String, dynamic>>>{};
  final packets = <String, String>{};
  final createKeys = <String, String>{};
  final resumeJobs = <String, Map<String, dynamic>>{};
  final edges = <Map<String, dynamic>>[];
  final permissionsFixture = <Map<String, dynamic>>[];
  final bus = StreamController<BridgeEvent>.broadcast(sync: true);
  final accountsFixture = [
    for (final id in ['claude1', 'claude2'])
      <String, dynamic>{
        'id': id,
        'label': id,
        'configDir': '/fixture/$id',
        'loggedIn': true,
        'plan': 'Max',
        'defaultModel': 'sonnet',
      },
  ];
  bool failArchive = false, failCreate = false, failPrompt = false;
  bool forceArchiveCapability = true;
  RcBridgeException? archiveError;
  final archiveErrors = <Map<String, dynamic>>[];
  bool acceptLostPrompt = false, loseCreateResponse = false;
  bool nativeLoggedIn = true, antigravityLoggedIn = true;
  final failedPaths = <String>{};
  final gates = <String, Completer<void>>{};
  int creates = 0, promptPosts = 0, archivePosts = 0, resumePosts = 0;
  Completer<void>? packetGate;
  Future<void> Function(String)? onPrompt;
  bool expirePacketOnce = false;
  bool loseResumeResponse = false;
  int packetVersion = 0;

  static Map<String, dynamic> sessionRow(
    String id,
    String backend, {
    String? account,
  }) => {
    'id': id,
    'backend': backend,
    'account': ?account,
    'accountLabel': ?account,
    'title': 'Task $id',
    'directory': '/project',
    'createdAt': '2026-12-07T00:00:00Z',
    'updatedAt': '2026-12-07T00:00:00Z',
    'status': 'error',
    'state': 'stopped',
    'model': 'sonnet',
    'permissions': {'permissionMode': 'interactive', 'autoAccess': false},
  };
  void emit(
    String type, {
    String id = 'source',
    Map<String, dynamic> data = const {},
  }) {
    if (type == 'session.resume_failed' && resumeJobs[id] != null) {
      resumeJobs[id] = {...resumeJobs[id]!, 'state': 'failed', 'retries': 3};
    }
    bus.add(
      BridgeEvent.fromJson({
        'id': 'event-${calls.length}-$type',
        'type': type,
        'backend': type == 'account.limit'
            ? ''
            : rows[id]?['backend'] ?? 'claude',
        'sessionId': type == 'account.limit' ? null : id,
        'at': DateTime.now().toUtc().toIso8601String(),
        'data': data,
      }),
    );
  }

  @override
  Stream<BridgeEvent> get events => bus.stream;
  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    void Function(HttpHeaders)? onResponse,
  }) async {
    calls.add('$method $path');
    if (body != null) bodies.putIfAbsent(path, () => []).add(body);
    await gates[path]?.future;
    if (failedPaths.contains(path)) {
      throw const RcBridgeException('offline', 'Fixture offline', status: 503);
    }
    if (path == '/info') {
      return {
        'version': '1',
        'pid': 1,
        'backends': [
          for (final backend in ['claude', 'antigravity'])
            {
              'id': backend,
              'installed': true,
              'loggedIn': backend == 'claude' || antigravityLoggedIn,
              'capabilities': {
                'sessions': true,
                'history': true,
                'prompt': true,
                'interrupt': true,
                'models': backend == 'claude',
                'permissions': true,
                'archive': true,
                'forceArchive': forceArchiveCapability,
              },
            },
        ],
      };
    }
    if (path == '/accounts') {
      return accountsFixture
          .where(
            (account) =>
                query['includeHidden'] == '1' || account['hidden'] != true,
          )
          .toList();
    }
    if (path == '/permissions') return permissionsFixture;
    if (path == '/session-links') return {'degraded': false, 'edges': edges};
    if (path == '/sessions' && method == 'GET') {
      return rows.values
          .where(
            (r) =>
                (query['backend'] == null ||
                    r['backend'] == query['backend']) &&
                (query['directory'] == null ||
                    r['directory'] == query['directory']),
          )
          .toList();
    }
    if (path == '/sessions' && method == 'POST') {
      if (expirePacketOnce) {
        expirePacketOnce = false;
        packetVersion++;
        throw const RcBridgeException(
          'packet_expired',
          'Gói đã hết hạn.',
          status: 409,
        );
      }
      if (failCreate) {
        throw const RcBridgeException(
          'rejected',
          'Không tạo được phiên',
          status: 409,
        );
      }
      final packet = body!['handoffPacketId'] as String?;
      final key = body['idempotencyKey'] as String?;
      if (key != null && createKeys.containsKey(key)) {
        return rows[createKeys[key]];
      }
      if (packet != null && packets.containsKey(packet)) {
        return rows[packets[packet]];
      }
      final id = 'destination-${++creates}';
      rows[id] = {
        ...sessionRow(
          id,
          body['backend'] as String,
          account: body['account'] as String?,
        ),
        'status': 'idle',
        'title': body['title'] ?? 'Đích',
        'permissions': body['permissions'],
        'handoffPacketId': packet,
      };
      if (packet != null) packets[packet] = id;
      if (key != null) createKeys[key] = id;
      if (loseCreateResponse) throw TimeoutException('response lost');
      return rows[id];
    }
    final segments = Uri.parse(path).pathSegments;
    final id = segments[1];
    if (segments.length == 2) {
      if (method == 'PATCH') {
        archivePosts++;
        if (archiveError case final error?) throw error;
        if (failArchive) {
          throw const RcBridgeException('offline', 'offline', status: 503);
        }
        rows[id] = {
          ...rows[id]!,
          'archived': true,
          'archivedAt': DateTime.now().toUtc().toIso8601String(),
          'errors': archiveErrors,
        };
      }
      return rows[id];
    }
    switch (segments[2]) {
      case 'handoff-packet':
        await packetGate?.future;
        final standard = body!['depth'] == 'standard';
        final pending =
            standard && (body['target'] as Map)['backend'] == 'opencode';
        return {
          'packetId':
              'packet-${(body['target'] as Map)['backend']}-$packetVersion',
          'summary': 'mechanical fallback',
          'summaryPending': pending,
          'continuationPrompt':
              'Bạn đang TIẾP TỤC công việc dở từ phiên trước ($id).\n'
              'PHA 0 chỉ đọc → XÁC NHẬN HIỂU → PHA 1 tự làm tiếp\n## Bản tóm tắt\n'
              '${pending ? '{{SUMMARY}}' : 'mechanical fallback'}',
          'summaryRequest': {
            'system': 'summary system',
            'prompt': 'condensed transcript',
          },
          'permissions': rows[id]!['permissions'],
          'goal': 'original request',
          'currentRequest': 'unfinished task',
          'userTurns': [],
          'constraints': [],
          'repo': {'cwd': '/project'},
        };
      case 'messages':
        return received[id] ?? [];
      case 'prompt':
        await onPrompt?.call(id);
        promptPosts++;
        if (!failPrompt || acceptLostPrompt) {
          received.putIfAbsent(id, () => []).add({
            'id': body!['id'],
            'role': 'user',
            'createdAt': DateTime.now().toUtc().toIso8601String(),
            'parts': [
              {'id': 'text', 'type': 'text', 'text': body['text']},
            ],
          });
        }
        if (failPrompt) throw TimeoutException('response lost');
        return {'id': body!['id'], 'accepted': true, 'duplicate': false};
      case 'interrupt':
        rows[id] = {...rows[id]!, 'status': 'idle', 'state': 'idle'};
        return {'ok': true};
      case 'resume-at':
        if (method == 'GET') return resumeJobs[id];
        if (method == 'DELETE') {
          resumeJobs.remove(id);
          return {'ok': true};
        }
        resumePosts++;
        resumeJobs[id] = {
          'sessionId': id,
          'id': 'resume-stable',
          'at': body!['at'],
          'state': 'pending',
          'retries': 0,
        };
        if (loseResumeResponse) throw TimeoutException('lost resume response');
        return resumeJobs[id];
    }
    throw StateError('Unexpected fixture route: $method $path');
  }
}

class AccountHandoffNativeClient extends OpencodeClient {
  AccountHandoffNativeClient(this.wire)
    : super(baseUrl: Uri.parse('http://unused'));
  final AccountHandoffWire wire;
  final rows = <OpencodeSession>[
    const OpencodeSession(
      id: 'native-source',
      title: 'Native source',
      directory: '/project',
    ),
  ];
  final receipts = <String, List<ChatMessage>>{};
  final statuses = <String, OpencodeSessionStatus>{};
  final permissions = <PendingRequest>[];
  final questions = <PendingRequest>[];
  Future<void> Function(String)? onHistory;
  Future<void> Function()? onCreate;
  bool loseCreateResponse = false, failPrompt = false, acceptLostPrompt = false;
  int creates = 0, prompts = 0;
  @override
  Future<List<OpencodeSession>> sessions(String directory) async => rows;
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => statuses;
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      permissions;
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async =>
      questions;
  @override
  Future<bool> supportsSessionArchive() async => true;
  @override
  Future<OpencodeSession> updateSession(
    String id, {
    required String directory,
    String? title,
    DateTime? archivedAt,
    bool restore = false,
  }) async {
    if (archivedAt != null || restore) wire.calls.add('archive-native');
    return OpencodeSession(
      id: id,
      directory: directory,
      archivedAt: archivedAt,
    );
  }

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    wire.calls.add('create-native');
    final session = OpencodeSession(
      id: 'native-${++creates}',
      title: title!,
      directory: directory,
    );
    rows.add(session);
    await onCreate?.call();
    if (loseCreateResponse) throw TimeoutException('lost create');
    return session;
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async {
    await onHistory?.call(sessionId);
    return receipts[sessionId] ??
        [
          ChatMessage(
            info: MessageInfo(id: 'u', sessionId: sessionId, role: 'user'),
            parts: [
              ChatPart({
                'type': 'text',
                'text': 'Original task: fix the bug, only change app code.',
              }),
            ],
          ),
        ];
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
    wire.calls.add('prompt-native');
    prompts++;
    if (!failPrompt || acceptLostPrompt) {
      receipts[sessionId] = [
        ChatMessage(
          info: MessageInfo(id: messageId!, sessionId: sessionId, role: 'user'),
          parts: [
            ChatPart({'type': 'text', 'text': text}),
          ],
        ),
      ];
    }
    if (failPrompt) throw TimeoutException('lost prompt');
  }

  @override
  Future<ChatOptions> chatOptions({required String directory}) async {
    wire.calls.add('native-options');
    if (wire.failedPaths.contains('native-options')) {
      throw StateError('Fixture offline');
    }
    return const ChatOptions(
      models: [accountHandoffModel],
      defaultModel: accountHandoffModel,
    );
  }

  @override
  Future<ProviderCatalog> providerCatalog() async => ProviderCatalog.fromJson({
    'connected': wire.nativeLoggedIn ? ['paid'] : [],
    'all': [
      {
        'id': 'paid',
        'models': {
          'recent-model': {'name': 'Recent'},
        },
      },
    ],
  });
}

MultiAgentClient accountHandoffClient(
  AccountHandoffWire wire,
  AccountHandoffNativeClient native,
) => MultiAgentClient(
  opencode: native,
  bridge: wire,
  backends: {
    for (final backend in [AgentBackendId.claude, AgentBackendId.antigravity])
      backend: BridgeSessionClient(
        wire,
        backend,
        BridgeBackendInfo.fromJson({
          'id': backend.name,
          'installed': true,
          'loggedIn': true,
          'capabilities': {
            'sessions': true,
            'history': true,
            'prompt': true,
            'interrupt': true,
            'permissions': true,
            'archive': true,
            'forceArchive': wire.forceArchiveCapability,
            'models': backend == AgentBackendId.claude,
          },
        }),
      ),
  },
);
