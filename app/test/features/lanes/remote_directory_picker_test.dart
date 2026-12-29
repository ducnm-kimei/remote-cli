import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/lanes/remote_directory_picker.dart';

class _Shell implements RemoteExecutor {
  _Shell(this.home);
  final String home;

  @override
  Future<ExecResult> exec(
    String command, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final result = Process.runSync(
      '/bin/sh',
      ['-c', command],
      environment: {'HOME': home},
    );
    return ExecResult(
      stdout: result.stdout as String,
      stderr: result.stderr as String,
      exitCode: result.exitCode,
    );
  }
}

Future<void> _show(
  WidgetTester tester,
  RemoteExecutor? Function() executor,
) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = const Size(828, 1792);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    CupertinoApp(
      home: Builder(
        builder: (context) => CupertinoButton(
          child: const Text('Mở'),
          onPressed: () async {
            final path = await Navigator.push<String>(
              context,
              CupertinoPageRoute(
                fullscreenDialog: true,
                builder: (_) => RemoteDirectoryPicker(
                  initialPath: '/old',
                  executor: executor,
                ),
              ),
            );
            if (context.mounted) {
              Navigator.of(context).push(
                CupertinoPageRoute(builder: (_) => Text(path ?? 'Đã huỷ')),
              );
            }
          },
        ),
      ),
    ),
  );
  await tester.tap(find.text('Mở'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'browse real shell folders, toggle hidden and return exact path',
    (tester) async {
      final home = Directory.current.createTempSync('picker-');
      addTearDown(() => home.deleteSync(recursive: true));
      const name = r"Thư mục ' $(pwd)";
      final project = Directory('${home.path}/$name/Dự án')
        ..createSync(recursive: true);
      Directory('${home.path}/.hidden').createSync();
      File('${home.path}/notes.txt').createSync();
      await _show(tester, () => _Shell(home.path));
      expect(find.text('notes.txt'), findsNothing);
      expect(find.text('.hidden'), findsNothing);
      await tester.tap(find.text('Hiện mục ẩn'));
      await tester.pumpAndSettle();
      expect(find.text('.hidden'), findsOneWidget);
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dự án'));
      await tester.pumpAndSettle();
      expect(find.text('Không có thư mục con hiển thị.'), findsOneWidget);
      await tester.tap(find.text('Chọn'));
      await tester.pumpAndSettle();
      expect(find.text(project.path), findsOneWidget);
    },
  );

  testWidgets('manual input still works without SSH', (tester) async {
    await _show(tester, () => null);
    expect(find.text('Chưa kết nối SSH.'), findsOneWidget);
    await tester.enterText(find.byType(CupertinoTextField), '/new path');
    await tester.tap(find.text('Chọn'));
    await tester.pumpAndSettle();
    expect(find.text('/new path'), findsOneWidget);
  });
}
