import '../../core/opencode/chat_models.dart';
import '../../core/opencode/onboarding_models.dart';

class HandoffSettings {
  const HandoffSettings({
    this.enabled = true,
    this.ratio = .6,
    this.budget = 150000,
    this.priceTier = true,
    this.hideTransferred = true,
  });
  final bool enabled;
  final double ratio;
  final int budget;
  final bool priceTier;
  final bool hideTransferred;

  HandoffSettings copyWith({
    bool? enabled,
    double? ratio,
    int? budget,
    bool? priceTier,
    bool? hideTransferred,
  }) => HandoffSettings(
    enabled: enabled ?? this.enabled,
    ratio: ratio ?? this.ratio,
    budget: budget ?? this.budget,
    priceTier: priceTier ?? this.priceTier,
    hideTransferred: hideTransferred ?? this.hideTransferred,
  );
  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'ratio': ratio,
    'budget': budget,
    'priceTier': priceTier,
    'hideTransferred': hideTransferred,
  };
  factory HandoffSettings.fromJson(Map<String, dynamic> json) =>
      HandoffSettings(
        enabled: json['enabled'] != false,
        ratio: ((json['ratio'] as num?)?.toDouble() ?? .6).clamp(.1, 1),
        budget: ((json['budget'] as num?)?.toInt() ?? 150000).clamp(
          0,
          100000000,
        ),
        priceTier: json['priceTier'] != false,
        hideTransferred: json['hideTransferred'] != false,
      );
}

enum HandoffTrigger { context, tier, budget, turns, error, manual }

class HandoffDecision {
  const HandoffDecision({
    this.trigger,
    this.reason = '',
    this.contextTokens = 0,
    this.threshold,
    this.contextLimit = 0,
    this.busy = false,
  });
  final HandoffTrigger? trigger;
  final String reason;
  final int contextTokens;
  final double? threshold;
  final int contextLimit;
  final bool busy;
  bool get needed => trigger != null;
  bool get canTransfer => needed && !busy;
  bool get reactive => trigger == HandoffTrigger.error;
  bool get warning => threshold != null && contextTokens >= threshold! * .8;
}

String tokenLabel(num value) => value >= 1000000
    ? '${(value / 1000000).toStringAsFixed(value % 1000000 == 0 ? 0 : 1)}M'
    : value >= 1000
    ? '${(value / 1000).toStringAsFixed(value % 1000 == 0 ? 0 : 1)}K'
    : '$value';

class HandoffPolicy {
  const HandoffPolicy();
  static final _turnError = RegExp(
    r'(\d+)\s*model turns|达到上限|turn limit|too many turns',
    caseSensitive: false,
  );
  static final _contextError = RegExp(
    r'context length|context window|maximum context|too many tokens|prompt is too long',
    caseSensitive: false,
  );
  static bool isLimitError(String? error) =>
      error != null &&
      (_turnError.hasMatch(error) || _contextError.hasMatch(error));
  static int? learnMaxTurns(String? error) {
    final match = RegExp(
      r'(\d+)\s*model turns',
      caseSensitive: false,
    ).firstMatch(error ?? '');
    final count = int.tryParse(match?.group(1) ?? '');
    return count != null && count > 0 ? count : null;
  }

  HandoffDecision evaluate({
    required int contextTokens,
    required int turns,
    ProviderModelInfo? model,
    String? providerId,
    int? maxTurns,
    String? error,
    bool busy = false,
    bool child = false,
    HandoffSettings settings = const HandoffSettings(),
  }) {
    final limit = model?.contextLimit ?? 0;
    final freeZen = providerId == 'opencode' && model?.isFree == true;
    final thresholds = <({double value, HandoffTrigger trigger, String reason})>[
      if (limit > 0)
        (
          value: settings.ratio * limit,
          trigger: HandoffTrigger.context,
          reason:
              'Context ${tokenLabel(contextTokens)} ≥ ${(settings.ratio * 100).round()}% của ${tokenLabel(limit)}',
        ),
      if (settings.priceTier && !freeZen)
        for (final size in model?.contextTiers ?? <int>[])
          if (size > 0)
            (
              value: .9 * size,
              trigger: HandoffTrigger.tier,
              reason:
                  'Context ${tokenLabel(contextTokens)} ≥ 90% bậc giá ${tokenLabel(size)}',
            ),
      if (settings.budget > 0 && !freeZen)
        (
          value: settings.budget.toDouble(),
          trigger: HandoffTrigger.budget,
          reason:
              'Context ${tokenLabel(contextTokens)} ≥ ngân sách ${tokenLabel(settings.budget)}',
        ),
    ]..sort((a, b) => a.value.compareTo(b.value));
    HandoffTrigger? trigger;
    var reason = '';
    if (!child) {
      if (isLimitError(error)) {
        trigger = HandoffTrigger.error;
        reason = 'Provider đã chạm giới hạn lượt hoặc context.';
      } else if (settings.enabled &&
          maxTurns != null &&
          maxTurns > 0 &&
          turns >= (maxTurns - 10).clamp(1, maxTurns)) {
        trigger = HandoffTrigger.turns;
        reason =
            'Đã dùng $turns lượt; giới hạn provider $maxTurns lượt (dự phòng 10).';
      } else if (settings.enabled) {
        for (final threshold in thresholds) {
          if (contextTokens >= threshold.value) {
            trigger = threshold.trigger;
            reason = threshold.reason;
            break;
          }
        }
      }
    }
    return HandoffDecision(
      trigger: trigger,
      reason: reason,
      contextTokens: contextTokens,
      contextLimit: limit,
      threshold: thresholds.firstOrNull?.value,
      busy: busy,
    );
  }
}

int modelTurns(List<ChatMessage> messages) => messages
    .expand((m) => m.parts)
    .where((p) => p.type == 'step-finish')
    .length;

MessageInfo? lastUsage(List<ChatMessage> messages) => messages.reversed
    .where((m) => m.info.role == 'assistant' && m.info.contextTokens > 0)
    .firstOrNull
    ?.info;

/// A successor keeps the session's own name. Also drops the suffixes that
/// earlier builds appended on every handoff.
String keptLaneTitle(String title) {
  final kept = title.replaceFirst(
    RegExp(r'(?:\s*(?:\(tiếp \d+\)|\[bg:[^\]]*\]))+$'),
    '',
  );
  return kept.isEmpty ? title : kept;
}
