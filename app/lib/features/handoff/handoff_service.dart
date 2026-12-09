import 'dart:async';

import '../../core/agents/agent_backend_id.dart';
import '../../core/agents/backend_capabilities.dart';
import '../../core/agents/multi_agent_client.dart';
import '../../core/bridge/bridge_session_client.dart';
import '../../core/bridge/rc_bridge_client.dart';
import '../../core/opencode/ephemeral_session_registry.dart';
import '../../core/opencode/message_id.dart';
import '../../core/opencode/opencode_client.dart';
import '../onboarding/temporary_prompt.dart';
import 'handoff_policy.dart';
import 'handoff_transcript.dart';
import 'account_handoff_models.dart';
import 'handoff_packet.dart';

part 'account_handoff_service.dart';

// Carries the same accepted link through native preflight and transport guards.
// The decorator still performs a fresh tree check before the mutation.
const handoffSessionArchive = #handoffSessionArchive;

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
    this.packetId,
    this.packetBacked = false,
    this.sourceBackend = AgentBackendId.opencode,
    this.targetBackend = AgentBackendId.opencode,
    this.sourceAccount,
    this.targetAccount,
    this.visited = const [],
    this.depth = HandoffDepth.lite,
    this.createAttempted = false,
    this.autoAccess = false,
    this.autoMerge = false,
    this.anchors = const {},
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
  final String? packetId, sourceAccount, targetAccount;
  final AgentBackendId sourceBackend, targetBackend;
  final List<String> visited;
  final HandoffDepth depth;
  final bool packetBacked, createAttempted, autoAccess, autoMerge;
  final Map<String, dynamic> anchors;
  bool get accountHandoff => packetId != null;
  String? get takeoverReference {
    if (!accepted || newId.isEmpty) return null;
    final prefix = '${targetBackend.name}:';
    return newId.startsWith(prefix) ? newId : '$prefix$newId';
  }

  Map<String, dynamic>? get takeoverTarget {
    final reference = takeoverReference;
    return reference == null
        ? null
        : {
            'backend': targetBackend.name,
            'id': reference.substring(reference.indexOf(':') + 1),
          };
  }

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
    String? newId,
    String? newTitle,
    bool? createAttempted,
    String? packetId,
    String? initialPrompt,
    String? summary,
    Map<String, dynamic>? anchors,
  }) => LaneLink(
    serverId: serverId,
    oldId: oldId,
    newId: newId ?? this.newId,
    oldTitle: oldTitle,
    newTitle: newTitle ?? this.newTitle,
    directory: directory,
    messageId: messageId,
    summary: summary ?? this.summary,
    reason: reason,
    initialPrompt: initialPrompt ?? this.initialPrompt,
    model: model,
    agent: agent,
    accepted: accepted ?? this.accepted,
    sourceArchive: sourceArchive ?? this.sourceArchive,
    markerMessageId: markerMessageId,
    markerComplete: markerComplete ?? this.markerComplete,
    packetId: packetId ?? this.packetId,
    packetBacked: packetBacked,
    sourceBackend: sourceBackend,
    targetBackend: targetBackend,
    sourceAccount: sourceAccount,
    targetAccount: targetAccount,
    visited: visited,
    depth: depth,
    createAttempted: createAttempted ?? this.createAttempted,
    autoAccess: autoAccess,
    autoMerge: autoMerge,
    anchors: anchors ?? this.anchors,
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
    'packetId': packetId,
    'packetBacked': packetBacked,
    'sourceBackend': sourceBackend.name,
    'targetBackend': targetBackend.name,
    'sourceAccount': sourceAccount,
    'targetAccount': targetAccount,
    'visited': visited,
    'depth': depth.name,
    'createAttempted': createAttempted,
    'autoAccess': autoAccess,
    'autoMerge': autoMerge,
    'anchors': anchors,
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
    packetId: json['packetId'] as String?,
    packetBacked: json['packetBacked'] == true,
    sourceBackend:
        AgentBackendId.parse(json['sourceBackend']) ??
        backendForSession(json['oldId'] as String),
    targetBackend:
        AgentBackendId.parse(json['targetBackend']) ??
        backendForSession(json['newId'] as String),
    sourceAccount: json['sourceAccount'] as String?,
    targetAccount: json['targetAccount'] as String?,
    visited: jsonStrings(json['visited']),
    depth: json['depth'] == 'standard'
        ? HandoffDepth.standard
        : HandoffDepth.lite,
    createAttempted: json['createAttempted'] == true,
    autoAccess: json['autoAccess'] == true,
    autoMerge: json['autoMerge'] == true,
    anchors: jsonObject(json['anchors']),
  );
}

/// A retained instance serializes transfers by source ID. Persistence is injected
/// so the same workflow runs from Flutter and the real-server Dart smoke.
class HandoffService {
  HandoffService({
    this.runner = const TemporaryPromptRunner(),
    this.canArchiveNativeSource,
    this.authPollDelay = const Duration(seconds: 1),
  });
  final TemporaryPromptRunner runner;
  final Duration authPollDelay;
  // Integration point for task 086's native session tree guard.
  final Future<bool> Function(OpencodeClient client, LaneLink link)?
  canArchiveNativeSource;
  final _running = <String, Future<LaneLink>>{};
  final _completed = <String, LaneLink>{};
  final _resuming = <String, Future<LaneLink>>{};

  void forgetUncreated(String serverId, String oldId) {
    final key = '$serverId/$oldId';
    if (_running.containsKey(key) || _resuming.containsKey(key)) {
      throw StateError('Đang bàn giao, chưa thể đổi đích.');
    }
    final link = _completed[key];
    if (link == null ||
        link.newId.isEmpty && !link.accepted && !link.createAttempted) {
      _completed.remove(key);
    }
  }

  Future<LaneLink> transfer({
    required OpencodeClient client,
    required String serverId,
    required OpencodeSession lane,
    ChatModel? model,
    EphemeralSessionRegistry? registry,
    String? agent,
    String? pending,
    required String reason,
    required Future<void> Function(LaneLink) saveLink,
    List<ChatMessage>? history,
    bool writeMarker = false,
    void Function(OpencodeSession)? onSourceArchived,
    HandoffTarget? target,
    HandoffDepth depth = HandoffDepth.lite,
    RcBridgeClient? bridge,
    LaneLink? retained,
    LaneLink? predecessor,
    bool autoAccess = false,
    bool autoMerge = false,
    Future<void> Function(LaneLink)? prepareTarget,
    Future<bool> Function()? confirmForceClose,
    Future<String?> Function()? forceArchiveSource,
    Future<bool> Function(String warning)? confirmContinueAfterWarning,
  }) {
    if (target != null) {
      return _transferAccount(
        client: client,
        bridge: bridge,
        serverId: serverId,
        lane: lane,
        target: target,
        depth: depth,
        reason: reason,
        registry: registry,
        retained: retained,
        predecessor: predecessor,
        autoAccess: autoAccess,
        autoMerge: autoMerge,
        saveLink: saveLink,
        prepareTarget: prepareTarget,
        onSourceArchived: onSourceArchived,
        confirmForceClose: confirmForceClose,
        forceArchiveSource: forceArchiveSource,
        confirmContinueAfterWarning: confirmContinueAfterWarning,
      );
    }
    if (model == null) throw StateError('Lane chưa có model để tóm tắt.');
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
      predecessor: predecessor,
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
    LaneLink? predecessor,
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
    final title = keptLaneTitle(lane.title);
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
      visited: predecessor?.visited ?? const [],
      anchors: predecessor?.anchors ?? const {},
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
    RcBridgeClient? bridge,
    Future<void> Function(LaneLink)? prepareTarget,
    EphemeralSessionRegistry? registry,
    bool sourceClosed = false,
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
      bridge: bridge,
      prepareTarget: prepareTarget,
      registry: registry,
      sourceClosed: sourceClosed,
    );
    _resuming[key] = operation;
    return operation.whenComplete(() => _resuming.remove(key));
  }

  Future<LaneLink> _resume({
    required OpencodeClient client,
    required LaneLink link,
    required Future<void> Function(LaneLink) saveLink,
    void Function(OpencodeSession)? onSourceArchived,
    RcBridgeClient? bridge,
    Future<void> Function(LaneLink)? prepareTarget,
    EphemeralSessionRegistry? registry,
    bool sourceClosed = false,
  }) async {
    if (link.accountHandoff && link.newId.isEmpty) {
      if (!sourceClosed && await _sourceWaiting(client, link, bridge: bridge)) {
        throw StateError(
          'Phiên nguồn đang chạy hoặc chờ quyền/câu hỏi. Hãy xử lý trước khi thử lại.',
        );
      }
      try {
        link = await _createAccountDestination(
          client,
          bridge,
          link,
          saveLink,
          registry,
          sourceClosed: sourceClosed,
        );
      } on RcBridgeException catch (error) {
        if (error.code != 'packet_expired' ||
            bridge == null ||
            !link.packetBacked) {
          rethrow;
        }
        // The bridge rejects expiration before its first create transaction.
        // Refresh just that draft, retaining the outbox ID and source policy.
        final source = await bridge.session(bridgeLocalId(link.oldId));
        final packet = inheritHandoffAnchors(
          await bridge.handoffPacket(
            bridgeLocalId(link.oldId),
            target: {
              'backend': link.targetBackend.name,
              'account': ?link.targetAccount,
              if (link.model != null) 'model': link.model!.modelId,
            },
            reason: link.reason,
            depth: link.depth.name,
          ),
          link.anchors,
          finished: source.state == AgentSessionState.finished,
        );
        link = link.copyWith(
          packetId: packet['packetId'] as String,
          initialPrompt: redactHandoff(packet['continuationPrompt'] as String),
          summary: redactHandoff(packet['summary'] as String? ?? ''),
          createAttempted: false,
          anchors: {
            for (final key in [
              'goal',
              'currentRequest',
              'userTurns',
              'constraints',
            ])
              key: packet[key],
          },
        );
        await saveLink(link);
        _completed['${link.serverId}/${link.oldId}'] = link;
        link = await _createAccountDestination(
          client,
          bridge,
          link,
          saveLink,
          registry,
          sourceClosed: sourceClosed,
        );
      }
    }
    if (!link.accepted) {
      if (link.initialPrompt == null) return link;
      await prepareTarget?.call(link);
      if (!await _handoffReceived(client, link)) {
        if (link.accountHandoff &&
            !sourceClosed &&
            await _sourceWaiting(client, link, bridge: bridge)) {
          throw StateError(
            'Phiên nguồn đang chạy hoặc chờ quyền/câu hỏi; chưa gửi bàn giao.',
          );
        }
        try {
          await client.promptAsync(
            link.newId,
            directory: link.directory,
            text: link.initialPrompt!,
            messageId: link.messageId,
            model: link.model,
            agent: link.agent,
          );
        } catch (_) {
          // A timed-out POST can already be durable at the destination.
          if (!link.accountHandoff) rethrow;
          if (!await _handoffReceived(client, link)) rethrow;
        }
      }
      link = link.markAccepted();
      // Do not archive until delivery confirmation itself is durable.
      await saveLink(link);
    }
    _completed['${link.serverId}/${link.oldId}'] = link;
    if (!link.needsSourceArchive) return link;
    return _archiveSource(client, link, saveLink, onSourceArchived, bridge);
  }

  Future<OpencodeSession> _source(OpencodeClient client, LaneLink link) async {
    final selected = sessionClient(client, link.oldId) ?? client;
    final source = selected is BridgeSessionClient
        ? selected.normalizeSession(await selected.refreshSession(link.oldId))
        : (await selected.sessions(link.directory))
              .where((session) => session.id == link.oldId)
              .firstOrNull;
    if (link.oldId.isEmpty ||
        link.oldId == link.newId ||
        source == null ||
        source.backend != link.sourceBackend ||
        (source.directory.isNotEmpty && source.directory != link.directory)) {
      throw StateError('Không xác nhận được phiên nguồn của bàn giao.');
    }
    return source;
  }

  Future<bool> _handoffReceived(OpencodeClient client, LaneLink link) async {
    final selected = sessionClient(client, link.newId);
    if (link.accountHandoff && selected is BridgeSessionClient) {
      String? before;
      do {
        final rows = await selected.bridge.messages(
          selected.local(link.newId),
          limit: 500,
          before: before,
        );
        if (rows.any((m) => m.id == link.messageId && !m.pending)) return true;
        if (rows.length < 500 || rows.first.id == before) return false;
        before = rows.first.id;
      } while (true);
    }
    return (await client.messages(
      link.newId,
      directory: link.directory,
      limit: null,
    )).any((m) => m.info.id == link.messageId);
  }

  Future<bool> _sourceWaiting(
    OpencodeClient client,
    LaneLink link, {
    RcBridgeClient? bridge,
    bool allowLimited = true,
  }) async {
    try {
      await _ensureSourceIdle(
        client,
        OpencodeSession(
          id: link.oldId,
          directory: link.directory,
          backend: link.sourceBackend,
        ),
        bridge: bridge,
        allowLimited: allowLimited,
      );
      return false;
    } on StateError {
      return true;
    }
  }

  Future<LaneLink> _archiveSource(
    OpencodeClient client,
    LaneLink link,
    Future<void> Function(LaneLink) saveLink,
    void Function(OpencodeSession)? onSourceArchived,
    RcBridgeClient? bridge,
  ) async {
    Future<LaneLink> remember(SourceArchiveStatus status) async {
      final next = link.copyWith(sourceArchive: status);
      if (next.sourceArchive != link.sourceArchive) await saveLink(next);
      _completed['${link.serverId}/${link.oldId}'] = next;
      return next;
    }

    Future<LaneLink> complete(OpencodeSession source) {
      onSourceArchived?.call(
        source is AccountSession
            ? source
            : OpencodeSession(
                id: source.id,
                projectId: source.projectId,
                directory: link.directory,
                parentId: source.parentId,
                title: source.title,
                updatedAt: source.updatedAt,
                archivedAt: source.archivedAt,
                backend: source.backend,
              ),
      );
      return remember(SourceArchiveStatus.completed);
    }

    try {
      // Reconcile before any marker or PATCH, including after a lost response.
      final source = await _source(client, link);
      if (source.archivedAt != null) return await complete(source);
      final selected = sessionClient(client, link.oldId) ?? client;
      if (!await selected.supportsSessionArchive()) {
        return await remember(SourceArchiveStatus.unsupported);
      }
      if (await _sourceWaiting(
        client,
        link,
        bridge: bridge,
        allowLimited: false,
      )) {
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
      if (await _sourceWaiting(
        client,
        link,
        bridge: bridge,
        allowLimited: false,
      )) {
        return await remember(SourceArchiveStatus.waiting);
      }
      OpencodeSession archived;
      try {
        final target = link.takeoverTarget;
        if (target == null) {
          throw StateError('Chưa xác nhận phiên đích đã nhận bàn giao.');
        }
        if (selected is BridgeSessionClient) {
          final direct = await selected.bridge.isDirectSessionChild(
            opener: {
              'backend': link.sourceBackend.name,
              'id': selected.local(link.oldId),
            },
            opened: target,
          );
          archived = await selected.archiveAfterHandoff(
            link.oldId,
            takeover: direct ? target : null,
          );
        } else {
          if (await canArchiveNativeSource?.call(client, link) == false) {
            return await remember(SourceArchiveStatus.waiting);
          }
          if (await _sourceWaiting(
            client,
            link,
            bridge: bridge,
            allowLimited: false,
          )) {
            return await remember(SourceArchiveStatus.waiting);
          }
          archived = await runZoned(
            () => client.updateSession(
              link.oldId,
              directory: link.directory,
              archivedAt: DateTime.now().toUtc(),
            ),
            zoneValues: {handoffSessionArchive: link},
          );
        }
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
          archived.backend != link.sourceBackend ||
          (archived.directory.isNotEmpty &&
              archived.directory != link.directory)) {
        throw StateError('Phản hồi lưu trữ không thuộc phiên nguồn.');
      }
      if (archived.archivedAt == null) archived = await _source(client, link);
      if (archived.archivedAt == null) {
        throw StateError('Server chưa xác nhận lưu trữ phiên nguồn.');
      }
      return await complete(archived);
    } catch (error) {
      // Delivery already succeeded. Cleanup failures must leave the successor
      // usable, with a separate retry state instead of a delivery exception.
      final pending = link.copyWith(
        sourceArchive:
            error is RcBridgeException &&
                error.status == 409 &&
                error.code == 'session_children_open'
            ? SourceArchiveStatus.waiting
            : SourceArchiveStatus.failed,
      );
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
