import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/notify/notification_action_dispatcher.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/pending_action_queue.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

import '../../support/fake_secure_store.dart';

void main() {
  late HttpServer server;
  late PendingActionQueue queue;
  late NotificationActionDispatcher dispatcher;
  late OpencodeClient client;
  late List<({String path, Object? body})> requests;
  late List<String> results;
  var ready = false;
  var statusCode = 200;
  PendingNotificationAction action(
    String id,
    NotificationKind kind,
    String value, {
    String serverId = 'server',
  }) => PendingNotificationAction(
    target: NotificationPayload(serverId: serverId, sessionId: 'lane'),
    kind: kind,
    requestId: id,
    directory: '/repo có dấu',
    value: value,
  );

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    requests = [];
    results = [];
    ready = true;
    statusCode = 200;
    server.listen((request) async {
      if (request.uri.path.startsWith('/permissions/')) {
        expect(request.uri.queryParameters, isEmpty);
      } else {
        expect(request.uri.queryParameters['directory'], '/repo có dấu');
      }
      requests.add((
        path: request.uri.path,
        body: jsonDecode(await utf8.decoder.bind(request).join()),
      ));
      request.response.statusCode = statusCode;
      request.response.write('true');
      await request.response.close();
    });
    client = OpencodeClient(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    queue = PendingActionQueue(FakeSecureStore());
    dispatcher = NotificationActionDispatcher(
      queue: queue,
      clientFor: (target) =>
          ready && target.serverId == 'server' ? client : null,
      onSent: (action) async => results.add('sent:${action.requestId}'),
      onExpired: (action) async => results.add('expired:${action.requestId}'),
      onFailure: (action) async => results.add('failed:${action.requestId}'),
    );
  });

  test('notification choices send precise API replies and clear their persisted actions', () async {
    for (final value in ['reject', 'once', 'always']) {
      await dispatcher.handle(
        action('per_$value', NotificationKind.permission, value),
      );
    }
    await dispatcher.handle(
      action('que_1', NotificationKind.question, 'Đồng ý'),
    );
    expect(requests.map((request) => request.path), [
      '/permission/per_reject/reply',
      '/permission/per_once/reply',
      '/permission/per_always/reply',
      '/question/que_1/reply',
    ]);
    expect(requests.map((request) => request.body), [
      {'reply': 'reject'},
      {'reply': 'once'},
      {'reply': 'always'},
      {
        'answers': [
          ['Đồng ý'],
        ],
      },
    ]);
    expect(await queue.read(), isEmpty);
    expect(results, [
      'sent:per_reject',
      'sent:per_once',
      'sent:per_always',
      'sent:que_1',
    ]);
  });

  test('offline queue drains when connected, isolates servers and ignores repeated tap', () async {
    ready = false;
    final first = action('p1', NotificationKind.permission, 'once');
    await dispatcher.handle(first);
    await queue.enqueue(
      action('p2', NotificationKind.permission, 'reject', serverId: 'other'),
    );
    expect(requests, isEmpty);
    ready = true;
    await dispatcher.drain();
    await dispatcher.handle(first);
    expect(requests, hasLength(1));
    expect((await queue.read()).single.target.serverId, 'other');
    expect(results, ['failed:p1', 'sent:p1']);
  });

  test('bridge 404 expires and 503 remains queued for retry', () async {
    final bridge = RcBridgeClient(baseUrl: client.baseUrl, password: 'fixture');
    addTearDown(bridge.close);
    final selected = BridgeSessionClient(
      bridge,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson({'id': 'claude', 'installed': true}),
    );
    dispatcher = NotificationActionDispatcher(
      queue: queue,
      clientFor: (target) =>
          target.backend == AgentBackendId.claude ? selected : null,
      onSent: (action) async => results.add('sent:${action.requestId}'),
      onExpired: (action) async => results.add('expired:${action.requestId}'),
      onFailure: (action) async => results.add('failed:${action.requestId}'),
    );
    PendingNotificationAction permission(String id) =>
        PendingNotificationAction(
          target: const NotificationPayload(
            serverId: 'server',
            sessionId: 'claude:lane',
            backend: AgentBackendId.claude,
          ),
          kind: NotificationKind.permission,
          requestId: 'claude:$id',
          directory: '/repo có dấu',
          value: 'reject',
        );
    statusCode = 404;
    await dispatcher.handle(permission('old'));
    expect(results, ['expired:claude:old']);
    expect(await queue.read(), isEmpty);
    statusCode = 503;
    await dispatcher.handle(permission('retry'));
    expect((await queue.read()).single.requestId, 'claude:retry');
    expect(results.last, 'failed:claude:retry');
    statusCode = 200;
    await dispatcher.drain();
    expect(results.last, 'sent:claude:retry');
    expect(await queue.read(), isEmpty);
    expect(requests.map((request) => request.path), [
      '/permissions/old/reply',
      '/permissions/retry/reply',
      '/permissions/retry/reply',
    ]);
    expect(
      requests.every(
        (request) => (request.body as Map)['decision'] == 'reject',
      ),
      isTrue,
    );
  });

  test(
    '404 expires once and is removed; network/server failure remains retryable',
    () async {
      statusCode = 404;
      await dispatcher.handle(action('old', NotificationKind.question, 'A'));
      expect(results, ['expired:old']);
      expect(await queue.read(), isEmpty);
      await dispatcher.drain();
      expect(requests, hasLength(1));
      statusCode = 503;
      await dispatcher.handle(
        action('retry', NotificationKind.permission, 'once'),
      );
      expect((await queue.read()).single.requestId, 'retry');
      expect(results.last, 'failed:retry');
      statusCode = 200;
      await dispatcher.drain();
      expect(await queue.read(), isEmpty);
      expect(results.last, 'sent:retry');
    },
  );
}
