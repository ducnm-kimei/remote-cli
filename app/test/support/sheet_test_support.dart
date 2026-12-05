import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/ui/theme/ios_theme.dart';

final sixtyModels = List.generate(
  60,
  (index) => ChatModel(
    providerId: index < 30 ? 'opencode' : 'private-provider',
    modelId: index == 0
        ? 'model-00-free-with-a-long-identifier-for-mobile-layout'
        : 'model-${index.toString().padLeft(2, '0')}-free',
    name: index == 0
        ? 'Model 00 — mô hình suy luận với tên rất dài trên màn hình nhỏ'
        : 'Model ${index.toString().padLeft(2, '0')}',
  ),
);

Future<void> loadSheetTestFonts() async {
  final bytes = ByteData.sublistView(
    await File('test/features/chat/goldens/Roboto.ttf').readAsBytes(),
  );
  for (final family in [
    'Roboto',
    'CupertinoSystemText',
    'CupertinoSystemDisplay',
  ]) {
    await (FontLoader(family)..addFont(Future.value(bytes))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
}

void usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetViewPadding);
  addTearDown(tester.view.resetPadding);
  addTearDown(tester.view.resetViewInsets);
}

void setSheetKeyboard(WidgetTester tester, double bottom) {
  tester.view.viewInsets = FakeViewPadding(bottom: bottom);
  tester.view.padding = FakeViewPadding(top: 47, bottom: bottom == 0 ? 34 : 0);
}

class SheetTestApp extends StatelessWidget {
  const SheetTestApp({super.key, required this.home});

  final Widget home;

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: IosTheme.material(Brightness.light),
    builder: (context, child) {
      final keyboard = MediaQuery.viewInsetsOf(context).bottom;
      return RepaintBoundary(
        key: const ValueKey('sheet-test-capture'),
        child: Stack(
          children: [
            child!,
            if (keyboard > 0)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: keyboard,
                child: IgnorePointer(
                  child: ColoredBox(
                    color: const Color(0xFFD1D3D9),
                    child: Center(
                      child: Text(
                        'Bàn phím mô phỏng · ${keyboard.round()} pt',
                        style: const TextStyle(
                          fontFamily: 'Roboto',
                          fontSize: 16,
                          color: Color(0xFF3C3C43),
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    },
    home: home,
  );
}
