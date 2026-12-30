part of 'handoff_controller.dart';

extension AccountHandoffActions on HandoffController {
  Future<void> discardAccountDraft(String id) async {
    final ref = handoffRef;
    if (_transfers.containsKey(id)) {
      throw StateError('Đang bàn giao, chưa thể đổi đích.');
    }
    await ref
        .read(handoffRepositoryProvider.notifier)
        .discardUncreated(serverId, id);
    ref.read(handoffServiceProvider).forgetUncreated(serverId, id);
    _put(id, const LaneHandoffState());
  }

  RcBridgeClient? get _bridge {
    final ref = handoffRef;
    final client = ref.read(laneClientProvider(serverId));
    return client is MultiAgentClient
        ? client.bridge
        : client is BridgeSessionClient
        ? client.bridge
        : null;
  }

  void _watchBridge(OpencodeClient? client) {
    final ref = handoffRef;
    unawaited(_bridgeEvents?.cancel());
    final bridge = client is MultiAgentClient
        ? client.bridge
        : client is BridgeSessionClient
        ? client.bridge
        : null;
    _bridgeEvents = bridge?.events.listen((event) {
      if (!ref.mounted) return;
      if (event.type == 'session.error' && isHandoffUsageLimit(event.data)) {
        final backend = AgentBackendId.parse(event.backend);
        if (backend != null) {
          final id = backendSessionId(backend, event.sessionId);
          unawaited(notifyUsageLimit(ref, serverId, id, event));
        }
      }
      if (const {
        'reconnected',
        'session.idle',
        'permission.resolved',
      }.contains(event.type)) {
        unawaited(recoverPending());
      }
    }, onError: (Object _) {});
  }

  Future<void> _prepareAccountTarget(LaneLink link) async {
    final ref = handoffRef;
    final key = (serverId: serverId, sessionId: link.newId);
    // Use the existing policy controller so already-mounted automation observes
    // inheritance before the continuation prompt can expose permission requests.
    final automation = ref.read(sessionAutomationProvider(key).notifier);
    await automation.restored;
    await automation.setAutoAccess(link.autoAccess);
    await automation.setAutoMerge(link.autoMerge);
    if (automation.currentPolicy.autoAccess != link.autoAccess ||
        automation.currentPolicy.autoMerge != link.autoMerge) {
      throw StateError(
        'Chưa lưu được chế độ quyền kế thừa ở đích. Hãy thử lại bàn giao.',
      );
    }
    if (link.model != null) {
      ref.read(chatPreferencesProvider(key).notifier).model(link.model!);
    }
  }

  Future<LaneLink?> transferAccount(
    String id, {
    required HandoffTarget target,
    required HandoffDepth depth,
    required bool limited,
    Future<bool> Function()? confirmForceClose,
    Future<bool> Function(String warning)? confirmContinueAfterWarning,
  }) {
    if (_transfers[id] case final operation?) return operation;
    Future<LaneLink?> run() async {
      final ref = handoffRef;
      final client = ref.read(laneClientProvider(serverId));
      final lanes = ref.read(lanesControllerProvider(serverId));
      final lane = lanes.lanes[id];
      if (client == null || lane == null) {
        throw StateError('Chưa kết nối session nguồn.');
      }
      final waiting = lane.isWaiting || lane.waitingFor != null;
      final sourceLimited = waiting && _bridge != null
          ? isHandoffUsageLimit(
              (await _bridge!.session(bridgeLocalId(id))).error,
            )
          : limited;
      if (waiting && !sourceLimited || lanes.childSessionIds.contains(id)) {
        throw StateError(
          'Đang chờ quyền/câu hỏi hoặc là phiên agent con; chưa thể chuyển.',
        );
      }
      final data = await ref.read(handoffRepositoryProvider.future);
      if (data.outgoing(serverId, id, includePending: true) case final link?) {
        return _recover(client, link);
      }
      _put(id, const LaneHandoffState(transferring: true));
      try {
        final sourceKey = (serverId: serverId, sessionId: id);
        final automation = ref.read(
          sessionAutomationProvider(sourceKey).notifier,
        );
        await automation.restored;
        // Includes a mode the source itself inherited.
        final policy = automation.currentPolicy;
        final link = await ref
            .read(handoffServiceProvider)
            .transfer(
              client: client,
              bridge: _bridge,
              serverId: serverId,
              lane: OpencodeSession(
                id: lane.id,
                title: lane.title,
                directory: lane.directory,
                projectId: lane.projectId,
                backend: lane.backend,
              ),
              target: target,
              depth: depth,
              reason: sourceLimited ? 'limit' : 'manual',
              predecessor: data.incoming(serverId, id),
              autoAccess: policy.autoAccess,
              autoMerge: policy.autoMerge,
              registry: ref.read(ephemeralSessionRegistryProvider(serverId)),
              saveLink: ref.read(handoffRepositoryProvider.notifier).link,
              prepareTarget: _prepareAccountTarget,
              confirmForceClose: confirmForceClose,
              confirmContinueAfterWarning: confirmContinueAfterWarning,
              forceArchiveSource: () =>
                  ref.read(sessionCleanupProvider).forceArchive(
                    (serverId: serverId, sessionId: id),
                    ref.read(lanesControllerProvider(serverId)).lanes[id] ??
                        lane,
                  ),
              onSourceArchived: ref
                  .read(lanesControllerProvider(serverId).notifier)
                  .handoffSourceArchived,
            );
        await ref.read(lanesControllerProvider(serverId).notifier).refresh();
        _put(id, LaneHandoffState(link: link, error: link.archiveMessage));
        await notifyAccountHandoff(ref, link);
        if (link.retrySourceArchive) _retryPendingLater(cleanup: true);
        return link;
      } catch (error) {
        _put(
          id,
          LaneHandoffState(
            error: error is StateError
                ? error.message.toString()
                : error is RcBridgeException
                ? error.message
                : 'Chưa hoàn tất bàn giao. Liên kết đã tạo được giữ để thử lại; phiên nguồn vẫn còn.',
          ),
        );
        rethrow;
      }
    }

    final operation = run();
    _transfers[id] = operation;
    return operation.whenComplete(() => _transfers.remove(id));
  }
}
