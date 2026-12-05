import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/handoff/handoff_controller.dart';
import 'package:remote_cli/features/lanes/lane_state.dart';
import 'package:remote_cli/features/lanes/lanes_controller.dart';
import 'package:remote_cli/features/progress/progress_prompt.dart';

import '../../support/fake_chat.dart';
import '../../support/fake_connection_manager.dart';
import '../../support/fake_lanes.dart';
import '../../support/fake_secure_store.dart';
import '../../support/fake_ssh.dart';

class _Handoff extends HandoffController {
  _Handoff() : super('server');
  int calls = 0;

  @override
  Map<String, LaneHandoffState> build() => {};

  @override
  Future<bool> beforeSend(
    String id,
    String text, {
    ChatModel? model,
    String? agent,
  }) async {
    calls++;
    return false;
  }
}

class _ImageClient extends FakeChatClient {
  bool failNextPrompt = false;
  final imagePrompts = <Map<String, Object?>>[];

  @override
  Future<void> promptWithAttachments(
    String sessionId, {
    required String directory,
    required String text,
    List<ChatImageAttachment> attachments = const [],
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) async {
    imagePrompts.add({
      'sessionId': sessionId,
      'directory': directory,
      'text': text,
      'messageId': messageId,
      'attachments': attachments,
    });
    if (failNextPrompt) {
      failNextPrompt = false;
      throw OpencodeHttpException(
        400,
        'POST',
        '/session/{id}/prompt_async',
      );
    }
  }
}

class _GatedSftp extends FakeRemoteSftp {
  Completer<void>? gate;
  bool failAfterWriteOnce = false;

  @override
  Future<void> writeBytes(String path, List<int> value, {int mode = 0x180}) async {
    await gate?.future;
    await super.writeBytes(path, value, mode: mode);
    if (failAfterWriteOnce) {
      failAfterWriteOnce = false;
      throw StateError('SFTP transport failure');
    }
  }
}

class _NoTimer implements Timer {
  bool _active = true;
  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => 0;
}

Future<void> _flush() async {
  for (var index = 0; index < 14; index++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late ProviderContainer container;
  late _ImageClient client;
  late _Handoff handoff;
  late FakeConnectionManager manager;
  late FakeLanesController lanes;
  late FakeSshConnection ssh;
  late _GatedSftp sftp;
  late List<Map<String, Object?>> logs;
  final imageFile = File('test/fixtures/chat-attachment-test.bin');

  setUp(() async {
    client = _ImageClient();
    handoff = _Handoff();
    lanes = FakeLanesController(
      'server',
      LaneState(
        projects: [OpencodeProject(id: 'p', worktree: '/project')],
        lanes: {chatLane.id: chatLane},
      ),
    );
    sftp = _GatedSftp();
    ssh = FakeSshConnection()..sftp = sftp;
    manager = FakeConnectionManager({
      'server': const ServerConnection(status: ConnectionStatus.ready),
    })
      ..clients['server'] = client
      ..sshConnections['server'] = ssh;
    logs = [];
    await imageFile.writeAsBytes([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
    container = ProviderContainer(
      overrides: [
        secureStoreProvider.overrideWithValue(FakeSecureStore()),
        connectionManagerProvider.overrideWith(() => manager),
        lanesControllerProvider('server').overrideWith(() => lanes),
        handoffControllerProvider('server').overrideWith(() => handoff),
        outboxTimerProvider.overrideWithValue((_, _) => _NoTimer()),
        outboxLogProvider.overrideWithValue(logs.add),
        progressPromptProvider.overrideWith((ref) async => 'system'),
      ],
    );
    addTearDown(() async {
      container.dispose();
      if (await imageFile.exists()) await imageFile.delete();
    });
  });

  ChatController chat() =>
      container.read(chatControllerProvider(chatKey).notifier);
  OutboxState outbox() => container.read(outboxControllerProvider('server'));

  ChatImageAttachment image({String filename = 'screen.png'}) =>
      ChatImageAttachment(
        localPath: imageFile.path,
        filename: filename,
        mimeType: 'image/png',
        sizeBytes: 8,
      );

  test('uploads over the matching SSH session and retry reuses the uploaded file', () async {
    final subscription = container.listen(chatControllerProvider(chatKey), (_, _) {});
    await _flush();
    client.failNextPrompt = true;
    sftp.gate = Completer<void>();
    final sending = chat().send('', attachments: [image(filename: '../screen.png')]);
    await _flush();
    expect(outbox().items.single.status, OutboxStatus.uploading);
    expect(
      container.read(chatControllerProvider(chatKey)).messages.single.delivery,
      MessageDelivery.uploading,
    );
    sftp.gate!.complete();
    expect(await sending, isFalse);

    final pending = outbox().items.single;
    final id = pending.messageId;
    final uploaded = pending.attachments.single.remotePath!;
    expect(uploaded, startsWith('/project/.remotecli-attachments/'));
    expect(uploaded, isNot(contains('..')));
    expect(sftp.binaryFiles, {uploaded: [0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]});
    expect(sftp.modes[uploaded], 0x180);
    expect(client.imagePrompts.single['sessionId'], chatKey.sessionId);
    expect(client.imagePrompts.single['directory'], '/project');
    expect(client.imagePrompts.single['text'], '');
    expect(
      (client.imagePrompts.single['attachments'] as List<ChatImageAttachment>)
          .single
          .remotePath,
      uploaded,
    );
    expect(handoff.calls, 0);
    expect(jsonEncode(logs), isNot(contains('/project/.remotecli-attachments')));
    expect(jsonEncode(logs), isNot(contains(imageFile.path)));
    expect(jsonEncode(logs), isNot(contains('137,80,78,71')));

    expect(await chat().retry(id), isTrue);
    expect(sftp.byteWrites, hasLength(1));
    expect(client.imagePrompts.map((prompt) => prompt['messageId']), [id, id]);
    expect(outbox().items.single.status, OutboxStatus.accepted);
    subscription.close();
  });

  test('upload failure keeps the image queued and retries the same target safely', () async {
    final subscription = container.listen(chatControllerProvider(chatKey), (_, _) {});
    await _flush();
    sftp.failAfterWriteOnce = true;
    expect(await chat().send('Mô tả ảnh', attachments: [image()]), isFalse);
    final failed = outbox().items.single;
    expect(failed.status, OutboxStatus.failed);
    expect(failed.attachments.single.localPath, imageFile.path);
    expect(failed.attachments.single.remotePath, isNull);
    expect(failed.lastError, contains('Không tải được ảnh lên server'));
    expect(client.imagePrompts, isEmpty);
    expect(sftp.binaryFiles.keys.single, endsWith('.uploading'));

    expect(await chat().retry(failed.messageId), isTrue);
    expect(sftp.byteWrites, hasLength(2));
    expect(sftp.byteWrites.first, sftp.byteWrites.last);
    expect(sftp.binaryFiles.keys, hasLength(1));
    expect(sftp.binaryFiles.keys.single, isNot(endsWith('.uploading')));
    expect(client.imagePrompts.single['text'], 'Mô tả ảnh');
    expect(outbox().items.single.status, OutboxStatus.accepted);
    subscription.close();
  });
}
