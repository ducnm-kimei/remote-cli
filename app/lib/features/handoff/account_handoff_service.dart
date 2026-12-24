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
    Future<bool> Function()? confirmForceClose,
    Future<String?> Function()? forceArchiveSource,
    Future<bool> Function(String warning)? confirmContinueAfterWarning,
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
      final source = await _ensureSourceIdle(
        client,
        lane,
        bridge: bridge,
        deferForceable: true,
      );
      if (target.backend == AgentBackendId.claude && bridge != null) {
        final account = await _checkedAccount(bridge, target.account);
        if (account == null ||
            account.loggedIn != true ||
            account.hidden ||
            accountBlocked(account, DateTime.now())) {
          throw StateError(
            'Tài khoản đích chưa đăng nhập, đã ẩn hoặc hết limit. Hãy chọn lại.',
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
      final signal = await _ensureSourceIdle(
        client,
        lane,
        bridge: bridge,
        deferForceable: true,
      );
      var sourceClosed = false;
      if (signal != null && _forceableHeld(signal)) {
        final canForce = capabilitiesFor(client, lane.id).forceArchive;
        if (canForce &&
            forceArchiveSource != null &&
            confirmForceClose != null) {
          if (!await confirmForceClose()) {
            throw StateError('Đã huỷ chuyển để giữ tiến trình terminal.');
          }
          final warning = await forceArchiveSource();
          if (warning == 'process_not_identified') {
            final proceed =
                await confirmContinueAfterWarning?.call(warning!) ?? false;
            if (!proceed) {
              throw StateError(
                'Chưa xác định được tiến trình terminal; tiến trình có thể còn chạy. Đã dừng chuyển.',
              );
            }
          }
          sourceClosed = true;
        } else if (!isHandoffUsageLimit(signal.error)) {
          throw StateError(
            canForce
                ? 'Phiên đang chạy hoặc được terminal/workflow giữ. Hãy dừng (interrupt) trước khi chuyển.'
                : 'Phiên đang mở ở terminal không có rcc nên app không dừng được. Hãy đóng phiên thủ công hoặc cập nhật bridge.',
          );
        }
        // A usage-limited turn is already dead: keep the old behaviour and let
        // the archive step wait for the terminal when force is unavailable.
      }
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
        newTitle: keptLaneTitle(lane.title),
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
        sourceClosed: sourceClosed,
      );
    }

    final operation = run();
    _running[key] = operation;
    return operation.whenComplete(() => _running.remove(key));
  }

  // An unfinished auth probe is not a logout: wait for it, then say so.
  Future<BridgeAccount?> _checkedAccount(
    RcBridgeClient bridge,
    String? id,
  ) async {
    final account = (await bridge.accountsWhenChecked(
      waitFor: (a) => a.id == id && !a.hidden,
      delay: authPollDelay,
    )).where((a) => a.id == id).firstOrNull;
    if (account != null && !account.hidden && account.loggedIn == null) {
      throw StateError(
        account.authChecking
            ? 'Đang kiểm tra đăng nhập tài khoản đích. Hãy thử lại sau ít giây.'
            : account.authStatusMessage,
      );
    }
    return account;
  }

  Future<BridgeSession?> _ensureSourceIdle(
    OpencodeClient client,
    OpencodeSession source, {
    RcBridgeClient? bridge,
    bool allowLimited = true,
    bool deferForceable = false,
  }) async {
    final selected = sessionClient(client, source.id) ?? client;
    final daemon = selected is BridgeSessionClient
        ? selected.bridge
        : bridge ?? (client is MultiAgentClient ? client.bridge : null);
    // Ownership must still match. A usage-limit turn is dead even if its
    // terminal, workflow or pending requests survive; only cleanup needs idle.
    final signal = selected is BridgeSessionClient
        ? await selected.refreshSession(source.id)
        : daemon != null && (daemon.processSignals || daemon.scannedAt != null)
        ? await daemon.session(source.id)
        : source is AccountSession
        ? source.source
        : null;
    if (signal != null) {
      final expectedId = selected is BridgeSessionClient
          ? selected.local(source.id)
          : source.id;
      if (signal.id != expectedId ||
          signal.backend != source.backend.name ||
          (signal.directory.isNotEmpty &&
              signal.directory != source.directory)) {
        throw StateError('Không xác nhận được ownership của phiên nguồn.');
      }
      if (allowLimited && isHandoffUsageLimit(signal.error)) return signal;
      if (signal.waitingFor != null ||
          signal.state == AgentSessionState.waiting) {
        throw StateError(
          'Đang chờ quyền hoặc câu hỏi; hãy trả lời trước khi chuyển.',
        );
      }
      if (signal.liveOnTerminal == true ||
          signal.liveKind != null ||
          signal.state == AgentSessionState.running ||
          const {
            BridgeSessionStatus.busy,
            BridgeSessionStatus.active,
          }.contains(signal.status)) {
        // A real turn still owns the source. Only a session left open by a
        // terminal/workflow with no active turn may be force-closed later.
        final running =
            signal.state == AgentSessionState.running ||
            const {
              BridgeSessionStatus.busy,
              BridgeSessionStatus.active,
            }.contains(signal.status);
        if (!running && deferForceable) {
          // Defer the terminal/workflow decision until a handoff packet exists.
        } else {
          throw StateError(
            'Phiên đang chạy hoặc được terminal/workflow giữ. Hãy dừng (interrupt) trước khi chuyển.',
          );
        }
      }
    }
    final requests = await Future.wait([
      selected is BridgeSessionClient
          ? selected.bridge.permissions().then(
              (rows) => rows
                  .where((p) => p.backend == source.backend.name)
                  .map(
                    (p) => PendingRequest(
                      id: p.id,
                      sessionId: selected.scoped(p.sessionId),
                    ),
                  )
                  .toList(),
            )
          : selected.pendingPermissions(directory: source.directory),
      selected.pendingQuestions(directory: source.directory),
      if (selected is! BridgeSessionClient && daemon != null)
        daemon.permissions().then(
          (rows) => [
            for (final p in rows)
              if (p.backend == source.backend.name)
                PendingRequest(id: p.id, sessionId: p.sessionId),
          ],
        ),
    ]);
    if (requests.expand((r) => r).any((r) => r.sessionId == source.id)) {
      throw StateError(
        'Đang chờ quyền hoặc câu hỏi; hãy trả lời trước khi chuyển.',
      );
    }
    // Keep the shared client's bridge ownership information even when the
    // source's prompt/history APIs are served by the native OpenCode client.
    if (selected is! BridgeSessionClient &&
        const {'busy', 'retry', 'active'}.contains(
          (await selected.sessionStatus(
            directory: source.directory,
          ))[source.id]?.type,
        )) {
      throw StateError(
        'Phiên đang chạy. Hãy dừng (interrupt) trước khi chuyển.',
      );
    }
    return signal;
  }

  bool _forceableHeld(BridgeSession signal) {
    final limited = isHandoffUsageLimit(signal.error);
    final running =
        !limited &&
        (signal.state == AgentSessionState.running ||
            const {
              BridgeSessionStatus.busy,
              BridgeSessionStatus.active,
            }.contains(signal.status));
    return !running &&
        (signal.liveOnTerminal == true || signal.liveKind != null);
  }

  Future<LaneLink> _createAccountDestination(
    OpencodeClient client,
    RcBridgeClient? bridge,
    LaneLink link,
    Future<void> Function(LaneLink) saveLink,
    EphemeralSessionRegistry? registry, {
    bool sourceClosed = false,
  }) async {
    final destination = client is MultiAgentClient
        ? client.forBackend(link.targetBackend)
        : client;
    OpencodeSession? created;
    // OpenCode has no idempotency key: create under a unique title so a lost
    // response can be matched, then give the session its real name back.
    final markedTitle = '${link.newTitle} [bg:${link.messageId}]';
    if (link.targetBackend == AgentBackendId.opencode) {
      // Native create APIs lack idempotency keys. A durable, unique title recovers
      // a lost response, including the crash between create and saving the ID.
      final rows = destination is BridgeSessionClient
          ? (await destination.bridge.sessions(
              backend: link.targetBackend.name,
              directory: link.directory,
            )).map(destination.normalizeSession).toList()
          : await destination.sessions(link.directory);
      created = rows.where((s) => s.title == markedTitle).firstOrNull;
      if (created == null && link.createAttempted) {
        throw StateError(
          'Chưa xác nhận được kết quả tạo phiên đích. Hãy kết nối lại để đối chiếu; liên kết đã được giữ.',
        );
      }
    }
    if (created == null) {
      if (link.targetBackend == AgentBackendId.claude && bridge != null) {
        final account = await _checkedAccount(bridge, link.targetAccount);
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
      final expectedTitle = link.targetBackend == AgentBackendId.opencode
          ? markedTitle
          : link.newTitle;
      registry?.beginHandoffTarget(expectedTitle);
      try {
        if (!sourceClosed) {
          await _ensureSourceIdle(
            client,
            OpencodeSession(
              id: link.oldId,
              directory: link.directory,
              backend: link.sourceBackend,
            ),
            bridge: bridge,
          );
        }
        if (link.targetBackend == AgentBackendId.opencode) {
          created = await destination.createSession(
            link.directory,
            title: markedTitle,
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
    link = link.copyWith(newId: created.id);
    await saveLink(link);
    if (created.title == markedTitle) {
      try {
        await destination.updateSession(
          created.id,
          directory: link.directory,
          title: link.newTitle,
        );
      } catch (_) {
        // Cosmetic only: the handoff must not fail because of a rename.
      }
    }
    _completed['${link.serverId}/${link.oldId}'] = link;
    return link;
  }
}
