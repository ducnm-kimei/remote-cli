import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/ephemeral_session_registry.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/onboarding/temporary_prompt.dart';

const source = OpencodeSession(
  id: 'old',
  title: 'Task (tiếp 2)',
  directory: '/project',
);
const selectedModel = ChatModel(providerId: 'paid', modelId: 'configured');

class SummaryRunner extends TemporaryPromptRunner {
  Completer<String>? gate;
  bool fail = false;
  int calls = 0;
  ChatModel? selected;
  @override
  Future<String> run({
    required OpencodeClient client,
    required ChatModel model,
    required String prompt,
    required String titlePrefix,
    EphemeralSessionRegistry? registry,
    String? system,
    String? directory,
    Future<void>? cancelWhen,
  }) async {
    calls++;
    selected = model;
    if (fail) throw StateError('provider unavailable');
    return gate?.future ?? 'seven-section summary';
  }
}

class TransferClient extends OpencodeClient {
  TransferClient() : super(baseUrl: Uri.parse('http://unused'));
  int creates = 0;
  int deletes = 0;
  bool failPrompt = false;
  final prompts = <Map<String, dynamic>>[];
  List<ChatMessage> history = [];
  bool sourceBusy = false;
  @override
  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async => {
    if (sourceBusy) 'old': const OpencodeSessionStatus(type: 'busy'),
  };
  @override
  Future<List<ChatMessage>> messages(
    String sessionId, {
    required String directory,
    int? limit = 100,
  }) async => history;
  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    creates++;
    return OpencodeSession(id: 'new', directory: directory, title: title!);
  }

  @override
  Future<void> deleteSession(String id, {required String directory}) async {
    deletes++;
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
  }) async {
    prompts.add({
      'id': sessionId,
      'directory': directory,
      'text': text,
      'model': model?.id,
      'agent': agent,
      'noReply': noReply,
      'messageId': messageId,
    });
    if (failPrompt) throw TimeoutException('uncertain');
  }
}

void main() {
  test('locks simultaneous transfers, preserves model/agent and marks old without model reply', () async {
    final runner = SummaryRunner()..gate = Completer<String>();
    final client = TransferClient();
    final service = HandoffService(runner: runner);
    final saved = <LaneLink>[];
    Future<LaneLink> transfer() => service.transfer(
      client: client,
      serverId: 's',
      lane: source,
      model: selectedModel,
      agent: 'build',
      pending: 'next task',
      history: [],
      reason: 'budget',
      writeMarker: true,
      saveLink: (link) async {
        saved.add(link);
      },
    );
    final a = transfer();
    final b = transfer();
    runner.gate!.complete('summary');
    final results = await Future.wait([a, b]);
    expect(results[0], same(results[1]));
    expect((await transfer()).newId, 'new');
    expect(client.creates, 1);
    expect(runner.calls, 1);
    expect(runner.selected?.id, selectedModel.id);
    expect(saved.last.newTitle, 'Task (tiếp 3)');
    expect(saved.map((l) => l.accepted), [false, true]);
    expect(
      client.prompts[0]['text'],
      contains('### Yêu cầu đang dở\nnext task'),
    );
    expect(client.prompts[0]['model'], selectedModel.id);
    expect(client.prompts[0]['agent'], 'build');
    expect(client.prompts[1]['id'], 'old');
    expect(client.prompts[1]['noReply'], true);
  });
  test(
    'summary failure uses condensed tail without switching to a free model',
    () async {
      final runner = SummaryRunner()..fail = true;
      final link = await HandoffService(runner: runner).transfer(
        client: TransferClient(),
        serverId: 's',
        lane: source,
        model: selectedModel,
        history: [
          ChatMessage(
            info: MessageInfo(id: 'u', sessionId: 'old', role: 'user'),
            parts: [
              ChatPart({'type': 'text', 'text': 'keep this context'}),
            ],
          ),
        ],
        reason: 'error',
        saveLink: (_) async {},
      );
      expect(link.summary, contains('keep this context'));
      expect(link.summary, startsWith('## Nhật ký rút gọn'));
      expect(runner.calls, 1);
      expect(runner.selected?.id, selectedModel.id);
    },
  );
  test('durable link prevents second lane after an uncertain prompt', () async {
    final client = TransferClient()..failPrompt = true;
    final service = HandoffService(runner: SummaryRunner());
    LaneLink? saved;
    Future<LaneLink> transfer() => service.transfer(
      client: client,
      serverId: 's',
      lane: source,
      model: selectedModel,
      history: [],
      reason: 'budget',
      saveLink: (link) async {
        saved = link;
      },
    );
    await expectLater(transfer(), throwsA(isA<TimeoutException>()));
    expect(saved, isNotNull);
    expect(await transfer(), saved);
    expect(client.creates, 1);
    expect(client.prompts, hasLength(1));
    client.failPrompt = false;
    final recovered = await HandoffService().resume(
      client: client,
      link: saved!,
      saveLink: (link) async {
        saved = link;
      },
    );
    expect(recovered.accepted, true);
    expect(client.prompts.last['messageId'], client.prompts.first['messageId']);
    expect(client.creates, 1);
  });
  test(
    'resume reconciles an already accepted prompt without sending it again',
    () async {
      final client = TransferClient();
      const link = LaneLink(
        serverId: 's',
        oldId: 'old',
        newId: 'new',
        oldTitle: 'Task',
        newTitle: 'Task (tiếp 1)',
        directory: '/project',
        messageId: 'stable',
        summary: 'summary',
        reason: 'budget',
        initialPrompt: 'continue',
        accepted: false,
      );
      client.history = [
        ChatMessage(
          info: MessageInfo(id: 'stable', sessionId: 'new', role: 'user'),
        ),
      ];
      final recovered = await HandoffService().resume(
        client: client,
        link: link,
        saveLink: (_) async {},
      );
      expect(recovered.accepted, true);
      expect(client.prompts, isEmpty);
    },
  );
  test('source becoming busy during summary postpones creation without aborting it', () async {
    final client = TransferClient()..sourceBusy = true;
    await expectLater(
      HandoffService(runner: SummaryRunner()).transfer(
        client: client,
        serverId: 's',
        lane: source,
        model: selectedModel,
        reason: 'budget',
        history: [],
        saveLink: (_) async {},
      ),
      throwsStateError,
    );
    expect(client.creates, 0);
    expect(client.prompts, isEmpty);
  });
  test(
    'storage failure deletes the unused successor and permits retry',
    () async {
      final client = TransferClient();
      final service = HandoffService(runner: SummaryRunner());
      await expectLater(
        service.transfer(
          client: client,
          serverId: 's',
          lane: source,
          model: selectedModel,
          history: [],
          reason: 'budget',
          saveLink: (_) async {
            throw StateError('disk');
          },
        ),
        throwsStateError,
      );
      expect(client.deletes, 1);
      expect(client.prompts, isEmpty);
      await service.transfer(
        client: client,
        serverId: 's',
        lane: source,
        model: selectedModel,
        history: [],
        reason: 'budget',
        saveLink: (_) async {},
      );
      expect(client.creates, 2);
    },
  );
}
