import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';
import 'package:remote_cli/core/notify/progress_notifications.dart';

NotificationIntent progress(String session, String title, [String body = '']) =>
    NotificationIntent(
      kind: NotificationKind.progress,
      target: NotificationPayload(serverId: 'server', sessionId: session),
      title: title,
      body: body,
    );

void main() {
  test('per-lane batches keep latest step and completed detail; IDs match completion', () {
    final batch = ProgressNotifications();
    final first = progress('a', 'Bước 1/3');
    expect(batch.add(first), true);
    expect(
      batch.add(progress('a', 'Đã xong 1/3', '✓ Xong: Viết model')),
      false,
    );
    expect(batch.add(progress('a', 'Bước 2/3')), false);
    expect(batch.add(progress('b', 'Bước 1/2')), true);
    final latest = batch.take(first.target.threadIdentifier)!;
    expect(latest.title, 'Bước 2/3');
    expect(latest.body, '✓ Xong: Viết model');
    expect(latest.silent, true);
    final done = NotificationIntent(
      kind: NotificationKind.idle,
      target: first.target,
      title: '✅ Đã xong',
      body: '',
    );
    expect(done.id, latest.id);
    expect(done.target.threadIdentifier, latest.target.threadIdentifier);
    expect(done.silent, false);
    expect(progress('b', '').id, isNot(latest.id));
    expect(batch.take(first.target.threadIdentifier), isNull);
    batch.clear();
    expect(batch.take(progress('b', '').target.threadIdentifier), isNull);
  });
}
