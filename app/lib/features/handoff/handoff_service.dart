import '../../core/agents/agent_backend_id.dart';
import '../../core/opencode/ephemeral_session_registry.dart';
import '../../core/opencode/message_id.dart';
import '../../core/opencode/opencode_client.dart';
import '../onboarding/temporary_prompt.dart';
import 'handoff_policy.dart';
import 'handoff_transcript.dart';

enum SourceArchiveStatus {
  notRequested,
  pending,
  waiting,
  failed,
  unsupported,
  completed,
}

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
    this.sourceArchive = SourceArchiveStatus.notRequested,
    this.markerMessageId,
    this.markerComplete = false,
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
  final SourceArchiveStatus sourceArchive;
  final String? markerMessageId;
  final bool markerComplete;
  bool get needsSourceArchive =>
      accepted &&
      sourceArchive != SourceArchiveStatus.notRequested &&
      sourceArchive != SourceArchiveStatus.completed;
  bool get retrySourceArchive =>
      needsSourceArchive && sourceArchive != SourceArchiveStatus.unsupported;
  String? get archiveMessage => !accepted
      ? null
      : switch (sourceArchive) {
          SourceArchiveStatus.pending =>
            'Đã bàn giao. Đang chờ lưu trữ phiên cũ.',
          SourceArchiveStatus.waiting => 'Đã bàn giao. Phiên cũ đang chạy hoặc chờ quyền/câu hỏi; sẽ lưu trữ khi rảnh.',
          SourceArchiveStatus.failed => 'Đã bàn giao. Chưa lưu trữ được phiên cũ; sẽ thử lại khi kết nối hoặc làm mới.',
          SourceArchiveStatus.unsupported => 'Đã bàn giao. Server opencode chưa hỗ trợ lưu trữ; hãy cập nhật server.',
          SourceArchiveStatus.notRequested ||
          SourceArchiveStatus.completed => null,
        };
  LaneLink markAccepted() => copyWith(accepted: true);
  LaneLink copyWith({
    bool? accepted,
    SourceArchiveStatus? sourceArchive,
    bool? markerComplete,
  }) => LaneLink(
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
    accepted: accepted ?? this.accepted,
    sourceArchive: sourceArchive ?? this.sourceArchive,
    markerMessageId: markerMessageId,
    markerComplete: markerComplete ?? this.markerComplete,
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
    'sourceArchive': sourceArchive.name,
    'markerMessageId': markerMessageId,
    'markerComplete': markerComplete,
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
    // Legacy accepted links may already have been restored by the user. Only
    // migrate interrupted deliveries into the new cleanup workflow.
    sourceArchive:
        SourceArchiveStatus.values
            .where((status) => status.name == json['sourceArchive'])
            .firstOrNull ??
        (json['accepted'] == false && json['initialPrompt'] is String
            ? SourceArchiveStatus.pending
            : SourceArchiveStatus.notRequested),
    markerMessageId: json['markerMessageId'] as String?,
    markerComplete: json['markerComplete'] == true,
  );
}

/// A retained instance serializes transfers by source ID. Persistence is injected
/// so the same workflow runs from Flutter and the real-server Dart smoke.
class HandoffService {
  HandoffService({this.runner = const TemporaryPromptRunner()});
  final TemporaryPromptRunner runner;
  final _running = <String, Future<LaneLink>>{};
  final _completed = <String, LaneLink>{};
  final _resuming = <String, Future<LaneLink>>{};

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
    void Function(OpencodeSession)? onSourceArchived,
  }) {
    final key = '$serverId/${lane.id}';
    if (_running[key] case final operation?) return operation;
    if (_completed[key] case final link?) return Future.value(link);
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
      onSourceArchived: onSourceArchived,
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
    void Function(OpencodeSession)? onSourceArchived,
  }) async {
    if (lane.backend != AgentBackendId.opencode) {
      throw StateError('Chỉ bàn giao phiên opencode.');
    }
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
      sourceArchive: SourceArchiveStatus.pending,
      markerMessageId: writeMarker ? newMessageId() : null,
    );
    try {
      await saveLink(link);
    } catch (_) {
      await client.deleteSession(next.id, directory: lane.directory);
      rethrow;
    }
    return resume(
      client: client,
      link: link,
      saveLink: saveLink,
      onSourceArchived: onSourceArchived,
    );
  }

  /// Reconcile an interrupted send before retrying its stable message ID. Never
  /// create a second successor, including after an app restart.
  Future<LaneLink> resume({
    required OpencodeClient client,
    required LaneLink link,
    required Future<void> Function(LaneLink) saveLink,
    void Function(OpencodeSession)? onSourceArchived,
  }) {
    final key = '${link.serverId}/${link.oldId}';
    if (_resuming[key] case final operation?) return operation;
    final cached = _completed[key];
    if (cached?.newId == link.newId &&
        cached?.sourceArchive == SourceArchiveStatus.completed) {
      return Future.value(cached!);
    }
    final operation = _resume(
      client: client,
      link: link,
      saveLink: saveLink,
      onSourceArchived: onSourceArchived,
    );
    _resuming[key] = operation;
    return operation.whenComplete(() => _resuming.remove(key));
  }

  Future<LaneLink> _resume({
    required OpencodeClient client,
    required LaneLink link,
    required Future<void> Function(LaneLink) saveLink,
    void Function(OpencodeSession)? onSourceArchived,
  }) async {
    if (!link.accepted) {
      if (link.initialPrompt == null) return link;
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
      link = link.markAccepted();
      // Do not archive until delivery confirmation itself is durable.
      await saveLink(link);
    }
    _completed['${link.serverId}/${link.oldId}'] = link;
    if (!link.needsSourceArchive) return link;
    return _archiveSource(client, link, saveLink, onSourceArchived);
  }

  Future<OpencodeSession> _source(OpencodeClient client, LaneLink link) async {
    final source = (await client.sessions(link.directory))
        .where((session) => session.id == link.oldId)
        .firstOrNull;
    if (link.oldId.isEmpty ||
        link.oldId == link.newId ||
        source == null ||
        source.backend != AgentBackendId.opencode ||
        (source.directory.isNotEmpty && source.directory != link.directory)) {
      throw StateError('Không xác nhận được phiên nguồn của bàn giao.');
    }
    return source;
  }

  Future<bool> _sourceWaiting(OpencodeClient client, LaneLink link) async {
    final requests = await Future.wait([
      client.pendingPermissions(directory: link.directory),
      client.pendingQuestions(directory: link.directory),
    ]);
    // Read status last, immediately before the next source mutation.
    final status = (await client.sessionStatus(
      directory: link.directory,
    ))[link.oldId];
    return const {'busy', 'retry', 'active'}.contains(status?.type) ||
        requests
            .expand((rows) => rows)
            .any((request) => request.sessionId == link.oldId);
  }

  Future<LaneLink> _archiveSource(
    OpencodeClient client,
    LaneLink link,
    Future<void> Function(LaneLink) saveLink,
    void Function(OpencodeSession)? onSourceArchived,
  ) async {
    Future<LaneLink> remember(SourceArchiveStatus status) async {
      final next = link.copyWith(sourceArchive: status);
      if (next.sourceArchive != link.sourceArchive) await saveLink(next);
      _completed['${link.serverId}/${link.oldId}'] = next;
      return next;
    }

    Future<LaneLink> complete(OpencodeSession source) {
      onSourceArchived?.call(
        OpencodeSession(
          id: source.id,
          projectId: source.projectId,
          directory: link.directory,
          parentId: source.parentId,
          title: source.title,
          updatedAt: source.updatedAt,
          archivedAt: source.archivedAt,
        ),
      );
      return remember(SourceArchiveStatus.completed);
    }

    try {
      // Reconcile before any marker or PATCH, including after a lost response.
      final source = await _source(client, link);
      if (source.archivedAt != null) return await complete(source);
      if (!await client.supportsSessionArchive()) {
        return await remember(SourceArchiveStatus.unsupported);
      }
      if (await _sourceWaiting(client, link)) {
        return await remember(SourceArchiveStatus.waiting);
      }
      if (link.markerMessageId != null && !link.markerComplete) {
        final messages = await client.messages(
          link.oldId,
          directory: link.directory,
          limit: null,
        );
        if (!messages.any(
          (message) => message.info.id == link.markerMessageId,
        )) {
          await client.promptAsync(
            link.oldId,
            directory: link.directory,
            messageId: link.markerMessageId,
            noReply: true,
            text:
                '➡️ Đã chuyển sang lane mới: ${link.newTitle} (${link.newId})',
          );
        }
        // prompt_async can acknowledge before the noReply write finishes.
        // Leave cleanup pending until the stable marker is visible, so a
        // delayed source touch cannot land after our archive PATCH.
        final confirmed = await client.messages(
          link.oldId,
          directory: link.directory,
          limit: null,
        );
        if (!confirmed.any(
          (message) => message.info.id == link.markerMessageId,
        )) {
          return await remember(SourceArchiveStatus.pending);
        }
        link = link.copyWith(markerComplete: true);
        await saveLink(link);
      }
      if (await _sourceWaiting(client, link)) {
        return await remember(SourceArchiveStatus.waiting);
      }
      OpencodeSession archived;
      try {
        archived = await client.updateSession(
          link.oldId,
          directory: link.directory,
          archivedAt: DateTime.now().toUtc(),
        );
      } catch (error) {
        // The server may have applied PATCH even when its response was lost.
        archived = await _source(client, link);
        if (archived.archivedAt == null) {
          if (error is OpencodeHttpException &&
              const {404, 405, 501}.contains(error.statusCode)) {
            return await remember(SourceArchiveStatus.unsupported);
          }
          rethrow;
        }
      }
      if (archived.id != link.oldId ||
          archived.backend != AgentBackendId.opencode ||
          (archived.directory.isNotEmpty &&
              archived.directory != link.directory)) {
        throw StateError('Phản hồi lưu trữ không thuộc phiên nguồn.');
      }
      if (archived.archivedAt == null) archived = await _source(client, link);
      if (archived.archivedAt == null) {
        throw StateError('Server chưa xác nhận lưu trữ phiên nguồn.');
      }
      return await complete(archived);
    } catch (_) {
      // Delivery already succeeded. Cleanup failures must leave the successor
      // usable, with a separate retry state instead of a delivery exception.
      final pending = link.copyWith(sourceArchive: SourceArchiveStatus.failed);
      try {
        await saveLink(pending);
      } catch (_) {
        // The persisted accepted/pending link still permits reconciliation.
      }
      _completed['${link.serverId}/${link.oldId}'] = pending;
      return pending;
    }
  }
}
