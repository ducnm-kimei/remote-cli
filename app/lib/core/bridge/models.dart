import 'dart:collection';

import '../agents/session_classification.dart';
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
  String? get permissionMode => this['permissionMode'] as String?;
}

class BridgeBackendInfo {
  BridgeBackendInfo.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      installed = json['installed'] as bool,
      version = json['version'] as String?,
      loggedIn = json['loggedIn'] as bool?,
      binary = json['binary'] as String?,
      accounts = json['accounts'] == null
          ? const []
          : bridgeList(json['accounts'], BridgeAccount.fromJson),
      capabilities = json['capabilities'] is Map<String, dynamic>
          ? BridgeCapabilities.fromJson(bridgeObject(json['capabilities']))
          : null;

  final String id;
  final bool installed;
  final String? version;
  final bool? loggedIn;
  final String? binary;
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
      email = json['email'] as String?,
      plan = json['plan'] as String?;

  final String id;
  final String label;
  final String configDir;
  final bool? loggedIn;
  final String? email;
  final String? plan;
}

class BridgeInfo {
  BridgeInfo.fromJson(Map<String, dynamic> json)
    : version = json['version'] as String,
      pid = json['pid'] as int,
      backends = bridgeList(json['backends'], BridgeBackendInfo.fromJson);

  final String version;
  final int pid;
  final List<BridgeBackendInfo> backends;
}

class BridgeSession {
  BridgeSession.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      backend = json['backend'] as String,
      title = json['title'] as String,
      directory = json['directory'] as String,
      createdAt = DateTime.parse(json['createdAt'] as String),
      updatedAt = DateTime.parse(json['updatedAt'] as String),
      status = BridgeSessionStatus.values.byName(json['status'] as String),
      origin = SessionOrigin.parse(json['origin']),
      state = AgentSessionState.parse(json['state']),
      account = json['account'] as String?,
      accountLabel = json['accountLabel'] as String?,
      model = json['model'] as String?;

  final String id;
  final String backend;
  final String title;
  final String directory;
  final DateTime createdAt;
  final DateTime updatedAt;
  final BridgeSessionStatus status;
  final SessionOrigin? origin;
  final AgentSessionState? state;
  final String? model;
  final String? account;
  final String? accountLabel;
}

class BridgeSessionPage {
  const BridgeSessionPage(this.sessions, this.nextCursor);

  final List<BridgeSession> sessions;
  final String? nextCursor;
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
      parts = bridgeList(json['parts'], BridgePart.fromJson);

  final String id;
  final String role;
  final bool pending;
  final DateTime createdAt;
  final List<BridgePart> parts;
}

class BridgePermission {
  BridgePermission.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      backend = json['backend'] as String,
      sessionId = json['sessionId'] as String,
      tool = json['tool'] as String,
      input = bridgeObject(json['input']),
      toolUseId = json['toolUseId'] as String?,
      createdAt = DateTime.parse(json['createdAt'] as String);

  final String id;
  final String backend;
  final String sessionId;
  final String tool;
  final Map<String, dynamic> input;
  final String? toolUseId;
  final DateTime createdAt;
}

class BridgePromptReceipt {
  BridgePromptReceipt.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      accepted = json['accepted'] as bool,
      duplicate = json['duplicate'] as bool;

  final String id;
  final bool accepted;
  final bool duplicate;
}

class BridgeEvent {
  BridgeEvent.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      type = json['type'] as String,
      backend = json['backend'] as String,
      sessionId = json['sessionId'] as String,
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
