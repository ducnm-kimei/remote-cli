import 'dart:async';

import '../opencode/bootstrap.dart';
import '../opencode/opencode_connection.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';
import 'cli_login.dart';

const cliInstallTimeout = Duration(minutes: 5);

class AgentInstallFailure implements Exception {
  const AgentInstallFailure(this.message, this.detail);
  final String message;
  final String detail;
}

// Installed CLIs must never be presented as a connection failure. Interactive
// login is independent of whether a session-control adapter is available yet.
class InstallableBackend implements AgentBackend {
  const InstallableBackend(this.id) : assert(id != AgentBackendId.opencode);

  @override
  final AgentBackendId id;
  @override
  bool get supportsControl => false;

  String get binaryName => id == AgentBackendId.claude ? 'claude' : 'agy';
  String get installScript => id == AgentBackendId.claude
      ? 'curl -fsSL https://claude.ai/install.sh | bash'
      : 'curl -fsSL https://antigravity.google/cli/install.sh | bash';

  String get installCommand => OpencodeBootstrap.loginShellCommand(
    'bash -o pipefail -c ${shellQuote(installScript)}',
  );

  String get lookupCommand => OpencodeBootstrap.loginShellCommand(
    'rc_binary=\$(command -v $binaryName 2>/dev/null || true); '
    'for rc_candidate in "\$rc_binary" "\$HOME/.local/bin/$binaryName" '
    '${id == AgentBackendId.claude ? '"\$HOME/.claude/local/claude" ' : ''}'
    '; do if [ -f "\$rc_candidate" ] && [ -x "\$rc_candidate" ]; then '
    'printf "__RC_BINARY__%s\\n" "\$rc_candidate"; exit 0; fi; done; exit 1',
  );

  @override
  Future<AgentBackendState> detect(RemoteExecutor ssh) async {
    final lookup = await ssh.exec(lookupCommand);
    if (lookup.exitCode == 1) {
      return const AgentBackendState(availability: AgentAvailability.missing);
    }
    final match = RegExp(
      r'^__RC_BINARY__(/[^\r\n\x00]+)$',
      multiLine: true,
    ).firstMatch(lookup.stdout);
    if (lookup.exitCode != 0 || match == null) {
      throw AgentInstallFailure(
        'Không phát hiện được ${id.label}.',
        lookup.stderr,
      );
    }
    final binary = match.group(1)!;
    final result = await ssh.exec('${shellQuote(binary)} --version');
    final version = RegExp(r'\d+\.\d+(?:\.\d+)?(?:[-+][\w.-]+)?')
        .firstMatch(result.stdout)
        ?.group(0);
    return AgentBackendState(
      availability: AgentAvailability.installed,
      binary: binary,
      version: version,
    );
  }

  @override
  Future<AgentBackendState> install(
    RemoteExecutor ssh, {
    required void Function(String) onOutput,
  }) async {
    try {
      final result = await ssh
          .execStreaming(
            installCommand,
            timeout: cliInstallTimeout,
            onOutput: onOutput,
          )
          .timeout(cliInstallTimeout);
      if (result.exitCode != 0) {
        throw AgentInstallFailure(
          'Cài ${id.label} thất bại. Kiểm tra Internet và thử lại.',
          '${result.stdout}\n${result.stderr}',
        );
      }
      final detected = await detect(ssh);
      if (!detected.installed) {
        throw AgentInstallFailure(
          'Bộ cài đã chạy nhưng chưa tìm thấy ${id.label}.',
          result.stdout,
        );
      }
      return detected;
    } on TimeoutException {
      throw AgentInstallFailure(
        'Cài ${id.label} quá thời gian chờ (5 phút). Hãy thử lại.',
        'Installer timeout: ${cliInstallTimeout.inSeconds}s',
      );
    }
  }

  @override
  Future<AgentLoginStatus> loginStatus(RemoteExecutor ssh) async {
    if (ssh is! SshConnection) return AgentLoginStatus.unknown;
    try {
      final detected = await detect(ssh);
      if (detected.binary == null) return AgentLoginStatus.loggedOut;
      return (await CliLoginService(ssh).status(id, detected.binary!)).$1;
    } catch (_) {
      return AgentLoginStatus.unknown;
    }
  }

  @override
  Future<AgentBackendConnection?> open(
    SshConnection ssh, {
    bool reconnecting = false,
    String? knownBinary,
    void Function(BootstrapStage)? onStage,
    OpencodeConnectionOptions? options,
  }) async => null;
}
