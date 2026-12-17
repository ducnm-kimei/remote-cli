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
  bool get bgAttach => this['bgAttach'] == true;
  bool get permissionAutomation => this['permissionAutomation'] == true;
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
  final int? sessionCount;
  final String? defaultModel;
  final BridgeAccountLimit? limit;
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

/// Which part of opening the bridge failed; shown without paths or secrets.
enum BridgeOpenStage { ssh, bootstrap, register, tunnel, info }

class BridgeOpenException implements Exception {
  const BridgeOpenException(this.stage, this.code);
  final BridgeOpenStage stage;
  final String? code;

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
  final String? scriptSha256;
  final int? autoArchiveMinutes;
  final BridgeOpencodeStatus? opencode;
  final List<BridgeBackendInfo> backends;
}

class BackgroundWork {
  const BackgroundWork({this.count = 0, this.since});
  factory BackgroundWork.fromJson(dynamic value) {
    if (value is! Map) return const BackgroundWork();
    final count = value['count'];
    final since = value['since'];
    return BackgroundWork(
      count: count is int && count > 0 ? count : 0,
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
  final DateTime? since;

  bool get active => count > 0;

  Map<String, dynamic> toJson() => {
    'count': count,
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
  final String? toolUseId;
  final String? automationReason;
  final DateTime createdAt;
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
      );

  final String id;
  final String text;
  final TerminalQueueItemState state;
  final String? error;
  final TerminalQueueMode mode;

  /// Why the bridge still has not typed this message, when it knows.
  final String? reason;
  final DateTime createdAt;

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
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'text': text,
    'state': state.name,
    'error': ?error,
    'mode': mode.name,
    'reason': ?reason,
    'createdAt': createdAt.toUtc().toIso8601String(),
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
