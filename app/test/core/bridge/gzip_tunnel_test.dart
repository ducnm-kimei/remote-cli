import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/connection/connection_forwarder.dart';
import 'package:remote_cli/core/connection/dual_ssh_connection.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';

import '../../support/fake_ssh.dart';
import '../connection/dual_ssh_connection_test.dart' show Wire;

void main() {
  test('bridge and native decode gzip through tunnel, including partial GET replay and POST', () async {
    final old = FakeSshConnection();
    final fresh = FakeSshConnection();
    final partial = Completer<void>();
    final payload = {
      'version': '1.6.4',
      'pid': 1,
      'backends': [],
      'healthy': true,
      'padding': 'Tiếng Việt' * 1000,
      'parents': [],
    };
    List<int> response(Map<String, Object> body) {
      final bytes = gzip.encode(utf8.encode(jsonEncode(body)));
      return [
        ...ascii.encode(
          'HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n'
          'Content-Type: application/json\r\nContent-Length: ${bytes.length}\r\n'
          'Connection: close\r\n\r\n',
        ),
        ...bytes,
      ];
    }

    old.forward = (_, _) async {
      late Wire wire;
      wire = Wire((bytes) {
        expect(
          ascii.decode(bytes).toLowerCase(),
          contains('accept-encoding: gzip'),
        );
        final raw = response({...payload, 'version': 'stale'});
        wire.output.add(raw.sublist(0, raw.length - 10));
        partial.complete();
      });
      return wire;
    };
    fresh.forward = (_, _) async {
      late Wire wire;
      wire = Wire((bytes) {
        expect(
          ascii.decode(bytes).toLowerCase(),
          contains('accept-encoding: gzip'),
        );
        wire.output.add(response(payload));
        unawaited(wire.output.close());
      });
      return wire;
    };
    final ssh = DualSshConnection(
      initial: old,
      connect: (_) async => fresh,
      onChange: () {},
      onEvent: (_) {},
    );
    final tunnel = ConnectionForwarder(ssh);
    final port = await tunnel.start(4097);
    final url = Uri.parse('http://127.0.0.1:$port');
    final bridge = RcBridgeClient(baseUrl: url, password: 'fixture');
    final native = OpencodeClient(baseUrl: url);
    addTearDown(() async {
      await bridge.close();
      native.close();
      await tunnel.close();
      await ssh.close();
    });
    final loading = bridge.info();
    await partial.future;
    // Let the routed channel retain the partial compressed bytes before replay.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    ssh.urgent.replace('network_changed');
    expect((await loading).version, '1.6.4');
    expect(await bridge.syncSessionTree({}, 'fixture'), isEmpty);
    expect((await native.health()).healthy, isTrue);
  });
}
