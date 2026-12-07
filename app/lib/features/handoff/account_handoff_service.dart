part of 'handoff_service.dart';

extension _AccountTransfer on HandoffService {
  Future<LaneLink> _transferAccount({
    required OpencodeClient client,
    required RcBridgeClient? bridge,
    required String serverId,
    required OpencodeSession lane,
    required HandoffTarget target,
    required HandoffDepth depth,
    required String reason,
    required Future<void> Function(LaneLink) saveLink,
    EphemeralSessionRegistry? registry,
    LaneLink? retained,
    LaneLink? predecessor,
    bool autoAccess = false,
    bool autoMerge = false,
    Future<void> Function(LaneLink)? prepareTarget,
    void Function(OpencodeSession)? onSourceArchived,
  }) {
    final key = '$serverId/${lane.id}';
    if (_running[key] case final operation?) return operation;
    Future<LaneLink> run() async {
      final existing = retained ?? _completed[key];
      if (existing != null) {
        return resume(
          client: client,
          bridge: bridge,
          link: existing,
          saveLink: saveLink,
          prepareTarget: prepareTarget,
          registry: registry,
          onSourceArchived: onSourceArchived,
        );
      }
      if (!target.enabled ||
          predecessor?.visited.contains(target.identity) == true) {
        throw StateError(
          'Đích đã bị khoá hoặc đã đi qua trong chuỗi bàn giao.',
        );
      }
      final sourceClient = sessionClient(client, lane.id) ?? client;
      BridgeSession? source;
      if (sourceClient is BridgeSessionClient) {
        source = await sourceClient.refreshSession(lane.id);
        if (source.status == BridgeSessionStatus.busy ||
            source.status == BridgeSessionStatus.active ||
            source.waitingFor != null) {
          throw StateError(
            'Hãy dừng phiên đang chạy và trả lời quyền/câu hỏi trước khi chuyển.',
          );
        }
      }
      await _ensureSourceIdle(sourceClient, lane);
      if (target.backend == AgentBackendId.claude && bridge != null) {
        final account = (await bridge.accounts(refresh: true))
            .where((a) => a.id == target.account)
            .firstOrNull;
        if (account == null ||
            account.loggedIn != true ||
            account.hidden ||
            account.busy ||
            accountBlocked(account, DateTime.now())) {
          throw StateError(
            'Tài khoản đích chưa đăng nhập, đang bận hoặc hết limit. Hãy chọn lại.',
          );
        }
      }
      late Map<String, dynamic> packet;
      ChatModel? nativeSummaryModel;
      final packetBacked = lane.backend != AgentBackendId.opencode;
      if (packetBacked) {
        if (bridge == null) throw StateError('Chưa kết nối bridge.');
        packet = await bridge.handoffPacket(
          bridgeLocalId(lane.id),
          target: target.toJson(),
          reason: reason,
          depth: depth.name,
        );
      } else {
        final nativeHistory = await sourceClient.messages(
          lane.id,
          directory: lane.directory,
          limit: null,
        );
        nativeSummaryModel = nativeHistory.reversed
            .map((m) => m.info.model)
            .whereType<ChatModel>()
            .firstOrNull;
        packet = nativeHandoffPacket(
          source: lane,
          history: nativeHistory,
          packetId: 'app-${newMessageId()}',
          inherited: predecessor?.anchors ?? const {},
        );
      }
      var summary = packet['summary'] as String? ?? '';
      packet = inheritHandoffAnchors(
        packet,
        predecessor?.anchors ?? const {},
        finished: source?.state == AgentSessionState.finished,
      );
      if (!packetBacked &&
          target.backend != AgentBackendId.opencode &&
          depth == HandoffDepth.standard) {
        // OpenCode sources cannot use the bridge packet endpoint. Retain its
        // existing tools-denied summary runner on the source's configured model.
        try {
          nativeSummaryModel ??= (await sourceClient.chatOptions(
            directory: lane.directory,
          )).defaultModel;
          if (nativeSummaryModel != null) {
            final request = jsonObject(packet['summaryRequest']);
            final result = await runner.run(
              client: sourceClient,
              model: nativeSummaryModel,
              prompt: request['prompt'] as String,
              system: request['system'] as String?,
              directory: lane.directory,
              registry: registry,
              titlePrefix: 'handoff (tạm)',
            );
            if (result.trim().isNotEmpty) summary = result;
          }
        } catch (_) {
          // The mechanical packet and verbatim anchors are sufficient to resume.
        }
      }
      if (target.backend == AgentBackendId.opencode &&
          (packet['summaryPending'] == true ||
              (!packetBacked && depth == HandoffDepth.standard))) {
        final destination = client is MultiAgentClient
            ? client.opencode
            : client;
        final request = jsonObject(packet['summaryRequest']);
        try {
          if (destination == null || target.model == null) {
            throw StateError('Chưa có model đích.');
          }
          summary = await runner.run(
            client: destination,
            model: target.model!,
            prompt: request['prompt'] as String,
            system: request['system'] as String?,
            titlePrefix: 'handoff (tạm)',
            directory: lane.directory,
            registry: registry,
          );
        } catch (_) {
          summary = packet['summary'] as String? ?? '';
        }
        if (summary.trim().isEmpty) {
          summary = fallbackHandoff(
            request['prompt'] as String? ??
                'Không có bản tóm tắt; đối chiếu các neo và repo ở Pha 0.',
          );
        }
      }
      await _ensureSourceIdle(sourceClient, lane);
      final sourceAccount = source?.account;
      if (target.backend == AgentBackendId.claude && bridge != null) {
        final account = (await bridge.accounts(refresh: true))
            .where((a) => a.id == target.account)
            .firstOrNull;
        if (account == null || accountBlocked(account, DateTime.now())) {
          throw StateError(
            'Tài khoản đích đã hết limit trong lúc chuẩn bị bàn giao. Hãy chọn đích khác.',
          );
        }
      }
      final sourceIdentity = '${lane.backend.name}:${sourceAccount ?? ''}';
      if (target.identity == sourceIdentity) {
        throw StateError('Đích trùng tài khoản/CLI nguồn.');
      }
      final messageId = newMessageId();
      final link = LaneLink(
        serverId: serverId,
        oldId: lane.id,
        newId: '',
        oldTitle: lane.title,
        newTitle: '${nextLaneTitle(lane.title)} [bg:$messageId]',
        directory: lane.directory,
        messageId: messageId,
        summary: redactHandoff(summary),
        reason: reason,
        initialPrompt: redactHandoff(
          (packet['continuationPrompt'] as String).replaceAll(
            '{{SUMMARY}}',
            summary,
          ),
        ),
        model: target.model,
        accepted: false,
        sourceArchive: SourceArchiveStatus.pending,
        packetId: packet['packetId'] as String,
        packetBacked: packetBacked,
        sourceBackend: lane.backend,
        targetBackend: target.backend,
        sourceAccount: sourceAccount,
        targetAccount: target.account,
        visited: {
          ...?predecessor?.visited,
          sourceIdentity,
          target.identity,
        }.toList(),
        depth: depth,
        // The persisted source policy controls app approvals; bridge permissions
        // remain interactive even when an app approval flag is inherited.
        autoAccess: autoAccess,
        autoMerge: autoMerge,
        anchors: {
          for (final key in [
            'goal',
            'currentRequest',
            'constraints',
            'userTurns',
          ])
            key: packet[key],
        },
      );
      await saveLink(link);
      _completed[key] = link;
      return resume(
        client: client,
        bridge: bridge,
        link: link,
        saveLink: saveLink,
        prepareTarget: prepareTarget,
        registry: registry,
        onSourceArchived: onSourceArchived,
      );
    }

    final operation = run();
    _running[key] = operation;
    return operation.whenComplete(() => _running.remove(key));
  }

  Future<void> _ensureSourceIdle(
    OpencodeClient client,
    OpencodeSession source,
  ) async {
    final requests = await Future.wait([
      client is BridgeSessionClient
          ? client.bridge.permissions().then(
              (rows) => rows
                  .map(
                    (p) => PendingRequest(
                      id: p.id,
                      sessionId: client.scoped(p.sessionId),
                    ),
                  )
                  .toList(),
            )
          : client.pendingPermissions(directory: source.directory),
      client.pendingQuestions(directory: source.directory),
    ]);
    if (requests.expand((r) => r).any((r) => r.sessionId == source.id)) {
      throw StateError(
        'Đang chờ quyền hoặc câu hỏi; hãy trả lời trước khi chuyển.',
      );
    }
    final busy = client is BridgeSessionClient
        ? const {
            BridgeSessionStatus.busy,
            BridgeSessionStatus.active,
          }.contains((await client.refreshSession(source.id)).status)
        : const {'busy', 'retry', 'active'}.contains(
            (await client.sessionStatus(
              directory: source.directory,
            ))[source.id]?.type,
          );
    if (busy) {
      throw StateError(
        'Phiên đang chạy. Hãy dừng (interrupt) trước khi chuyển.',
      );
    }
  }

  Future<LaneLink> _createAccountDestination(
    OpencodeClient client,
    RcBridgeClient? bridge,
    LaneLink link,
    Future<void> Function(LaneLink) saveLink,
    EphemeralSessionRegistry? registry,
  ) async {
    final destination = client is MultiAgentClient
        ? client.forBackend(link.targetBackend)
        : client;
    OpencodeSession? created;
    if (link.targetBackend == AgentBackendId.opencode) {
      // Native create APIs lack idempotency keys. A durable, unique title recovers
      // a lost response, including the crash between create and saving the ID.
      final rows = destination is BridgeSessionClient
          ? (await destination.bridge.sessions(
              backend: link.targetBackend.name,
              directory: link.directory,
            )).map(destination.normalizeSession).toList()
          : await destination.sessions(link.directory);
      created = rows.where((s) => s.title == link.newTitle).firstOrNull;
      if (created == null && link.createAttempted) {
        throw StateError(
          'Chưa xác nhận được kết quả tạo phiên đích. Hãy kết nối lại để đối chiếu; liên kết đã được giữ.',
        );
      }
    }
    if (created == null) {
      if (link.targetBackend == AgentBackendId.claude && bridge != null) {
        final account = (await bridge.accounts(refresh: true))
            .where((a) => a.id == link.targetAccount)
            .firstOrNull;
        if (account == null ||
            account.loggedIn != true ||
            account.hidden ||
            accountBlocked(account, DateTime.now())) {
          throw StateError(
            'Tài khoản đích không còn sẵn sàng; phiên nguồn chưa được lưu trữ.',
          );
        }
      }
      link = link.copyWith(createAttempted: true);
      await saveLink(link);
      final expectedTitle =
          link.packetBacked && link.targetBackend != AgentBackendId.opencode
          ? link.targetBackend == AgentBackendId.claude
                ? 'Claude Code'
                : 'Antigravity'
          : link.newTitle;
      registry?.beginHandoffTarget(expectedTitle);
      try {
        if (link.targetBackend == AgentBackendId.opencode) {
          created = await destination.createSession(
            link.directory,
            title: link.newTitle,
            askToolPermission: true,
          );
        } else {
          if (bridge == null || destination is! BridgeSessionClient) {
            throw StateError('Chưa kết nối CLI đích.');
          }
          created = destination.normalizeSession(
            await bridge.createSession(
              backend: link.targetBackend.name,
              directory: link.directory,
              account: link.targetAccount,
              model: link.model?.modelId,
              title: link.newTitle,
              handoffPacketId: link.packetBacked ? link.packetId : null,
              idempotencyKey: link.packetBacked ? null : link.messageId,
              permissions: {
                'permissionMode': 'interactive',
                'autoAccess': link.autoAccess,
              },
            ),
          );
        }
        registry?.markHandoffTarget(created.id);
      } catch (error) {
        final rejected =
            error is RcBridgeException && (error.status ?? 500) < 500 ||
            error is OpencodeHttpException && error.statusCode < 500;
        if (rejected) await saveLink(link.copyWith(createAttempted: false));
        rethrow;
      } finally {
        registry?.endHandoffTarget(expectedTitle);
      }
    }
    link = link.copyWith(newId: created.id, newTitle: created.title);
    await saveLink(link);
    _completed['${link.serverId}/${link.oldId}'] = link;
    return link;
  }
}
