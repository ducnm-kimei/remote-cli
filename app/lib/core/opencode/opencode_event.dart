import 'models.dart';
import 'opencode_v2_adapter.dart';
import 'todo.dart';

class OpencodeEvent {
  const OpencodeEvent({
    required this.type,
    this.directory,
    this.properties = const {},
    this.receivedAt,
  });

  final String type;
  final String? directory;
  final Map<String, dynamic> properties;
  final DateTime? receivedAt;

  List<OpencodeTodo>? get todos =>
      type == 'todo.updated' && properties['todos'] is List
      ? OpencodeTodo.parse(properties['todos'])
      : null;

  String? get sessionID =>
      jsonString(properties['sessionID']) ??
      jsonString(jsonObject(properties['info'])['sessionID']) ??
      jsonString(jsonObject(properties['part'])['sessionID']) ??
      (type.startsWith('session.')
          ? jsonString(jsonObject(properties['info'])['id'])
          : null);

  factory OpencodeEvent.fromJson(
    Map<String, dynamic> json, {
    DateTime? receivedAt,
  }) {
    if (json['type'] is String &&
        json['data'] is Map &&
        json['properties'] == null) {
      final normalized = OpencodeV2EventAdapter().convert(json);
      return normalized.isEmpty
          ? const OpencodeEvent(type: '')
          : OpencodeEvent.fromJson(normalized.first, receivedAt: receivedAt);
    }
    var payload = json;
    String? directory = jsonString(json['directory']);
    for (var depth = 0; depth < 8 && payload['type'] is! String; depth++) {
      final nested = jsonObject(payload['payload']);
      if (nested.isEmpty) break;
      payload = nested;
      directory ??= jsonString(payload['directory']);
    }
    var type = jsonString(payload['type']) ?? '';
    var properties = jsonObject(payload['properties']);
    // Newer servers also publish versioned session/message changes as sync events.
    if (type == 'sync') {
      final sync = jsonObject(payload['syncEvent']);
      type = (jsonString(sync['type']) ?? '').replaceFirst(
        RegExp(r'\.\d+$'),
        '',
      );
      properties = jsonObject(sync['data']);
    }
    if (type == 'permission.v2.asked') type = 'permission.asked';
    // Native abort is an end-of-turn acknowledgement. Publishing it as a
    // model error would fail the next outbox item already waiting for stop.
    if (type == 'session.error' &&
        const {
          'MessageAbortedError',
          'AbortError',
        }.contains(jsonObject(properties['error'])['name'])) {
      type = 'session.status';
      properties = {
        'sessionID': properties['sessionID'],
        'status': {'type': 'idle', 'state': 'stopped'},
      };
    }
    return OpencodeEvent(
      type: type,
      directory: directory,
      properties: Map.unmodifiable(properties),
      receivedAt: receivedAt ?? DateTime.now().toUtc(),
    );
  }
}
