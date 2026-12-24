import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/bridge/models.dart';
import 'package:remote_cli/core/opencode/request_failure.dart';

void main() {
  test('Codex compatibility failure preserves the safe reason and status', () {
    final failure = OpencodeRequestFailure.from(
      const RcBridgeException(
        'codex_protocol_unsupported',
        'raw server details',
        status: 502,
      ),
      endpoint: 'POST /session',
    );

    expect(failure.description, 'Giao thức Codex chưa được hỗ trợ');
    expect(failure.statusCode, 502);
    expect(failure.toString(), isNot(contains('raw server details')));
  });
}
