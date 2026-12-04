import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/features/onboarding/onboarding_logic.dart';

import '../../support/fake_onboarding.dart';

void main() {
  test(
    'secrets in TOML, JSON, YAML, env, headers and curl retain exact values',
    () {
      final cases = {
        'api_key = "fixture with spaces"': 'fixture with spaces',
        '"access_token": "fixture-json"': 'fixture-json',
        "password: 'fixture-yaml'": 'fixture-yaml',
        'CLIENT_SECRET=fixture-env': 'fixture-env',
        "curl -H 'Authorization: Bearer fixture-header'": 'fixture-header',
        'Authorization: Basic Zml4dHVyZS1jcmVkZW50aWFsLW9ubHk=':
            'Basic Zml4dHVyZS1jcmVkZW50aWFsLW9ubHk=',
        'token = "sk-fake-1234567890abcdefghij"':
            'sk-fake-1234567890abcdefghij',
        'value: aabbccddeeff00112233445566778899':
            'aabbccddeeff00112233445566778899',
        'value: QWxhZGRpbjpvcGVuIHNlc2FtZUZpeHR1cmU=':
            'QWxhZGRpbjpvcGVuIHNlc2FtZUZpeHR1cmU=',
        'value: QWxhZG_RpbjpvcGVuIHNlc2FtZUZpeHR1cmU-':
            'QWxhZG_RpbjpvcGVuIHNlc2FtZUZpeHR1cmU-',
      };
      for (final entry in cases.entries) {
        final masked = SecretMasker.mask(entry.key);
        expect(masked.text, isNot(contains(entry.value)), reason: entry.key);
        expect(masked.secrets.values, contains(entry.value), reason: entry.key);
        expect(
          masked.secrets.values.any((value) => value.contains('<SECRET_')),
          isFalse,
        );
        expect(SecretMasker.mask(masked.text).text, masked.text);
      }
    },
  );

  test('overlapping and repeated secrets do not mask placeholders or lose JSON quoting', () {
    const secret = 'sk-fake-1234567890abcdefghij';
    final masked = SecretMasker.mask(
      '{"api_key":"$secret","authorization":"Bearer $secret"}',
    );
    expect(masked.secrets, {'<SECRET_1>': secret});
    expect(jsonDecode(masked.text), {
      'api_key': '<SECRET_1>',
      'authorization': 'Bearer <SECRET_1>',
    });
    expect(masked.redact('HTTP 401 $secret'), 'HTTP 401 <SECRET_1>');
  });

  test('URLs and model names are preserved', () {
    const source = '''base_url = "https://api.example-relay.test/v1/abcdefghijklmnopqrstuvwxyz0123456789"
model = "deepseek-v4.1-flash-free"
model = "some-long-provider-model-name-20261204"
model = "abcdefghijklmnopqrstuvwxyz0123456789"
http_headers = { "User-Agent" = "remote-cli" }
''';
    final masked = SecretMasker.mask(source);
    expect(masked.text, source);
    expect(masked.secrets, isEmpty);
  });

  test('existing placeholders cannot collide with newly detected secrets', () {
    final masked = SecretMasker.mask(
      'api_key = "fixture"\ntoken = "<SECRET_1>"',
    );
    expect(masked.secrets, {'<SECRET_2>': 'fixture'});
    expect(masked.text, contains('api_key = "<SECRET_2>"'));
    expect(masked.text, contains('token = "<SECRET_1>"'));
  });

  test('sensitive header names and custom credential values are masked', () {
    final headers = {
      'Authorization': 'Bearer fixture-auth',
      'x-api-key': 'fixture-x-api',
      'API_KEY': 'fixture-underscore',
      'api-key': 'fixture-api',
      'X-Access-Token': 'fixture-token',
      'Secret': 'fixture-secret',
      'PASSWORD': 'fixture-password',
      'Cookie': 'sid=fixture-cookie; path=/',
      'X-Session': 'fixture-session',
      'X-Signature': 'fixture-signature',
      'x-relay-key': 'fixture-relay',
      'X-Custom': 'sk-short-fixture',
      'X-Opaque': 'abcdefghijklmnopqr_9',
      'X-Bearer': 'Bearer fixture-custom',
      'User-Agent': 'opencode/2.4.4',
    };
    for (final source in [
      jsonEncode({'headers': headers}),
      'http_headers = { ${headers.entries.map((e) => '"${e.key}" = "${e.value}"').join(', ')} }',
      headers.entries.map((e) => '${e.key}: ${e.value}').join('\n'),
    ]) {
      final masked = SecretMasker.mask(source);
      for (final entry in headers.entries) {
        expect(masked.text, contains(entry.key));
        if (entry.key == 'User-Agent') {
          expect(masked.text, contains(entry.value));
        } else {
          expect(masked.text, isNot(contains(entry.value)), reason: entry.key);
        }
      }
      expect(SecretMasker.mask(masked.text).text, masked.text);
    }
  });

  test(
    'public config names do not exempt secret values inside header maps',
    () {
      for (final source in [
        '{"name":"public-provider-name","headers":{"name":"abcdefghijklmnopqrst"}}',
        'http_headers = { "name" = "abcdefghijklmnopqrst" }',
      ]) {
        final masked = SecretMasker.mask(source);
        expect(masked.text, isNot(contains('abcdefghijklmnopqrst')));
      }
    },
  );

  test('plain and curl cookie headers hide every cookie on the line', () {
    const cookie = 'sid=fixture-cookie; other=fixture-other';
    for (final source in ['Cookie: $cookie', "curl -H 'Cookie: $cookie'"]) {
      final masked = SecretMasker.mask(source);
      expect(masked.text, isNot(contains('fixture-cookie')));
      expect(masked.text, isNot(contains('fixture-other')));
      expect(masked.secrets.values, contains(cookie));
    }
  });

  test('error prefixes cannot hide nested header assignments', () {
    final masked = SecretMasker.mask(
      'HTTP 403: Cookie: sid=fixture-cookie; x-api-key: fixture-error; https://api.example/v1?key=fixture-query',
    );
    for (final value in [
      'sid=fixture-cookie',
      'fixture-error',
      'fixture-query',
    ]) {
      expect(masked.text, isNot(contains(value)));
    }
  });

  test('known keys are remembered before a server echoes them in an error', () {
    final initial = SecretMasker.mask(
      'https://api.example/v1',
      knownSecrets: ['fixture-changed-key'],
    );
    expect(initial.text, 'https://api.example/v1');
    expect(
      initial.redact('HTTP 403: fixture-changed-key'),
      'HTTP 403: <SECRET_1>',
    );
  });

  test('masking a response preserves a null API key placeholder', () {
    final response = assistantFixture.replaceFirst('"<SECRET_1>"', 'null');
    final masked = SecretMasker.mask(response);
    expect(
      AssistantProviderParser.parse(masked.text).apiKeyPlaceholder,
      isNull,
    );
    expect(masked.secrets, isEmpty);
  });

  test('base URL query credentials preserve the URL and other parameters', () {
    const url =
        'https://api.example-relay.test/v1?key=fixture-query&version=2&ToKeN=fixture%2Ftoken#docs';
    final masked = SecretMasker.mask(jsonEncode({'baseURL': url}));
    final safeUrl = (jsonDecode(masked.text) as Map)['baseURL'] as String;
    expect(
      safeUrl,
      'https://api.example-relay.test/v1?key=<SECRET_1>&version=2&ToKeN=<SECRET_2>#docs',
    );
    expect(masked.restore(safeUrl), url);
    expect(SecretMasker.mask(masked.text).text, masked.text);
  });

  test(
    'header and URL placeholders round-trip independently of the API key',
    () {
      const apiKey = 'fixture-primary';
      final initial = SecretMasker.mask('api_key = "$apiKey"');
      final value = jsonDecode(assistantFixture) as Map<String, dynamic>;
      value['baseURL'] =
          'https://api.example-relay.test/v1?key=fixture-query&v=1';
      final headers = <String, String>{
        'Authorization': 'Bearer $apiKey',
        'x-api-key': 'fixture-second-key',
        'Cookie': 'sid="fixture-cookie"; path=\\demo',
        'X-Custom': 'sk-short-fixture',
        'User-Agent': 'opencode/2.4.4',
      };
      value['headers'] = headers;
      final masked = SecretMasker.mask(
        jsonEncode(value),
        secrets: initial.secrets,
      );
      expect(masked.text, isNot(contains('fixture-query')));
      expect(masked.secrets['<SECRET_1>'], apiKey);
      final draft = AssistantProviderParser.parse(masked.text);
      final restored = draft.restoreProfile(masked);
      expect(restored.baseURL, value['baseURL']);
      expect(restored.headers, {
        ...headers,
        'Authorization': 'Bearer {file:~/.config/opencode/relay.key}',
      });
      expect(jsonEncode(restored.toJson()), isNot(contains('<SECRET_')));
      final safeUrl = draft.profile.baseURL
          .replaceAll('<', '%3C')
          .replaceAll('>', '%3E');
      expect(masked.restore(safeUrl), value['baseURL']);
    },
  );

  test(
    'repair errors keep a stable map for raw, JSON and URL encoded secrets',
    () {
      final initial = SecretMasker.mask('api_key = "fixture-primary"');
      final config = SecretMasker.mask(
        '{"headers":{"Cookie":"sid=fixture-cookie","X-Custom":"abcdefghijklmnopqr_9"},"baseURL":"https://api.example/v1?token=fixture-query"}',
        secrets: initial.secrets,
      );
      final error = SecretMasker.mask(
        'HTTP 403: sid=fixture-cookie; sid%3Dfixture-cookie; fixture-query; fixture-primary; {"x-signature":"fixture-new-error"}',
        secrets: config.secrets,
      );
      for (final secret in config.secrets.values) {
        expect(error.text, isNot(contains(secret)));
      }
      expect(error.text, isNot(contains('sid%3Dfixture-cookie')));
      expect(error.text, isNot(contains('fixture-new-error')));
      for (final entry in config.secrets.entries) {
        expect(error.secrets, containsPair(entry.key, entry.value));
      }
      expect(error.secrets.values, contains('fixture-new-error'));
      expect(
        SecretMasker.mask(error.text, secrets: error.secrets).text,
        error.text,
      );
    },
  );

  test('unknown header or URL placeholders cannot become provider values', () {
    final masked = SecretMasker.mask('api_key = "fixture-primary"');
    for (final field in ['headers', 'baseURL', 'apiKeyPlaceholder']) {
      final value = jsonDecode(assistantFixture) as Map<String, dynamic>;
      value[field] = switch (field) {
        'headers' => {'X-Custom': '<SECRET_99>'},
        'baseURL' => 'https://api.example/v1?key=%3CSECRET_99%3E',
        _ => '<SECRET_99>',
      };
      final draft = AssistantProviderParser.parse(jsonEncode(value));
      expect(() => draft.restoreProfile(masked), throwsFormatException);
    }
  });

  test('assistant JSON accepts fences, braces in strings and surrounding explanation', () {
    for (final response in [
      assistantFixture,
      '```json\n$assistantFixture\n```',
      'Đề xuất: $assistantFixture\nXong.',
    ]) {
      final draft = AssistantProviderParser.parse(response);
      expect(draft.profile.npm, '@ai-sdk/openai');
      expect(draft.apiKeyPlaceholder, '<SECRET_1>');
      expect(draft.profile.defaultModel, 'gpt-example');
    }
  });

  test(
    'assistant rejects malformed JSON, invalid schema and invented keys',
    () {
      for (final response in [
        'no json',
        '{"name":',
        '[]',
        '{}',
        assistantFixture.replaceFirst('@ai-sdk/openai', '@unsupported/sdk'),
        assistantFixture.replaceFirst('<SECRET_1>', 'invented-key'),
        assistantFixture.replaceFirst('["gpt-example"]', '[1]'),
      ]) {
        expect(
          () => AssistantProviderParser.parse(response),
          throwsFormatException,
          reason: response,
        );
      }
    },
  );

  test('auth prompts parse wire keys, option values and eq/neq conditions', () {
    final prompt = ProviderAuthPrompt.fromJson({
      'type': 'select',
      'key': 'deploymentType',
      'message': 'Deployment',
      'options': [
        {
          'label': 'GitHub Enterprise',
          'value': 'enterprise',
          'hint': 'Self hosted',
        },
      ],
      'when': {'key': 'kind', 'op': 'eq', 'value': 'custom'},
    });
    expect(prompt.key, 'deploymentType');
    expect(prompt.options.single.value, 'enterprise');
    expect(isAuthPromptVisible(prompt, {'kind': 'custom'}), isTrue);
    expect(isAuthPromptVisible(prompt, {'kind': 'public'}), isFalse);
    final neq = ProviderAuthPrompt.fromJson({
      'key': 'url',
      'when': {'key': 'kind', 'op': 'neq', 'value': 'public'},
    });
    expect(isAuthPromptVisible(neq, {'kind': 'custom'}), isTrue);
    expect(isAuthPromptVisible(neq, {'kind': 'public'}), isFalse);
  });

  test('headless retains original method index and hides browser fallback', () {
    final methods = [
      ProviderAuthMethod(type: 'api', label: 'API'),
      ProviderAuthMethod(type: 'oauth', label: 'ChatGPT (browser)'),
      ProviderAuthMethod(type: 'oauth', label: 'ChatGPT (headless)'),
      ProviderAuthMethod(type: 'oauth', label: 'Device code'),
    ];
    final preferred = preferredOAuthMethods(methods);
    expect(methods.indexOf(preferred.first), 2);
    expect(preferred.map((m) => m.label), [
      'ChatGPT (headless)',
      'Device code',
    ]);
    expect(preferredOAuthProviders(['other', 'github-copilot', 'openai']), [
      'openai',
      'github-copilot',
      'other',
    ]);
  });

  test(
    'device codes require a recognizable code instead of ordinary instructions',
    () {
      expect(findDeviceCode('Enter ABCD-EFGH at the URL'), 'ABCD-EFGH');
      expect(findDeviceCode('Mã: 12345678'), '12345678');
      expect(findDeviceCode('Please login to continue'), isNull);
    },
  );

  test(
    'free models require both prices to be zero and prefer known Zen IDs',
    () async {
      final catalog = await FakeOnboardingClient().providerCatalog();
      expect(catalog.freeModels.map((m) => m.model.id), [
        'big-pickle',
        'deepseek-v4.1-flash-free',
      ]);
      expect(
        chooseFreeZenModel(catalog.freeModels)!.model.id,
        'deepseek-v4.1-flash-free',
      );
      expect(chooseFreeZenModel([]), isNull);
    },
  );
}
