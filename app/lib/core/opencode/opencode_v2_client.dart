import 'dart:convert';
import 'dart:io';

import 'opencode_client.dart';
import 'semver.dart';

class OpencodeV2Client extends OpencodeClient {
  OpencodeV2Client({
    required super.baseUrl,
    required String password,
    super.timeout,
  }) : _authorization =
           'Basic ${base64Encode(utf8.encode('opencode:$password'))}';

  final String _authorization;

  @override
  OpencodeProtocol get protocol => OpencodeProtocol.v2;

  @override
  Map<String, String> get requestHeaders => {
    HttpHeaders.authorizationHeader: _authorization,
  };

  @override
  String get eventPath => '/api/event';

  @override
  Future<OpencodeHealth> health() async {
    final info = jsonObject(await request('GET', '/info'));
    final version = jsonString(info['version']);
    if (version == null) {
      throw const FormatException(
        'Phản hồi info của opencode v2 không hợp lệ.',
      );
    }
    return OpencodeHealth(healthy: true, version: version);
  }

  @override
  Future<List<OpencodeProject>> projects() async {
    final response = await request('GET', '/project');
    final rows = response is List
        ? response.whereType<Map>().map(jsonObject)
        : _dataRows(response);
    return rows
        .map(OpencodeProject.fromJson)
        .where((project) => project.worktree.isNotEmpty)
        .toList();
  }

  @override
  Future<List<OpencodeSession>> sessions(String directory) async {
    final sessions = <OpencodeSession>[];
    final cursors = <String>{};
    String? cursor;
    do {
      final response = await request(
        'GET',
        '/session',
        query: {
          if (directory.isNotEmpty) 'directory': directory,
          'cursor': ?cursor,
        },
      );
      final root = jsonObject(response);
      sessions.addAll(
        _dataRows(response)
            .map(OpencodeSession.fromJson)
            .where((session) => session.id.isNotEmpty),
      );
      final next = jsonString(jsonObject(root['cursor'])['next']);
      if (next == null || !cursors.add(next)) break;
      cursor = next;
    } while (true);
    return sessions;
  }

  @override
  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
    bool askToolPermission = false,
  }) async {
    final response = jsonObject(
      await request(
        'POST',
        '/session',
        body: {
          'location': {'directory': directory},
          'title': ?(title != null && title.trim().isNotEmpty
              ? title.trim()
              : null),
        },
      ),
    );
    final data = jsonObject(response['data']);
    final session = OpencodeSession.fromJson({
      ...data,
      'directory': jsonString(data['directory']) ?? directory,
    });
    if (session.id.isEmpty) {
      throw const FormatException('Phản hồi tạo lane không hợp lệ.');
    }
    return session;
  }

  @override
  Future<Object?> request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
    Duration? requestTimeout,
    Future<void>? cancelWhen,
    void Function(HttpHeaders)? onResponse,
  }) {
    final supported =
        (method == 'GET' &&
            const {'/info', '/project', '/session'}.contains(path)) ||
        (method == 'POST' && path == '/session');
    if (!supported) throw const UnsupportedOnV2();
    return super.request(
      method,
      '/api$path',
      query: query,
      body: body,
      requestTimeout: requestTimeout,
      cancelWhen: cancelWhen,
      onResponse: onResponse,
    );
  }

  static Iterable<Map<String, dynamic>> _dataRows(Object? response) {
    final data = jsonObject(response)['data'];
    if (data is! List) {
      throw const FormatException(
        'Phản hồi danh sách opencode v2 không hợp lệ.',
      );
    }
    return data.whereType<Map>().map(jsonObject);
  }
}
