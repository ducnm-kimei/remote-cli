import 'dart:async';

import '../../core/opencode/ephemeral_session_registry.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/onboarding_models.dart';
import 'onboarding_logic.dart';

class TemporaryPromptCancelled implements Exception {
  const TemporaryPromptCancelled();

  @override
  String toString() => 'Đã huỷ yêu cầu model.';
}

const freeZenQuotaMessage =
    'Model miễn phí của OpenCode Zen tạm thời hết hạn mức — '
    'hãy đăng nhập ChatGPT/Copilot hoặc nhập API key';

class FreeZenQuotaExceeded implements Exception {
  const FreeZenQuotaExceeded();

  @override
  String toString() => freeZenQuotaMessage;
}

const temporaryPromptSystem =
    'Chỉ trả lời bằng văn bản, không gọi công cụ. '
    'Chỉ sử dụng thông tin trong tin nhắn. Nếu một yêu cầu công cụ bị từ chối, '
    'hãy tiếp tục trả lời bằng văn bản.';

class TemporaryPromptRunner {
  const TemporaryPromptRunner({
    this.timeout = const Duration(minutes: 10),
    this.pollInterval = const Duration(milliseconds: 700),
  });

  final Duration timeout;
  final Duration pollInterval;

  Future<String> run({
    required OpencodeClient client,
    required ChatModel model,
    required String prompt,
    required String titlePrefix,
    EphemeralSessionRegistry? registry,
    String? system,
    String? directory,
    Future<void>? cancelWhen,
  }) async {
    var cancelled = false;
    final cancellation = cancelWhen?.then<void>((_) => cancelled = true);
    void checkCancellation() {
      if (cancelled) throw const TemporaryPromptCancelled();
    }

    String? sessionId;
    var completed = false;
    try {
      if (directory == null) {
        final projects = await client.projects();
        if (projects.isEmpty) {
          throw StateError('Server chưa có project để chạy thử.');
        }
        directory = projects.first.worktree;
      }
      checkCancellation();
      registry?.beginTemporary(titlePrefix);
      late OpencodeSession session;
      try {
        session = await client.createSession(
          directory,
          title: '$titlePrefix-${DateTime.now().millisecondsSinceEpoch}',
          askToolPermission: true,
        );
        sessionId = session.id;
        registry?.register(session.id);
      } finally {
        registry?.endTemporary(titlePrefix);
      }
      checkCancellation();
      await client.promptAsync(
        session.id,
        directory: directory,
        text: prompt,
        model: model,
        system: '$temporaryPromptSystem${system == null ? '' : '\n$system'}',
      );
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        await Future.any([Future<void>.delayed(pollInterval), ?cancellation]);
        checkCancellation();
        final permissions = await client.pendingPermissions(
          directory: directory,
        );
        for (final permission in permissions) {
          if (permission.sessionId != session.id) continue;
          checkCancellation();
          try {
            await client.replyPermission(
              permission.id,
              PermissionReply.reject,
              directory: directory,
              message: temporaryPromptSystem,
            );
          } on OpencodeHttpException catch (error) {
            // Another listener may have already rejected an expired request.
            if (error.statusCode != 404) rethrow;
          }
        }
        final messages = await client.messages(
          session.id,
          directory: directory,
        );
        final status = (await client.sessionStatus(
          directory: directory,
        ))[session.id];
        if (status?.isFreeTierLimited == true) {
          throw const FreeZenQuotaExceeded();
        }
        if (status?.type == 'retry') {
          throw StateError(status?.message ?? 'Model đang tạm ngừng phục vụ.');
        }
        final answer = messages
            .where((message) => message.info.role == 'assistant')
            .lastOrNull;
        if (answer?.info.error case final error?) throw StateError(error);
        if (answer != null &&
            answer.info.completedAt != null &&
            status?.isBusy != true) {
          if (answer.text.trim().isEmpty) {
            // A completed tool turn can precede the follow-up text answer.
            if (answer.parts.any((part) => part.type == 'tool')) continue;
            throw StateError('Model trả về nội dung trống.');
          }
          completed = true;
          return answer.text;
        }
      }
      throw TimeoutException('Model chưa trả lời trong thời gian cho phép.');
    } finally {
      if (sessionId != null && directory != null) {
        if (!completed) {
          try {
            await client.abort(sessionId, directory: directory);
          } catch (_) {
            // Deleting the session below also stops work on older servers.
          }
        }
        await client.deleteSession(sessionId, directory: directory);
        registry?.unregister(sessionId);
      }
    }
  }

  Future<String> runFree({
    required OpencodeClient client,
    required ProviderCatalog catalog,
    required String prompt,
    required String titlePrefix,
    EphemeralSessionRegistry? registry,
    String? preferredModelId,
    String? system,
    String? directory,
    Future<void>? cancelWhen,
    void Function(String modelId)? onAttempt,
    void Function(String modelId, Object error)? onFailure,
  }) async {
    final remaining = [...catalog.freeModels];
    final ordered = <({String providerId, ProviderModelInfo model})>[];
    final selected = remaining
        .where((m) => m.model.id == preferredModelId)
        .firstOrNull;
    if (selected != null) {
      ordered.add(selected);
      remaining.remove(selected);
    }
    while (remaining.isNotEmpty) {
      final next = chooseFreeZenModel(remaining)!;
      ordered.add(next);
      remaining.remove(next);
    }
    if (ordered.isEmpty) {
      throw StateError('Không tìm thấy model miễn phí của OpenCode Zen.');
    }
    Object? lastError;
    var quotaFailures = 0;
    for (final candidate in ordered) {
      try {
        onAttempt?.call(candidate.model.id);
        return await run(
          client: client,
          model: ChatModel(
            providerId: candidate.providerId,
            modelId: candidate.model.id,
          ),
          prompt: prompt,
          titlePrefix: titlePrefix,
          registry: registry,
          system: system,
          directory: directory,
          cancelWhen: cancelWhen,
        );
      } on TemporaryPromptCancelled {
        rethrow;
      } catch (error) {
        lastError = error;
        if (error is FreeZenQuotaExceeded) quotaFailures++;
        onFailure?.call(candidate.model.id, error);
      }
    }
    if (quotaFailures == ordered.length) throw const FreeZenQuotaExceeded();
    throw StateError('Các model miễn phí chưa dùng được. $lastError');
  }
}
