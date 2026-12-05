import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/features/servers/server_profile.dart';

import '../../support/server_fixtures.dart';

void main() {
  for (final authType in ServerAuthType.values) {
    test('JSON round trip preserves all fields for ${authType.name}', () {
      final profile = testServer(
        authType: authType,
        port: 2222,
        hostKeyFingerprint: 'SHA256:test-fingerprint',
      );
      final json =
          jsonDecode(jsonEncode(profile.toJson())) as Map<String, dynamic>;
      final restored = ServerProfile.fromJson(json);

      expect(restored.toJson(), profile.toJson());
      expect(restored.createdAt, profile.createdAt);
      expect(json['authType'], authType.name);
      expect(
        json.keys,
        unorderedEquals([
          'id',
          'name',
          'host',
          'port',
          'username',
          'authType',
          'hostKeyFingerprint',
          'createdAt',
          'enabledBackends',
          'hasSelectedBackends',
          'cliChoiceVersion',
        ]),
      );
    });
  }

  test('port defaults to 22 and fingerprint can be absent', () {
    final profile = testServer();
    final json = profile.toJson()
      ..remove('port')
      ..remove('hostKeyFingerprint');
    final restored = ServerProfile.fromJson(json);

    expect(profile.port, 22);
    expect(restored.port, 22);
    expect(restored.hostKeyFingerprint, isNull);
    expect(restored.toJson(), profile.toJson());
  });

  test('legacy profiles ask for CLI selection and retain enabled backends', () {
    final json = testServer().toJson()..remove('hasSelectedBackends');
    final restored = ServerProfile.fromJson(json);

    expect(restored.hasSelectedBackends, isFalse);
    expect(restored.enabledBackends, {AgentBackendId.opencode});
  });

  test('explicit CLI selection state is preserved', () {
    final json = testServer().toJson()..['hasSelectedBackends'] = true;

    expect(ServerProfile.fromJson(json).hasSelectedBackends, isTrue);
  });

  test('missing CLI choice version requires an explicit selection', () {
    final json = testServer().toJson()
      ..['hasSelectedBackends'] = true
      ..remove('cliChoiceVersion');
    final restored = ServerProfile.fromJson(json);

    expect(restored.hasSelectedBackends, isTrue);
    expect(restored.cliChoiceVersion, 0);
    expect(
      restored.withBackends({AgentBackendId.opencode}).cliChoiceVersion,
      1,
    );
    expect(restored.withHostKeyFingerprint('fingerprint').cliChoiceVersion, 0);
  });

  test('CLI choice survives JSON, TOFU and unknown future backend IDs', () {
    final selected = testServer().withBackends({
      AgentBackendId.claude,
      AgentBackendId.antigravity,
    });
    final restored = ServerProfile.fromJson({
      ...selected.toJson(),
      'enabledBackends': ['claude', 'antigravity', 'future-cli'],
    });
    expect(restored.enabledBackends, selected.enabledBackends);
    expect(restored.hasSelectedBackends, isTrue);
    expect(
      restored.withHostKeyFingerprint('fingerprint').enabledBackends,
      selected.enabledBackends,
    );
  });
}
