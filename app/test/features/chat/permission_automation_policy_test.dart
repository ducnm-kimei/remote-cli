import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/features/chat/permission_automation_policy.dart';

class _PolicyWire extends RcBridgeClient {
  _PolicyWire() : super(baseUrl: Uri.parse('http://127.0.0.1:1'), password: '');
  final calls = <Map<String, dynamic>>[];
  String? reason;

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) async {
    expect(method, 'POST');
    expect(path, '/automation/evaluate');
    calls.add(body!);
    return {'decision': reason == null ? 'once' : 'ask', 'reason': reason};
  }
}

void main() {
  test('the app sends 047 shell inputs intact and displays only the bridge verdict', () async {
    final wire = _PolicyWire();
    addTearDown(wire.close);
    for (final command in [
      "cat <<'EOF'\nliteral git merge main\nEOF",
      r'echo $(git merge main)',
      'git merge main',
      r'eval "$UNKNOWN"',
      'read -s password',
      'while true; do ls',
      'cat <(ls)',
      'cat <(git merge topic)',
    ]) {
      for (final reason in <String?>[
        null,
        'lệnh merge — Auto merge đang tắt',
        'yêu cầu nhập mật khẩu/đăng nhập',
      ]) {
        wire.reason = reason;
        expect(
          await wire.permissionAutomationReason(
            backend: 'codex',
            sessionId: 'cdx:example',
            tool: 'bash',
            input: {'command': command},
          ),
          reason,
        );
        expect(wire.calls.last, {
          'session': {'backend': 'codex', 'id': 'cdx:example'},
          'tool': 'bash',
          'input': {'command': command},
        });
      }
    }
  });

  test(
    'Auto merge prompt instructions remain independent of permission approval',
    () {
      expect(promptWithAutoMerge('Làm tiếp', enabled: false), 'Làm tiếp');
      expect(
        promptWithAutoMerge('Làm tiếp', enabled: true),
        contains(autoMergeInstruction),
      );
    },
  );
}
