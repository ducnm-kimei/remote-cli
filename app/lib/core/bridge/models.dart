import 'dart:collection';

import '../agents/session_classification.dart';
import '../opencode/semver.dart';
export '../agents/session_classification.dart';

Map<String, dynamic> bridgeObject(Object? value) {
  if (value is Map<String, dynamic>) return value;
  throw const FormatException('Phản hồi rc-bridge không hợp lệ.');
}

List<T> bridgeList<T>(Object? value, T Function(Map<String, dynamic>) parse) {
  if (value is! List) {
    throw const FormatException('Danh sách rc-bridge không hợp lệ.');
  }
  return value.map((row) => parse(bridgeObject(row))).toList();
}

String _permissionString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is String && value.isNotEmpty) return value;
  throw const FormatException('Yêu cầu quyền rc-bridge không hợp lệ.');
}

List<BridgePermission> bridgePermissions(
  Object? value, {
  void Function()? onInvalid,
}) {
  if (value is! List) {
    throw const FormatException('Danh sách quyền rc-bridge không hợp lệ.');
  }
  final result = <BridgePermission>[];
  for (final row in value) {
    try {
      result.add(BridgePermission.fromJson(bridgeObject(row)));
    } on FormatException {
      onInvalid?.call();
    } on TypeError {
      onInvalid?.call();
    }
  }
  return result;
}

enum BridgeSessionStatus { idle, busy, error, active }

enum BridgePartType { text, reasoning, tool }

enum BridgePermissionDecision { once, always, reject }

// Keep map access for the app's BackendCapabilities adapter and future wire keys.
class BridgeCapabilities extends UnmodifiableMapView<String, dynamic> {
  BridgeCapabilities.fromJson(super.json);

  bool get sessions => this['sessions'] == true;
  bool get prompt => this['prompt'] == true;
  bool get interrupt => this['interrupt'] == true;
  bool get models => this['models'] == true;
  bool get stream => this['stream'] == true;
  bool get resume => this['resume'] == true;
  bool get permissions => this['permissions'] == true;
  bool get history => this['history'] == true;
  bool get imageInput => this['imageInput'] == true;
  bool get terminalQueue => this['terminalQueue'] == true;
  bool get messageQueue => this['messageQueue'] == true;
  bool get bgAttach => this['bgAttach'] == true;
  bool get permissionAutomation => this['permissionAutomation'] == true;
  bool get automationRules => this['automationRules'] == true;
  String? get permissionMode => this['permissionMode'] as String?;
}

class BridgeBackendInfo {
  BridgeBackendInfo.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      installed = json['installed'] as bool,
      discoveryPending = json['discoveryPending'] == true,
      version = json['version'] as String?,
      loggedIn = json['loggedIn'] as bool?,
      authReason = json['authReason'] as String?,
      binary = json['binary'] as String?,
      controlReason = json['controlReason'] as String?,
      compatibilityReason = json['compatibilityReason'] as String?,
      schemaSha256 = json['schemaSha256'] as String?,
      recoveryStatus = json['recoveryStatus'] as String?,
      systemVersion = json['systemVersion'] as String?,
      accounts = json['accounts'] == null
          ? const []
          : bridgeList(json['accounts'], BridgeAccount.fromJson),
      capabilities = json['capabilities'] is Map<String, dynamic>
          ? BridgeCapabilities.fromJson(bridgeObject(json['capabilities']))
          : null;

  final String id;
  final bool installed;
  final bool discoveryPending;
  final String? version;
  final bool? loggedIn;
  final String? authReason;
  final String? binary;
  final String? controlReason;
  final String? compatibilityReason;
  final String? schemaSha256;
  final String? recoveryStatus;
  final String? systemVersion;
  final List<BridgeAccount> accounts;
  // Absence preserves the app's legacy Claude defaults; an empty map disables all.
  final BridgeCapabilities? capabilities;
}

class BridgeAccount {
  BridgeAccount.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      label = json['label'] as String,
      configDir = json['configDir'] as String,
      loggedIn = json['loggedIn'] as bool?,
      authReason = json['authReason'] as String?,
      email = json['email'] as String?,
      plan = json['plan'] as String?,
      createdBy = json['createdBy'] as String? ?? 'auto',
      hidden = json['hidden'] == true,
      isDefault =
          json['isDefault'] == true ||
          (json['configDir'] as String).endsWith('/.claude'),
      busy = json['busy'] == true,
      forceClose = json['forceClose'] == true,
      sessionCount = json['sessionCount'] as int?,
      defaultModel =
          json['defaultModel'] as String? ?? json['model'] as String?,
      limit = json['limit'] is Map<String, dynamic>
          ? BridgeAccountLimit.fromJson(bridgeObject(json['limit']))
          : null;

  final String id;
  final String label;
  final String configDir;
  final bool? loggedIn;
  final String? authReason;
  bool get authChecking => loggedIn == null && authReason == 'checking';
  String get authStatusMessage => switch (authReason) {
    'checking' =>
      'Chưa xác minh đăng nhập: CLI đang phản hồi chậm. Hãy kiểm tra lại.',
    'probe_failed' => 'Không xác minh được đăng nhập từ CLI. Hãy kiểm tra lại.',
    _ => 'Chưa xác minh trạng thái đăng nhập. Hãy kiểm tra lại.',
  };
  final String? email;
  final String? plan;
  final String createdBy;
  final bool hidden;
  final bool isDefault;
  final bool busy;

  /// The bridge can close this account's sessions and remove its aliases.
  final bool forceClose;
  final int? sessionCount;
  final String? defaultModel;
  final BridgeAccountLimit? limit;
}

/// What a force close or alias removal reported back.
class AccountActionResult {
  const AccountActionResult({
    this.problems = const [],
    this.removedAliases = const [],
    this.aliasRemaining = false,
  });

  factory AccountActionResult.fromJson(Map<String, dynamic> json) {
    final problems = <String>{};
    for (final key in ['warnings', 'errors', 'closeWarnings', 'closeErrors']) {
      if (json[key] case final List<dynamic> rows) {
        for (final row in rows) {
          if (row case {'message': final String message}) problems.add(message);
        }
      }
    }
    return AccountActionResult(
      problems: problems.toList(),
      removedAliases: [
        if (json['removedAliases'] case final List<dynamic> names)
          ...names.whereType<String>(),
      ],
      aliasRemaining: json['aliasRemaining'] == true,
    );
  }

  final List<String> problems;
  final List<String> removedAliases;
  final bool aliasRemaining;
}

class AntigravityAccount {
  const AntigravityAccount({
    required this.id,
    required this.label,
    required this.isDefault,
    required this.active,
    this.loggedIn,
    this.email,
    this.homeDir,
  });

  AntigravityAccount.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      label = json['label'] as String,
      isDefault = json['isDefault'] == true,
      active = json['active'] == true,
      loggedIn = json['loggedIn'] as bool?,
      email = json['email'] as String?,
      homeDir = json['homeDir'] as String?;

  final String id;
  final String label;
  final bool isDefault;
  final bool active;
  final bool? loggedIn;
  final String? email;
  final String? homeDir;
}

class BridgeAccountLimit {
  BridgeAccountLimit.fromJson(Map<String, dynamic> json)
    : blocked = json['blocked'] == true,
      scope = json['scope'] as String?,
      warning = json['warning'] == true,
      resetsAt = switch (json['until'] ?? json['resetsAt'] ?? json['resetAt']) {
        final String value => DateTime.tryParse(value),
        final num value => DateTime.fromMillisecondsSinceEpoch(
          (value < 100000000000 ? value * 1000 : value).toInt(),
          isUtc: true,
        ),
        _ => null,
      };

  final bool blocked;
  final String? scope;
  final bool warning;
  final DateTime? resetsAt;
}

class AntigravityQuotaBucket {
  const AntigravityQuotaBucket({
    required this.id,
    required this.name,
    required this.window,
    this.remainingFraction,
    this.resetTime,
    this.description,
  });

  AntigravityQuotaBucket.fromJson(Map<String, dynamic> json)
    : id = (json['id'] as String?) ?? '',
      name = (json['name'] as String?) ?? '',
      window = (json['window'] as String?) ?? '',
      remainingFraction = (json['remainingFraction'] as num?)?.toDouble(),
      resetTime = json['resetTime'] is String
          ? DateTime.tryParse(json['resetTime'] as String)
          : null,
      description = json['description'] as String?;

  final String id;
  final String name;
  final String window;
  final double? remainingFraction;
  final DateTime? resetTime;
  final String? description;
}

class AntigravityQuotaGroup {
  const AntigravityQuotaGroup({
    required this.name,
    this.description,
    this.buckets = const [],
  });

  AntigravityQuotaGroup.fromJson(Map<String, dynamic> json)
    : name = (json['name'] as String?) ?? '',
      description = json['description'] as String?,
      buckets = [
        if (json['buckets'] is List)
          for (final item in json['buckets'] as List)
            if (item is Map)
              AntigravityQuotaBucket.fromJson(Map<String, dynamic>.from(item)),
      ];

  final String name;
  final String? description;
  final List<AntigravityQuotaBucket> buckets;
}

class AntigravityAccountQuota {
  const AntigravityAccountQuota({
    required this.accountId,
    this.groups = const [],
    this.summary = '',
  });

  AntigravityAccountQuota.fromJson(Map<String, dynamic> json)
    : accountId = (json['accountId'] as String?) ?? '',
      groups = [
        if (json['groups'] is List)
          for (final item in json['groups'] as List)
            if (item is Map)
              AntigravityQuotaGroup.fromJson(Map<String, dynamic>.from(item)),
      ],
      summary = (json['summary'] as String?) ?? '';

  final String accountId;
  final List<AntigravityQuotaGroup> groups;
  final String summary;
}

class ClaudeQuotaWindow {
  const ClaudeQuotaWindow({
    required this.id,
    required this.name,
    required this.utilization,
    this.resetsAt,
    this.lockedReason,
  });

  ClaudeQuotaWindow.fromJson(Map<String, dynamic> json)
    : id = (json['id'] as String?) ?? '',
      name = (json['name'] as String?) ?? '',
      utilization = (json['utilization'] as num?)?.toDouble() ?? 0.0,
      resetsAt = json['resetsAt'] is String
          ? DateTime.tryParse(json['resetsAt'] as String)
          : null,
      lockedReason = json['lockedReason'] as String?;

  final String id;
  final String name;
  final double utilization;
  final DateTime? resetsAt;
  final String? lockedReason;
}

class ClaudeUsageBreakdownRow {
  const ClaudeUsageBreakdownRow({
    required this.key,
    required this.name,
    required this.percent,
    required this.percentOfLimit,
  });

  ClaudeUsageBreakdownRow.fromJson(Map<String, dynamic> json)
    : key = (json['key'] as String?) ?? '',
      name = (json['name'] as String?) ?? '',
      percent = (json['percent'] as num?)?.toDouble() ?? 0.0,
      percentOfLimit = (json['percentOfLimit'] as num?)?.toDouble() ?? 0.0;

  final String key;
  final String name;
  final double percent;
  final double percentOfLimit;
}

class ClaudeExtraUsage {
  const ClaudeExtraUsage({
    required this.enabled,
    this.utilization,
    this.usedCredits,
    this.monthlyLimit,
    this.currency,
  });

  ClaudeExtraUsage.fromJson(Map<String, dynamic> json)
    : enabled = json['enabled'] == true,
      utilization = (json['utilization'] as num?)?.toDouble(),
      usedCredits = (json['usedCredits'] as num?)?.toDouble(),
      monthlyLimit = (json['monthlyLimit'] as num?)?.toDouble(),
      currency = json['currency'] as String?;

  final bool enabled;
  final double? utilization;
  final double? usedCredits;
  final double? monthlyLimit;
  final String? currency;
}

class ClaudeAccountQuota {
  const ClaudeAccountQuota({
    required this.accountId,
    required this.source,
    this.plan,
    this.rateLimitTier,
    this.windows = const [],
    this.breakdown = const [],
    this.extraUsage,
    this.localLimit,
    this.note,
  });

  ClaudeAccountQuota.fromJson(Map<String, dynamic> json)
    : accountId = (json['accountId'] as String?) ?? '',
      source = (json['source'] as String?) ?? 'local',
      plan = json['plan'] as String?,
      rateLimitTier = json['rateLimitTier'] as String?,
      windows = [
        if (json['windows'] is List)
          for (final item in json['windows'] as List)
            if (item is Map)
              ClaudeQuotaWindow.fromJson(Map<String, dynamic>.from(item)),
      ],
      breakdown = [
        if (json['breakdown'] is List)
          for (final item in json['breakdown'] as List)
            if (item is Map)
              ClaudeUsageBreakdownRow.fromJson(Map<String, dynamic>.from(item)),
      ],
      extraUsage = json['extraUsage'] is Map
          ? ClaudeExtraUsage.fromJson(
              Map<String, dynamic>.from(json['extraUsage'] as Map),
            )
          : null,
      localLimit = json['localLimit'] is Map
          ? BridgeAccountLimit.fromJson(
              Map<String, dynamic>.from(json['localLimit'] as Map),
            )
          : null,
      note = json['note'] as String?;

  final String accountId;
  final String source;
  final String? plan;
  final String? rateLimitTier;
  final List<ClaudeQuotaWindow> windows;
  final List<ClaudeUsageBreakdownRow> breakdown;
  final ClaudeExtraUsage? extraUsage;
  final BridgeAccountLimit? localLimit;
  final String? note;
}

/// Which part of opening the bridge failed; shown without paths or secrets.
enum BridgeOpenStage { ssh, bootstrap, register, tunnel, info }

class BridgeOpenException implements Exception {
  const BridgeOpenException(this.stage, this.code, {this.status});
  final BridgeOpenStage stage;
  final String? code;
  final int? status;

  String get message => switch (stage) {
    BridgeOpenStage.ssh => 'Không mở được SSH tới server để chuẩn bị bridge. Hãy kiểm tra kết nối rồi thử lại.',
    BridgeOpenStage.bootstrap =>
      'Chưa chuẩn bị được bridge trên server (bootstrap). Hãy thử lại.',
    BridgeOpenStage.register =>
      'Chưa đăng ký được mật khẩu thiết bị với bridge. Hãy thử lại.',
    BridgeOpenStage.tunnel =>
      'Chưa mở được tunnel tới bridge trên server. Hãy thử lại.',
    BridgeOpenStage.info =>
      'Bridge đã chạy nhưng chưa trả lời /info. Hãy thử lại.',
  };

  @override
  String toString() => 'BridgeOpenException(${stage.name}, $code): $message';
}

class BridgeAccountLoadException implements Exception {
  const BridgeAccountLoadException(this.stage, {this.code});
  final String stage;
  final String? code;

  bool get authRejected => stage == 'auth';

  String get message => switch (stage) {
    'auth' => 'Bridge không chấp nhận mật khẩu của thiết bị này',
    'ssh' => 'Không mở được SSH tới server để chuẩn bị bridge. Hãy kiểm tra kết nối rồi thử lại.',
    'bootstrap' =>
      'Chưa chuẩn bị được bridge trên server (bootstrap). Hãy thử lại.',
    'register' =>
      'Chưa đăng ký được mật khẩu thiết bị với bridge. Hãy thử lại.',
    'tunnel' => 'Chưa mở được tunnel tới bridge trên server. Hãy thử lại.',
    'info' => 'Bridge đã chạy nhưng chưa trả lời /info. Hãy thử lại.',
    'bridge' =>
      'Chưa chuẩn bị được kết nối bridge để tải tài khoản Claude. Hãy thử lại.',
    _ =>
      code == 'unauthorized'
          ? 'Bridge từ chối xác thực khi tải tài khoản Claude. Hãy thử lại kết nối bridge.'
          : 'Không tải được tài khoản Claude từ bridge. Hãy thử lại.',
  };

  @override
  String toString() => message;
}

/// The bridge's periodic `opencode: {installed, running, state}` report.
class BridgeOpencodeStatus {
  const BridgeOpencodeStatus({
    this.installed,
    this.running,
    this.state = OpencodeUpdateState.unknown,
  });

  factory BridgeOpencodeStatus.fromJson(Map<String, dynamic> json) =>
      BridgeOpencodeStatus(
        installed: json['installed'] as String?,
        running: json['running'] as String?,
        state: switch (json['state']) {
          'current' => OpencodeUpdateState.current,
          'stale' => OpencodeUpdateState.stale,
          _ => OpencodeUpdateState.unknown,
        },
      );

  final String? installed;
  final String? running;
  final OpencodeUpdateState state;

  OpencodeUpdateStatus get update => OpencodeUpdateStatus(
    installed: installed,
    running: running,
    state: state,
  );
}

class BridgeInfo {
  BridgeInfo.fromJson(Map<String, dynamic> json)
    : version = json['version'] as String,
      pid = json['pid'] as int,
      managedBridge = json['managedBridge'] == true,
      automationRules = json['automationRules'] == true,
      bypassPermissions = json['bypassPermissions'] is bool
          ? json['bypassPermissions'] as bool
          : null,
      scriptSha256 = json['scriptSha256'] is String
          ? json['scriptSha256'] as String
          : null,
      autoArchiveMinutes = json['autoArchiveMinutes'] is int
          ? json['autoArchiveMinutes'] as int
          : null,
      opencode = json['opencode'] is Map<String, dynamic>
          ? BridgeOpencodeStatus.fromJson(bridgeObject(json['opencode']))
          : null,
      backends = bridgeList(json['backends'], BridgeBackendInfo.fromJson);

  final String version;
  final int pid;
  final bool managedBridge;
  final bool automationRules;

  /// Null when the bridge is too old to support bypassing permissions.
  final bool? bypassPermissions;
  final String? scriptSha256;
  final int? autoArchiveMinutes;
  final BridgeOpencodeStatus? opencode;
  final List<BridgeBackendInfo> backends;
}

class BridgeAutomationRule {
  const BridgeAutomationRule({
    required this.id,
    required this.kind,
    required this.target,
    required this.pattern,
    required this.scope,
    this.directory,
    required this.enabled,
    this.preset,
    required this.createdAt,
  });

  factory BridgeAutomationRule.fromJson(Map<String, dynamic> json) =>
      BridgeAutomationRule(
        id: json['id'] as String,
        kind: json['kind'] as String,
        target: json['target'] as String,
        pattern: json['pattern'] as String,
        scope: (json['scope'] as String?) ?? 'server',
        directory: json['directory'] as String?,
        enabled: json['enabled'] == true,
        preset: json['preset'] as String?,
        createdAt: (json['createdAt'] as String?) ?? '',
      );

  final String id;
  final String kind;
  final String target;
  final String pattern;
  final String scope;
  final String? directory;
  final bool enabled;
  final String? preset;
  final String createdAt;

  bool get isAllow => kind == 'allow';
  bool get isAsk => kind == 'ask';
}

class BridgeAutomationPreset {
  const BridgeAutomationPreset({
    required this.id,
    required this.name,
    required this.kind,
    required this.count,
    required this.enabledCount,
    required this.enabled,
  });

  factory BridgeAutomationPreset.fromJson(Map<String, dynamic> json) =>
      BridgeAutomationPreset(
        id: json['id'] as String,
        name: json['name'] as String,
        kind: json['kind'] as String,
        count: (json['count'] as num?)?.toInt() ?? 0,
        enabledCount: (json['enabledCount'] as num?)?.toInt() ?? 0,
        enabled: json['enabled'] == true,
      );

  final String id;
  final String name;
  final String kind;
  final int count;
  final int enabledCount;
  final bool enabled;
}

class BridgeAutomationRulesSnapshot {
  const BridgeAutomationRulesSnapshot({
    required this.rules,
    required this.presets,
  });

  factory BridgeAutomationRulesSnapshot.fromJson(Map<String, dynamic> json) =>
      BridgeAutomationRulesSnapshot(
        rules: bridgeList(json['rules'], BridgeAutomationRule.fromJson),
        presets: bridgeList(json['presets'], BridgeAutomationPreset.fromJson),
      );

  final List<BridgeAutomationRule> rules;
  final List<BridgeAutomationPreset> presets;
}

class BridgeRulePreviewResult {
  const BridgeRulePreviewResult({
    required this.decision,
    this.reason,
    this.matchedRule,
  });

  factory BridgeRulePreviewResult.fromJson(Map<String, dynamic> json) =>
      BridgeRulePreviewResult(
        decision: (json['decision'] as String?) ?? 'ask',
        reason: json['reason'] as String?,
        matchedRule: json['matchedRule'] is Map<String, dynamic>
            ? BridgeAutomationRule.fromJson(bridgeObject(json['matchedRule']))
            : null,
      );

  final String decision;
  final String? reason;
  final BridgeAutomationRule? matchedRule;

  bool get isOnce => decision == 'once';
}

class BackgroundWork {
  const BackgroundWork({
    this.count = 0,
    this.subagents = 0,
    this.shells = 0,
    this.since,
  });
  factory BackgroundWork.fromJson(dynamic value) {
    if (value is! Map) return const BackgroundWork();
    final rawCount = value['count'];
    final rawSubagents = value['subagents'];
    final rawShells = value['shells'];
    final since = value['since'];
    final subagents = rawSubagents is int && rawSubagents > 0
        ? rawSubagents
        : 0;
    final shells = rawShells is int && rawShells > 0 ? rawShells : 0;
    final parsedCount = rawCount is int && rawCount > 0 ? rawCount : 0;
    final count = parsedCount >= subagents + shells
        ? parsedCount
        : subagents + shells;
    return BackgroundWork(
      count: count,
      subagents: subagents,
      shells: shells,
      since: since is num && since > 0
          ? DateTime.fromMillisecondsSinceEpoch(
              (since * 1000).round(),
              isUtc: true,
            )
          : null,
    );
  }

  static const none = BackgroundWork();

  final int count;
  final int subagents;
  final int shells;
  final DateTime? since;

  bool get active => count > 0;

  String get summaryLabel {
    final parts = <String>[
      if (subagents > 0) '$subagents subagent',
      if (shells > 0) '$shells shell',
    ];
    if (parts.isNotEmpty) return parts.join(', ');
    if (count > 1) return '$count tác vụ nền';
    if (count == 1) return '1 tác vụ nền';
    return '';
  }

  Map<String, dynamic> toJson() => {
    'count': count,
    if (subagents > 0) 'subagents': subagents,
    if (shells > 0) 'shells': shells,
    if (since != null) 'since': since!.millisecondsSinceEpoch / 1000,
  };
}

const sessionChildrenOpenMessage =
    'Còn phiên con chưa đóng được nên thao tác chưa hoàn tất.';

class BridgeSession {
  BridgeSession.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      backgroundWork = BackgroundWork.fromJson(json['backgroundWork']),
      backend = json['backend'] as String,
      title = json['title'] as String,
      directory = json['directory'] as String,
      createdAt = DateTime.parse(json['createdAt'] as String),
      updatedAt = DateTime.parse(json['updatedAt'] as String),
      createdAtTrusted = json['createdAtTrusted'] == true,
      lastAssistantResponseAt = DateTime.tryParse(
        json['lastAssistantResponseAt'] as String? ?? '',
      ),
      lastAssistantResponseId = json['lastAssistantResponseId'] as String?,
      assistantResponseIds = json['assistantResponseIds'] is List
          ? List.unmodifiable(
              (json['assistantResponseIds'] as List).whereType<String>().take(
                64,
              ),
            )
          : const [],
      status = BridgeSessionStatus.values.byName(json['status'] as String),
      origin = SessionOrigin.parse(json['origin']),
      autoArchiveEligible = json['autoArchiveEligible'] == true,
      state = AgentSessionState.parse(json['state']),
      liveOnTerminal = json['liveOnTerminal'] is bool
          ? json['liveOnTerminal'] as bool
          : null,
      liveKind = json['liveKind'] as String?,
      parentSessionId = json['parentSessionId'] as String?,
      treeParentId = json['treeParentId'] as String?,
      treeParentVerified = json['treeParentVerified'] == true,
      treeParentIncomplete = json['treeParentVerified'] == false,
      waitingFor = json['waitingFor'] as String?,
      account = json['account'] as String?,
      accountLabel = json['accountLabel'] as String?,
      needsRecovery = json['needsRecovery'] == true,
      archived = json['archived'] as bool?,
      archivedBy = json['archivedBy'] as String?,
      archivedAt = DateTime.tryParse(json['archivedAt'] as String? ?? ''),
      restoredAt = DateTime.tryParse(json['restoredAt'] as String? ?? ''),
      model = json['model'] as String?,
      error = json['error'] is Map ? bridgeObject(json['error']) : const {},
      permissions = json['permissions'] is Map
          ? bridgeObject(json['permissions'])
          : const {},
      handoffPacketId = json['handoffPacketId'] as String?,
      warning = json['warning'] as String?,
      warnings = json['warnings'] is List
          ? List.unmodifiable(
              (json['warnings'] as List).whereType<Map>().map(bridgeObject),
            )
          : const <Map<String, dynamic>>[],
      errors = json['errors'] is List
          ? List.unmodifiable(
              (json['errors'] as List).whereType<Map>().map(
                (value) => bridgeObject(value),
              ),
            )
          : const <Map<String, dynamic>>[];

  final String id;
  final String backend;
  final String title;
  final String directory;
  final BackgroundWork backgroundWork;
  final DateTime createdAt;
  final DateTime updatedAt;
  final bool createdAtTrusted;
  final DateTime? lastAssistantResponseAt;
  final String? lastAssistantResponseId;
  final List<String> assistantResponseIds;
  final BridgeSessionStatus status;
  final SessionOrigin? origin;
  final bool autoArchiveEligible;
  final AgentSessionState? state;
  final bool? liveOnTerminal;
  final String? liveKind;
  final String? parentSessionId;
  final String? treeParentId;
  final bool treeParentVerified;
  final bool treeParentIncomplete;
  final String? waitingFor;
  final String? model;
  final String? account;
  final String? accountLabel;
  final bool needsRecovery;
  final bool? archived;
  final String? archivedBy;
  final DateTime? archivedAt;
  final DateTime? restoredAt;
  final Map<String, dynamic> error, permissions;
  final String? handoffPacketId;
  final String? warning;
  final List<Map<String, dynamic>> errors, warnings;

  bool get hasErrors => errors.isNotEmpty;

  String? get archiveWarningMessage {
    if (warning == null) return null;
    if (warnings.isNotEmpty) {
      return warnings
          .map(
            (issue) =>
                '${issue['backend'] ?? backend} · ${issue['id'] ?? id}: '
                '${issue['message'] ?? 'Đã lưu trữ; chưa xác nhận được tiến trình đã dừng.'}',
          )
          .join('\n');
    }
    return '$backend · $id: Đã lưu trữ; chưa xác nhận được tiến trình đã dừng. Hãy kiểm tra terminal.';
  }

  String get archiveFailureMessage => [
    sessionChildrenOpenMessage,
    for (final failure in errors)
      '${failure['backend'] ?? 'CLI'} · ${failure['id'] ?? id}: '
          '${failure['message'] ?? 'Không đóng được phiên (${failure['code'] ?? 'child_close_failed'}).'}',
  ].join('\n');

  bool get terminalBusy =>
      backend == 'codex' && (liveOnTerminal == true || liveKind != null) ||
      backend == 'claude' &&
          liveOnTerminal == true &&
          liveKind != 'headless' &&
          (state == AgentSessionState.running ||
              state == AgentSessionState.waiting);
}

class BridgeSessionPage {
  const BridgeSessionPage(this.sessions, this.nextCursor, {this.scannedAt});

  final List<BridgeSession> sessions;
  final String? nextCursor;
  final DateTime? scannedAt;
}

class BridgePart {
  BridgePart.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      type = BridgePartType.values.byName(json['type'] as String),
      text = json['text'] as String?,
      tool = json['tool'] as String?,
      input = json['input'],
      output = json['output'],
      status = json['status'] as String?;

  final String id;
  final BridgePartType type;
  final String? text;
  final String? tool;
  final Object? input;
  final Object? output;
  final String? status;
}

class BridgeMessage {
  BridgeMessage.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      role = json['role'] as String,
      pending = json['pending'] == true,
      createdAt = DateTime.parse(json['createdAt'] as String),
      completedAt = DateTime.tryParse(json['completedAt'] as String? ?? ''),
      turnComplete = json['turnComplete'] == true,
      interrupted = json['interrupted'] == true,
      finish = json['finish'] as String?,
      model = json['model'] as String?,
      tokens = json['tokens'] is Map<String, dynamic>
          ? Map.unmodifiable(bridgeObject(json['tokens']))
          : const {},
      parts = bridgeList(json['parts'], BridgePart.fromJson),
      workerTask = json['type'] == 'workerTask'
          ? Map.unmodifiable(bridgeObject(json))
          : null;

  final String id;
  final String role;
  // Task 157: a coding worker shown as a progress card inside the opener's chat.
  final Map<String, dynamic>? workerTask;
  final bool pending;
  final DateTime createdAt;
  final DateTime? completedAt;
  final bool turnComplete;
  final bool interrupted;
  final String? finish;
  final String? model;
  final Map<String, dynamic> tokens;
  final List<BridgePart> parts;
}

class BridgeAutomationState {
  BridgeAutomationState.fromJson(Map<String, dynamic> json)
    : autoAccess = json['autoAccess'] == true,
      autoMerge = json['autoMerge'] == true,
      autoAccessSource = json['autoAccessSource'] as String? ?? 'default',
      autoMergeSource = json['autoMergeSource'] as String? ?? 'default',
      parentSessionId = json['parentSessionId'] as String?,
      autoAccessInheritedFrom = json['autoAccessInheritedFrom'] as String?,
      autoMergeInheritedFrom = json['autoMergeInheritedFrom'] as String?;

  final bool autoAccess;
  final bool autoMerge;
  final String autoAccessSource;
  final String autoMergeSource;
  final String? parentSessionId;
  final String? autoAccessInheritedFrom;
  final String? autoMergeInheritedFrom;

  bool get autoAccessExplicit => autoAccessSource == 'session';
  bool get autoMergeExplicit => autoMergeSource == 'session';
  bool get followsAccess => autoAccessSource == 'parent';
  bool get followsMerge => autoMergeSource == 'parent';
}

class BridgePermission {
  BridgePermission.fromJson(Map<String, dynamic> json)
    : id = _permissionString(json, 'id'),
      backend = _permissionString(json, 'backend'),
      sessionId = _permissionString(json, 'sessionId'),
      tool = _permissionString(json, 'tool'),
      input = json['input'] == null ? {} : bridgeObject(json['input']),
      questions = switch (json['questions']) {
        final List items => [
          for (final item in items)
            if (item is Map) Map<String, dynamic>.from(item),
        ],
        _ => const [],
      },
      automationReason = json['automationReason'] as String?,
      toolUseId = switch (json['toolUseId'] ?? json['tool_use_id']) {
        final String value => value,
        _ => null,
      },
      createdAt = switch (json['createdAt']) {
        final String value =>
          DateTime.tryParse(value) ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        _ => DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      };

  final String id;
  final String backend;
  final String sessionId;
  final String tool;
  final Map<String, dynamic> input;
  final List<Map<String, dynamic>> questions;
  final String? toolUseId;
  final String? automationReason;
  final DateTime createdAt;

  bool get isQuestion => questions.isNotEmpty;
}

class BridgePromptReceipt {
  BridgePromptReceipt.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      accepted = json['accepted'] as bool,
      duplicate = json['duplicate'] as bool,
      recovered = json['recovered'] == true;

  final String id;
  final bool accepted;
  final bool duplicate;
  final bool recovered;
}

enum TerminalQueueItemState {
  queued,
  sending,
  delivered,
  unknown,
  failed;

  static TerminalQueueItemState parse(Object? value) =>
      values.where((state) => state.name == value).firstOrNull ?? unknown;

  bool get pending => this == queued || this == sending;
  bool get needsAttention => this == unknown || this == failed;
}

enum TerminalQueueMode { idle, now }

class TerminalQueueItem {
  const TerminalQueueItem({
    required this.id,
    required this.text,
    this.state = TerminalQueueItemState.queued,
    this.error,
    this.mode = TerminalQueueMode.idle,
    this.reason,
    required this.createdAt,
    this.deliverer,
    this.attachments = const [],
  });

  factory TerminalQueueItem.fromJson(Map<String, dynamic> json) =>
      TerminalQueueItem(
        id: json['id'] as String,
        text: json['text'] as String? ?? '',
        state: TerminalQueueItemState.parse(json['state']),
        error: json['error'] as String?,
        mode:
            TerminalQueueMode.values
                .where((mode) => mode.name == json['mode'])
                .firstOrNull ??
            TerminalQueueMode.idle,
        reason: json['reason'] is String ? json['reason'] as String : null,
        createdAt:
            DateTime.tryParse(json['createdAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        deliverer: json['deliverer'] is String
            ? json['deliverer'] as String
            : null,
        attachments: [
          for (final row in (json['attachments'] as List? ?? const []))
            if (row is Map) Map<String, dynamic>.from(row),
        ],
      );

  final String id;
  final String text;
  final TerminalQueueItemState state;
  final String? error;
  final TerminalQueueMode mode;

  /// Why the bridge still has not typed this message, when it knows.
  final String? reason;
  final DateTime createdAt;

  /// How the bridge delivers this item (`terminal`, `runtime`, `none`, …).
  final String? deliverer;

  /// Images of an app-local item, as `ChatImageAttachment` JSON. Never sent to
  /// the bridge queue.
  final List<Map<String, dynamic>> attachments;

  TerminalQueueItem copyWith({
    TerminalQueueItemState? state,
    String? error,
    bool clearError = false,
    TerminalQueueMode? mode,
    String? reason,
    bool clearReason = false,
  }) => TerminalQueueItem(
    id: id,
    text: text,
    state: state ?? this.state,
    error: clearError ? null : error ?? this.error,
    mode: mode ?? this.mode,
    reason: clearReason ? null : reason ?? this.reason,
    createdAt: createdAt,
    deliverer: deliverer,
    attachments: attachments,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'text': text,
    'state': state.name,
    'error': ?error,
    'mode': mode.name,
    'reason': ?reason,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'deliverer': ?deliverer,
    if (attachments.isNotEmpty) 'attachments': attachments,
  };
}

class TerminalQueueSnapshot {
  const TerminalQueueSnapshot({this.injectable, this.items = const []});

  factory TerminalQueueSnapshot.fromJson(Map<String, dynamic> json) {
    final raw = json['items'];
    return TerminalQueueSnapshot(
      injectable: json['injectable'] is bool
          ? json['injectable'] as bool
          : null,
      items: raw is List
          ? [
              for (final row in raw)
                TerminalQueueItem.fromJson(bridgeObject(row)),
            ]
          : const [],
    );
  }

  /// Null means the bridge cannot tell whether terminal input is safe.
  final bool? injectable;
  final List<TerminalQueueItem> items;
}

class BridgeAttachment {
  const BridgeAttachment({
    required this.path,
    required this.mime,
    required this.name,
  });

  final String path;
  final String mime;
  final String name;

  Map<String, dynamic> toJson() => {'path': path, 'mime': mime, 'name': name};
}

class BridgeEvent {
  BridgeEvent.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      type = json['type'] as String,
      backend = json['backend'] as String,
      sessionId = json['sessionId'] as String? ?? '',
      at = DateTime.parse(json['at'] as String),
      data = bridgeObject(json['data']);

  final String id;
  final String type;
  final String backend;
  final String sessionId;
  final DateTime at;
  final Map<String, dynamic> data;
}

class RcBridgeException implements Exception {
  const RcBridgeException(this.code, this.message, {this.status});

  final String code;
  final String message;
  final int? status;

  @override
  String toString() => 'RcBridgeException($code): $message';
}

class SystemBattery {
  const SystemBattery({required this.percent, required this.status});

  factory SystemBattery.fromJson(Map<String, dynamic> json) => SystemBattery(
    percent: (json['percent'] as num?)?.toInt() ?? 0,
    status: json['status'] as String? ?? '',
  );

  final int percent;
  final String status;
}

class SystemCpuStats {
  const SystemCpuStats({
    required this.cores,
    this.percent,
    this.loadAvg = const [],
    this.temperatureC,
  });

  factory SystemCpuStats.fromJson(Map<String, dynamic> json) {
    final rawLoad = json['loadAvg'];
    return SystemCpuStats(
      percent: (json['percent'] as num?)?.toDouble(),
      cores: (json['cores'] as num?)?.toInt() ?? 1,
      loadAvg: rawLoad is List
          ? [
              for (final value in rawLoad)
                if (value is num) value.toDouble(),
            ]
          : const [],
      temperatureC: (json['temperatureC'] as num?)?.toDouble(),
    );
  }

  final double? percent;
  final int cores;
  final List<double> loadAvg;
  final double? temperatureC;
}

class SystemMemoryStats {
  const SystemMemoryStats({
    required this.totalBytes,
    required this.usedBytes,
    required this.availableBytes,
    required this.percent,
    this.swapTotalBytes = 0,
    this.swapUsedBytes = 0,
    this.swapPercent = 0,
  });

  factory SystemMemoryStats.fromJson(Map<String, dynamic> json) =>
      SystemMemoryStats(
        totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
        usedBytes: (json['usedBytes'] as num?)?.toInt() ?? 0,
        availableBytes: (json['availableBytes'] as num?)?.toInt() ?? 0,
        percent: (json['percent'] as num?)?.toDouble() ?? 0,
        swapTotalBytes: (json['swapTotalBytes'] as num?)?.toInt() ?? 0,
        swapUsedBytes: (json['swapUsedBytes'] as num?)?.toInt() ?? 0,
        swapPercent: (json['swapPercent'] as num?)?.toDouble() ?? 0,
      );

  final int totalBytes;
  final int usedBytes;
  final int availableBytes;
  final double percent;
  final int swapTotalBytes;
  final int swapUsedBytes;
  final double swapPercent;
}

class SystemDiskStats {
  const SystemDiskStats({
    required this.mount,
    required this.totalBytes,
    required this.usedBytes,
    required this.freeBytes,
    required this.percent,
  });

  factory SystemDiskStats.fromJson(Map<String, dynamic> json) =>
      SystemDiskStats(
        mount: json['mount'] as String? ?? '/',
        totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
        usedBytes: (json['usedBytes'] as num?)?.toInt() ?? 0,
        freeBytes: (json['freeBytes'] as num?)?.toInt() ?? 0,
        percent: (json['percent'] as num?)?.toDouble() ?? 0,
      );

  final String mount;
  final int totalBytes;
  final int usedBytes;
  final int freeBytes;
  final double percent;
}

class SystemProcessStat {
  const SystemProcessStat({
    required this.pid,
    required this.name,
    required this.cpuPercent,
    required this.memoryBytes,
  });

  factory SystemProcessStat.fromJson(Map<String, dynamic> json) =>
      SystemProcessStat(
        pid: (json['pid'] as num?)?.toInt() ?? 0,
        name: json['name'] as String? ?? '',
        cpuPercent: (json['cpuPercent'] as num?)?.toDouble() ?? 0,
        memoryBytes: (json['memoryBytes'] as num?)?.toInt() ?? 0,
      );

  final int pid;
  final String name;
  final double cpuPercent;
  final int memoryBytes;
}

class SystemStats {
  const SystemStats({
    required this.hostname,
    required this.os,
    required this.kernel,
    required this.arch,
    required this.cpu,
    required this.memory,
    this.uptimeSeconds,
    this.battery,
    this.disks = const [],
    this.topCpu = const [],
    this.topMemory = const [],
    this.collectedAt,
  });

  factory SystemStats.fromJson(Map<String, dynamic> json) {
    final rawBattery = json['battery'];
    final rawDisks = json['disks'];
    final rawTopCpu = json['topCpu'];
    final rawTopMem = json['topMemory'];
    final collectedMs = (json['collectedAt'] as num?)?.toInt();
    return SystemStats(
      hostname: json['hostname'] as String? ?? '',
      os: json['os'] as String? ?? '',
      kernel: json['kernel'] as String? ?? '',
      arch: json['arch'] as String? ?? '',
      uptimeSeconds: (json['uptimeSeconds'] as num?)?.toInt(),
      battery: rawBattery is Map
          ? SystemBattery.fromJson(bridgeObject(rawBattery))
          : null,
      cpu: SystemCpuStats.fromJson(bridgeObject(json['cpu'])),
      memory: SystemMemoryStats.fromJson(bridgeObject(json['memory'])),
      disks: rawDisks is List
          ? [
              for (final row in rawDisks)
                SystemDiskStats.fromJson(bridgeObject(row)),
            ]
          : const [],
      topCpu: rawTopCpu is List
          ? [
              for (final row in rawTopCpu)
                SystemProcessStat.fromJson(bridgeObject(row)),
            ]
          : const [],
      topMemory: rawTopMem is List
          ? [
              for (final row in rawTopMem)
                SystemProcessStat.fromJson(bridgeObject(row)),
            ]
          : const [],
      collectedAt: collectedMs != null
          ? DateTime.fromMillisecondsSinceEpoch(collectedMs)
          : null,
    );
  }

  final String hostname;
  final String os;
  final String kernel;
  final String arch;
  final int? uptimeSeconds;
  final SystemBattery? battery;
  final SystemCpuStats cpu;
  final SystemMemoryStats memory;
  final List<SystemDiskStats> disks;
  final List<SystemProcessStat> topCpu;
  final List<SystemProcessStat> topMemory;
  final DateTime? collectedAt;
}
