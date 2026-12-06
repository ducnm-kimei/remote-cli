import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_diagnostics.dart';
import 'package:remote_cli/core/outbox/outbox_controller.dart';
import 'package:remote_cli/core/storage/secure_store.dart';
import 'package:remote_cli/core/storage/chat_image_store.dart';
import 'package:remote_cli/core/storage/outbox_store.dart';
import 'package:remote_cli/features/chat/chat_controller.dart';
import 'package:remote_cli/features/chat/session_automation.dart';
import 'package:remote_cli/features/chat/permission_automation_policy.dart';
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
      throw OpencodeHttpException(400, 'POST', '/session/{id}/prompt_async');
    }
  }
}

class _GatedSftp extends FakeRemoteSftp {
  Completer<void>? gate;
  bool failAfterWriteOnce = false;
  Future<void> Function()? afterRename;

  @override
  Future<void> writeBytes(
    String path,
    List<int> value, {
    int mode = 0x180,
  }) async {
    await gate?.future;
    await super.writeBytes(path, value, mode: mode);
    if (failAfterWriteOnce) {
      failAfterWriteOnce = false;
      throw StateError('SFTP transport failure');
    }
  }

  @override
  Future<void> rename(String oldPath, String newPath) async {
    await super.rename(oldPath, newPath);
    await afterRename?.call();
  }
}

class _CrashableSecureStore extends FakeSecureStore {
  bool failWrites = false;

  @override
  Future<void> write(String key, String value) async {
    if (failWrites) throw StateError('Simulated process interruption.');
    await super.write(key, value);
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
  late List<Map<String, Object?>> diagnostics;
  late _CrashableSecureStore secureStore;
  late Directory imageSupport;
  final imageFile = File('test/fixtures/chat-attachment-test.bin');

  ProviderContainer makeContainer() => ProviderContainer(
    overrides: [
      secureStoreProvider.overrideWithValue(secureStore),
      connectionManagerProvider.overrideWith(() => manager),
      lanesControllerProvider('server').overrideWith(() => lanes),
      handoffControllerProvider('server').overrideWith(() => handoff),
      outboxTimerProvider.overrideWithValue((_, _) => _NoTimer()),
      outboxLogProvider.overrideWithValue(logs.add),
      opencodeDiagnosticsProvider.overrideWithValue(
        (event) => diagnostics.add(event.toJson()),
      ),
      chatImageStoreProvider.overrideWithValue(
        ChatImageStore(applicationSupportDirectory: () async => imageSupport),
      ),
      progressPromptProvider.overrideWith((ref) async => 'system'),
    ],
  );

  setUp(() async {
    imageSupport = await Directory('test/fixtures').createTemp('chat-images-');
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
    manager =
        FakeConnectionManager({
            'server': const ServerConnection(status: ConnectionStatus.ready),
          })
          ..clients['server'] = client
          ..sshConnections['server'] = ssh;
    logs = [];
    diagnostics = [];
    secureStore = _CrashableSecureStore();
    await imageFile.writeAsBytes([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
    container = makeContainer();
    addTearDown(() async {
      container.dispose();
      if (await imageFile.exists()) await imageFile.delete();
      await imageSupport.delete(recursive: true);
    });
  });

  ChatController chat() =>
      container.read(chatControllerProvider(chatKey).notifier);
  OutboxState outbox() => container.read(outboxControllerProvider('server'));

  test(
    'Auto merge guidance preserves image-only and text/image prompts',
    () async {
      container.listen(chatControllerProvider(chatKey), (_, _) {});
      await _flush();
      final automation = container.read(
        sessionAutomationProvider(chatKey).notifier,
      );
      await automation.setAutoMerge(true);
      final attachment = ChatImageAttachment(
        localPath: imageFile.path,
        filename: 'screen.png',
        mimeType: 'image/png',
        sizeBytes: 8,
      );
      expect(await chat().send('', attachments: [attachment]), isTrue);
      expect(client.imagePrompts.single['text'], autoMergeInstruction);
      expect(
        (client.imagePrompts.single['attachments'] as List<ChatImageAttachment>)
            .single
            .uploaded,
        isTrue,
      );
      expect(handoff.calls, 0);
      await automation.setAutoMerge(false);
      expect(await chat().send('Xem ảnh', attachments: [attachment]), isTrue);
      expect(client.imagePrompts.last['text'], 'Xem ảnh');
      expect(
        (client.imagePrompts.last['attachments'] as List<ChatImageAttachment>)
            .single
            .uploaded,
        isTrue,
      );
      expect(handoff.calls, 0);
    },
  );

  ChatImageAttachment image({
    String filename = 'screen.png',
    String? localPath,
  }) => ChatImageAttachment(
    localPath: localPath ?? imageFile.path,
    filename: filename,
    mimeType: 'image/png',
    sizeBytes: 8,
  );

  test(
    'uploads over the matching SSH session and retry reuses the uploaded file',
    () async {
      final subscription = container.listen(
        chatControllerProvider(chatKey),
        (_, _) {},
      );
      await _flush();
      client.failNextPrompt = true;
      sftp.gate = Completer<void>();
      final sending = chat().send(
        '',
        attachments: [image(filename: '../screen.png')],
      );
      await _flush();
      expect(outbox().items.single.status, OutboxStatus.uploading);
      expect(
        container
            .read(chatControllerProvider(chatKey))
            .messages
            .single
            .delivery,
        MessageDelivery.uploading,
      );
      sftp.gate!.complete();
      expect(await sending, isFalse);

      final pending = outbox().items.single;
      final id = pending.messageId;
      final uploaded = pending.attachments.single.remotePath!;
      expect(uploaded, startsWith('/project/.remotecli-attachments/'));
      expect(uploaded, isNot(contains('..')));
      expect(sftp.binaryFiles, {
        uploaded: [0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4],
      });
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
      expect(
        jsonEncode(logs),
        isNot(contains('/project/.remotecli-attachments')),
      );
      expect(jsonEncode(logs), isNot(contains(imageFile.path)));
      expect(jsonEncode(logs), isNot(contains('137,80,78,71')));
      final promptDiagnostics = diagnostics
          .where((event) => (event['event'] as String).startsWith('prompt.'))
          .toList();
      expect(promptDiagnostics, isNotEmpty);
      expect(
        promptDiagnostics.every((event) => event['directory'] == ''),
        isTrue,
      );
      expect(jsonEncode(promptDiagnostics), isNot(contains(uploaded)));

      expect(await chat().retry(id), isTrue);
      expect(sftp.byteWrites, hasLength(1));
      expect(client.imagePrompts.map((prompt) => prompt['messageId']), [
        id,
        id,
      ]);
      expect(outbox().items.single.status, OutboxStatus.accepted);
      subscription.close();
    },
  );

  test(
    'upload failure keeps the image queued and retries the same target safely',
    () async {
      final subscription = container.listen(
        chatControllerProvider(chatKey),
        (_, _) {},
      );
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
    },
  );

  test(
    'recovered outbox reuses a renamed upload and durable source after restart',
    () async {
      final subscription = container.listen(
        chatControllerProvider(chatKey),
        (_, _) {},
      );
      await _flush();
      final imageStore = container.read(chatImageStoreProvider);
      final durablePath = await imageStore.persist(
        await imageFile.readAsBytes(),
        filename: 'screen.png',
      );
      await imageFile.delete();
      sftp.afterRename = () async => secureStore.failWrites = true;

      expect(
        await chat().send('', attachments: [image(localPath: durablePath)]),
        isFalse,
      );
      final interrupted = outbox().items.single;
      final id = interrupted.messageId;
      final remote = sftp.binaryFiles.keys.single;
      expect(interrupted.status, OutboxStatus.failed);
      final persisted = (jsonDecode(
        secureStore.values[OutboxStore.key('server')]!,
      ) as List).single;
      final interruptedOnDisk = OutboxItem.fromJson(
        Map<String, dynamic>.from(persisted as Map),
      );
      expect(interruptedOnDisk.status, OutboxStatus.sending);
      expect(interruptedOnDisk.attachments.single.remotePath, isNull);
      expect(await File(durablePath).exists(), isTrue);
      subscription.close();
      container.dispose();

      secureStore.failWrites = false;
      lanes = FakeLanesController(
        'server',
        LaneState(
          projects: [OpencodeProject(id: 'p', worktree: '/project')],
          lanes: {chatLane.id: chatLane},
        ),
      );
      handoff = _Handoff();
      manager = FakeConnectionManager()
        ..clients['server'] = client
        ..sshConnections['server'] = ssh;
      container = makeContainer();
      container.read(outboxControllerProvider('server'));
      final restoredController = container.read(
        outboxControllerProvider('server').notifier,
      );
      await restoredController.restored;
      expect(restoredController.item(id)?.status, OutboxStatus.uncertain);

      manager.emit(
        'server',
        const ServerConnection(status: ConnectionStatus.ready),
      );
      await _flush();
      final recovered = restoredController.item(id)!;
      expect(recovered.attachments.single.remotePath, remote);
      expect(recovered.status, OutboxStatus.accepted);
      expect(sftp.byteWrites, hasLength(1));
      expect(client.imagePrompts.single['messageId'], id);
      expect(
        (client.imagePrompts.single['attachments'] as List<ChatImageAttachment>)
            .single
            .remotePath,
        remote,
      );
      expect(await File(durablePath).exists(), isTrue);
    },
  );

  for (final caption in ['', 'Mô tả ảnh']) {
    for (final existingDraft in [false, true]) {
      test(
        'edit failed ${caption.isEmpty ? 'image-only' : 'image-caption'} preserves files and ${existingDraft ? 'existing' : 'empty'} draft without duplicates',
        () async {
          final subscription = container.listen(
            chatControllerProvider(chatKey),
            (_, _) {},
          );
          addTearDown(subscription.close);
          await _flush();
          final store = container.read(chatImageStoreProvider);
          final durablePath = await store.persist(
            await imageFile.readAsBytes(),
            filename: 'screen.png',
          );
          final original = image(localPath: durablePath);
          final preferences = container.read(
            chatPreferencesProvider(chatKey).notifier,
          );
          preferences.draft(caption);
          preferences.attachments([original]);
          client.failNextPrompt = true;
          expect(await chat().send(caption, attachments: [original]), isFalse);
          final failed = outbox().items.single;
          expect(failed.status, OutboxStatus.failed);
          expect(
            container.read(chatPreferencesProvider(chatKey)).attachments,
            isEmpty,
          );

          String? otherPath;
          if (existingDraft) {
            otherPath = await store.persist([
              1,
              2,
              3,
              4,
            ], filename: 'other.png');
            preferences.draft('Bản nháp mới');
            preferences.attachments([
              image(filename: 'other.png', localPath: otherPath),
              // Same file restored from metadata, not the same Dart object.
              ChatImageAttachment.fromJson(failed.attachments.single.toJson()),
            ]);
          }
          await chat().editFailed(failed.messageId);
          await chat().editFailed(failed.messageId);

          final restored = container.read(chatPreferencesProvider(chatKey));
          final expectedText = existingDraft
              ? caption.isEmpty
                    ? 'Bản nháp mới'
                    : 'Bản nháp mới\n\n$caption'
              : caption;
          expect(restored.draft, expectedText);
          expect(restored.attachments.map((image) => image.localPath), [
            ?otherPath,
            durablePath,
          ]);
          expect(
            restored.attachments.last.remotePath,
            failed.attachments.single.remotePath,
          );
          expect(outbox().items, isEmpty);
          expect(await OutboxStore(secureStore).read('server'), isEmpty);
          for (final image in restored.attachments) {
            expect(await File(image.localPath).exists(), isTrue);
          }

          expect(
            await chat().send(
              restored.draft,
              attachments: restored.attachments,
            ),
            isTrue,
          );
          final sent = outbox().items.single;
          expect(sent.messageId, isNot(failed.messageId));
          expect(sent.text, expectedText);
          expect(sent.attachments, hasLength(existingDraft ? 2 : 1));
          expect(sent.status, OutboxStatus.accepted);
          expect(sftp.byteWrites, hasLength(existingDraft ? 2 : 1));
          expect(client.imagePrompts.last['text'], expectedText);
          expect(client.imagePrompts.last['attachments'], sent.attachments);
          expect(
            container.read(chatPreferencesProvider(chatKey)).attachments,
            isEmpty,
          );
          expect(
            container.read(chatPreferencesProvider(chatKey)).draft,
            isEmpty,
          );
        },
      );
    }
  }

  test(
    'discarding a failed image still cleans up its local durable file',
    () async {
      final subscription = container.listen(
        chatControllerProvider(chatKey),
        (_, _) {},
      );
      addTearDown(subscription.close);
      await _flush();
      final store = container.read(chatImageStoreProvider);
      final durablePath = await store.persist(
        await imageFile.readAsBytes(),
        filename: 'screen.png',
      );
      client.failNextPrompt = true;
      expect(
        await chat().send('', attachments: [image(localPath: durablePath)]),
        isFalse,
      );
      final failed = outbox().items.single;

      await chat().discardFailed(failed.messageId);

      expect(outbox().items, isEmpty);
      expect(await File(durablePath).exists(), isFalse);
      expect(sftp.binaryFiles, isNotEmpty);
    },
  );
}
