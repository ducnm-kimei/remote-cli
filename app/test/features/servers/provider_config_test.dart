import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/bootstrap.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/servers/provider_config.dart';
import 'package:remote_cli/features/servers/provider_profile.dart';

import '../../support/fake_ssh.dart';
import '../../support/fake_provider_client.dart';

ProviderProfile profile({bool setAsDefault = false}) => ProviderProfile(
  id: 'profile-id',
  name: 'Xingchi',
  providerKey: 'xingchi',
  npm: ProviderNpm.openaiCompatible.packageName,
  baseURL: 'https://api.example/v1',
  models: const ['gpt-6.1-sol', 'gpt-mini'],
  defaultModel: setAsDefault ? 'gpt-6.1-sol' : null,
  headers: const {'User-Agent': 'opencode/2.4.4'},
  setAsDefault: setAsDefault,
);

void main() {
  for (final removing in [false, true]) {
    test('${removing ? 'remove' : 'install'} never disposes or restarts while another directory is busy', () async {
      final client = FakeProviderClient()
        ..globalList = const [
          OpencodeSession(id: 'cli-attach', directory: '/fixture/other'),
        ]
        ..statuses['/fixture/other'] = {
          'cli-attach': const OpencodeSessionStatus(type: 'busy'),
        };
      final commands = <String>[];
      final ssh = FakeSshConnection()
        ..sftp = (FakeRemoteSftp()
          ..files['/fixture/.config/opencode/opencode.json'] =
              '{"provider":{"xingchi":{"name":"Old"}}}'
          ..files['/fixture/.config/opencode/xingchi.key'] = 'fixture-old')
        ..execHandler = (command) {
          commands.add(command);
          if (command == 'printf %s "\$HOME"') return execOutput('/fixture');
          if (command == OpencodeBootstrap.restartCommand) {
            if (removing) {
              client.providers.clear();
            } else {
              client.providers['xingchi'] = profile().models.toSet();
            }
          }
          if (command == OpencodeBootstrap.loginLookup) {
            return execOutput('/fixture/bin/opencode');
          }
          if (command == OpencodeBootstrap.healthCommand) {
            return execOutput('{"healthy":true,"version":"1.19.6"}\n200');
          }
          return execOutput('');
        };
      if (removing) client.providers['xingchi'] = profile().models.toSet();
      final installer = ProviderInstaller();
      if (removing) {
        await installer.remove(ssh: ssh, client: client, providerKey: 'xingchi');
      } else {
        await installer.install(
          ssh: ssh,
          client: client,
          profile: profile(),
          secret: 'fixture-new',
        );
      }
      expect(client.disposeCalls, 0);
      expect(commands, isNot(contains(OpencodeBootstrap.restartCommand)));
    });
  }

  test('installs provider while preserving unrelated config and providers', () {
    final source = <String, dynamic>{
      'model': 'other/model',
      'theme': 'dark',
      'provider': {
        'other': {'name': 'Keep'},
        'xingchi': {'name': 'Old'},
      },
    };

    final merged = ProviderConfigMerger.install(source, profile());
    expect(merged['model'], 'other/model');
    expect(merged['theme'], 'dark');
    expect(merged['provider']['other'], {'name': 'Keep'});
    expect(merged['provider']['xingchi']['npm'], '@ai-sdk/openai-compatible');
    expect(
      merged['provider']['xingchi']['options']['apiKey'],
      '{file:~/.config/opencode/xingchi.key}',
    );
    expect(merged['provider']['xingchi']['models'].keys.toSet(), {
      'gpt-6.1-sol',
      'gpt-mini',
    });
    expect(merged['provider']['xingchi']['options']['headers'], {
      'User-Agent': 'opencode/2.4.4',
    });
    expect(source['provider']['xingchi'], {'name': 'Old'});
  });

  test('sets model only when the selected profile requests it', () {
    final config = {'model': 'keep/me'};
    expect(ProviderConfigMerger.install(config, profile())['model'], 'keep/me');
    expect(
      ProviderConfigMerger.install(
        config,
        profile(setAsDefault: true),
      )['model'],
      'xingchi/gpt-6.1-sol',
    );
  });

  test('removes only the requested provider and preserves all other keys', () {
    final config = <String, dynamic>{
      'model': 'xingchi/gpt-6.1-sol',
      'other': true,
      'provider': {
        'xingchi': {'name': 'Xingchi'},
        'other': {'name': 'Other'},
      },
    };
    final removed = ProviderConfigMerger.remove(config, 'xingchi');
    expect(removed['model'], 'xingchi/gpt-6.1-sol');
    expect(removed['other'], true);
    expect(removed['provider'], {
      'other': {'name': 'Other'},
    });
  });

  test('rejects comments and non-object JSON without merging', () {
    expect(
      () => ProviderConfigMerger.decode('{ // comment\n "model": "x" }'),
      throwsFormatException,
    );
    expect(() => ProviderConfigMerger.decode('[]'), throwsFormatException);
  });

  test('validates provider keys and header names and values', () {
    expect(profile().validate(), isNull);
    expect(
      profile().copyWithForTest(providerKey: 'Xingchi').validate(),
      isNotNull,
    );
    expect(
      profile().copyWithForTest(headers: const {'bad name': 'x'}).validate(),
      isNotNull,
    );
    expect(
      profile().copyWithForTest(headers: const {'X-Token': 'a\nb'}).validate(),
      isNotNull,
    );
  });

  test(
    'fetches models over SSH and passes bearer credential through stdin',
    () async {
      final ssh = FakeSshConnection()
        ..execHandler = (_) =>
            execOutput('{"data":[{"id":"model-b"},{"id":"model-a"}]}');
      final models = await ProviderInstaller().fetchModels(
        ssh,
        profile(),
        'fixture-value',
      );
      expect(models, ['model-a', 'model-b']);
      expect(ssh.streamedCommand, contains('--config -'));
      expect(ssh.streamedCommand, isNot(contains('fixture-value')));
      expect(utf8.decode(ssh.streamedInput!), contains('Bearer fixture-value'));
    },
  );

  test(
    'fetch models reports HTTP status without echoing the response or secret',
    () async {
      final ssh = FakeSshConnection()
        ..execHandler = (_) =>
            execOutput('fixture-sensitive-response\nREMOTE_CLI_HTTP:403');
      await expectLater(
        ProviderInstaller().fetchModels(ssh, profile(), 'fixture-value'),
        throwsA(
          isA<StateError>()
              .having((e) => e.message, 'status', contains('HTTP 403'))
              .having(
                (e) => e.message,
                'safe error',
                isNot(contains('fixture-sensitive')),
              ),
        ),
      );
    },
  );

  test('header file reference resolves only in SSH request stdin', () async {
    final ssh = FakeSshConnection()
      ..execHandler = (_) =>
          execOutput('{"data":[{"id":"model"}]}\nREMOTE_CLI_HTTP:200');
    final referenceProfile = profile().copyWithForTest(
      headers: {'X-Api-Key': '{file:~/.config/opencode/xingchi.key}'},
    );
    await ProviderInstaller().fetchModels(
      ssh,
      referenceProfile,
      'fixture-value',
    );
    expect(
      utf8.decode(ssh.streamedInput!),
      contains('X-Api-Key: fixture-value'),
    );
    expect(referenceProfile.headers['X-Api-Key'], contains('{file:'));
    expect(ssh.streamedCommand, isNot(contains('fixture-value')));
  });
}

extension _ProviderProfileTestCopy on ProviderProfile {
  ProviderProfile copyWithForTest({
    String? providerKey,
    Map<String, String>? headers,
  }) => ProviderProfile(
    id: id,
    name: name,
    providerKey: providerKey ?? this.providerKey,
    npm: npm,
    baseURL: baseURL,
    models: models,
    defaultModel: defaultModel,
    headers: headers ?? this.headers,
    setAsDefault: setAsDefault,
  );
}
