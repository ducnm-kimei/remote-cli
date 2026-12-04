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
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final String username;
  final ServerAuthType authType;
  final String? hostKeyFingerprint;
  final DateTime createdAt;

  ServerProfile withHostKeyFingerprint(String? fingerprint) => ServerProfile(
    id: id,
    name: name,
    host: host,
    port: port,
    username: username,
    authType: authType,
    hostKeyFingerprint: fingerprint,
    createdAt: createdAt,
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
  );
}
