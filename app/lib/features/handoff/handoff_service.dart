import '../../core/opencode/ephemeral_session_registry.dart';
import '../../core/opencode/message_id.dart';
import '../../core/opencode/opencode_client.dart';
import '../onboarding/temporary_prompt.dart';
import 'handoff_policy.dart';
import 'handoff_transcript.dart';

class LaneLink {
  const LaneLink({
    required this.serverId,
    required this.oldId,
    required this.newId,
    required this.oldTitle,
    required this.newTitle,
    required this.directory,
    required this.messageId,
    required this.summary,
    required this.reason,
    this.initialPrompt,
    this.model,
    this.agent,
    this.accepted = true,
  });
  final String serverId,
      oldId,
      newId,
      oldTitle,
      newTitle,
      directory,
      messageId,
      summary,
      reason;
  final String? initialPrompt;
  final ChatModel? model;
  final String? agent;
  final bool accepted;
  LaneLink markAccepted() => LaneLink(
    serverId: serverId,
    oldId: oldId,
    newId: newId,
    oldTitle: oldTitle,
    newTitle: newTitle,
    directory: directory,
    messageId: messageId,
    summary: summary,
    reason: reason,
    initialPrompt: initialPrompt,
    model: model,
    agent: agent,
  );
  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'oldId': oldId,
    'newId': newId,
    'oldTitle': oldTitle,
    'newTitle': newTitle,
    'directory': directory,
    'messageId': messageId,
    'summary': summary,
    'reason': reason,
    'initialPrompt': initialPrompt,
    'model': model?.toJson(),
    'agent': agent,
    'accepted': accepted,
  };
  factory LaneLink.fromJson(Map<String, dynamic> json) => LaneLink(
    serverId: json['serverId'] as String,
    oldId: json['oldId'] as String,
    newId: json['newId'] as String,
    oldTitle: json['oldTitle'] as String,
    newTitle: json['newTitle'] as String,
    directory: json['directory'] as String,
    messageId: json['messageId'] as String,
    summary: json['summary'] as String,
    reason: json['reason'] as String,
    initialPrompt: json['initialPrompt'] as String?,
    model: json['model'] is Map
        ? ChatModel.fromJson(jsonObject(json['model']))
        : null,
    agent: json['agent'] as String?,
    accepted: json['accepted'] != false,
  );
}

/// A retained instance serializes transfers by source ID. Persistence is injected
/// so the same workflow runs from Flutter and the real-server Dart smoke.
class HandoffService {
  HandoffService({this.runner = const TemporaryPromptRunner()});
  final TemporaryPromptRunner runner;
  final _running = <String, Future<LaneLink>>{};
  final _completed = <String, LaneLink>{};

  Future<LaneLink> transfer({
    required OpencodeClient client,
    required String serverId,
    required OpencodeSession lane,
    required ChatModel model,
    EphemeralSessionRegistry? registry,
    String? agent,
    String? pending,
    required String reason,
    required Future<void> Function(LaneLink) saveLink,
    List<ChatMessage>? history,
    bool writeMarker = false,
  }) {
    final key = '$serverId/${lane.id}';
    if (_completed[key] case final link?) return Future.value(link);
    if (_running[key] case final operation?) return operation;
    final operation = _transfer(
      client: client,
      serverId: serverId,
      lane: lane,
      model: model,
      registry: registry,
      agent: agent,
      pending: pending,
      reason: reason,
      history: history,
      writeMarker: writeMarker,
      saveLink: (link) async {
        await saveLink(link);
        // Once persisted, never create another successor after an HTTP timeout.
        _completed[key] = link;
      },
    );
    _running[key] = operation;
    return operation.whenComplete(() => _running.remove(key));
  }

  Future<LaneLink> _transfer({
    required OpencodeClient client,
    required String serverId,
    required OpencodeSession lane,
    required ChatModel model,
    EphemeralSessionRegistry? registry,
    String? agent,
    String? pending,
    required String reason,
    required Future<void> Function(LaneLink) saveLink,
    List<ChatMessage>? history,
    required bool writeMarker,
  }) async {
    history ??= await client.messages(
      lane.id,
      directory: lane.directory,
      limit: null,
    );
    final transcript = condenseTranscript(history);
    var summary = '';
    try {
      // Deliberately keep the lane's configured model; no free-model fallback.
      summary = await runner.run(
        client: client,
        model: model,
        prompt: '$handoffPrompt$transcript',
        titlePrefix: 'handoff (tạm)',
        registry: registry,
        system: handoffSystem,
        directory: lane.directory,
      );
    } catch (_) {
      summary = fallbackHandoff(transcript);
    }
    if (summary.trim().isEmpty) summary = fallbackHandoff(transcript);
    if ((await client.sessionStatus(
          directory: lane.directory,
        ))[lane.id]?.isBusy ==
        true) {
      throw StateError('Lane đã chạy trở lại; sẽ kiểm tra sau khi rảnh.');
    }
    final title = nextLaneTitle(lane.title);
    registry?.beginHandoffTarget(title);
    late OpencodeSession next;
    try {
      next = await client.createSession(lane.directory, title: title);
      registry?.markHandoffTarget(next.id);
    } finally {
      registry?.endHandoffTarget(title);
    }
    final link = LaneLink(
      serverId: serverId,
      oldId: lane.id,
      newId: next.id,
      oldTitle: lane.title,
      newTitle: next.title,
      directory: lane.directory,
      messageId: newMessageId(),
      summary: summary,
      reason: reason,
      initialPrompt: continuationPrompt(lane.id, summary, pending: pending),
      model: model,
      agent: agent,
      accepted: false,
    );
    try {
      await saveLink(link);
    } catch (_) {
      await client.deleteSession(next.id, directory: lane.directory);
      rethrow;
    }
    final delivered = await resume(
      client: client,
      link: link,
      saveLink: saveLink,
    );
    if (writeMarker) {
      try {
        await client.promptAsync(
          lane.id,
          directory: lane.directory,
          noReply: true,
          text: '➡️ Đã chuyển sang lane mới: ${next.title} (${next.id})',
        );
      } catch (_) {
        // The durable app link remains authoritative on older servers.
      }
    }
    return delivered;
  }

  /// Reconcile an interrupted send before retrying its stable message ID. Never
  /// create a second successor, including after an app restart.
  Future<LaneLink> resume({
    required OpencodeClient client,
    required LaneLink link,
    required Future<void> Function(LaneLink) saveLink,
  }) async {
    if (link.accepted || link.initialPrompt == null) return link;
    final messages = await client.messages(
      link.newId,
      directory: link.directory,
      limit: null,
    );
    if (!messages.any((m) => m.info.id == link.messageId)) {
      await client.promptAsync(
        link.newId,
        directory: link.directory,
        text: link.initialPrompt!,
        messageId: link.messageId,
        model: link.model,
        agent: link.agent,
      );
    }
    final delivered = link.markAccepted();
    await saveLink(delivered);
    _completed['${link.serverId}/${link.oldId}'] = delivered;
    return delivered;
  }
}
