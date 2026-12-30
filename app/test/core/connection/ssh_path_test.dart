import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/ssh_path.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';

class _CountedSsh extends FakeSshConnection {
  int closeCalls = 0;
  @override
  Future<void> close() async {
    closeCalls++;
    await super.close();
  }
}

Future<void> closePath(WidgetTester tester, SshPath path) async {
  await tester.runAsync(path.close);
}

void main() {
  late FakeSshConnection old;
  late SshPath path;
  late Completer<SshConnection> replacement;
  late ConnectionCancellation candidate;
  late List<SshPathEvent> events;
  var opens = 0;
  void setup() {
    opens = 0;
    old = FakeSshConnection()..onPing = () => Completer<void>().future;
    replacement = Completer<SshConnection>();
    events = [];
    path = SshPath(
      kind: SshPathKind.urgent,
      initial: old,
      connect: (cancellation) {
        opens++;
        candidate = cancellation;
        return replacement.future;
      },
      onChange: () {},
      onEvent: events.add,
    );
  }

  testWidgets('a network change takes two failed pings to swap the socket', (
    tester,
  ) async {
    setup();
    unawaited(path.verify('network_changed'));
    await tester.pump(SshPath.networkChangeTimeout);
    expect(opens, 0);
    await tester.pump(SshPath.networkChangeTimeout);
    expect(opens, 1);
    expect(old.closed, isFalse);
    await closePath(tester, path);
  });

  testWidgets('a second ping that answers keeps the old socket', (
    tester,
  ) async {
    setup();
    var pings = 0;
    old.onPing = () async {
      if (pings++ == 0) await Completer<void>().future;
    };
    unawaited(path.verify('network_changed'));
    await tester.pump(SshPath.networkChangeTimeout);
    await tester.pump();
    expect(opens, 0);
    expect(events.map((event) => event.reason), ['probe_ok']);
    await closePath(tester, path);
  });

  testWidgets('29s retains old; 30s races; 60s declares loss', (tester) async {
    setup();
    await tester.pump(const Duration(seconds: 10));
    expect(path.slow, isTrue);
    await tester.pump(const Duration(seconds: 19));
    expect(opens, 0);
    await tester.pump(const Duration(seconds: 1));
    // One last ping before racing.
    expect(opens, 0);
    await tester.pump(SshPath.verifyTimeout);
    expect(opens, 1);
    expect(old.closed, isFalse);
    expect(path.lost, isFalse);
    await tester.pump(const Duration(seconds: 29));
    expect(path.lost, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(path.lost, isTrue);
    expect(events.map((event) => event.reason), [
      'silent_30s',
      'replacement_timeout',
    ]);
    await closePath(tester, path);
  });

  testWidgets(
    'old receives at 45s, cancels candidate and closes its late result',
    (tester) async {
      setup();
      await tester.pump(const Duration(seconds: 30));
      await tester.pump(const Duration(seconds: 15));
      old.receiveBytes();
      expect(path.active, same(old));
      expect(candidate.isCancelled, isTrue);
      expect(path.slow, isFalse);
      final fresh = FakeSshConnection();
      replacement.complete(fresh);
      await tester.pump();
      expect(fresh.closed, isTrue);
      expect(old.closed, isFalse);
      expect(path.revision, 0);
      await closePath(tester, path);
    },
  );

  testWidgets('replacement first closes old and ignores its late bytes', (
    tester,
  ) async {
    setup();
    await tester.pump(const Duration(seconds: 30));
    await tester.pump(SshPath.verifyTimeout);
    final fresh = FakeSshConnection();
    replacement.complete(fresh);
    await tester.pump();
    expect(candidate.isCancelled, isFalse);
    expect(path.active, same(fresh));
    expect(old.closed, isTrue);
    path.received(old);
    expect(path.active, same(fresh));
    expect(path.revision, 1);
    await closePath(tester, path);
  });

  testWidgets(
    'a ping reply cannot cancel repair of confirmed broken forwarding',
    (tester) async {
      setup();
      path.replace('http_path_failed');
      old.receiveBytes();
      expect(candidate.isCancelled, isFalse);
      expect(old.closed, isFalse);
      final fresh = FakeSshConnection();
      replacement.complete(fresh);
      await tester.pump();
      expect(path.active, same(fresh));
      expect(old.closed, isTrue);
      expect(
        events.map((event) => event.reason),
        isNot(contains('old_recovered')),
      );
      await closePath(tester, path);
    },
  );

  testWidgets(
    'raw bytes trickle for 90s despite a hung ping, never reconnect',
    (tester) async {
      setup();
      for (var tick = 0; tick < 18; tick++) {
        await tester.pump(const Duration(seconds: 5));
        old.receiveBytes();
      }
      expect(opens, 0);
      expect(path.lost, isFalse);
      expect(path.slow, isFalse);
      await closePath(tester, path);
    },
  );

  testWidgets('network changes and socket close start immediately', (
    tester,
  ) async {
    setup();
    path.replace('network_changed');
    expect(opens, 1);
    old.ended.complete();
    await tester.pump();
    expect(opens, 2);
    expect(path.active, isNull);
    await closePath(tester, path);
  });

  testWidgets(
    'duplicate repairs coalesce and disconnect closes both handoff sockets',
    (tester) async {
      final old = _CountedSsh();
      final fresh = _CountedSsh();
      final opening = Completer<SshConnection>();
      final handoff = Completer<void>();
      var opens = 0;
      final path = SshPath(
        kind: SshPathKind.bulk,
        initial: old,
        connect: (_) {
          opens++;
          return opening.future;
        },
        beforeRetire: (_) => handoff.future,
        onChange: () {},
        onEvent: (_) {},
      );
      for (var retry = 0; retry < 50; retry++) {
        path.replace('http_path_failed');
      }
      expect(opens, 1);
      opening.complete(fresh);
      await tester.pump();
      expect(path.active, same(fresh));
      for (var retry = 0; retry < 50; retry++) {
        path.replace('http_path_failed');
      }
      expect(opens, 1);
      await closePath(tester, path);
      expect(old.closed, isTrue);
      expect(fresh.closed, isTrue);
      handoff.complete();
      await tester.pump();
      expect(old.closeCalls, 1);
      expect(fresh.closeCalls, 1);
    },
  );

  testWidgets('disconnect rejects and closes a late SSH replacement', (
    tester,
  ) async {
    setup();
    path.replace('http_path_failed');
    await closePath(tester, path);
    final fresh = FakeSshConnection();
    replacement.complete(fresh);
    await tester.pump();
    expect(old.closed, isTrue);
    expect(fresh.closed, isTrue);
  });

  testWidgets('failed bulk is optional and its retry cannot reset deadline', (
    tester,
  ) async {
    var attempts = 0;
    final bulk = SshPath(
      kind: SshPathKind.bulk,
      connect: (_) async {
        attempts++;
        throw StateError('unavailable');
      },
      onChange: () {},
      onEvent: (_) {},
    );
    bulk.startBulk();
    await tester.pump();
    for (var tick = 0; tick < 13; tick++) {
      await tester.pump(const Duration(seconds: 5));
    }
    expect(attempts, greaterThan(1));
    expect(bulk.lost, isFalse);
    expect(bulk.active, isNull);
    await closePath(tester, bulk);
  });
}
