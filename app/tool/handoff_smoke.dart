import 'dart:async';
import 'dart:io';

import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_connection.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/handoff/handoff_policy.dart';
import 'package:remote_cli/features/handoff/handoff_service.dart';
import 'package:remote_cli/features/handoff/handoff_transcript.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_secret.dart';

class SmokeClient extends OpencodeClient {
  SmokeClient(Uri url)
    : super(baseUrl: url, timeout: const Duration(seconds: 20));
  final temporaryIds = <String>[];
  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final result = await super.createSession(
      directory,
      title: title,
      askToolPermission: askToolPermission,
    );
    if (title?.startsWith('handoff (tạm)') == true) temporaryIds.add(result.id);
    return result;
  }
}

Future<List<ChatMessage>> waitForAnswer(
  OpencodeClient client,
  String id,
  String directory,
  int previousAnswers,
) async {
  final deadline = DateTime.now().add(const Duration(minutes: 5));
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    for (final permission in await client.pendingPermissions(
      directory: directory,
    )) {
      if (permission.sessionId == id) {
        await client.replyPermission(
          permission.id,
          PermissionReply.reject,
          directory: directory,
          message: 'Smoke chỉ trả lời văn bản, không sửa file.',
        );
      }
    }
    final messages = await client.messages(
      id,
      directory: directory,
      limit: null,
    );
    final answers = messages.where((m) => m.info.role == 'assistant').toList();
    final status = (await client.sessionStatus(directory: directory))[id];
    if (answers.length > previousAnswers) {
      final last = answers.last;
      if (last.info.error case final error?) throw StateError(error);
      if (last.info.completedAt != null &&
          status?.isBusy != true &&
          last.text.isNotEmpty) {
        return messages;
      }
    }
  }
  throw TimeoutException('Smoke chờ model quá 5 phút.');
}

Future<void> main() async {
  SshConnection? ssh;
  OpencodeConnection? tunnel;
  final cancellation = ConnectionCancellation();
  final env = Platform.environment;
  final root = Directory.current.path.endsWith('/app')
      ? Directory.current.parent.path
      : Directory.current.path;
  final directory = env['RC_SMOKE_DIRECTORY'] ?? root;
  if (directory != root && !directory.startsWith('$root/')) {
    throw ArgumentError('Smoke phải ở trong worktree hiện tại.');
  }
  SmokeClient? client;
  final owned = <String>{};
  try {
    stdout.writeln(
      'Handoff smoke: ${DateTime.now().toUtc().toIso8601String()}',
    );
    Uri url;
    if (env['RC_SSH_HOST'] != null) {
      final keyPath = env['RC_SSH_KEY'];
      if (keyPath == null || !keyPath.startsWith('$root/')) {
        throw ArgumentError('RC_SSH_KEY phải nằm trong worktree.');
      }
      ssh = await const DartSshConnector().connect(
        profile: ServerProfile(
          id: 'smoke-handoff',
          name: 'Handoff smoke',
          host: env['RC_SSH_HOST']!,
          port: int.parse(env['RC_SSH_PORT'] ?? '22'),
          username: env['RC_SSH_USER']!,
          authType: ServerAuthType.privateKey,
          createdAt: DateTime.now().toUtc(),
        ),
        secret: ServerSecret(privateKey: await File(keyPath).readAsString()),
        cancellation: cancellation,
        onVerifyHostKey: (_) async => true,
      );
      tunnel = await OpencodeConnection.open(ssh);
      url = tunnel.client.baseUrl;
      stdout.writeln('Transport: SSH tunnel');
    } else {
      url = Uri.parse('http://127.0.0.1:4096');
      stdout.writeln('Transport: loopback 4096 (RC_SSH_* chưa được đặt)');
    }
    client = SmokeClient(url);
    stdout.writeln('opencode ${(await client.health()).version}');
    final config = await client.serverConfig();
    final options = await client.chatOptions(directory: directory);
    final model = options.defaultModel;
    if (model == null) throw StateError('Server chưa cấu hình model.');
    stdout.writeln(
      'Model: ${model.id}; configured: ${config['model'] == model.id}',
    );
    final lane = await client.createSession(
      directory,
      title: 'smoke-handoff-${DateTime.now().millisecondsSinceEpoch}',
      askToolPermission: true,
    );
    owned.add(lane.id);
    var history = <ChatMessage>[];
    for (final prompt in [
      'Chỉ hội thoại văn bản, không dùng công cụ và không sửa file. Ghi nhớ tên hàm calculateLaneTotal. Trả lời tên hàm này.',
      'Chọn ngôn ngữ Dart cho hàm vừa đặt tên. Chỉ xác nhận bằng một câu, không dùng công cụ hay sửa file.',
      'Viết hàm vừa đặt tên, nhận hai số nguyên a, b và trả về tổng, bằng Dart trong câu trả lời. Không gọi công cụ, không sửa file.',
    ]) {
      final count = history.where((m) => m.info.role == 'assistant').length;
      await client.promptAsync(
        lane.id,
        directory: directory,
        text: prompt,
        model: model,
        agent: options.defaultAgent,
        system: 'Chỉ trả lời văn bản. Không dùng công cụ, không đọc/sửa file.',
      );
      history = await waitForAnswer(client, lane.id, directory, count);
      stdout.writeln(
        'Lượt ${history.where((m) => m.info.role == 'user').length}: ${history.last.text}',
      );
    }
    final usage = lastUsage(history);
    if (usage == null) throw StateError('Không nhận được token usage thật.');
    final catalog = await client.providerCatalog();
    final metadata = catalog.providers
        .where((p) => p.id == model.providerId)
        .firstOrNull
        ?.models[model.modelId];
    final normal = const HandoffPolicy().evaluate(
      contextTokens: usage.contextTokens,
      turns: modelTurns(history),
      model: metadata,
      providerId: model.providerId,
    );
    stdout.writeln(
      'contextTokens=${usage.contextTokens}; turns=${modelTurns(history)}; mặc định=${normal.trigger?.name ?? 'không chuyển'}',
    );
    final forced = const HandoffPolicy().evaluate(
      contextTokens: usage.contextTokens,
      turns: modelTurns(history),
      model: metadata,
      providerId: model.providerId,
      settings: const HandoffSettings(budget: 1),
    );
    if (forced.trigger != HandoffTrigger.budget) {
      throw StateError(
        'budget=1 không kích hoạt C. Model smoke phải là model provider đã cấu hình, có phí.',
      );
    }
    stdout.writeln('Buộc chuyển: ${forced.reason}');
    final markerBefore = history
        .where((m) => m.info.role == 'assistant')
        .map((m) => m.info.id)
        .toList();
    final link = await HandoffService().transfer(
      client: client,
      serverId: 'smoke',
      lane: lane,
      model: model,
      agent: options.defaultAgent,
      history: history,
      reason: forced.reason,
      pending: 'Hàm vừa viết tên gì? Chỉ trả lời tên hàm. Không gọi công cụ hoặc sửa file.',
      writeMarker: true,
      saveLink: (link) async {
        owned.add(link.newId);
      },
    );
    stdout.writeln(
      '--- BẢN BÀN GIAO ---\n${link.summary}\n--- HẾT BÀN GIAO ---',
    );
    for (final section in handoffSections) {
      if (!link.summary.contains('## $section')) {
        throw StateError('Bàn giao thiếu mục $section.');
      }
    }
    final next = await waitForAnswer(client, link.newId, directory, 0);
    final answer = next.where((m) => m.info.role == 'assistant').last.text;
    stdout.writeln('Lane mới trả lời: $answer');
    if (!answer.contains('calculateLaneTotal')) {
      throw StateError('Lane mới không nhớ tên hàm.');
    }
    final old = await client.messages(
      lane.id,
      directory: directory,
      limit: null,
    );
    final markerAfter = old
        .where((m) => m.info.role == 'assistant')
        .map((m) => m.info.id)
        .toList();
    if (markerBefore.join(',') != markerAfter.join(',') ||
        modelTurns(old) != modelTurns(history) ||
        old.last.info.role != 'user' ||
        !old.last.text.startsWith('➡️ Đã chuyển sang lane mới:') ||
        (await client.sessionStatus(directory: directory))[lane.id]?.isBusy ==
            true) {
      throw StateError('noReply không hoạt động.');
    }
    stdout.writeln(
      'noReply: OK, assistant không tăng; step-finish=${modelTurns(old)} (trước=${modelTurns(history)})',
    );
    final sessions = await client.sessions(directory);
    if (client.temporaryIds.isEmpty ||
        sessions.any((s) => client!.temporaryIds.contains(s.id))) {
      throw StateError('Session tạm chưa được xoá.');
    }
    stdout.writeln('Session tạm: ${client.temporaryIds.length} đã xoá.');
    stdout.writeln('HANDOFF SMOKE: OK');
  } catch (error) {
    stderr.writeln(
      'HANDOFF SMOKE: FAIL (${error is StateError ? error.message : error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    for (final id in {...owned, ...?client?.temporaryIds}) {
      try {
        await client!.abort(id, directory: directory);
        await client.deleteSession(id, directory: directory);
      } on OpencodeHttpException catch (e) {
        if (e.statusCode != 404) {
          stderr.writeln('Không dọn được session smoke $id.');
          exitCode = 1;
        }
      } catch (_) {
        stderr.writeln('Không dọn được session smoke $id.');
        exitCode = 1;
      }
    }
    await tunnel?.close();
    cancellation.cancel();
    await ssh?.close();
    stdout.writeln('Đã dọn lane smoke và đóng transport.');
  }
}
