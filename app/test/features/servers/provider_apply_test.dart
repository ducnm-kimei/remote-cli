import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/servers/provider_apply.dart';

import '../../support/fake_provider_client.dart';
import '../../support/fake_ssh.dart';

const changes = [
  ProviderChange(
    providerKey: 'fixture-provider',
    shouldExist: true,
    modelIds: {'model'},
  ),
];

FakeSshConnection restartFixture(
  List<String> commands, {
  void Function()? onRestart,
  bool restartFails = false,
  bool healthTimesOut = false,
}) => FakeSshConnection()
  ..execHandler = (command) {
    commands.add(command);
    if (command == OpencodeBootstrap.restartCommand) {
      if (restartFails) {
        return execOutput('fixture-sensitive-output', exitCode: 1);
      }
      onRestart?.call();
    }
    if (command == OpencodeBootstrap.loginLookup) {
      return execOutput('/fixture/bin/opencode');
    }
    if (command == OpencodeBootstrap.healthCommand) {
      return healthTimesOut
          ? execOutput('', exitCode: 28)
          : execOutput('{"healthy":true,"version":"1.19.6"}\n200');
    }
    return execOutput('');
  };

void busy(FakeProviderClient client, [String id = 'attached']) {
  client.statuses['/fixture/project'] = {
    ...?client.statuses['/fixture/project'],
    id: const OpencodeSessionStatus(type: 'busy'),
  };
}

void main() {
  test('idle reload verifies immediately without restarting', () async {
    final client = FakeProviderClient();
    client.onDispose = () => client.providers['fixture-provider'] = {'model'};
    final commands = <String>[];
    final result = await const ProviderApplier().apply(
      client: client,
      ssh: restartFixture(commands),
      changes: changes,
    );
    expect(result.applied, isTrue);
    expect(client.disposeCalls, 1);
    expect(commands, isEmpty);
  });

  test(
    'idle server restarts once when reload does not expose a new provider',
    () async {
      final client = FakeProviderClient();
      final commands = <String>[];
      final result = await const ProviderApplier().apply(
        client: client,
        changes: changes,
        ssh: restartFixture(
          commands,
          onRestart: () {
            client.providers['fixture-provider'] = {'model'};
          },
        ),
      );
      expect(result.applied, isTrue);
      expect(client.disposeCalls, 1);
      expect(
        commands.where((c) => c == OpencodeBootstrap.restartCommand),
        hasLength(1),
      );
    },
  );

  for (final accept in [false, true]) {
    test(
      'busy apply ${accept ? 'requires explicit consent before reload and restart' : 'can be deferred without interruption'}',
      () async {
        final client = FakeProviderClient();
        busy(client);
        final commands = <String>[];
        var confirmations = 0;
        final result = await const ProviderApplier().apply(
          client: client,
          changes: changes,
          ssh: restartFixture(
            commands,
            onRestart: () {
              client.providers['fixture-provider'] = {'model'};
            },
          ),
          confirmInterruption: (activity) async {
            expect(client.disposeCalls, 0);
            expect(commands, isEmpty);
            expect(activity.count, 1);
            confirmations++;
            return accept;
          },
        );
        expect(confirmations, 1);
        expect(result.applied, accept);
        expect(client.disposeCalls, accept ? 1 : 0);
        expect(
          commands.where((c) => c == OpencodeBootstrap.restartCommand),
          hasLength(accept ? 1 : 0),
        );
      },
    );
  }

  test('new sessions during confirmation require updated consent', () async {
    final client = FakeProviderClient();
    busy(client);
    final counts = <int>[];
    final result = await const ProviderApplier().apply(
      client: client,
      changes: changes,
      confirmInterruption: (activity) async {
        counts.add(activity.count);
        if (counts.length == 1) {
          busy(client, 'new-session');
          return true;
        }
        return false;
      },
    );
    expect(counts, [1, 2]);
    expect(result.applied, isFalse);
    expect(client.disposeCalls, 0);
  });

  test(
    'unknown activity needs explicit consent and is checked again',
    () async {
      final client = FakeProviderClient()..failDiscovery = true;
      client.onDispose = () => client.providers['fixture-provider'] = {'model'};
      final deferred = await const ProviderApplier().apply(
        client: client,
        changes: changes,
      );
      expect(deferred.applied, isFalse);
      expect(client.disposeCalls, 0);
      var confirmations = 0;
      final applied = await const ProviderApplier().apply(
        client: client,
        changes: changes,
        confirmInterruption: (activity) async {
          expect(activity.complete, isFalse);
          confirmations++;
          return true;
        },
      );
      expect(applied.applied, isTrue);
      expect(confirmations, 1);
      expect(client.disposeCalls, 1);
    },
  );

  test(
    'Apply when sessions have become idle proceeds without a confirmation',
    () async {
      final client = FakeProviderClient();
      busy(client);
      final saved = await const ProviderApplier().apply(
        client: client,
        changes: changes,
      );
      expect(saved.applied, isFalse);
      client.statuses.clear();
      client.onDispose = () => client.providers['fixture-provider'] = {'model'};
      final applied = await const ProviderApplier().apply(
        client: client,
        changes: saved.changes,
        confirmInterruption: (_) async =>
            fail('Idle server must not need consent'),
      );
      expect(applied.applied, isTrue);
    },
  );

  test(
    'rechecks activity before restart if a session starts after reload',
    () async {
      final client = FakeProviderClient();
      client.onDispose = () => busy(client);
      final commands = <String>[];
      final result = await const ProviderApplier().apply(
        client: client,
        ssh: restartFixture(commands),
        changes: changes,
      );
      expect(client.disposeCalls, 1);
      expect(result.applied, isFalse);
      expect(result.activity.count, 1);
      expect(commands, isEmpty);
    },
  );

  for (final step in [
    ProviderApplyStep.restart,
    ProviderApplyStep.start,
    ProviderApplyStep.verify,
  ]) {
    test('$step failure says saved and does not leak command output', () async {
      final client = FakeProviderClient();
      final commands = <String>[];
      await expectLater(
        const ProviderApplier().apply(
          client: client,
          changes: changes,
          ssh: restartFixture(
            commands,
            restartFails: step == ProviderApplyStep.restart,
            healthTimesOut: step == ProviderApplyStep.start,
          ),
        ),
        throwsA(
          isA<ProviderApplyException>()
              .having((e) => e.step, 'failed step', step)
              .having((e) => e.message, 'saved config', contains('đã được ghi'))
              .having(
                (e) => e.message,
                'safe error',
                isNot(contains('fixture-sensitive')),
              ),
        ),
      );
      expect(
        commands.where((c) => c == OpencodeBootstrap.restartCommand),
        hasLength(1),
      );
    });
  }

  test(
    'verification request failure reports saved config and verify step',
    () async {
      final client = FakeProviderClient()..failVerification = true;
      await expectLater(
        const ProviderApplier().apply(client: client, changes: changes),
        throwsA(
          isA<ProviderApplyException>()
              .having((e) => e.step, 'step', ProviderApplyStep.verify)
              .having((e) => e.message, 'saved', contains('đã được ghi')),
        ),
      );
    },
  );

  for (final failDispose in [false, true]) {
    test('removed auth still connected via env/config is not a failure '
        '(${failDispose ? 'restart once' : 'reload only'})', () async {
      final client = FakeProviderClient()
        ..failDispose = failDispose
        ..connected.add('fixture-provider');
      final commands = <String>[];
      final result = await const ProviderApplier().apply(
        client: client,
        ssh: restartFixture(commands),
        changes: const [
          ProviderChange(
            providerKey: 'fixture-provider',
            shouldExist: false,
            auth: true,
          ),
        ],
      );
      expect(result.applied, isTrue);
      expect(
        commands.where((c) => c == OpencodeBootstrap.restartCommand),
        hasLength(failDispose ? 1 : 0),
      );
    });
  }

  test('unsupported disposal keeps the guarded restart fallback', () async {
    final client = FakeProviderClient()..failDispose = true;
    final commands = <String>[];
    final result = await const ProviderApplier().apply(
      client: client,
      changes: changes,
      ssh: restartFixture(
        commands,
        onRestart: () {
          client.providers['fixture-provider'] = {'model'};
        },
      ),
    );
    expect(result.applied, isTrue);
    expect(
      commands.where((c) => c == OpencodeBootstrap.restartCommand),
      hasLength(1),
    );
  });
}
