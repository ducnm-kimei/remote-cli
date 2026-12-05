import '../connection/connection_failure.dart';
import '../opencode/bootstrap.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_connection.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';

class OpencodeBackend implements AgentBackend {
  const OpencodeBackend({
    this.openConnection = OpencodeConnection.open,
    this.reopenConnection = OpencodeConnection.reopen,
  });

  final OpenOpencode openConnection;
  final ReopenOpencode reopenConnection;

  @override
  AgentBackendId get id => AgentBackendId.opencode;
  @override
  bool get supportsControl => true;

  @override
  Future<AgentBackendState> detect(RemoteExecutor ssh) async {
    final bootstrap = OpencodeBootstrap(ssh);
    try {
      final binary = await bootstrap.locateBinary();
      final version = await bootstrap.detectVersion(binary);
      return AgentBackendState(
        availability: AgentAvailability.installed,
        binary: binary,
        version: version.value,
        login: AgentLoginStatus.notRequired,
      );
    } on ConnectionFailure catch (error) {
      if (error.code != ConnectionErrorCode.opencodeMissing) rethrow;
      return const AgentBackendState(availability: AgentAvailability.missing);
    }
  }

  @override
  Future<AgentBackendState> install(
    RemoteExecutor ssh, {
    required void Function(String) onOutput,
  }) async {
    await OpencodeBootstrap(ssh).install(onOutput: onOutput);
    return detect(ssh);
  }

  @override
  Future<AgentLoginStatus> loginStatus(RemoteExecutor ssh) async =>
      AgentLoginStatus.notRequired;

  @override
  Future<OpencodeBackendConnection> open(
    SshConnection ssh, {
    bool reconnecting = false,
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  }) async => OpencodeBackendConnection(
    reconnecting
        ? await reopenConnection(
            ssh,
            knownBinary: knownBinary,
            onStage: onStage,
            options: options,
          )
        : await openConnection(ssh, onStage: onStage, options: options),
  );
}

class OpencodeBackendConnection implements AgentBackendConnection {
  const OpencodeBackendConnection(this.connection);
  final OpencodeConnection connection;

  @override
  AgentSessionClient get sessionClient =>
      OpencodeSessionClient(connection.client);
  @override
  Future<void> close() => connection.close();
}

class OpencodeSessionClient implements AgentSessionClient {
  const OpencodeSessionClient(this.client);
  final OpencodeClient client;

  @override
  Future<List<OpencodeSession>> sessions(String directory) =>
      client.sessions(directory);
  @override
  Future<OpencodeSession> createSession(String directory, {String? title}) =>
      client.createSession(directory, title: title);
  @override
  Future<List<ChatMessage>> messages(String id, {required String directory}) =>
      client.messages(id, directory: directory);
  @override
  Future<ChatOptions> chatOptions({required String directory}) =>
      client.chatOptions(directory: directory);
  @override
  Future<void> promptAsync(
    String id, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
  }) => client.promptAsync(
    id,
    directory: directory,
    text: text,
    messageId: messageId,
    model: model,
    agent: agent,
  );

  @override
  Future<void> promptWithAttachments(
    String id, {
    required String directory,
    required String text,
    List<ChatImageAttachment> attachments = const [],
    String? messageId,
    ChatModel? model,
    String? agent,
    String? system,
    Map<String, bool>? tools,
    bool noReply = false,
  }) => client.promptWithAttachments(
    id,
    directory: directory,
    text: text,
    attachments: attachments,
    messageId: messageId,
    model: model,
    agent: agent,
    system: system,
    tools: tools,
    noReply: noReply,
  );
  @override
  Future<void> abort(String id, {required String directory}) =>
      client.abort(id, directory: directory);
  @override
  Future<void> replyPermission(
    String id,
    PermissionReply reply, {
    required String directory,
  }) => client.replyPermission(id, reply, directory: directory);
}
