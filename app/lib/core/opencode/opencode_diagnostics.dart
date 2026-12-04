import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'chat_models.dart';
import 'request_failure.dart';

final opencodeDiagnosticsProvider = Provider<void Function(OpencodeDiagnostic)>(
  (ref) =>
      (diagnostic) =>
          developer.log(jsonEncode(diagnostic.toJson()), name: 'rc.chat'),
);

// A fixed allowlist keeps prompt text, error messages, response bodies, headers
// and provider configuration out of both diagnostics and application state.
class OpencodeDiagnostic {
  const OpencodeDiagnostic({
    required this.event,
    required this.serverId,
    required this.sessionId,
    required this.directory,
    this.endpoint,
    this.messageId,
    this.messageIds,
    this.model,
    this.failure,
    this.hasMore,
  });

  final String event;
  final String serverId;
  final String sessionId;
  final String directory;
  final String? endpoint;
  final String? messageId;
  final List<String>? messageIds;
  final ChatModel? model;
  final OpencodeRequestFailure? failure;
  final bool? hasMore;

  Map<String, Object?> toJson() => {
    'event': event,
    'serverId': serverId,
    'sessionId': sessionId,
    'directory': directory,
    'endpoint': ?endpoint,
    'messageId': ?messageId,
    if (messageIds != null) 'messageIds': messageIds,
    if (model != null) ...{
      'providerId': model!.providerId,
      'modelId': model!.modelId,
    },
    if (failure != null) ...{
      'kind': failure!.kind,
      'attempts': failure!.attempts,
      'statusCode': ?failure!.statusCode,
    },
    'hasMore': ?hasMore,
  };
}
