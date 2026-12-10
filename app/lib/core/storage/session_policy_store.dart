import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../agents/agent_backend_id.dart';
import 'secure_store.dart';

typedef SessionPolicyKey = ({
  String serverId,
  AgentBackendId backend,
  String sessionId,
});

class SessionPermissionPolicy {
  const SessionPermissionPolicy({
    this.autoAccess = false,
    this.autoMerge = false,
  });
  final bool autoAccess;
  final bool autoMerge;
}

enum AutoPermissionStatus { reserved, approved, failed }

class AutoPermissionAttempt {
  const AutoPermissionAttempt({
    required this.status,
    required this.label,
    required this.at,
  });
  final AutoPermissionStatus status;
  // Only a tool name or a fixed command label; never tool input.
  final String label;
  final DateTime at;

  AutoPermissionAttempt withStatus(AutoPermissionStatus value) =>
      AutoPermissionAttempt(status: value, label: label, at: at);

  Map<String, dynamic> toJson() => {
    'status': status.name,
    'label': label,
    'at': at.toIso8601String(),
  };
}

class SessionPolicyRecord {
  const SessionPolicyRecord({
    this.policy = const SessionPermissionPolicy(),
    this.attempts = const {},
    this.inheritedAccess = false,
    this.inheritedMerge = false,
    this.unconfirmedAccess = false,
    this.unconfirmedMerge = false,
  });

  /// The user never chose this switch here, so the parent one applies.
  final bool inheritedAccess;
  final bool inheritedMerge;

  /// The user changed this switch, but the bridge has not acknowledged it yet.
  final bool unconfirmedAccess;
  final bool unconfirmedMerge;
  final SessionPermissionPolicy policy;
  final Map<String, AutoPermissionAttempt> attempts;

  bool get inherited => inheritedAccess && inheritedMerge;
}

final sessionPolicyStoreProvider = Provider(
  (ref) => SessionPolicyStore(ref.read(secureStoreProvider)),
);

class SessionPolicyStore {
  const SessionPolicyStore(this.storage);
  final SecureStore storage;

  static String key(SessionPolicyKey scope) =>
      'chat.session-policy.v1.${base64Url.encode(utf8.encode(jsonEncode([scope.serverId, scope.backend.name, scope.sessionId])))}';

  Future<SessionPolicyRecord> read(SessionPolicyKey scope) async {
    final raw = await storage.read(key(scope));
    if (raw == null) {
      return const SessionPolicyRecord(
        inheritedAccess: true,
        inheritedMerge: true,
      );
    }
    final data = jsonDecode(raw) as Map<String, dynamic>;
    final legacyInherited = data['inherited'] == true;
    return SessionPolicyRecord(
      inheritedAccess: data['inheritedAccess'] == true || legacyInherited,
      inheritedMerge: data['inheritedMerge'] == true || legacyInherited,
      unconfirmedAccess: data['unconfirmedAccess'] == true,
      unconfirmedMerge: data['unconfirmedMerge'] == true,
      policy: SessionPermissionPolicy(
        autoAccess: data['autoAccess'] == true,
        autoMerge: data['autoMerge'] == true,
      ),
      attempts: {
        for (final entry
            in (data['attempts'] as Map<String, dynamic>? ?? {}).entries)
          entry.key: AutoPermissionAttempt(
            // A process may have stopped after POST but before saving its result.
            // Leave that request for manual review instead of submitting twice.
            status: entry.value['status'] == 'approved'
                ? AutoPermissionStatus.approved
                : AutoPermissionStatus.failed,
            label: entry.value['label'] as String,
            at: DateTime.parse(entry.value['at'] as String),
          ),
      },
    );
  }

  Future<void> write(SessionPolicyKey scope, SessionPolicyRecord record) =>
      storage.write(
        key(scope),
        jsonEncode({
          'autoAccess': record.policy.autoAccess,
          'autoMerge': record.policy.autoMerge,
          if (record.inheritedAccess) 'inheritedAccess': true,
          if (record.inheritedMerge) 'inheritedMerge': true,
          if (record.unconfirmedAccess) 'unconfirmedAccess': true,
          if (record.unconfirmedMerge) 'unconfirmedMerge': true,
          'attempts': {
            for (final entry in record.attempts.entries)
              entry.key: entry.value.toJson(),
          },
        }),
      );
}
