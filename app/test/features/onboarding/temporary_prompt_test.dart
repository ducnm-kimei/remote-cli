import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_registry.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/onboarding/temporary_prompt.dart';

import '../../support/fake_onboarding.dart';

void main() {
  const runner = TemporaryPromptRunner(
    timeout: Duration(seconds: 1),
    pollInterval: Duration(milliseconds: 1),
  );

  test('tracks pending creation, registers before prompting and retains ID until after deletion', () async {
    final registry = EphemeralSessionRegistry();
    addTearDown(registry.dispose);
    final client = _RegistryPromptClient(registry);
    final result = runner.run(
      client: client,
      registry: registry,
      model: const ChatModel(providerId: 'paid', modelId: 'configured'),
      prompt: 'ok',
      titlePrefix: 'api-key-test',
    );
    await client.creating.future;
    expect(registry.pendingPrefixes, {'api-key-test'});
    expect(registry.sessionIds, isEmpty);
    client.createGate.complete();
    await client.deleting.future;
    expect(registry.pendingPrefixes, isEmpty);
    expect(registry.sessionIds, {'ses_0'});
    client.deleteGate.complete();
    expect(await result, 'ok');
    expect(client.deleted, ['ses_0']);
    expect(registry.sessionIds, {'ses_0'});
  });

  test(
    'creation failure releases pending prefix without registering an ID',
    () async {
      final registry = EphemeralSessionRegistry();
      addTearDown(registry.dispose);
      final client = _RegistryPromptClient(registry)..failCreate = true;
      client.createGate.complete();
      await expectLater(
        runner.run(
          client: client,
          registry: registry,
          model: const ChatModel(providerId: 'paid', modelId: 'configured'),
          prompt: 'ok',
          titlePrefix: 'setup-assistant',
        ),
        throwsStateError,
      );
      expect(registry.pendingPrefixes, isEmpty);
      expect(registry.sessionIds, isEmpty);
      expect(client.deleted, isEmpty);
    },
  );

  test(
    'free fallback deletes failed sessions and uses the next preferred model',
    () async {
      final client = FakeOnboardingClient()
        ..failingModels.add('deepseek-v4.1-flash-free');
      final reply = await runner.runFree(
        client: client,
        catalog: await client.providerCatalog(),
        prompt: 'masked input',
        system: 'system instructions',
        titlePrefix: 'setup-assistant',
      );
      expect(reply, 'ok');
      expect(client.prompts.map((p) => p.model!.modelId), [
        'deepseek-v4.1-flash-free',
        'big-pickle',
      ]);
      expect(client.prompts.last.system, contains('system instructions'));
      expect(client.prompts.last.system, contains(temporaryPromptSystem));
      expect(client.created.every((s) => s.askToolPermission), isTrue);
      expect(client.prompts.every((p) => p.tools == null), isTrue);
      expect(client.deleted, client.created.map((s) => s.id));
      expect(client.aborted, ['ses_0']);
    },
  );

  test('rejects only temporary-session permissions and keeps waiting after tool calls', () async {
    final client = _ToolAttemptClient();
    expect(
      await runner.run(
        client: client,
        model: const ChatModel(providerId: 'opencode', modelId: 'big-pickle'),
        prompt: 'fixture',
        titlePrefix: 'setup-assistant',
      ),
      'ok',
    );
    expect(client.permissionReplies, [
      (id: 'per_first', reply: PermissionReply.reject, directory: '/fixture'),
      (id: 'per_second', reply: PermissionReply.reject, directory: '/fixture'),
    ]);
    expect(client.permissions.single.id, 'per_other');
    expect(client.toolOnlyMessages, 1);
    expect(client.aborted, isEmpty);
    expect(client.deleted, ['ses_0']);
  });

  test('cancel stops polling, aborts and deletes the session', () async {
    final client = FakeOnboardingClient()..replyReady = false;
    final cancel = Completer<void>();
    final result = runner.run(
      client: client,
      model: const ChatModel(providerId: 'opencode', modelId: 'big-pickle'),
      prompt: 'fixture',
      titlePrefix: 'setup-assistant',
      cancelWhen: cancel.future,
    );
    final check = expectLater(result, throwsA(isA<TemporaryPromptCancelled>()));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    cancel.complete();
    await check;
    expect(client.aborted, ['ses_0']);
    expect(client.deleted, ['ses_0']);
  });

  test(
    'quota retry status falls back without waiting for the scheduled retry',
    () async {
      final client = FakeOnboardingClient()
        ..retryingModels.add('deepseek-v4.1-flash-free');
      final errors = <Object>[];
      expect(
        await runner.runFree(
          client: client,
          catalog: await client.providerCatalog(),
          prompt: 'fixture',
          titlePrefix: 'setup-assistant',
          onFailure: (id, error) => errors.add(error),
        ),
        'ok',
      );
      expect(errors.single, isA<FreeZenQuotaExceeded>());
      expect(client.prompts.last.model!.modelId, 'big-pickle');
      expect(client.aborted, ['ses_0']);
      expect(client.deleted, ['ses_0', 'ses_1']);
    },
  );

  test(
    'quota action reason is retained even without an English error message',
    () async {
      final status = OpencodeSessionStatus.fromJson({
        'type': 'retry',
        'message': 'Thử lại sau',
        'action': {'reason': 'free_tier_limit'},
      });
      expect(status.actionReason, 'free_tier_limit');
      expect(status.isFreeTierLimited, isTrue);
      expect(
        const OpencodeSessionStatus(
          type: 'busy',
          actionReason: 'free_tier_limit',
        ).isFreeTierLimited,
        isFalse,
      );
      expect(
        const OpencodeSessionStatus(
          type: 'retry',
          message: 'Upstream unavailable',
        ).isFreeTierLimited,
        isFalse,
      );
      final client = FakeOnboardingClient()
        ..retryStatuses['deepseek-v4.1-flash-free'] = status;
      expect(
        await runner.runFree(
          client: client,
          catalog: await client.providerCatalog(),
          prompt: 'fixture',
          titlePrefix: 'setup-assistant',
        ),
        'ok',
      );
      expect(client.prompts.last.model!.modelId, 'big-pickle');
      expect(client.aborted, ['ses_0']);
      expect(client.deleted, ['ses_0', 'ses_1']);
    },
  );

  test(
    'all models at quota give a clear account/key notice after cleanup',
    () async {
      final client = FakeOnboardingClient()
        ..retryStatuses['deepseek-v4.1-flash-free'] =
            const OpencodeSessionStatus(
              type: 'retry',
              actionReason: 'free_tier_limit',
            )
        ..retryingModels.add('big-pickle');
      await expectLater(
        runner.runFree(
          client: client,
          catalog: await client.providerCatalog(),
          prompt: 'fixture',
          titlePrefix: 'setup-assistant',
        ),
        throwsA(
          isA<FreeZenQuotaExceeded>().having(
            (e) => e.toString(),
            'notice',
            freeZenQuotaMessage,
          ),
        ),
      );
      expect(client.aborted, ['ses_0', 'ses_1']);
      expect(client.deleted, ['ses_0', 'ses_1']);
    },
  );

  test(
    'other retry errors retain their cause instead of reporting quota',
    () async {
      final client = FakeOnboardingClient()
        ..retryStatuses['deepseek-v4.1-flash-free'] =
            const OpencodeSessionStatus(
              type: 'retry',
              message: 'Upstream unavailable',
            )
        ..retryStatuses['big-pickle'] = const OpencodeSessionStatus(
          type: 'retry',
          message: 'Upstream unavailable',
        );
      await expectLater(
        runner.runFree(
          client: client,
          catalog: await client.providerCatalog(),
          prompt: 'fixture',
          titlePrefix: 'setup-assistant',
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'cause',
            contains('Upstream unavailable'),
          ),
        ),
      );
    },
  );

  test(
    'timeout aborts and deletes a session with an incomplete answer',
    () async {
      final client = FakeOnboardingClient()..replyReady = false;
      await expectLater(
        const TemporaryPromptRunner(
          timeout: Duration(milliseconds: 10),
          pollInterval: Duration(milliseconds: 1),
        ).run(
          client: client,
          model: const ChatModel(providerId: 'opencode', modelId: 'big-pickle'),
          prompt: 'fixture',
          titlePrefix: 'setup-assistant',
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(client.aborted, ['ses_0']);
      expect(client.deleted, ['ses_0']);
    },
  );
}

class _RegistryPromptClient extends FakeOnboardingClient {
  _RegistryPromptClient(this.registry);
  final EphemeralSessionRegistry registry;
  final creating = Completer<void>();
  final createGate = Completer<void>();
  final deleting = Completer<void>();
  final deleteGate = Completer<void>();
  bool failCreate = false;

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    creating.complete();
    await createGate.future;
    if (failCreate) throw StateError('create failed');
    return super.createSession(
      directory,
      title: title,
      askToolPermission: askToolPermission,
    );
  }

  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) {
    expect(registry.sessionIds, contains(sessionId));
    expect(registry.pendingPrefixes, isEmpty);
    return super.promptAsync(
      sessionId,
      directory: directory,
      text: text,
      model: model,
      system: system,
    );
  }

  @override
  Future<void> deleteSession(String id, {required String directory}) async {
    deleting.complete();
    await deleteGate.future;
    await super.deleteSession(id, directory: directory);
  }
}

class _ToolAttemptClient extends FakeOnboardingClient {
  _ToolAttemptClient() {
    permissions.addAll(const [
      PendingRequest(id: 'per_other', sessionId: 'ses_other'),
      PendingRequest(id: 'per_first', sessionId: 'ses_0'),
    ]);
  }

  var toolOnlyMessages = 0;

  @override
  Future<void> replyPermission(
    String requestId,
    PermissionReply reply, {
    required String directory,
    String? message,
  }) async {
    await super.replyPermission(
      requestId,
      reply,
      directory: directory,
      message: message,
    );
    if (requestId == 'per_first') {
      permissions.add(
        const PendingRequest(id: 'per_second', sessionId: 'ses_0'),
      );
    }
  }

  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) {
    if (permissionReplies.length >= 2) {
      return super.messages(sessionId, directory: directory);
    }
    toolOnlyMessages++;
    return Future.value([
      ChatMessage(
        info: MessageInfo(
          id: 'msg_tool',
          sessionId: sessionId,
          role: 'assistant',
          completedAt: DateTime.utc(2026),
        ),
        parts: [
          ChatPart({
            'type': 'tool',
            'tool': 'bash',
            'state': {'status': 'error', 'error': 'Permission rejected'},
          }),
        ],
      ),
    ]);
  }

  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {'ses_0': const OpencodeSessionStatus(type: 'idle')};
}
