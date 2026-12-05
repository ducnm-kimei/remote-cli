import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../opencode/chat_models.dart';
import '../opencode/message_id.dart';

final chatImageStoreProvider = Provider<ChatImageStore>(
  (ref) => ChatImageStore(),
);

class ChatImageStore {
  ChatImageStore({Future<Directory> Function()? applicationSupportDirectory})
    : _applicationSupportDirectory =
          applicationSupportDirectory ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _applicationSupportDirectory;

  Future<String> persist(List<int> bytes, {required String filename}) async {
    if (bytes.isEmpty || bytes.length > maxChatImageBytes) {
      throw ArgumentError('Ảnh phải có dung lượng tối đa 20 MB.');
    }
    final root = await _root();
    await root.create(recursive: true);
    final extension =
        RegExp(r'\.[A-Za-z0-9]{1,12}$').firstMatch(filename)?.group(0) ?? '';
    final target = File('${root.path}/${newMessageId()}$extension');
    await target.create(exclusive: true);
    try {
      await target.writeAsBytes(bytes, flush: true);
      return target.path;
    } catch (_) {
      try {
        await target.delete();
      } catch (_) {
        // Preserve the original write failure.
      }
      rethrow;
    }
  }

  Future<void> delete(String path) async {
    final root = await _root();
    final prefix = '${root.absolute.path}${Platform.pathSeparator}';
    final file = File(path).absolute;
    if (!file.path.startsWith(prefix)) return;
    if (await file.exists()) await file.delete();
  }

  Future<Directory> _root() async {
    final support = await _applicationSupportDirectory();
    return Directory('${support.path}${Platform.pathSeparator}chat-images');
  }
}
