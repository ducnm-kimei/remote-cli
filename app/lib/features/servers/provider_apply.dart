import '../../core/opencode/bootstrap.dart';
import '../../core/opencode/opencode_client.dart';
import '../../core/opencode/provider_activity.dart';
import '../../core/ssh/ssh_connector.dart';

class ProviderChange {
  const ProviderChange({
    required this.providerKey,
    required this.shouldExist,
    this.modelIds = const {},
    this.auth = false,
  });

  final String providerKey;
  final bool shouldExist;
  final Set<String> modelIds;
  final bool auth;

  Future<bool> verified(OpencodeClient client) async => auth
      ? (await client.providerCatalog()).connectedIds.contains(providerKey) ==
            shouldExist
      : await client.hasProvider(providerKey, modelIds: modelIds) ==
            shouldExist;
}

class ProviderApplyResult {
  const ProviderApplyResult({
    required this.changes,
    required this.activity,
    required this.applied,
  });

  final List<ProviderChange> changes;
  final ProviderActivity activity;
  final bool applied;

  String get message => applied
      ? 'Đã áp dụng cấu hình provider.'
      : 'Đã lưu. Sẽ có hiệu lực khi khởi động lại opencode. '
            '${activity.description}';
}

enum ProviderApplyStep { reload, restart, start, verify }

class ProviderApplyException implements Exception {
  const ProviderApplyException(this.step, this.changes, this.detail);

  final ProviderApplyStep step;
  final List<ProviderChange> changes;
  final String detail;

  String get message => 'Cấu hình/đăng nhập đã được ghi. $detail';

  @override
  String toString() => message;
}

class ProviderApplier {
  const ProviderApplier();

  Future<ProviderApplyResult> apply({
    required OpencodeClient client,
    SshConnection? ssh,
    required List<ProviderChange> changes,
    Future<bool> Function(ProviderActivity)? confirmInterruption,
    void Function(String chunk)? onOutput,
  }) async {
    ProviderActivity? approved;
    var activity = await loadProviderActivity(client);
    Future<bool> allowed() async {
      if (activity.idle || approved?.covers(activity) == true) return true;
      if (confirmInterruption == null || !await confirmInterruption(activity)) {
        return false;
      }
      approved = activity;
      // The confirmation dialog may have been open while more sessions started.
      activity = await loadProviderActivity(client);
      return allowed();
    }

    ProviderApplyResult result(bool applied) => ProviderApplyResult(
      changes: changes,
      activity: activity,
      applied: applied,
    );

    if (!await allowed()) return result(false);
    var disposed = true;
    try {
      await client.disposeProviders();
    } catch (_) {
      disposed = false;
      // Older builds lack a dispose endpoint. Verify, then use the same guarded
      // restart fallback; never include response bodies or credentials in errors.
    }
    var reloaded = disposed;
    Future<bool> verified() async {
      try {
        for (final change in changes) {
          // Removing auth cannot disconnect a provider that env/config still
          // supplies; once the server has reloaded there is nothing to retry.
          if (reloaded && change.auth && !change.shouldExist) continue;
          if (!await change.verified(client)) return false;
        }
        return true;
      } catch (_) {
        throw ProviderApplyException(
          ProviderApplyStep.verify,
          changes,
          'Không kiểm tra được provider trên opencode.',
        );
      }
    }

    if (await verified()) return result(true);
    activity = await loadProviderActivity(client);
    if (!await allowed()) return result(false);
    if (ssh == null) {
      throw ProviderApplyException(
        disposed ? ProviderApplyStep.restart : ProviderApplyStep.reload,
        changes,
        disposed
            ? 'Provider chưa có hiệu lực; cần kết nối SSH để khởi động lại opencode.'
            : 'Không tải lại được provider; cần kết nối SSH để khởi động lại opencode.',
      );
    }
    final bootstrap = OpencodeBootstrap(ssh);
    try {
      await bootstrap.restartServer(onOutput: onOutput);
    } catch (_) {
      throw ProviderApplyException(
        ProviderApplyStep.restart,
        changes,
        'Không khởi động lại được opencode.',
      );
    }
    try {
      // A failed health probe must not cause another implicit restart.
      await bootstrap.ensureServer(allowRestart: false);
    } catch (_) {
      throw ProviderApplyException(
        ProviderApplyStep.start,
        changes,
        'Đã dừng/khởi động lại nhưng opencode chưa sẵn sàng.',
      );
    }
    reloaded = true;
    if (!await verified()) {
      throw ProviderApplyException(
        ProviderApplyStep.verify,
        changes,
        changes.any((change) => change.shouldExist)
            ? 'Provider hoặc model vẫn thiếu sau khi khởi động lại opencode.'
            : 'Provider vẫn còn sau khi gỡ và khởi động lại opencode.',
      );
    }
    return result(true);
  }
}
