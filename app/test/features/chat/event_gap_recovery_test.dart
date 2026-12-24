import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/agents/agent_backend_id.dart';
import 'package:remote_cli/core/agents/multi_agent_client.dart';
import 'package:remote_cli/core/bridge/bridge_session_client.dart';
import 'package:remote_cli/core/bridge/rc_bridge_client.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';

import '../../support/fake_bridge.dart';
import '../../support/fake_secure_store.dart';
import 'bridge_chat_test.dart' show until;

void main() {
  test('event gap fills every missed page, removes handled permission, keeps clients and drafts', () async {
    final fake = FakeBridge();
    await fake.start();
    const id = 'claude:${FakeBridge.sessionId}';
    const key = (serverId: 'server', sessionId: id);
    Map<String, dynamic> message(int index) => {
      'id': 'm$index',
      'role': 'assistant',
      'createdAt': DateTime.utc(2026, 12, 11, 0, 0, index).toIso8601String(),
      'parts': [
        {'id': 'p$index', 'type': 'text', 'text': 'Message $index'},
      ],
    };
    fake.history = [message(0)];
    fake.pending.add({
      'id': 'permission',
      'sessionId': FakeBridge.sessionId,
      'backend': 'claude',
      'tool': 'Read',
      'input': {},
      'createdAt': DateTime.utc(2026).toIso8601String(),
    });
    final adapter = BridgeSessionClient(
      fake.client,
      AgentBackendId.claude,
      BridgeBackendInfo.fromJson((fake.info['backends'] as List).first),
    );
    final client = MultiAgentClient(
      opencode: null,
      backends: {AgentBackendId.claude: adapter},
      bridge: fake.client,
    );
    final container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        laneClientProvider('server').overrideWithValue(client),
        autoSessionArchiveEnabledProvider.overrideWithValue(false),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await fake.close();
    });
    container.read(lanesControllerProvider('server'));
    await fake.connected.future;
    await until(
      () => container.read(lanesControllerProvider('server')).hasSnapshot,
    );
    final chat = container.listen(chatControllerProvider(key), (_, _) {});
    addTearDown(chat.close);
    await until(
      () => chat.read().messages.isNotEmpty && chat.read().requests.isNotEmpty,
    );
    final controller = container.read(chatControllerProvider(key).notifier);
    container.read(chatPreferencesProvider(key).notifier).draft('Giữ bản nháp');
    final listReads = fake.requests
        .where((request) => request == 'GET /sessions')
        .length;
    fake.client.onTransportFailure!();
    fake.pending.clear();
    fake.history = List.generate(66, message);
    fake.history[0]['parts'] = [
      {'id': 'p0', 'type': 'text', 'text': 'Message 0 missed tail'},
    ];
    // A live message from after the gap must not hide the intervening 65 rows.
    await fake.emit('message.created', message(65));
    await fake.emit('part.delta', {
      'messageId': 'm0',
      'partId': 'p0',
      'type': 'text',
      'delta': ' tail',
    });
    fake.client.onReconnect!();
    await until(
      () =>
          chat.read().messages.length == 66 &&
          chat.read().requests.isEmpty &&
          !chat.read().synchronizing,
    );
    expect(
      chat.read().messages.map((message) => message.info.id).toSet(),
      hasLength(66),
    );
    expect(chat.read().messages.first.text, 'Message 0 missed tail');
    await fake.emit('part.delta', {
      'messageId': 'm0',
      'partId': 'p0',
      'type': 'text',
      'delta': '!',
    });
    await until(() => chat.read().messages.first.text.endsWith('!'));
    expect(chat.read().messages.first.text, 'Message 0 missed tail!');
    expect(
      container.read(chatControllerProvider(key).notifier),
      same(controller),
    );
    expect(container.read(laneClientProvider('server')), same(client));
    expect(container.read(chatPreferencesProvider(key)).draft, 'Giữ bản nháp');
    expect(
      fake.requests.where((request) => request == 'GET /sessions').length,
      listReads,
    );
    expect(
      container.read(lanesControllerProvider('server')).permissions,
      isEmpty,
    );
  });
}
