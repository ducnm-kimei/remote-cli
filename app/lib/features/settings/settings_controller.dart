import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/notify/notification_intent.dart';
import '../../core/storage/secure_store.dart';
import 'app_settings.dart';

final settingsControllerProvider =
    AsyncNotifierProvider<SettingsController, AppSettings>(
      SettingsController.new,
    );

class SettingsController extends AsyncNotifier<AppSettings> {
  static const storageKey = 'settings.v1';
  Future<void> _tail = Future.value();

  @override
  Future<AppSettings> build() async {
    final store = ref.read(secureStoreProvider);
    final encoded = await store.read(storageKey);
    if (encoded == null) return const AppSettings();
    final saved = AppSettings.decode(encoded);
    final settings = saved.migrateNotificationDefaults();
    if (saved.needsNotificationDefaultsMigration) {
      await store.write(storageKey, settings.encode());
    }
    return settings;
  }

  Future<void> _update(AppSettings Function(AppSettings) change) {
    final result = _tail.then((_) async {
      final current = state.asData?.value ?? await future;
      final next = change(current);
      await ref.read(secureStoreProvider).write(storageKey, next.encode());
      if (ref.mounted) state = AsyncData(next);
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> setKind(
    NotificationKind kind,
    bool enabled, {
    String? serverId,
  }) => _update((current) {
    final disabled = {
      ...(serverId == null
          ? current.disabledKinds
          : current.disabledFor(serverId)),
    };
    enabled ? disabled.remove(kind) : disabled.add(kind);
    return serverId == null
        ? current.copyWith(disabledKinds: disabled)
        : current.copyWith(
            serverDisabledKinds: {
              ...current.serverDisabledKinds,
              serverId: disabled,
            },
          );
  });

  Future<void> useDefaults(String serverId) => _update(
    (current) => current.copyWith(
      serverDisabledKinds: {...current.serverDisabledKinds}..remove(serverId),
    ),
  );

  Future<void> setKeepBackground(bool enabled) =>
      _update((current) => current.copyWith(keepBackgroundConnection: enabled));
  Future<void> setAutoConnectOnLaunch(bool enabled) =>
      _update((current) => current.copyWith(autoConnectOnLaunch: enabled));
  Future<void> setAgentStepProgress(bool enabled) =>
      _update((current) => current.copyWith(agentStepProgress: enabled));
  Future<void> setAutoStopStaleLanes(bool enabled) =>
      _update((current) => current.copyWith(autoStopStaleLanes: enabled));
  Future<void> setStaleLaneThresholdMinutes(int minutes) {
    if (!const {15, 30, 60, 120}.contains(minutes)) {
      throw ArgumentError.value(minutes, 'minutes');
    }
    return _update(
      (current) => current.copyWith(staleLaneThresholdMinutes: minutes),
    );
  }

  Future<void> markServerConnected(String serverId) => _update(
    (current) => current.copyWith(
      lastConnectedServerIds: {...current.lastConnectedServerIds, serverId},
    ),
  );
  Future<void> markNotificationPermissionRequested() => _update(
    (current) => current.copyWith(notificationPermissionRequested: true),
  );

  Future<void> setPushRelayUrl(String url) =>
      _update((current) => current.copyWith(pushRelayUrl: url.trim()));
}
