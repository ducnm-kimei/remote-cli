// Run with: dart --enable-vm-service=0 run test/core/opencode/ssh_smoke_metrics.dart
// Executes the existing real SSH smoke and observes its rc.connect diagnostics.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import '../../../tool/ssh_smoke.dart' as smoke;

Future<void> main() async {
  final service = await developer.Service.getInfo();
  final uri = service.serverUri;
  if (uri == null) throw StateError('Cần --enable-vm-service=0 để đo channel.');
  final socket = await WebSocket.connect(
    uri.replace(scheme: 'ws', path: '${uri.path}ws').toString(),
  );
  final listening = Completer<void>();
  final observed = Completer<void>();
  int? maximum;
  int? remaining;
  final subscription = socket.listen((data) {
    final message = jsonDecode(data as String) as Map<String, dynamic>;
    if (message['id'] == 'listen') {
      if (message['error'] != null) {
        listening.completeError(StateError('Không đăng ký được log VM.'));
      } else {
        listening.complete();
      }
    }
    final params = message['params'];
    if (params is! Map || params['streamId'] != 'Logging') return;
    final record = (params['event'] as Map)['logRecord'] as Map?;
    if (record == null) return;
    final logger = record['loggerName'] as Map?;
    if (logger?['valueAsString'] != 'rc.connect') return;
    final text = (record['message'] as Map?)?['valueAsString'] as String? ?? '';
    final match = RegExp(r'channelsMax=(\d+) channelsOpen=(\d+)')
        .firstMatch(text);
    if (match == null) return;
    final value = int.parse(match.group(1)!);
    if (maximum == null || value > maximum!) maximum = value;
    remaining = int.parse(match.group(2)!);
    if (!observed.isCompleted) observed.complete();
  });
  try {
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 'listen',
        'method': 'streamListen',
        'params': {'streamId': 'Logging'},
      }),
    );
    await listening.future.timeout(const Duration(seconds: 3));
    await smoke.main();
    await observed.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    stdout.writeln(
      maximum == null
          ? 'Không có số đo channel thật (chưa mở tunnel).'
          : 'SSH CHANNELS: max=$maximum; after close=$remaining',
    );
  } finally {
    await subscription.cancel();
    await socket.close();
    await developer.Service.controlWebServer(
      enable: false,
      silenceOutput: true,
    );
  }
}
