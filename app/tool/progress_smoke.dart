// dart run tool/progress_smoke.dart (RC_OPENCODE_URL / RC_SMOKE_DIRECTORY optional).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/opencode/opencode_event.dart';
import 'package:remote_cli/core/opencode/sse_client.dart';
import 'package:remote_cli/features/progress/progress_state.dart';

Future<void> main() async {
  final env = Platform.environment;
  final client = OpencodeClient(
    baseUrl: Uri.parse(env['RC_OPENCODE_URL'] ?? 'http://127.0.0.1:4096'),
  );
  final directory = env['RC_SMOKE_DIRECTORY'] ?? Directory.current.path;
  SseClient? sse;
  StreamSubscription<OpencodeEvent>? subscription;
  String? sessionId;
  var finished = false;
  try {
    final health = await client.health();
    stdout.writeln('opencode ${health.version}; project: $directory');
    final connected = Completer<void>();
    final idle = Completer<void>();
    var progress = ProgressSnapshot(const []);
    final steps = <String>{};
    var updates = 0;
    var sawBusy = false;
    sse = SseClient(baseUrl: client.baseUrl);
    subscription = sse.events.listen((event) {
      if (event.type == 'server.connected' && !connected.isCompleted) {
        connected.complete();
      }
      if (sessionId == null || event.sessionID != sessionId) return;
      if (event.todos case final todos?) {
        updates++;
        stdout.writeln('todo.updated ${jsonEncode(event.properties)}');
        final next = ProgressSnapshot(todos);
        final change = ProgressChange.between(progress, next);
        stdout.writeln(
          'Tiến độ: ${next.label} (${next.completed}/${next.total})',
        );
        if (change.reportable) stdout.writeln(change.line);
        if (next.current != null) steps.add(next.current!.content);
        progress = next;
      }
      if (event.type == 'session.status' &&
          jsonObject(event.properties['status'])['type'] == 'busy') {
        sawBusy = true;
      }
      if (event.type == 'session.error' && !idle.isCompleted) {
        idle.completeError(StateError('Session smoke báo lỗi.'));
      }
      if (sawBusy &&
          (event.type == 'session.idle' ||
              (event.type == 'session.status' &&
                  jsonObject(event.properties['status'])['type'] == 'idle')) &&
          !idle.isCompleted) {
        idle.complete();
      }
    });
    await connected.future.timeout(const Duration(seconds: 10));
    final session = await client.createSession(
      directory,
      title: 'smoke-progress-${DateTime.now().millisecondsSinceEpoch}',
    );
    sessionId = session.id;
    final initial = await client.todos(session.id, directory: directory);
    if (initial.isNotEmpty) {
      throw StateError('Session mới có todo ngoài dự kiến.');
    }
    await (() async {
      await client.promptAsync(
        session.id,
        directory: directory,
        system: progressSystemPrompt,
        text: 'Thực hiện lần lượt đúng 3 bước nhỏ: (1) tính 7 + 5; (2) tính 9 × 3; (3) tóm tắt hai kết quả bằng một câu. Không đọc, tạo, sửa hay ghi file. Không chạy shell. Chỉ dùng công cụ ghi danh sách công việc nếu cần.',
        tools: const {
          'bash': false,
          'read': false,
          'edit': false,
          'write': false,
          'apply_patch': false,
          'task': false,
        },
      );
      await idle.future;
    })().timeout(const Duration(minutes: 5));
    finished = true;
    final finalTodos = ProgressSnapshot(
      await client.todos(session.id, directory: directory),
    );
    if (updates < 4 ||
        steps.length != 3 ||
        !progress.isComplete ||
        progress.total != 3 ||
        !finalTodos.isComplete ||
        finalTodos.total != 3) {
      throw StateError(
        'Cần 3 bước in_progress → completed thật; nhận $updates cập nhật, ${steps.length} bước đang làm, ${finalTodos.completed}/${finalTodos.total} hoàn tất.',
      );
    }
    final history = await client.messages(session.id, directory: directory);
    if (history.any((message) => message.info.error != null)) {
      throw StateError('Model báo lỗi.');
    }
    if (history
        .expand((message) => message.parts)
        .any((part) => part.type == 'tool' && part.tool != 'todowrite')) {
      throw StateError('Smoke đã gọi công cụ ngoài todowrite.');
    }
    stdout.writeln(
      'PROGRESS SMOKE: OK ($updates todo.updated, 3/3 bước; system trên prompt_async hoạt động).',
    );
  } catch (error) {
    stderr.writeln(
      'PROGRESS SMOKE: FAIL (${error is StateError ? error.message : error.runtimeType})',
    );
    exitCode = 1;
  } finally {
    if (sessionId != null) {
      try {
        if (!finished) await client.abort(sessionId, directory: directory);
        await client.deleteSession(sessionId, directory: directory);
      } catch (_) {
        stderr.writeln('Không dọn được session smoke.');
        exitCode = 1;
      }
    }
    await subscription?.cancel();
    await sse?.close();
  }
}
