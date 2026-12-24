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
    this.recoveryAction,
  });

  final AgentBackendId backend;
  final String label;
  final String? account, plan, disabledReason, recoveryAction;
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
    recoveryAction: recoveryAction,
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

bool isHandoffUsageLimit(Map<String, dynamic> error) {
  if (error['code'] == 'usage_limit' ||
      error['code'] == 'usage_limit_reached' ||
      error['apiError'] == 'usage_limit_reached') {
    return true;
  }
  if ((error['code'] ?? error['error']) != 'rate_limit') return false;
  final params = error['apiErrorParams'];
  final info = params is Map ? params['rate_limit_info'] : null;
  if (info is Map && info['status'] == 'rejected') return true;
  return RegExp(
    r"hit your (?:5.hour|weekly|7.day) limit|usage limit reached",
    caseSensitive: false,
  ).hasMatch(error['message'] as String? ?? '');
}

DateTime? handoffLimitReset(Map<String, dynamic> error) {
  final params = error['apiErrorParams'];
  final info = params is Map ? params['rate_limit_info'] : null;
  for (final row in [error, info, error['quotaLimits']]) {
    if (row is Map<String, dynamic>) {
      final reset = BridgeAccountLimit.fromJson(row).resetsAt;
      if (reset != null) return reset;
    }
  }
  return null;
}

List<HandoffTarget> handoffTargets({
  required List<BridgeAccount> accounts,
  required List<HandoffTarget> otherBackends,
  required Set<String> visited,
  required String sourceIdentity,
  required DateTime now,
}) => [
  for (final account in accounts)
    if ('claude:${account.id}' != sourceIdentity)
      HandoffTarget(
        backend: AgentBackendId.claude,
        account: account.id,
        label: account.label,
        plan: account.plan,
        model: account.defaultModel == null
            ? null
            : ChatModel(providerId: 'claude', modelId: account.defaultModel!),
        models: const [
          ChatModel(providerId: 'claude', modelId: 'sonnet'),
          ChatModel(providerId: 'claude', modelId: 'opus'),
          ChatModel(providerId: 'claude', modelId: 'haiku'),
        ],
        recoveryAction: account.hidden
            ? 'Khôi phục'
            : account.loggedIn != true && !account.authChecking
            ? 'Đăng nhập'
            : null,
        disabledReason: account.hidden
            ? 'Tài khoản đã ẩn'
            : account.loggedIn != true
            ? account.loggedIn == false
                  ? 'Chưa đăng nhập'
                  : account.authChecking
                  ? 'Đang kiểm tra đăng nhập'
                  : 'Chưa xác nhận đăng nhập'
            : accountBlocked(account, now)
            ? account.limit?.resetsAt == null
                  ? 'Đã hết limit; chưa rõ giờ reset'
                  : 'limit đến ${handoffTime(account.limit!.resetsAt!)}'
            : visited.contains('claude:${account.id}')
            ? 'Đã đi qua trong chuỗi bàn giao'
            : null,
      ),
  for (final target in otherBackends)
    if (target.identity != sourceIdentity)
      HandoffTarget(
        backend: target.backend,
        label: target.label,
        model: target.model,
        models: target.models,
        recoveryAction: target.recoveryAction,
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
    this.groupErrors = const {},
    this.loadingGroups = const {},
    this.loading = false,
    this.resumeFailed = false,
  });
  final BridgeSession? source;
  final List<BridgeAccount> accounts;
  final List<HandoffTarget> targets;
  final String? error;
  final Map<AgentBackendId, String> groupErrors;
  final Set<AgentBackendId> loadingGroups;
  final bool loading;
  final bool resumeFailed;
  AccountHandoffSnapshot copyWith({
    BridgeSession? source,
    List<BridgeAccount>? accounts,
    List<HandoffTarget>? targets,
    String? error,
    bool clearError = false,
    Map<AgentBackendId, String>? groupErrors,
    Set<AgentBackendId>? loadingGroups,
    bool? loading,
    bool? resumeFailed,
  }) => AccountHandoffSnapshot(
    source: source ?? this.source,
    accounts: accounts ?? this.accounts,
    targets: targets ?? this.targets,
    error: clearError ? null : error ?? this.error,
    groupErrors: groupErrors ?? this.groupErrors,
    loadingGroups: loadingGroups ?? this.loadingGroups,
    loading: loading ?? this.loading,
    resumeFailed: resumeFailed ?? this.resumeFailed,
  );
  bool get limited => source != null && isHandoffUsageLimit(source!.error);
  DateTime? get resetsAt =>
      handoffLimitReset(source?.error ?? {}) ??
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
