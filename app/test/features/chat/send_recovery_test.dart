import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';

class _Wire extends RcBridgeClient {
  _Wire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture') {
    processSignals = true;
  }
  String? liveKind;
  bool probeFails = false;
  void Function()? onProbe;
  final notices = <String?>[];
  var blocked = 0;

  @override
  Future<BridgeSession> session(String id) async {
    onProbe?.call();
    if (probeFails) throw const RcBridgeException('probe_failed', 'Chưa rõ');
    return BridgeSession.fromJson({
      'id': id,
      'backend': 'opencode',
      'directory': '/project',
      'title': 'Test',
      'createdAt': '2026-12-07T00:00:00Z',
      'updatedAt': '2026-12-07T00:00:00Z',
      'status': 'idle',
      'liveOnTerminal': liveKind == 'interactive',
      'liveKind': liveKind,
    });
  }

  @override
  void reportRecoveryNotice(
    String backend,
    String sessionId, {
    String? promptId,
  }) {
    notices.add(promptId);
  }

  @override
  void reportSendBlocked(String sessionId) {
    blocked++;
  }
}

class _Native extends OpencodeClient {
  _Native() : super(baseUrl: Uri.parse('http://127.0.0.1:2'));
  List<OpencodeSession> rows = [
    const OpencodeSession(id: 'ses_root', directory: '/project'),
  ];
  final statuses = <String, OpencodeSessionStatus>{
    'ses_root': const OpencodeSessionStatus(type: 'busy'),
  };
  List<PendingRequest> permissions = [], questions = [];
  var aborts = 0, executions = 0, promptCalls = 0;
  Completer<void>? abortGate, abortStarted;
  bool abortFails = false, remainsBusy = false, promptFails = false;
  final ids = <String>{};
  @override
  Future<List<OpencodeSession>?> globalSessions() async => rows;
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => Map.of(statuses);
  @override
  Future<List<PendingRequest>> pendingPermissions({String? directory}) async =>
      permissions;
  @override
  Future<List<PendingRequest>> pendingQuestions({String? directory}) async =>
      questions;
  @override
  Future<MessagePage> messagePage(
    String sessionId, {
    required String directory,
    int? limit = 100,
    String? before,
  }) async => MessagePage(messages: []);
  @override
  Future<void> abort(String sessionId, {required String directory}) async {
    aborts++;
    if (abortStarted != null && !abortStarted!.isCompleted) abortStarted!.complete();
    await abortGate?.future;
    if (abortFails) throw OpencodeHttpException(500, 'POST', '/abort');
    if (!remainsBusy) {
      statuses[sessionId] = const OpencodeSessionStatus(type: 'idle');
    }
  }

  @override
  Future<void> promptWithAttachments(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
    List<ChatImageAttachment> attachments = const [],
  }) async {
    promptCalls++;
    if (promptFails) throw OpencodeHttpException(409, 'POST', '/prompt');
    if (ids.add(messageId!)) executions++;
  }
}

void main() {
  late _Wire wire;
  late _Native native;
  late MultiAgentClient client;
  late DateTime now;
  void seed() => client.observeOpenCodeSnapshot(
    sessions: native.rows,
    statuses: native.statuses,
  );
  Future<void> send() => client.promptWithAttachments(
    'ses_root',
    directory: '/project',
    text: 'next',
    messageId: 'same-id',
  );

  setUp(() {
    wire = _Wire();
    native = _Native();
    now = DateTime.utc(2026, 12, 7);
    client = MultiAgentClient(
      opencode: native,
      backends: {},
      bridge: wire,
      watchdogClock: () => now,
    );
    seed();
  });
  tearDown(() async {
    native.close();
    await wire.close();
  });

  test(
    'stalled OpenCode aborts before sending once with the same ID',
    () async {
      now = now.add(const Duration(minutes: 10));
      await send();
      await send();
      expect(native.aborts, 1);
      expect(native.executions, 1);
      expect(native.ids, {'same-id'});
      expect(wire.notices, ['same-id']);
    },
  );

  for (final kind in [
    'permission',
    'question',
    'child',
    'progress',
    'recent',
    'unknown',
    'probe',
  ]) {
    test(
      '$kind preserves the live or uncertain turn and the unsent message',
      () async {
        now = now.add(const Duration(minutes: 10));
        if (kind == 'permission') {
          native.permissions = [
            const PendingRequest(id: 'p', sessionId: 'ses_root'),
          ];
        }
        if (kind == 'question') {
          native.questions = [
            const PendingRequest(id: 'q', sessionId: 'ses_root'),
          ];
        }
        if (kind == 'child') {
          native.rows.add(
            const OpencodeSession(
              id: 'ses_child',
              parentId: 'ses_root',
              directory: '/project',
            ),
          );
          native.statuses['ses_child'] = const OpencodeSessionStatus(
            type: 'busy',
          );
        }
        if (kind == 'progress') {
          client.observeOpenCodeEvent(
            OpencodeEvent(
              type: 'message.part.delta',
              properties: {
                'sessionID': 'ses_root',
                'partID': 'part',
                'delta': 'new',
              },
            ),
          );
        }
        if (kind == 'recent') now = now.subtract(const Duration(minutes: 1));
        if (kind == 'unknown') {
          native.rows = [const OpencodeSession(id: 'ses_root')];
        }
        if (kind == 'probe') wire.probeFails = true;
        await expectLater(send(), throwsA(isA<Exception>()));
        expect(native.aborts, 0);
        expect(native.executions, 0);
        expect(wire.notices, isEmpty);
      },
    );
  }

  for (final kind in ['interactive', 'headless']) {
    test(
      '$kind keeps confirmation semantics and never aborts the owner',
      () async {
        now = now.add(const Duration(minutes: 10));
        wire.liveKind = kind;
        await expectLater(send(), throwsA(isA<OpencodeHttpException>()));
        expect(native.aborts, 0);
        expect(native.executions, 0);
        client = MultiAgentClient(
          opencode: native,
          backends: {},
          bridge: wire,
          confirmExternalSend: (_, _) async => true,
        );
        await send();
        expect(native.aborts, 0);
        expect(native.executions, 1);
      },
    );
  }

  test('abort failure or still-busy response does not send or loop', () async {
    now = now.add(const Duration(minutes: 10));
    native.abortFails = true;
    await expectLater(send(), throwsA(isA<OpencodeHttpException>()));
    expect(native.aborts, 1);
    expect(native.executions, 0);
    expect(wire.notices, isEmpty);
    native.abortFails = false;
    native.remainsBusy = true;
    await expectLater(send(), throwsA(isA<OpencodeHttpException>()));
    expect(native.aborts, 2);
    expect(native.executions, 0);
  });

  test('retry after caller timeout joins recovery instead of aborting or sending twice', () async {
    now = now.add(const Duration(minutes: 10));
    native.abortStarted = Completer<void>();
    native.abortGate = Completer<void>();
    final first = send();
    await native.abortStarted!.future;
    await expectLater(first.timeout(Duration.zero), throwsA(isA<TimeoutException>()));
    final retry = send();
    native.abortGate!.complete();
    await Future.wait([first, retry]);
    expect(native.aborts, 1);
    expect(native.promptCalls, 1);
    expect(native.executions, 1);
    expect(wire.notices, ['same-id']);
  });

  test(
    'progress during the final ownership probe cancels automatic abort',
    () async {
      now = now.add(const Duration(minutes: 10));
      var probes = 0;
      wire.onProbe = () {
        if (++probes != 2) return;
        client.observeOpenCodeEvent(
          OpencodeEvent(
            type: 'message.part.delta',
            properties: {
              'sessionID': 'ses_root',
              'partID': 'new-part',
              'delta': 'alive',
            },
          ),
        );
      };
      await expectLater(send(), throwsA(isA<OpencodeHttpException>()));
      expect(native.aborts, 0);
      expect(native.executions, 0);
    },
  );

  test(
    'failed send after recovery keeps the same message ID for explicit retry',
    () async {
      now = now.add(const Duration(minutes: 10));
      native.promptFails = true;
      await expectLater(send(), throwsA(isA<OpencodeHttpException>()));
      expect(native.aborts, 1);
      expect(wire.notices, isEmpty);
      native.promptFails = false;
      await send();
      expect(native.aborts, 1);
      expect(native.ids, {'same-id'});
      expect(wire.notices, ['same-id']);
    },
  );

  test('recovery notice clears the card and deduplicates HTTP and SSE by prompt ID', () {
    var state = ChatState(
      sessionId: 'ses_root',
      resumeBlocked: true,
      sessionError: 'old',
    );
    OpencodeEvent event(String promptId) => OpencodeEvent(
      type: 'session.recovered',
      properties: {
        'sessionID': 'ses_root',
        'promptId': promptId,
        'message': 'Đã bỏ lượt công cụ dở dang và gửi tin của bạn',
      },
    );
    state = apply(apply(state, event('one')), event('one'));
    expect(state.resumeBlocked, isFalse);
    expect(state.sessionError, isNull);
    expect(state.progressEntries, hasLength(1));
    state = apply(state, event('two'));
    expect(state.progressEntries, hasLength(2));
  });
}
import 'dart:async';
