import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

  Future<OpencodeHealth> health() async {
    final http = HttpClient()
      ..connectionTimeout = timeout
      ..findProxy = (_) => 'DIRECT';
    try {
      return await (() async {
        final request = await http.getUrl(baseUrl.resolve('/global/health'));
        request.followRedirects = false;
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) {
          throw const HttpException('opencode health không trả về HTTP 200.');
        }
        final body = await utf8.decoder.bind(response).join();
        return OpencodeHealth.fromJson(
          jsonDecode(body) as Map<String, dynamic>,
        );
      })().timeout(timeout);
    } finally {
      http.close(force: true);
    }
  }
}
