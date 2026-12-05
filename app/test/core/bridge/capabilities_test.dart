import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/models.dart';

void main() {
  test(
    'info keeps distinct capabilities and unknown login for each backend',
    () {
      final info = BridgeInfo.fromJson({
        'version': '1.0.0',
        'pid': 42,
        'backends': [
          {
            'id': 'claude',
            'installed': true,
            'loggedIn': true,
            'capabilities': {
              'stream': true,
              'resume': true,
              'permissions': true,
              'history': true,
              'permissionMode': 'interactive',
            },
          },
          {
            'id': 'antigravity',
            'installed': true,
            'version': '1.5.25',
            'capabilities': {
              'stream': true,
              'resume': true,
              'permissions': true,
              'history': true,
              'permissionMode': 'interactive',
              'futureFeature': true,
            },
          },
        ],
      });
      final claude = info.backends.first;
      final agy = info.backends.last;
      expect(claude.capabilities.permissions, isTrue);
      expect(agy.loggedIn, isNull);
      expect(agy.capabilities.stream, isTrue);
      expect(agy.capabilities.resume, isTrue);
      expect(agy.capabilities.permissions, isTrue);
      expect(agy.capabilities.history, isTrue);
      expect(agy.capabilities.permissionMode, 'interactive');
    },
  );

  test('headless fallback keeps configured rules without permission cards', () {
    final capabilities = BridgeCapabilities.fromJson({
      'stream': true,
      'resume': true,
      'permissions': false,
      'history': true,
      'permissionMode': 'configured-rules',
    });
    expect(capabilities.permissions, isFalse);
    expect(capabilities.permissionMode, 'configured-rules');
  });

  test(
    'older bridges and partial capabilities disable unadvertised features',
    () {
      final old = BridgeBackendInfo.fromJson({
        'id': 'claude',
        'installed': false,
      });
      expect(old.capabilities.stream, isFalse);
      expect(old.capabilities.resume, isFalse);
      expect(old.capabilities.permissions, isFalse);
      expect(old.capabilities.history, isFalse);
      expect(old.capabilities.permissionMode, isNull);
      final partial = BridgeCapabilities.fromJson({'history': true});
      expect(partial.history, isTrue);
      expect(partial.stream, isFalse);
    },
  );
}
