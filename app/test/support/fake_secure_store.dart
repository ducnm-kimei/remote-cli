import 'package:remote_cli/core/storage/secure_store.dart';

class FakeSecureStore implements SecureStore {
  final values = <String, String>{};
  String? failNextWriteForKey;
  bool failReads = false;
  bool failNextDelete = false;
  int writeCount = 0;

  @override
  Future<String?> read(String key) async {
    if (failReads) throw StateError('Test storage read failure');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writeCount++;
    if (failNextWriteForKey == key) {
      failNextWriteForKey = null;
      throw StateError('Test storage write failure');
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (failNextDelete) {
      failNextDelete = false;
      throw StateError('Test storage delete failure');
    }
    values.remove(key);
  }
}
