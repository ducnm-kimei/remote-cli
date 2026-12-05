import 'package:flutter/material.dart';
import 'package:remote_cli/core/agents/ios_browser.dart';

// Run once on an iOS simulator after verify: no accounts, credentials or PTY.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Kiểm tra mở Safari'))),
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    await Future<void>.delayed(const Duration(seconds: 1));
    IosBrowser.open(Uri.parse('https://example.com'));
    debugPrint('IOS_BROWSER_SMOKE: system browser dispatched');
  });
}
