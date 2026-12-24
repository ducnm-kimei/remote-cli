import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/chat_models.dart';
import 'package:remote_cli/core/opencode/onboarding_models.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';

void main() {
  const policy = HandoffPolicy();
  const model = ProviderModelInfo(
    id: 'm',
    name: 'M',
    contextLimit: 272000,
    inputCost: 2,
    outputCost: 4,
    contextTiers: [200000],
  );
  HandoffDecision evaluate(
    int tokens, {
    ProviderModelInfo? metadata = model,
    HandoffSettings settings = const HandoffSettings(budget: 0),
    int turns = 0,
    int? maxTurns,
    String? error,
    bool busy = false,
    bool child = false,
    String provider = 'custom',
  }) => policy.evaluate(
    contextTokens: tokens,
    turns: turns,
    model: metadata,
    settings: settings,
    maxTurns: maxTurns,
    error: error,
    busy: busy,
    child: child,
    providerId: provider,
  );

  test('A: context ratio has inclusive boundary, warning and reason', () {
    expect(evaluate(163199).needed, false);
    expect(evaluate(163200).trigger, HandoffTrigger.context);
    expect(evaluate(163200).reason, contains('60% của 272K'));
    expect(evaluate(130560).warning, true);
    expect(evaluate(130559).warning, false);
    expect(evaluate(500000, metadata: null).needed, false);
  });
  test(
    'B: picks context pricing tier before ratio; supports missing tiers',
    () {
      const settings = HandoffSettings(budget: 0, ratio: 1);
      expect(evaluate(180000, settings: settings).trigger, HandoffTrigger.tier);
      expect(evaluate(179999, settings: settings).needed, false);
      expect(
        evaluate(180000, settings: settings.copyWith(priceTier: false)).needed,
        false,
      );
      expect(
        evaluate(
          180000,
          settings: settings,
          metadata: const ProviderModelInfo(
            id: 'm',
            name: 'M',
            contextLimit: 1000000,
          ),
        ).needed,
        false,
      );
    },
  );
  test('C: absolute budget also applies to known models, 0 disables', () {
    expect(
      evaluate(
        150000,
        metadata: null,
        settings: const HandoffSettings(),
      ).trigger,
      HandoffTrigger.budget,
    );
    expect(
      evaluate(150000, settings: const HandoffSettings()).trigger,
      HandoffTrigger.budget,
    );
    expect(
      evaluate(
        149999,
        metadata: null,
        settings: const HandoffSettings(),
      ).needed,
      false,
    );
    expect(evaluate(999999, metadata: null).needed, false);
  });
  test('free Zen skips budget and pricing; free custom still has budget', () {
    const free = ProviderModelInfo(
      id: 'free',
      name: 'Free',
      contextLimit: 1000000,
      inputCost: 0,
      outputCost: 0,
      contextTiers: [100000],
    );
    expect(
      evaluate(
        200000,
        metadata: free,
        provider: 'opencode',
        settings: const HandoffSettings(),
      ).needed,
      false,
    );
    expect(
      evaluate(600000, metadata: free, provider: 'opencode').trigger,
      HandoffTrigger.context,
    );
    expect(
      evaluate(
        200000,
        metadata: free,
        settings: const HandoffSettings(),
      ).needed,
      true,
    );
    expect(
      evaluate(
        0,
        metadata: free,
        provider: 'opencode',
        turns: 90,
        maxTurns: 100,
      ).trigger,
      HandoffTrigger.turns,
    );
    expect(
      evaluate(
        0,
        metadata: free,
        provider: 'opencode',
        error: 'turn limit',
      ).reactive,
      true,
    );
  });
  test('D: declared and learned limits reserve ten turns', () {
    for (final limit in [
      100,
      HandoffPolicy.learnMaxTurns('reached 100 model turns')!,
    ]) {
      expect(evaluate(0, turns: 89, maxTurns: limit).needed, false);
      expect(
        evaluate(0, turns: 90, maxTurns: limit).trigger,
        HandoffTrigger.turns,
      );
    }
    expect(evaluate(0, turns: 100).needed, false);
    expect(evaluate(0, turns: 1, maxTurns: 5).needed, true);
  });
  test('E: English/Chinese provider limit and context errors only', () {
    for (final error in [
      'reached 100 model turns',
      '达到上限',
      'turn limit',
      'too many turns',
      'Context length exceeded',
      'context window exhausted',
      'maximum context',
      'too many tokens',
      'prompt is too long',
    ]) {
      expect(
        evaluate(0, error: error).trigger,
        HandoffTrigger.error,
        reason: error,
      );
    }
    for (final error in [
      'HTTP 500',
      'rate limit',
      'invalid API key',
      'tool failed',
      'permission denied',
    ]) {
      expect(HandoffPolicy.isLimitError(error), false, reason: error);
      expect(evaluate(0, error: error).needed, false);
    }
    expect(HandoffPolicy.learnMaxTurns('reached 100 model turns'), 100);
    expect(HandoffPolicy.learnMaxTurns('达到上限'), null);
    expect(HandoffPolicy.learnMaxTurns('too many tokens: 4000'), null);
  });
  test('busy never transfers; disabled proactive checks and child sessions never trigger', () {
    expect(evaluate(200000, busy: true).canTransfer, false);
    expect(evaluate(0, error: 'turn limit', busy: true).canTransfer, false);
    expect(evaluate(999999, child: true, error: 'turn limit').needed, false);
    expect(
      evaluate(999999, settings: const HandoffSettings(enabled: false)).needed,
      false,
    );
    expect(
      evaluate(
        0,
        error: 'context window exhausted',
        settings: const HandoffSettings(enabled: false),
      ).trigger,
      HandoffTrigger.error,
    );
  });
  test('counts model step-finish parts and excludes output tokens', () {
    final info = MessageInfo(
      id: 'm',
      sessionId: 's',
      role: 'assistant',
      tokens: {
        'input': 10,
        'output': 200,
        'cache': {'read': 20, 'write': 30},
      },
    );
    expect(info.contextTokens, 60);
    expect(
      modelTurns([
        ChatMessage(
          info: info,
          parts: [
            ChatPart({'type': 'step-finish'}),
            ChatPart({'type': 'tool'}),
            ChatPart({'type': 'step-finish'}),
          ],
        ),
      ]),
      2,
    );
    expect(
      lastUsage([
        ChatMessage(info: info),
        ChatMessage(
          info: MessageInfo(
            id: 'err',
            sessionId: 's',
            role: 'assistant',
            error: 'turn limit',
          ),
        ),
      ]),
      info,
    );
  });
  test(
    'metadata parses context tiers, ignores unrelated types and missing limit',
    () {
      final metadata = ProviderModelInfo.fromJson('m', {
        'limit': {'context': 1000000},
        'cost': {
          'input': 1,
          'output': 2,
          'tiers': [
            {
              'tier': {'type': 'context', 'size': 272000},
            },
            {
              'tier': {'type': 'output', 'size': 100},
            },
          ],
        },
      });
      expect(metadata.contextLimit, 1000000);
      expect(metadata.contextTiers, [272000]);
      expect(ProviderModelInfo.fromJson('m', {}).contextLimit, 0);
    },
  );
  test('successor keeps the session name without handoff suffixes', () {
    expect(keptLaneTitle('Task'), 'Task');
    expect(keptLaneTitle('Task (tiếp 9)'), 'Task');
    expect(keptLaneTitle('Task (tiếp 1) [bg:msg_1] (tiếp 2)'), 'Task');
    expect(keptLaneTitle('Task (tiếp 2) revised'), 'Task (tiếp 2) revised');
  });
}
