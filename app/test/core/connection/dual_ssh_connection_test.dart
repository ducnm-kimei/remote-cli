import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

import '../../support/fake_ssh.dart';

class Wire implements SshForwardChannel {
  Wire(this.onRequest, {this.onDestroyed}) {
    input.stream.listen(onRequest);
  }
  final void Function(List<int>) onRequest;
  final void Function()? onDestroyed;
  final input = StreamController<List<int>>(sync: true);
  final output = StreamController<List<int>>(sync: true);
  bool closed = false;
  @override
  Stream<List<int>> get stream => output.stream;
  @override
  StreamSink<List<int>> get sink => input.sink;
  void respond(String body) {
    output.add(
      utf8.encode(
        'HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body',
      ),
    );
    unawaited(output.close());
  }

  void respondSse() => output.add(
    utf8.encode('HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n'),
  );

  @override
  void destroy() {
    if (closed) return;
    closed = true;
    onDestroyed?.call();
    if (!output.isClosed) unawaited(output.close());
  }
}

Future<SshForwardChannel> request(DualSshConnection ssh, String line) async {
  final channel = await ssh.forwardLocal('127.0.0.1', 4097);
  channel.sink.add(utf8.encode('$line HTTP/1.1\r\nHost: localhost\r\n\r\n'));
  return channel;
}

void main() {
  test('classifies bridge and native v1/v2 endpoints', () {
    for (final target in [
      '/events',
      '/global/event',
      '/api/event',
      '/permissions',
      '/permissions/p/reply',
      '/bypass-permissions',
      '/session/s/prompt_async',
      '/sessions/s/interrupt',
      '/api/session/s/permission/p/reply',
      '/api/session/s/form/q/reply',
    ]) {
      expect(urgentHttpRequest('POST', target), isTrue, reason: target);
    }
    for (final target in [
      '/sessions',
      '/sessions/disk',
      '/sessions/s/messages',
      '/session/s/message',
      '/api/session',
      '/api/session/s/message',
      '/accounts',
    ]) {
      expect(urgentHttpRequest('GET', target), isFalse, reason: target);
    }
  });

  testWidgets(
    'hung bulk does not queue permission; unavailable bulk falls back',
    (tester) async {
      final urgent = FakeSshConnection();
      final bulk = FakeSshConnection()..onPing = () => Completer<void>().future;
      var urgentRequests = 0;
      var bulkRequests = 0;
      urgent.forward = (_, _) async {
        late Wire wire;
        wire = Wire((_) {
          urgentRequests++;
          wire.respond('{}');
        });
        return wire;
      };
      bulk.forward = (_, _) async => Wire((_) {
        bulkRequests++;
      });
      final opening = Completer<SshConnection>();
      final ssh = DualSshConnection(
        initial: urgent,
        connect: (_) => opening.future,
        onChange: () {},
        onEvent: (_) {},
      );
      ssh.startBulk();
      final fallback = await request(ssh, 'GET /sessions');
      final fallbackResult = fallback.stream.toList();
      await tester.pump();
      expect(await tester.runAsync(() => fallbackResult), isNotEmpty);
      opening.complete(bulk);
      await tester.pump();
      final history = await request(ssh, 'GET /sessions/s/messages');
      final historyResult = history.stream.toList();
      await tester.pump();
      final permission = await request(ssh, 'POST /permissions/p/reply');
      final result = permission.stream.toList();
      await tester.pump();
      expect(await tester.runAsync(() => result), isNotEmpty);
      expect(urgentRequests, 2);
      expect(bulkRequests, 1);
      await tester.runAsync(ssh.close);
      await tester.runAsync(() => historyResult);
    },
  );

  test(
    'opens replacement SSE and waits for its response before retiring old SSE',
    () async {
      final old = FakeSshConnection();
      final fresh = FakeSshConnection();
      final events = <String>[];
      late Wire oldWire;
      late Wire newWire;
      old.forward = (_, _) async {
        oldWire = Wire((_) {
          events.add('old-request');
          oldWire.respondSse();
        }, onDestroyed: () => events.add('old-destroyed'));
        return oldWire;
      };
      fresh.forward = (_, _) async {
        newWire = Wire(
          (_) => events.add('new-request'),
          onDestroyed: () => events.add('new-destroyed'),
        );
        return newWire;
      };
      final replacement = Completer<SshConnection>();
      final ssh = DualSshConnection(
        initial: old,
        connect: (_) => replacement.future,
        onChange: () {},
        onEvent: (_) {},
      );
      final sse = await request(ssh, 'GET /global/event');
      final eventSubscription = sse.stream.listen((_) {});
      await Future<void>.delayed(Duration.zero);
      expect(events, ['old-request']);

      ssh.urgent.replace('network_changed');
      replacement.complete(fresh);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(events, contains('new-request'));
      expect(oldWire.closed, isFalse);

      events.add('new-response');
      newWire.respondSse();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(
        events.indexOf('new-request'),
        lessThan(events.indexOf('old-destroyed')),
      );
      expect(
        events.indexOf('new-response'),
        lessThan(events.indexOf('old-destroyed')),
      );
      expect(oldWire.closed, isTrue);

      await Future.wait([eventSubscription.cancel(), ssh.close()])
          .timeout(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'replays partial reads on bulk replacement without touching urgent',
    (tester) async {
      final urgent = FakeSshConnection();
      final bulk = FakeSshConnection()..onPing = () => Completer<void>().future;
      final fresh = FakeSshConnection();
      final gate = Completer<SshConnection>();
      var connects = 0;
      var urgentRequests = 0;
      urgent.forward = (_, _) async => Wire((_) {
        urgentRequests++;
      });
      bulk.forward = (_, _) async {
        late Wire wire;
        wire = Wire(
          (_) => wire.output.add(
            utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{'),
          ),
        );
        return wire;
      };
      fresh.forward = (_, _) async {
        late Wire wire;
        wire = Wire((_) => wire.respond('[]'));
        return wire;
      };
      final ssh = DualSshConnection(
        initial: urgent,
        connect: (_) => ++connects == 1 ? Future.value(bulk) : gate.future,
        onChange: () {},
        onEvent: (_) {},
      );
      ssh.startBulk();
      await tester.pump();
      final history = await request(ssh, 'GET /sessions/s/messages');
      final result = history.stream.expand((bytes) => bytes).toList();
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));
      await tester.pump(SshPath.verifyTimeout);
      gate.complete(fresh);
      await tester.pump();
      expect(
        utf8.decode((await tester.runAsync(() => result))!),
        endsWith('\r\n\r\n[]'),
      );
      expect(urgentRequests, 0);
      expect(urgent.closed, isFalse);
      expect(bulk.closed, isTrue);
      await tester.runAsync(ssh.close);
    },
  );

  testWidgets(
    'prompt during urgent switch is submitted once; permission is replayed',
    (tester) async {
      final old = FakeSshConnection();
      final fresh = FakeSshConnection();
      var prompts = 0;
      var replies = 0;
      Wire? sending;
      Future<SshForwardChannel> forward(bool replacement) async {
        late Wire wire;
        wire = Wire((bytes) {
          final text = utf8.decode(bytes);
          if (text.contains('/prompt ')) {
            prompts++;
            sending = wire;
          }
          if (text.contains('/reply ')) replies++;
          if (replacement) wire.respond('{}');
        });
        return wire;
      }

      old.forward = (_, _) => forward(false);
      fresh.forward = (_, _) => forward(true);
      final gate = Completer<SshConnection>();
      final ssh = DualSshConnection(
        initial: old,
        connect: (_) => gate.future,
        onChange: () {},
        onEvent: (_) {},
      );
      final prompt = await request(ssh, 'POST /sessions/s/prompt');
      final sent = prompt.stream.toList();
      final reply = await request(ssh, 'POST /permissions/p/reply');
      final replied = reply.stream.toList();
      await tester.pump();
      ssh.urgent.replace('network_changed');
      gate.complete(fresh);
      await tester.pump();
      expect(await tester.runAsync(() => replied), isNotEmpty);
      // The prompt in flight keeps its socket until the answer arrives.
      expect(old.closed, isFalse);
      sending!.respond('{}');
      expect(await tester.runAsync(() => sent), isNotEmpty);
      prompt.destroy();
      await tester.pump();
      expect(old.closed, isTrue);
      expect(prompts, 1);
      expect(replies, 2);
      await tester.runAsync(ssh.close);
    },
  );
}
