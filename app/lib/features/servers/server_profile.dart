import '../../core/agents/agent_backend_id.dart';

enum ServerAuthType { password, privateKey }

class ServerProfile {
  const ServerProfile({
    required this.id,
    required this.name,
    required this.host,
    this.port = 22,
    required this.username,
    required this.authType,
    this.hostKeyFingerprint,
    required this.createdAt,
    this.enabledBackends = const {AgentBackendId.opencode},
    this.hasSelectedBackends = true,
    this.cliChoiceVersion = 0,
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final String username;
  final ServerAuthType authType;
  final String? hostKeyFingerprint;
  final DateTime createdAt;
  final Set<AgentBackendId> enabledBackends;
  final bool hasSelectedBackends;
  final int cliChoiceVersion;

  ServerProfile withHostKeyFingerprint(String? fingerprint) => ServerProfile(
    id: id,
    name: name,
    host: host,
    port: port,
    username: username,
    authType: authType,
    hostKeyFingerprint: fingerprint,
    createdAt: createdAt,
    enabledBackends: enabledBackends,
    hasSelectedBackends: hasSelectedBackends,
    cliChoiceVersion: cliChoiceVersion,
  );

  ServerProfile withBackends(Set<AgentBackendId> backends) => ServerProfile(
    id: id,
    name: name,
    host: host,
    port: port,
    username: username,
    authType: authType,
    hostKeyFingerprint: hostKeyFingerprint,
    createdAt: createdAt,
    enabledBackends: Set.unmodifiable(backends),
    hasSelectedBackends: true,
    cliChoiceVersion: 1,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    'username': username,
    'authType': authType.name,
    'hostKeyFingerprint': hostKeyFingerprint,
    'createdAt': createdAt.toIso8601String(),
    'enabledBackends': enabledBackends.map((id) => id.name).toList()..sort(),
    'hasSelectedBackends': hasSelectedBackends,
    'cliChoiceVersion': cliChoiceVersion,
  };

  factory ServerProfile.fromJson(Map<String, dynamic> json) => ServerProfile(
    id: json['id'] as String,
    name: json['name'] as String,
    host: json['host'] as String,
    port: json['port'] as int? ?? 22,
    username: json['username'] as String,
    authType: ServerAuthType.values.byName(json['authType'] as String),
    hostKeyFingerprint: json['hostKeyFingerprint'] as String?,
    createdAt: DateTime.parse(json['createdAt'] as String),
    enabledBackends: json['enabledBackends'] is List
        ? Set.unmodifiable(
            (json['enabledBackends'] as List)
                .map(AgentBackendId.parse)
                .whereType<AgentBackendId>(),
          )
        : const {AgentBackendId.opencode},
    hasSelectedBackends: json['hasSelectedBackends'] as bool? ?? false,
    cliChoiceVersion: json['cliChoiceVersion'] as int? ?? 0,
  );
}
