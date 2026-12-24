import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/models.dart';
import 'package:remote_cli/core/storage/assistant_response_store.dart';

import '../../support/fake_secure_store.dart';

void main() {
  test('restart retains identity, original clock, fallback creation and bounded lookup revision', () async {
    final storage = FakeSecureStore();
    final store = AssistantResponseStore(storage);
    final first = AssistantResponse(id: 'first', at: DateTime.utc(2026));
    await store.record(
      'server',
      'session',
      response: first,
      createdAt: DateTime.utc(2025),
      inspectedVersion: 'v1',
    );
    await store.record(
      'server',
      'session',
      response: AssistantResponse(id: 'first', at: DateTime.utc(2027)),
      createdAt: DateTime.utc(2027),
    );
    final restarted = AssistantResponseStore(storage);
    final cache = await restarted.load('server');
    expect(cache['session']!.response!.at, first.at);
    expect(cache['session']!.createdAt, DateTime.utc(2025));
    expect(cache['session']!.inspectedVersion, 'v1');
    await restarted.record(
      'server',
      'session',
      response: AssistantResponse(id: 'stale', at: DateTime.utc(2025)),
    );
    expect(cache['session']!.response!.id, 'first');
    await restarted.record(
      'server',
      'session',
      response: AssistantResponse(id: 'second', at: DateTime.utc(2028)),
    );
    expect(
      (await AssistantResponseStore(
        storage,
      ).load('server'))['session']!.response!.id,
      'second',
    );
    final replay = AssistantResponseStore(storage);
    await replay.record(
      'server',
      'session',
      response: AssistantResponse(id: 'first', at: DateTime.utc(2029)),
    );
    expect((await replay.load('server'))['session']!.response!.id, 'second');
    expect(await restarted.load('other-server'), isEmpty);
  });
}
