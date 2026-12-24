import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/features/chat/chat_reducer.dart';
import 'package:remote_cli/features/chat/chat_state.dart';
import 'package:remote_cli/features/lanes/session_tree_guard.dart';

class _Wire extends RcBridgeClient {
  _Wire()
    : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: 'fixture') {
    processSignals = true;
  }
  String? liveKind;
  bool probeFails = false;
  bool claimFails = false;
  Completer<void>? claimGate;
  void Function()? onProbe;
  final claims = <String>[];
  final notices = <String?>[];
  var blocked = 0, probes = 0;

  @override
  Future<void> markSessionInteractive(String id) async {
    claims.add(id);
    await claimGate?.future;
    if (claimFails) {
      throw const RcBridgeException('claim_failed', 'Chưa xác minh nguồn gốc');
    }
  }

  @override
  Future<BridgeSession> session(String id) async {
    probes++;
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
  Completer<void>? promptGate, promptStarted;
  bool abortFails = false, remainsBusy = false, promptFails = false;
  final ids = <String>{};
  final deliveries = <(String, String)>{};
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
    if (abortStarted != null && !abortStarted!.isCompleted) {
      abortStarted!.complete();
    }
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
    if (promptStarted != null && !promptStarted!.isCompleted) {
      promptStarted!.complete();
    }
    await promptGate?.future;
    if (promptFails) throw OpencodeHttpException(409, 'POST', '/prompt');
    if (messageId == null || deliveries.add((sessionId, messageId))) {
      executions++;
    }
    if (messageId != null) ids.add(messageId);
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
  Future<void> send({
    String sessionId = 'ses_root',
    String? messageId = 'same-id',
    bool textOnly = false,
  }) => textOnly
      ? client.promptAsync(
          sessionId,
          directory: '/project',
          text: 'next',
          messageId: messageId,
        )
      : client.promptWithAttachments(
          sessionId,
          directory: '/project',
          text: 'next',
          messageId: messageId,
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
      // Each send can repeat the idempotent interactive claim.
      expect(wire.claims, ['ses_root', 'ses_root']);
      expect(wire.notices, ['same-id']);
    },
  );

  for (final textOnly in [false, true]) {
    test(
      'interactive provenance is claimed before native delivery ($textOnly)',
      () async {
        now = now.add(const Duration(minutes: 10));
        wire.claimGate = Completer<void>();
        final pending = send(textOnly: textOnly);
        try {
          await Future<void>.delayed(Duration.zero);
          expect(wire.claims, ['ses_root']);
          expect(native.aborts, 1);
          expect(native.promptCalls, 0);
          expect(native.executions, 0);
        } finally {
          wire.claimGate!.complete();
          await pending;
        }
        expect(native.promptCalls, 1);
        expect(native.executions, 1);
        expect(wire.notices, ['same-id']);
      },
    );

    test(
      'failed provenance claim blocks delivery and allows explicit retry ($textOnly)',
      () async {
        now = now.add(const Duration(minutes: 10));
        wire.claimFails = true;
        await expectLater(
          send(textOnly: textOnly),
          throwsA(isA<RcBridgeException>()),
        );
        expect(wire.claims, ['ses_root']);
        expect(native.aborts, 1);
        expect(native.promptCalls, 0);
        expect(native.executions, 0);
        expect(wire.notices, isEmpty);
        wire.claimFails = false;
        await send(textOnly: !textOnly);
        expect(wire.claims, ['ses_root', 'ses_root']);
        expect(native.aborts, 1);
        expect(native.promptCalls, 1);
        expect(native.executions, 1);
        expect(wire.notices, ['same-id']);
      },
    );
  }

  test(
    'redecorating retains the warmed watchdog and recovery receipt',
    () async {
      now = now.add(const Duration(minutes: 10));
      final original = client;
      for (var reconnect = 0; reconnect < 2; reconnect++) {
        expect(
          guardSessionTransport(client, (_, _) async {
            throw StateError('Archive guard remains active');
          }),
          same(original),
        );
      }
      await send();
      expect(native.aborts, 1);
      expect(native.executions, 1);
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

  for (final textOnly in [false, true]) {
    test(
      'caller timeout during recovery shares delivery across prompt methods ($textOnly)',
      () async {
        now = now.add(const Duration(minutes: 10));
        native.abortStarted = Completer<void>();
        native.abortGate = Completer<void>();
        final first = send(textOnly: textOnly);
        await native.abortStarted!.future;
        await expectLater(
          first.timeout(Duration.zero),
          throwsA(isA<TimeoutException>()),
        );
        final retry = send(textOnly: !textOnly);
        await Future<void>.delayed(Duration.zero);
        expect(native.aborts, 1);
        expect(native.promptCalls, 0);
        expect(wire.probes, 2);
        native.abortGate!.complete();
        await Future.wait([first, retry]);
        expect(native.aborts, 1);
        expect(native.promptCalls, 1);
        expect(native.executions, 1);
        expect(wire.notices, ['same-id']);
      },
    );
  }

  test(
    'caller timeout while prompt is pending keeps retry in the same delivery',
    () async {
      now = now.add(const Duration(minutes: 10));
      native.promptStarted = Completer<void>();
      native.promptGate = Completer<void>();
      final first = send();
      await native.promptStarted!.future;
      // The native turn can already be running before its HTTP reply arrives.
      native.statuses['ses_root'] = const OpencodeSessionStatus(type: 'busy');
      await expectLater(
        first.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      final retry = send(textOnly: true);
      await Future<void>.delayed(Duration.zero);
      expect(native.aborts, 1);
      expect(native.promptCalls, 1);
      expect(wire.probes, 2);
      native.promptGate!.complete();
      await Future.wait([first, retry]);
      expect(native.executions, 1);
      expect(wire.notices, ['same-id']);
    },
  );

  for (final messageId in <String?>['second-id', null]) {
    test(
      'same-session sends wait for recovery and delivery ($messageId)',
      () async {
        now = now.add(const Duration(minutes: 10));
        native.abortStarted = Completer<void>();
        native.abortGate = Completer<void>();
        native.promptStarted = Completer<void>();
        native.promptGate = Completer<void>();
        final first = send();
        await native.abortStarted!.future;
        final second = send(messageId: messageId);
        final third = send(messageId: messageId);
        await Future<void>.delayed(Duration.zero);
        expect(native.aborts, 1);
        expect(native.promptCalls, 0);
        expect(wire.probes, 2);
        native.abortGate!.complete();
        await native.promptStarted!.future;
        await Future<void>.delayed(Duration.zero);
        expect(native.promptCalls, 1);
        expect(wire.probes, 2);
        native.promptGate!.complete();
        await Future.wait([first, second, third]);
        expect(native.aborts, 1);
        expect(native.promptCalls, messageId == null ? 3 : 2);
        expect(native.executions, messageId == null ? 3 : 2);
        expect(wire.notices, ['same-id']);
      },
    );
  }

  test('the same message ID in another session is independent', () async {
    now = now.add(const Duration(minutes: 10));
    native.abortStarted = Completer<void>();
    native.abortGate = Completer<void>();
    final first = send();
    await native.abortStarted!.future;
    try {
      await send(sessionId: 'ses_other').timeout(const Duration(seconds: 2));
      expect(native.promptCalls, 1);
      expect(native.executions, 1);
    } finally {
      native.abortGate!.complete();
      await first;
    }
    expect(native.aborts, 1);
    expect(native.promptCalls, 2);
    expect(native.executions, 2);
  });

  test('failed recovery after caller timeout releases delivery and queue reservations', () async {
    now = now.add(const Duration(minutes: 10));
    native.abortStarted = Completer<void>();
    native.abortGate = Completer<void>();
    native.abortFails = true;
    final first = send();
    await native.abortStarted!.future;
    await expectLater(
      first.timeout(Duration.zero),
      throwsA(isA<TimeoutException>()),
    );
    final retry = send();
    final second = send(messageId: 'second-id');
    final failures = Future.wait([
      for (final attempt in [first, retry, second])
        expectLater(attempt, throwsA(isA<OpencodeHttpException>())),
    ]);
    native.abortGate!.complete();
    await failures;
    expect(native.aborts, 2);
    expect(native.promptCalls, 0);
    expect(wire.notices, isEmpty);
    native.abortFails = false;
    await send();
    expect(native.aborts, 3);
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
