import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';

export 'models.dart';

class OpencodeHealth {
  const OpencodeHealth({required this.healthy, required this.version});

  final bool healthy;
  final String version;

  factory OpencodeHealth.fromJson(Map<String, dynamic> json) {
    if (json['healthy'] is! bool ||
        json['version'] is! String ||
        (json['version'] as String).isEmpty) {
      throw const FormatException('Phản hồi health không hợp lệ.');
    }
    return OpencodeHealth(
      healthy: json['healthy'] as bool,
      version: json['version'] as String,
    );
  }
}

class OpencodeClient {
  const OpencodeClient({
    required this.baseUrl,
    this.timeout = const Duration(seconds: 5),
  });

  final Uri baseUrl;
  final Duration timeout;

  Future<OpencodeHealth> health() async => OpencodeHealth.fromJson(
    jsonObject(await _request('GET', '/global/health')),
  );

  Future<List<OpencodeProject>> projects() async =>
      _objects(await _request('GET', '/project'))
          .map(OpencodeProject.fromJson)
          .where((project) => project.worktree.isNotEmpty)
          .toList();

  Future<List<OpencodeSession>> sessions(String directory) async =>
      _objects(
            await _request(
              'GET',
              '/session',
              query: {'directory': directory, 'scope': 'project'},
            ),
          )
          .map(OpencodeSession.fromJson)
          .where((session) => session.id.isNotEmpty)
          .toList();

  Future<OpencodeSession> createSession(
    String directory, {
    String? title,
  }) async {
    final session = OpencodeSession.fromJson(
      jsonObject(
        await _request(
          'POST',
          '/session',
          query: {'directory': directory},
          body: {
            if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
          },
        ),
      ),
    );
    if (session.id.isEmpty) {
      throw const FormatException('Phản hồi tạo lane không hợp lệ.');
    }
    return session;
  }

  Future<void> deleteSession(String id, {required String directory}) async {
    await _request(
      'DELETE',
      '/session/${Uri.encodeComponent(id)}',
      query: {'directory': directory},
    );
  }

  Future<Map<String, OpencodeSessionStatus>> sessionStatus({
    String? directory,
  }) async {
    final json = jsonObject(
      await _request('GET', '/session/status', query: _directory(directory)),
    );
    return {
      for (final entry in json.entries)
        entry.key: OpencodeSessionStatus.fromJson(jsonObject(entry.value)),
    };
  }

  Future<List<PendingRequest>> pendingPermissions({String? directory}) =>
      _pending('/permission', directory);

  Future<List<PendingRequest>> pendingQuestions({String? directory}) =>
      _pending('/question', directory);

  Future<List<PendingRequest>> _pending(String path, String? directory) async =>
      _objects(await _request('GET', path, query: _directory(directory)))
          .map(PendingRequest.fromJson)
          .where(
            (request) => request.id.isNotEmpty && request.sessionId.isNotEmpty,
          )
          .toList();

  Map<String, String> _directory(String? directory) => {
    'directory': ?directory,
  };

  List<Map<String, dynamic>> _objects(Object? value) {
    if (value is! List) {
      throw const FormatException('Phản hồi danh sách không hợp lệ.');
    }
    return value.whereType<Map>().map(jsonObject).toList();
  }

  Future<Object?> _request(
    String method,
    String path, {
    Map<String, String> query = const {},
    Map<String, dynamic>? body,
  }) async {
    final http = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = (_) => 'DIRECT';
    try {
      return await (() async {
        final request = await http.openUrl(
          method,
          baseUrl
              .resolve(path)
              .replace(queryParameters: query.isEmpty ? null : query),
        );
        request.followRedirects = false;
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.write(jsonEncode(body));
        }
        final response = await request.close();
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw HttpException(
            'opencode $method $path: HTTP ${response.statusCode}.',
          );
        }
        final responseBody = await utf8.decoder.bind(response).join();
        return responseBody.isEmpty ? null : jsonDecode(responseBody);
      })().timeout(timeout);
    } finally {
      http.close(force: true);
    }
  }
}
