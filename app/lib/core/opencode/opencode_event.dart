import 'models.dart';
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
      final data = jsonObject(json['data']);
      var type = jsonString(json['type'])!;
      if (type == 'session.renamed' ||
          type == 'session.metadata.updated' ||
          type == 'session.archived' ||
          type == 'session.unarchived' ||
          type == 'session.moved') {
        type = 'session.updated';
      }
      final session = jsonObject(data['session'] ?? data['info']);
      final sessionId =
          jsonString(data['sessionID']) ??
          jsonString(session['id']) ??
          jsonString(data['id']);
      final location = jsonObject(json['location']);
      final directory = jsonString(location['directory']);
      final info = {
        ...data,
        ...session,
        'id': ?sessionId,
        'directory': ?directory,
      };
      return OpencodeEvent(
        type: type,
        directory: directory,
        properties: Map.unmodifiable({
          ...data,
          'sessionID': ?sessionId,
          'info': ?(type == 'session.created' || type == 'session.updated'
              ? info
              : null),
        }),
        receivedAt: receivedAt ?? DateTime.now().toUtc(),
      );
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
    return OpencodeEvent(
      type: type,
      directory: directory,
      properties: Map.unmodifiable(properties),
      receivedAt: receivedAt ?? DateTime.now().toUtc(),
    );
  }
}
