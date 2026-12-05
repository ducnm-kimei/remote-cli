import 'package:remote_cli/core/connection/connection_manager.dart';
import 'package:remote_cli/core/opencode/opencode_client.dart';
import 'package:remote_cli/core/ssh/host_key_policy.dart';
import 'package:remote_cli/core/ssh/ssh_connector.dart';

class FakeConnectionManager extends ConnectionManager {
  FakeConnectionManager([this.initial = const {}]);

  final Map<String, ServerConnection> initial;
  final connectCalls = <String>[];
  final disconnectCalls = <String>[];
  final retryCalls = <String>[];
  final restartCalls = <String>[];
  int healthChecks = 0;
  bool readyAfterHostKey = false;
  final answers = <bool>[];
  final clients = <String, OpencodeClient>{};
  final sshConnections = <String, SshConnection>{};

  @override
  SshConnection? sshFor(String serverId) => sshConnections[serverId];

  @override
  OpencodeClient? clientFor(String serverId) => clients[serverId];

  @override
  Map<String, ServerConnection> build() => initial;

  void emit(String id, ServerConnection connection) =>
      state = {...state, id: connection};

  @override
  Future<void> connect(String serverId) async => connectCalls.add(serverId);

  @override
  Future<void> restartOpencode(String serverId) async =>
      restartCalls.add(serverId);

  @override
  void retryNow(String serverId) => retryCalls.add(serverId);

  @override
  Future<void> checkAllHealth() async => healthChecks++;

  @override
  Future<void> disconnect(String serverId) async {
    disconnectCalls.add(serverId);
    emit(serverId, const ServerConnection());
  }

  @override
  void answerHostKey(String serverId, HostKeyInfo key, bool accepted) {
    if (!identical(state[serverId]?.hostKey, key)) return;
    answers.add(accepted);
    emit(
      serverId,
      ServerConnection(
        status: readyAfterHostKey && accepted
            ? ConnectionStatus.ready
            : ConnectionStatus.verifyingHostKey,
      ),
    );
  }
}
