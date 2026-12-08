import '../opencode/bootstrap.dart';
import '../opencode/semver.dart';
import '../ssh/ssh_connector.dart';
import 'agent_backend.dart';
import 'installable_backend.dart';

const minSupportedCodex = '0.161.0';
const codexSetupOnly =
    'Codex dùng sandbox chỉ đọc; bạn duyệt từng yêu cầu quyền trong ứng dụng.';
const codexDeviceLoginUrl = 'https://auth.openai.com/codex/device';

AgentLoginStatus parseCodexLoginStatus(ExecResult result) {
  final output = '${result.stdout}\n${result.stderr}'.trim();
  if (result.exitCode == 0 && output == 'Logged in using ChatGPT') {
    return AgentLoginStatus.loggedIn;
  }
  if ((result.exitCode == 1 && output == 'Not logged in') ||
      (result.exitCode == 0 &&
          (RegExp(r'^Logged in using an API key(?: - [^\r\n]+)?$')
                  .hasMatch(output) ||
              const {
                'Logged in using access token',
                'Logged in using personal access token',
                'Logged in using workload identity',
              }.contains(output)))) {
    return AgentLoginStatus.loggedOut;
  }
  return AgentLoginStatus.unknown;
}

class CodexBackend extends InstallableBackend {
  const CodexBackend() : super(AgentBackendId.codex);

  @override
  String? parseVersion(ExecResult result) => result.exitCode == 0
      ? RegExp(r'^codex-cli (\d+\.\d+\.\d+)$')
            .firstMatch(result.stdout.trim())
            ?.group(1)
      : null;

  @override
  Future<AgentBackendState> detect(RemoteExecutor ssh) async {
    final detected = await super.detect(ssh);
    if (!detected.installed) return detected;
    final version = detected.version;
    final error = version == null
        ? 'Không nhận ra phiên bản Codex. Đã tắt điều khiển và đăng nhập tự động.'
        : compareSemver(version, minSupportedCodex) < 0
        ? 'Codex cần phiên bản $minSupportedCodex trở lên. Hãy cập nhật CLI trên server.'
        : null;
    return AgentBackendState(
      availability: error == null
          ? AgentAvailability.installed
          : AgentAvailability.failed,
      binary: detected.binary,
      version: version,
      login: error == null
          ? await _status(ssh, detected.binary!)
          : AgentLoginStatus.unknown,
      error: error,
      detail: error ?? codexSetupOnly,
    );
  }

  Future<AgentLoginStatus> _status(RemoteExecutor ssh, String binary) async {
    try {
      return parseCodexLoginStatus(
        await ssh.exec(
          '${shellQuote(binary)} login status',
          timeout: const Duration(seconds: 20),
        ),
      );
    } catch (_) {
      return AgentLoginStatus.unknown;
    }
  }

  @override
  Future<AgentLoginStatus> loginStatus(RemoteExecutor ssh) async =>
      (await detect(ssh)).login;

  @override
  Future<AgentBackendState> install(
    RemoteExecutor ssh, {
    required void Function(String) onOutput,
  }) async {
    final existing = await detect(ssh);
    if (existing.installed) {
      if (existing.error != null) {
        throw AgentInstallFailure(existing.error!, existing.detail!);
      }
      onOutput('Codex đã được cài. Đã kiểm tra lại phiên bản.\n');
      return existing;
    }
    final installed = await super.install(ssh, onOutput: onOutput);
    if (installed.error != null) {
      throw AgentInstallFailure(installed.error!, installed.detail!);
    }
    return installed;
  }
}
