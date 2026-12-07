import '../../core/agents/agent_backend_id.dart';
import '../../core/bridge/models.dart';
import '../../core/opencode/chat_models.dart';

enum HandoffDepth {
  lite,
  standard;

  String get description => this == lite
      ? 'Gọn · ngân sách ước lượng ≤ 5.000 token'
      : 'Đầy đủ · ngân sách ước lượng ≤ 10.000 token';
}

class HandoffTarget {
  const HandoffTarget({
    required this.backend,
    required this.label,
    this.account,
    this.plan,
    this.model,
    this.models = const [],
    this.disabledReason,
  });

  final AgentBackendId backend;
  final String label;
  final String? account, plan, disabledReason;
  final ChatModel? model;
  final List<ChatModel> models;
  String get identity => '${backend.name}:${account ?? ''}';
  bool get enabled => disabledReason == null;
  String get modelLabel => model?.id ?? '${backend.name}/mặc định tài khoản';
  HandoffTarget withModel(ChatModel? value) => HandoffTarget(
    backend: backend,
    label: label,
    account: account,
    plan: plan,
    model: value,
    models: models,
    disabledReason: disabledReason,
  );
  Map<String, dynamic> toJson() => {
    'backend': backend.name,
    'account': ?account,
    if (model != null) 'model': model!.modelId,
  };
}

String handoffTime(DateTime value) {
  final local = value.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
}

bool accountBlocked(BridgeAccount account, DateTime now) =>
    account.limit?.blocked == true &&
    (account.limit?.resetsAt == null || account.limit!.resetsAt!.isAfter(now));

List<HandoffTarget> handoffTargets({
  required List<BridgeAccount> accounts,
  required List<HandoffTarget> otherBackends,
  required Set<String> visited,
  required String sourceIdentity,
  required DateTime now,
}) => [
  for (final account in accounts)
    if (!account.hidden &&
        account.loggedIn == true &&
        'claude:${account.id}' != sourceIdentity)
      HandoffTarget(
        backend: AgentBackendId.claude,
        account: account.id,
        label: account.label,
        plan: account.plan,
        model: account.defaultModel == null
            ? null
            : ChatModel(providerId: 'claude', modelId: account.defaultModel!),
        disabledReason: accountBlocked(account, now)
            ? account.limit?.resetsAt == null
                  ? 'Đã hết limit; chưa rõ giờ reset'
                  : 'limit đến ${handoffTime(account.limit!.resetsAt!)}'
            : visited.contains('claude:${account.id}')
            ? 'Đã đi qua trong chuỗi bàn giao'
            : account.busy
            ? 'Tài khoản đang đăng xuất hoặc bận'
            : null,
      ),
  for (final target in otherBackends)
    if (target.identity != sourceIdentity)
      HandoffTarget(
        backend: target.backend,
        label: target.label,
        model: target.model,
        models: target.models,
        disabledReason: visited.contains(target.identity)
            ? 'Đã đi qua trong chuỗi bàn giao'
            : target.disabledReason,
      ),
];

class AccountHandoffSnapshot {
  const AccountHandoffSnapshot({
    this.source,
    this.accounts = const [],
    this.targets = const [],
    this.error,
    this.loading = false,
    this.resumeFailed = false,
  });
  final BridgeSession? source;
  final List<BridgeAccount> accounts;
  final List<HandoffTarget> targets;
  final String? error;
  final bool loading;
  final bool resumeFailed;
  bool get limited => source?.error['code'] == 'usage_limit';
  DateTime? get resetsAt =>
      DateTime.tryParse(source?.error['resetsAt'] as String? ?? '') ??
      accounts
          .where((a) => a.id == source?.account)
          .firstOrNull
          ?.limit
          ?.resetsAt;
  bool get allClaudeBlocked =>
      accounts.where((a) => !a.hidden && a.loggedIn == true).isNotEmpty &&
      accounts
          .where((a) => !a.hidden && a.loggedIn == true)
          .every((a) => accountBlocked(a, DateTime.now()));
  DateTime? get earliestReset {
    final dates =
        accounts
            .where(
              (a) =>
                  !a.hidden &&
                  a.loggedIn == true &&
                  accountBlocked(a, DateTime.now()),
            )
            .map((a) => a.limit?.resetsAt)
            .whereType<DateTime>()
            .toList()
          ..sort();
    return dates.firstOrNull;
  }
}
