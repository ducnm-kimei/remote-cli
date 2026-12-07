import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend.dart';
import 'package:remote_cli/core/agents/cli_login.dart';

void main() {
  final capture = Platform.environment['RC_LOGIN_URL_CAPTURE'];
  test(
    'real agy PTY captures reassemble with the production parser across packets',
    () {
      final captures = jsonDecode(File(capture!).readAsStringSync()) as List;
      expect(captures, hasLength(2));
      for (final row in captures.cast<Map>()) {
        final parts = (row['parts'] as List).cast<String>();
        final expected = parts.join();
        final output = LoginOutput(
          backendId: AgentBackendId.antigravity,
          ptyWidth: row['width'] as int,
        );
        final text =
            '${parts.join('\r\n')}\r\nThen paste the authorization code: ';
        for (var offset = 0; offset < text.length; offset += 13) {
          output.add(
            text.substring(offset, (offset + 13).clamp(0, text.length)),
          );
          expect(
            output.url == null || output.url.toString() == expected,
            isTrue,
          );
        }
        expect(output.url.toString() == expected, isTrue);
        expect(output.url!.queryParameters['response_type'], 'code');
        expect(
          isCompleteLoginUrl(
            output.url!,
            backendId: AgentBackendId.antigravity,
          ),
          isTrue,
        );
        expect(output.display, isNot(contains('client_id=')));
        expect(output.display, isNot(contains('code_challenge=')));
      }
    },
    skip: capture == null
        ? 'Set RC_LOGIN_URL_CAPTURE after survey_login_url.py'
        : false,
  );
}
