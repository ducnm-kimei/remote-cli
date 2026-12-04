import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:remote_cli/core/connection/connection_failure.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/ssh/dartssh_connector.dart';
import 'package:remote_cli/core/ssh/local_forwarder.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';
import 'package:remote_cli/features/onboarding/onboarding_logic.dart';
import 'package:remote_cli/features/onboarding/temporary_prompt.dart';
import 'package:remote_cli/features/servers/server_profile.dart';
import 'package:remote_cli/features/servers/server_secret.dart';

const _fakeApiKey = 'sk-fake-1234567890abcdefghij';
const _fakeHeader = 'fixture-header-only-010-review3';

class _SmokeClient extends OpencodeClient {
  _SmokeClient({required super.baseUrl});

  @override
  Future<void> promptAsync(
    String sessionId, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) async {
    if ([text, system ?? ''].any(
      (value) => value.contains(_fakeApiKey) || value.contains(_fakeHeader),
    )) {
      throw StateError('Payload gửi model còn chứa secret giả chưa che.');
    }
    if (text.contains('http_headers')) {
      if (!text.contains('"x-api-key" = "<SECRET_')) {
        throw StateError('Payload thiếu placeholder cho header bí mật giả.');
      }
      stdout.writeln(
        'Đã xác nhận payload gửi model chỉ có placeholder cho API key/header.',
      );
    }
    await super.promptAsync(
      sessionId,
      directory: directory,
      text: text,
      messageId: messageId,
      model: model,
      agent: agent,
      system: system,
      tools: tools,
    );
  }
}

Future<void> main() async {
  final env = Platform.environment;
  SshConnection? ssh;
  LocalForwarder? tunnel;
  final cancellation = ConnectionCancellation();
  final promptCancellation = Completer<void>();
  final stop = ProcessSignal.sigterm.watch().listen((_) {
    if (!promptCancellation.isCompleted) promptCancellation.complete();
  });
  MaskedInput? masked;
  OpencodeClient? smokeClient;
  String? originalConfig;
  String? smokeDirectory;
  var passed = false;
  try {
    var baseUrl = Uri.parse(env['RC_OPENCODE_URL'] ?? 'http://127.0.0.1:4096');
    final host = env['RC_SSH_HOST'];
    if (host != null) {
      final username = env['RC_SSH_USER'];
      final keyPath = env['RC_SSH_KEY'];
      if (username == null || keyPath == null) {
        throw StateError('Cần RC_SSH_USER và RC_SSH_KEY khi dùng RC_SSH_HOST.');
      }
      ssh = await const DartSshConnector().connect(
        profile: ServerProfile(
          id: 'onboarding-smoke',
          name: 'Onboarding smoke',
          host: host,
          port: int.parse(env['RC_SSH_PORT'] ?? '22'),
          username: username,
          authType: ServerAuthType.privateKey,
          createdAt: DateTime.now().toUtc(),
        ),
        secret: ServerSecret(privateKey: await File(keyPath).readAsString()),
        cancellation: cancellation,
        onVerifyHostKey: (key) async {
          stdout.writeln('Host key smoke: ${key.fingerprint}');
          return true;
        },
      );
      tunnel = LocalForwarder(ssh);
      final port = await tunnel.start(4096);
      baseUrl = Uri.parse('http://127.0.0.1:$port');
    }
    final client = _SmokeClient(baseUrl: baseUrl);
    smokeClient = client;
    final health = await client.health();
    if (!health.healthy) throw StateError('Server chưa sẵn sàng.');
    stdout.writeln('opencode ${health.version}: $baseUrl');
    originalConfig = jsonEncode(await client.serverConfig());
    final catalog = await client.providerCatalog();
    if (catalog.freeModels.isEmpty) {
      throw StateError('Không có model Zen miễn phí.');
    }
    stdout.writeln(
      'Model Zen miễn phí: ${catalog.freeModels.map((m) => m.model.id).join(', ')}',
    );
    final auth = await client.providerAuthMethods();
    stdout.writeln(
      'Provider có OAuth: ${auth.values.where((methods) => methods.any((m) => m.type == 'oauth')).length}',
    );
    final headless =
        auth['openai']?.any((m) => m.type == 'oauth' && m.isHeadless) ?? false;
    stdout.writeln('OpenAI có method headless: $headless');
    if (!headless) throw StateError('Không có ChatGPT headless.');
    masked = SecretMasker.mask('''model_provider = "example-relay"
model = "gpt-example"
[model_providers.example-relay]
name = "Example Relay"
base_url = "https://api.example-relay.test/v1"
wire_api = "responses"
http_headers = { "User-Agent" = "opencode/2.4.4", "x-api-key" = "$_fakeHeader" }
experimental_bearer_token = "$_fakeApiKey"
''');
    if (masked.text.contains('sk-fake') ||
        masked.text.contains(_fakeHeader) ||
        masked.secrets.length != 2) {
      throw StateError('Input chưa được che trước khi gửi.');
    }
    stdout.writeln('Input gửi model (đã che):\n${masked.text}');
    // On localhost, stay in the worktree containing this script.
    final local =
        host == null || {'localhost', '127.0.0.1', '::1'}.contains(host);
    final directory =
        env['RC_SMOKE_DIRECTORY'] ??
        (local
            ? File.fromUri(Platform.script).parent.parent.parent.path
            : null);
    smokeDirectory = directory;
    const runner = TemporaryPromptRunner(timeout: Duration(minutes: 2));
    String? workingModel;
    final reply = await runner.runFree(
      client: client,
      catalog: catalog,
      directory: directory,
      prompt: 'Chỉ trả lời: ok',
      titlePrefix: 'onboarding-free-smoke',
      cancelWhen: promptCancellation.future,
      onFailure: (id, error) =>
          stdout.writeln('$id: ${SecretMasker.mask(error.toString()).text}'),
      onAttempt: (id) {
        workingModel = id;
        stdout.writeln('Thử model miễn phí: $id');
      },
    );
    stdout.writeln('Model miễn phí trả lời: ${SecretMasker.mask(reply).text}');
    if (!reply.toLowerCase().contains('ok')) {
      throw StateError('Phản hồi thiếu ok.');
    }

    final response = await runner.runFree(
      client: client,
      catalog: catalog,
      directory: directory,
      preferredModelId: workingModel,
      prompt: masked.text,
      system: assistantSystemPrompt,
      titlePrefix: 'setup-assistant-smoke',
      cancelWhen: promptCancellation.future,
      onFailure: (id, error) =>
          stdout.writeln('$id: ${masked!.redact(error.toString())}'),
      onAttempt: (id) => stdout.writeln('Model trợ lý: $id'),
    );
    final draft = AssistantProviderParser.parse(response);
    final restored = draft.restoreProfile(masked);
    stdout.writeln('JSON trợ lý:\n${masked.redact(response)}');
    if (draft.profile.npm != '@ai-sdk/openai' ||
        draft.profile.baseURL != 'https://api.example-relay.test/v1' ||
        !masked.secrets.containsKey(draft.apiKeyPlaceholder)) {
      throw StateError(
        'JSON không khớp Responses API, base URL hoặc placeholder.',
      );
    }
    if (restored.headers['x-api-key'] != _fakeHeader ||
        restored.headers['User-Agent'] != 'opencode/2.4.4' ||
        draft.profile.headers['x-api-key'] == _fakeHeader) {
      throw StateError('Header placeholder không được giữ và khôi phục đúng.');
    }
    stdout.writeln(
      'Đã khôi phục đúng header từ placeholder trong bộ nhớ; không áp dụng lên server.',
    );
    passed = true;
  } catch (error) {
    final message = error is ConnectionFailure
        ? error.message
        : error.toString();
    stderr.writeln(
      'ONBOARDING SMOKE: FAIL (${masked?.redact(message) ?? SecretMasker.mask(message).text})',
    );
    exitCode = 1;
  } finally {
    if (!promptCancellation.isCompleted) promptCancellation.complete();
    await stop.cancel();
    if (smokeClient != null && originalConfig != null) {
      try {
        if (jsonEncode(await smokeClient.serverConfig()) != originalConfig) {
          throw StateError('Cấu hình server thay đổi trong smoke.');
        }
        stdout.writeln(
          'Cấu hình server và model mặc định trước/sau trùng nhau.',
        );
        if (smokeDirectory != null) {
          final sessions = await smokeClient.sessions(smokeDirectory);
          if (sessions.any(
            (s) =>
                s.directory == smokeDirectory &&
                (s.title.startsWith('onboarding-free-smoke-') ||
                    s.title.startsWith('setup-assistant-smoke-')),
          )) {
            throw StateError('Vẫn còn session tạm của smoke.');
          }
        }
        stdout.writeln('Đã xác nhận dọn session tạm.');
      } catch (error) {
        stderr.writeln(
          'Kiểm tra sau smoke thất bại: ${masked?.redact(error.toString()) ?? SecretMasker.mask(error.toString()).text}',
        );
        exitCode = 1;
      }
    }
    await tunnel?.close();
    cancellation.cancel();
    await ssh?.close();
  }
  if (passed && exitCode == 0) stdout.writeln('ONBOARDING SMOKE: OK');
}
