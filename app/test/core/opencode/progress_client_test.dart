import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/features/progress/progress_state.dart';

void main() {
  test(
    'todo GET and prompt_async system use the directory and exact wire shape',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final prompts = <Map<String, dynamic>>[];
      server.listen((request) async {
        expect(request.uri.queryParameters['directory'], 'project có dấu');
        if (request.method == 'GET') {
          expect(request.uri.path, '/session/ses_1/todo');
          request.response.write(
            jsonEncode([
              {
                'content': 'Viết test',
                'status': 'in_progress',
                'priority': 'high',
                'future': true,
              },
            ]),
          );
        } else {
          expect(request.uri.path, '/session/ses_1/prompt_async');
          prompts.add(
            jsonObject(jsonDecode(await utf8.decoder.bind(request).join())),
          );
          request.response.statusCode = 204;
        }
        await request.response.close();
      });
      final client = OpencodeClient(
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      );
      final todos = await client.todos('ses_1', directory: 'project có dấu');
      expect(todos.single.status, TodoStatus.inProgress);
      expect(todos.single.priority, 'high');
      await client.promptAsync(
        'ses_1',
        directory: 'project có dấu',
        text: 'Làm 3 bước',
        system: progressSystemPrompt,
      );
      await client.promptAsync(
        'ses_1',
        directory: 'project có dấu',
        text: 'Chào',
      );
      expect(prompts.first['system'], progressSystemPrompt);
      expect(prompts.last.containsKey('system'), false);
      var enabled = true;
      client.setDefaultSystemPrompt(
        () async => enabled ? progressSystemPrompt : null,
      );
      await client.promptAsync(
        'ses_1',
        directory: 'project có dấu',
        text: 'Tiếp tục ở lane mới',
      );
      expect(prompts.last['system'], progressSystemPrompt);
      await client.promptAsync(
        'ses_1',
        directory: 'project có dấu',
        text: 'Session tạm',
        system: 'Only summarize',
      );
      expect(prompts.last['system'], 'Only summarize');
      await client.promptAsync(
        'ses_1',
        directory: 'project có dấu',
        text: 'Marker',
        noReply: true,
      );
      expect(prompts.last.containsKey('system'), false);
      enabled = false;
      await client.promptAsync(
        'ses_1',
        directory: 'project có dấu',
        text: 'Tắt nhắc tiến độ',
      );
      expect(prompts.last.containsKey('system'), false);
    },
  );
}
