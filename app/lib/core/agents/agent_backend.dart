import '../opencode/bootstrap.dart';
import '../opencode/opencode_client.dart';
import '../opencode/opencode_connection.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend_id.dart';

export 'agent_backend_id.dart';

enum AgentLoginStatus { unknown, notRequired, loggedIn, loggedOut }

enum AgentAvailability {
  detecting,
  missing,
  installed,
  installing,
  ready,
  failed,
}

enum CliSetupPhase { none, detecting, choosing, preparing, complete }

class AgentBackendState {
  const AgentBackendState({
    this.availability = AgentAvailability.detecting,
    this.binary,
    this.version,
    this.login = AgentLoginStatus.unknown,
    this.error,
    this.detail,
  });

  final AgentAvailability availability;
  final String? binary;
  final String? version;
  final AgentLoginStatus login;
  final String? error;
  final String? detail;

  bool get installed => binary != null;
  bool get ready => availability == AgentAvailability.ready;

  String get label => switch (availability) {
    AgentAvailability.detecting => 'Đang phát hiện…',
    AgentAvailability.missing => 'Chưa cài',
    AgentAvailability.installing => 'Đang cài…',
    AgentAvailability.installed =>
      'Đã cài${version == null ? '' : ' · $version'}',
    AgentAvailability.ready =>
      'Sẵn sàng${version == null ? '' : ' · $version'}',
    AgentAvailability.failed => error ?? 'Chưa sẵn sàng',
  };
}

// Shared session/chat contract. The existing normalized message and session
// models remain usable by v1/v2 and by the future bridge adapters.
abstract interface class AgentSessionClient {
  Future<List<OpencodeSession>> sessions(String directory);
  Future<OpencodeSession> createSession(String directory, {String? title});
  Future<List<ChatMessage>> messages(String id, {required String directory});
  Future<ChatOptions> chatOptions({required String directory});
  Future<void> promptAsync(
    String id, {
    required String directory,
    required String text,
    String? messageId,
    ChatModel? model,
    String? agent,
  });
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
  });
  Future<void> abort(String id, {required String directory});
  Future<void> replyPermission(
    String id,
    PermissionReply reply, {
    required String directory,
  });
}

abstract interface class AgentBackendConnection {
  AgentSessionClient get sessionClient;
  Future<void> close();
}

abstract interface class AgentBackend {
  AgentBackendId get id;
  bool get supportsControl;
  Future<AgentBackendState> detect(RemoteExecutor ssh);
  Future<AgentBackendState> install(
    RemoteExecutor ssh, {
    required void Function(String) onOutput,
  });
  Future<AgentLoginStatus> loginStatus(RemoteExecutor ssh);
  Future<AgentBackendConnection?> open(
    SshConnection ssh, {
    bool reconnecting = false,
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  });
}

typedef OpenOpencode = Future<OpencodeConnection> Function(
  SshConnection ssh, {
  void Function(BootstrapStage)? onStage,
  OpencodeConnectionOptions? options,
});

typedef ReopenOpencode = Future<OpencodeConnection> Function(
  SshConnection ssh, {
  String? knownBinary,
  void Function(BootstrapStage)? onStage,
  OpencodeConnectionOptions? options,
});
