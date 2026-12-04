import 'dart:io';

// Run the real Riverpod/Flutter controllers in flutter_tester rather than
// reimplementing the reconnect state machine in a standalone Dart script.
Future<void> main(List<String> arguments) async {
  final app = File.fromUri(Platform.script).parent.parent;
  final process = await Process.start(
    'flutter',
    [
      'test',
      '--no-pub',
      '--reporter',
      'expanded',
      'tool/reconnect_smoke_test.dart',
    ],
    workingDirectory: app.path,
    environment: {
      if (arguments.contains('--observe-heartbeat'))
        'RC_OBSERVE_HEARTBEAT': '1',
    },
    mode: ProcessStartMode.inheritStdio,
  );
  exitCode = await process.exitCode;
}
