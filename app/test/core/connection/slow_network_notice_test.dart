import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/connection/connection_status_widgets.dart';
import 'package:remote_cli/core/connection/ssh_path.dart';

void main() {
  testWidgets(
    'slow notice is small and keeps existing input and buttons usable',
    (tester) async {
      final input = TextEditingController(text: 'Bản nháp');
      addTearDown(input.dispose);
      var taps = 0;
      Future<void> show(ServerConnection connection) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                SlowNetworkNotice(connection: connection),
                TextField(controller: input),
                TextButton(
                  onPressed: () => taps++,
                  child: const Text('Duyệt quyền'),
                ),
              ],
            ),
          ),
        ),
      );
      await show(
        const ServerConnection(
          status: ConnectionStatus.ready,
          slowNetwork: true,
        ),
      );
      expect(find.text('mạng chậm'), findsOneWidget);
      await tester.tap(find.text('Duyệt quyền'));
      expect(taps, 1);
      expect(input.text, 'Bản nháp');
      await show(
        const ServerConnection(
          status: ConnectionStatus.ready,
          lostPaths: {SshPathKind.bulk},
        ),
      );
      expect(find.textContaining('Mất kết nối đường tải'), findsOneWidget);
      await tester.tap(find.text('Duyệt quyền'));
      expect(taps, 2);
      expect(input.text, 'Bản nháp');
    },
  );
}
