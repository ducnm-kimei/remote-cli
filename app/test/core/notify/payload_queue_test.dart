import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/pending_action_queue.dart';

import '../../support/fake_secure_store.dart';

const target = NotificationPayload(
  serverId: 'server / 1',
  sessionId: 'lane/#?',
);
PendingNotificationAction action(String id, {String value = 'once'}) =>
    PendingNotificationAction(
      target: target,
      kind: NotificationKind.permission,
      requestId: id,
      directory: '/project có dấu',
      value: value,
    );

void main() {
  test(
    'payload round trip, escaped route, lane/server grouping and invalid data',
    () {
      final decoded = NotificationPayload.decode(target.encode())!;
      expect(decoded.toJson(), {
        'serverId': 'server / 1',
        'sessionId': 'lane/#?',
      });
      expect(decoded.route, '/servers/server%20%2F%201/lanes/lane%2F%23%3F');
      expect(decoded.threadIdentifier, target.threadIdentifier);
      expect(
        const NotificationPayload(
          serverId: 'other',
          sessionId: 'lane/#?',
        ).threadIdentifier,
        isNot(target.threadIdentifier),
      );
      for (final encoded in [
        null,
        '',
        '{',
        '[]',
        '{}',
        '{"serverId":"x","sessionId":1}',
        '{"serverId":"","sessionId":"s"}',
      ]) {
        expect(NotificationPayload.decode(encoded), isNull);
      }
    },
  );

  test(
    'action round trip retains exact Unicode label, request and directory',
    () {
      final original = PendingNotificationAction(
        target: target,
        kind: NotificationKind.question,
        requestId: 'que/1',
        directory: '/project có dấu',
        value: 'Có / "đồng ý" ✅',
      );
      final decoded = PendingNotificationAction.decode(original.encode())!;
      expect(decoded.encode(), original.encode());
      expect(decoded.id, original.id);
      expect(decoded.id, inInclusiveRange(0, 0x7fffffff));
      final invalid = jsonDecode(action('p').encode()) as Map<String, dynamic>;
      for (final change in [
        {'value': 'yes'},
        {'kind': 'error'},
        {'requestId': ''},
        {'directory': ''},
      ]) {
        expect(
          PendingNotificationAction.decode(jsonEncode({...invalid, ...change})),
          isNull,
        );
      }
    },
  );

  test('concurrent enqueue/removal persists across queue instances and deduplicates taps', () async {
    final store = FakeSecureStore();
    final queue = PendingActionQueue(store);
    await Future.wait([
      queue.enqueue(action('p1')),
      queue.enqueue(action('p2')),
      queue.enqueue(action('p1', value: 'reject')),
    ]);
    expect((await queue.read()).map((item) => item.requestId), ['p1', 'p2']);
    expect((await queue.read()).first.value, 'once');
    final relaunched = PendingActionQueue(store);
    await relaunched.remove(action('p1'));
    expect((await relaunched.read()).single.requestId, 'p2');
    expect(store.values.containsKey('pending_actions.v1'), isTrue);
    await relaunched.remove(action('p2'));
    expect(await queue.read(), isEmpty);
  });

  test('failed persistence is reported and does not poison subsequent queue operations', () async {
    final store = FakeSecureStore()
      ..failNextWriteForKey = PendingActionQueue.storageKey;
    final queue = PendingActionQueue(store);
    await expectLater(queue.enqueue(action('p1')), throwsStateError);
    await queue.enqueue(action('p2'));
    expect((await queue.read()).single.requestId, 'p2');
    store.values[PendingActionQueue.storageKey] =
        '[{},${action('p2').encode()}]';
    expect((await queue.read()).single.requestId, 'p2');
  });
}
