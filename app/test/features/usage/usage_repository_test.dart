import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/servers/server_repository.dart';
import 'package:remote_cli/features/usage/usage_repository.dart';
import 'package:remote_cli/features/usage/usage_summary.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_secure_store.dart';
import '../../support/server_fixtures.dart';

class _Source extends UsageSource {
  final failed = <String>{};
  final calls = <String>[];
  @override
  Future<List<UsageSession>> load(
    OpencodeClient client,
    String serverId,
  ) async {
    calls.add(serverId);
    if (failed.contains(serverId)) throw StateError('offline');
    return [
      UsageSession(
        serverId: serverId,
        id: 'same',
        model: (providerId: 'custom', modelId: 'gpt'),
        updatedAt: DateTime.now(),
        tokens: const UsageTokens(input: 1000),
      ),
    ];
  }
}

void main() {
  test(
    'loads raw GET /session totals and only verified Zen models are free',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final paths = <Uri>[];
      server.listen((request) async {
        paths.add(request.uri);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(
            request.uri.path == '/session'
                ? [
                    for (final provider in ['xingchi', 'opencode'])
                      {
                        'id': provider,
                        'model': {'providerID': provider, 'id': 'm'},
                        'tokens': {
                          'input': 42,
                          'cache': {'read': 12},
                        },
                        'cost': 0,
                        'time': {'updated': 1000},
                      },
                  ]
                : {
                    'all': [
                      for (final provider in ['xingchi', 'opencode'])
                        {
                          'id': provider,
                          'name': provider,
                          'models': {
                            'm': {
                              'cost': {'input': 0, 'output': 0},
                            },
                          },
                        },
                    ],
                  },
          ),
        );
        await request.response.close();
      });
      final rows = await const UsageSource().load(
        OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:${server.port}')),
        'mac',
      );
      expect(paths.first.path, '/session');
      expect(paths.first.queryParameters['scope'], 'global');
      expect(rows.first.tokens.total, 54);
      expect(rows.first.free, isFalse);
      expect(rows.last.free, isTrue);
      expect(
        rows.first.updatedAt,
        DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
      );
    },
  );

  test('cache survives restart and failed server refresh; prices use provider/model keys', () async {
    final store = FakeSecureStore();
    final source = _Source();
    final manager = FakeConnectionManager({
      'mac': const ServerConnection(status: ConnectionStatus.ready),
      'vps': const ServerConnection(status: ConnectionStatus.ready),
    })..clients.addAll({'mac': FakeChatClient(), 'vps': FakeChatClient()});
    ProviderContainer create() {
      final container = ProviderContainer(
        overrides: [
          secureStoreProvider.overrideWithValue(store),
          connectionManagerProvider.overrideWith(() => manager),
          usageSourceProvider.overrideWithValue(source),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    final container = create();
    for (final id in ['mac', 'vps']) {
      await container
          .read(serverRepositoryProvider.notifier)
          .save(testServer(id: id), secret: testPasswordSecret);
    }
    final repository = container.read(usageRepositoryProvider.notifier);
    await Future.wait([repository.refresh(), repository.refresh()]);
    expect(source.calls.length, 2);
    expect(
      container.read(usageRepositoryProvider).requireValue.sessions.length,
      2,
    );
    source.failed.add('vps');
    await repository.refresh();
    final data = container.read(usageRepositoryProvider).requireValue;
    expect(data.staleServers, ['vps']);
    expect(data.sessions.length, 2);
    const model = (providerId: 'xingchi', modelId: 'gpt');
    const price = UsagePrice(
      input: 2,
      output: 3,
      cacheRead: .1,
      cacheWrite: .5,
    );
    await container.read(usagePricesProvider.notifier).save(model, price);
    final restarted = create();
    expect(
      (await restarted.read(usageRepositoryProvider.future)).sessions.length,
      2,
    );
    final prices = await restarted.read(usagePricesProvider.future);
    expect(prices[usagePriceKey(model)]!.cacheRead, .1);
    expect(
      prices[usagePriceKey((providerId: 'other', modelId: 'gpt'))],
      isNull,
    );
  });
}
