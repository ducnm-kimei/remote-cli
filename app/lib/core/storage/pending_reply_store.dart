import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'secure_store.dart';

final pendingReplyStoreProvider = Provider(
  (ref) => PendingReplyStore(ref.watch(secureStoreProvider)),
);

enum PendingReplyKind { answer, reject, permission }

/// An answer to a question / permission card that has not reached the server.
class PendingReply {
  const PendingReply({
    required this.requestId,
    required this.kind,
    required this.createdAt,
    this.answers = const [],
    this.permissionReply,
    this.message,
    this.attempts = 0,
    this.stalled = false,
    this.waiting = false,
  });

  factory PendingReply.answer(
    String requestId,
    List<List<String>> answers, {
    DateTime? now,
  }) => PendingReply(
    requestId: requestId,
    kind: PendingReplyKind.answer,
    answers: answers,
    createdAt: now ?? DateTime.now().toUtc(),
  );

  factory PendingReply.reject(String requestId, {DateTime? now}) =>
      PendingReply(
        requestId: requestId,
        kind: PendingReplyKind.reject,
        createdAt: now ?? DateTime.now().toUtc(),
      );

  factory PendingReply.permission(
    String requestId,
    String reply, {
    String? message,
    DateTime? now,
  }) => PendingReply(
    requestId: requestId,
    kind: PendingReplyKind.permission,
    permissionReply: reply,
    message: message,
    createdAt: now ?? DateTime.now().toUtc(),
  );

  factory PendingReply.fromJson(Map<String, dynamic> json) => PendingReply(
    requestId: json['requestId'] as String,
    kind:
        PendingReplyKind.values
            .where((kind) => kind.name == json['kind'])
            .firstOrNull ??
        PendingReplyKind.answer,
    answers: [
      for (final row in (json['answers'] as List? ?? const []))
        [for (final value in (row as List)) '$value'],
    ],
    permissionReply: json['permissionReply'] as String?,
    message: json['message'] as String?,
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    attempts: json['attempts'] as int? ?? 0,
    stalled: json['stalled'] == true,
  );

  final String requestId;
  final PendingReplyKind kind;
  final List<List<String>> answers;

  /// `once`, `always` or `reject` for a permission card.
  final String? permissionReply;
  final String? message;
  final DateTime createdAt;
  final int attempts;

  /// Automatic retries are exhausted; only the user's retry tap resends.
  final bool stalled;

  /// The first delivery attempt failed (or has no client yet), so the reply is
  /// waiting for a retry. False while the first attempt is still in flight.
  final bool waiting;

  /// What the card shows as the chosen answer while the reply is pending.
  String get label => switch (kind) {
    PendingReplyKind.answer => answers.expand((a) => a).join(', '),
    PendingReplyKind.reject => 'reject',
    PendingReplyKind.permission => permissionReply ?? 'once',
  };

  PendingReply copyWith({int? attempts, bool? stalled, bool? waiting}) =>
      PendingReply(
        requestId: requestId,
        kind: kind,
        answers: answers,
        permissionReply: permissionReply,
        message: message,
        createdAt: createdAt,
        attempts: attempts ?? this.attempts,
        stalled: stalled ?? this.stalled,
        waiting: waiting ?? this.waiting,
      );

  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    'kind': kind.name,
    if (answers.isNotEmpty) 'answers': answers,
    'permissionReply': ?permissionReply,
    'message': ?message,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'attempts': attempts,
    'stalled': stalled,
  };
}

/// Durable replies so a pending answer survives an app restart.
class PendingReplyStore {
  const PendingReplyStore(this.storage);
  final SecureStore storage;

  static String key(String serverId, String sessionId) =>
      'chat.pendingReplies.v1.$serverId.$sessionId';

  Future<List<PendingReply>> read(String serverId, String sessionId) async {
    final raw = await storage.read(key(serverId, sessionId));
    if (raw == null) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return [
      for (final row in decoded)
        if (row is Map) PendingReply.fromJson(Map<String, dynamic>.from(row)),
    ];
  }

  Future<void> write(
    String serverId,
    String sessionId,
    List<PendingReply> items,
  ) => items.isEmpty
      ? storage.delete(key(serverId, sessionId))
      : storage.write(
          key(serverId, sessionId),
          jsonEncode([for (final item in items) item.toJson()]),
        );
}
