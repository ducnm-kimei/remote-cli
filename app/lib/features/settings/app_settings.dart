import 'dart:convert';

import '../../core/notify/notification_intent.dart';

class AppSettings {
  static const currentNotificationDefaultsVersion = 2;
  static const defaultDisabledKinds = {NotificationKind.progress};

  const AppSettings({
    this.disabledKinds = defaultDisabledKinds,
    this.serverDisabledKinds = const {},
    this.keepBackgroundConnection = false,
    this.notificationPermissionRequested = false,
    this.autoConnectOnLaunch = true,
    this.lastConnectedServerIds = const {},
    this.agentStepProgress = true,
    this.autoStopStaleLanes = true,
    this.staleLaneThresholdMinutes = 60,
    this.notificationDefaultsVersion = currentNotificationDefaultsVersion,
    this.pushRelayUrl = '',
  });

  final Set<NotificationKind> disabledKinds;
  final Map<String, Set<NotificationKind>> serverDisabledKinds;
  final bool keepBackgroundConnection;
  final bool notificationPermissionRequested;
  final bool autoConnectOnLaunch;
  final Set<String> lastConnectedServerIds;
  final bool agentStepProgress;
  final bool autoStopStaleLanes;
  final int staleLaneThresholdMinutes;
  final int notificationDefaultsVersion;
  final String pushRelayUrl;

  bool get needsNotificationDefaultsMigration =>
      notificationDefaultsVersion < currentNotificationDefaultsVersion;

  AppSettings migrateNotificationDefaults() {
    if (!needsNotificationDefaultsMigration) return this;
    // Version 1 already migrated the other notification defaults.
    Set<NotificationKind> migrate(Set<NotificationKind> disabled) =>
        notificationDefaultsVersion < 1
        ? defaultDisabledKinds
        : ({...disabled}..remove(NotificationKind.created));
    return copyWith(
      disabledKinds: migrate(disabledKinds),
      serverDisabledKinds: {
        for (final entry in serverDisabledKinds.entries)
          entry.key: migrate(entry.value),
      },
      notificationDefaultsVersion: currentNotificationDefaultsVersion,
    );
  }

  Set<NotificationKind> disabledFor(String serverId) =>
      serverDisabledKinds[serverId] ?? disabledKinds;

  AppSettings copyWith({
    Set<NotificationKind>? disabledKinds,
    Map<String, Set<NotificationKind>>? serverDisabledKinds,
    bool? keepBackgroundConnection,
    bool? notificationPermissionRequested,
    bool? autoConnectOnLaunch,
    Set<String>? lastConnectedServerIds,
    bool? agentStepProgress,
    bool? autoStopStaleLanes,
    int? staleLaneThresholdMinutes,
    int? notificationDefaultsVersion,
    String? pushRelayUrl,
  }) => AppSettings(
    disabledKinds: disabledKinds ?? this.disabledKinds,
    serverDisabledKinds: serverDisabledKinds ?? this.serverDisabledKinds,
    keepBackgroundConnection:
        keepBackgroundConnection ?? this.keepBackgroundConnection,
    notificationPermissionRequested:
        notificationPermissionRequested ?? this.notificationPermissionRequested,
    autoConnectOnLaunch: autoConnectOnLaunch ?? this.autoConnectOnLaunch,
    lastConnectedServerIds:
        lastConnectedServerIds ?? this.lastConnectedServerIds,
    agentStepProgress: agentStepProgress ?? this.agentStepProgress,
    autoStopStaleLanes: autoStopStaleLanes ?? this.autoStopStaleLanes,
    staleLaneThresholdMinutes:
        staleLaneThresholdMinutes ?? this.staleLaneThresholdMinutes,
    notificationDefaultsVersion:
        notificationDefaultsVersion ?? this.notificationDefaultsVersion,
    pushRelayUrl: pushRelayUrl ?? this.pushRelayUrl,
  );

  String encode() => jsonEncode({
    'disabledKinds': disabledKinds.map((kind) => kind.name).toList(),
    'serverDisabledKinds': serverDisabledKinds.map(
      (id, kinds) => MapEntry(id, kinds.map((kind) => kind.name).toList()),
    ),
    'keepBackgroundConnection': keepBackgroundConnection,
    'notificationPermissionRequested': notificationPermissionRequested,
    'autoConnectOnLaunch': autoConnectOnLaunch,
    'lastConnectedServerIds': lastConnectedServerIds.toList(),
    'agentStepProgress': agentStepProgress,
    'autoStopStaleLanes': autoStopStaleLanes,
    'staleLaneThresholdMinutes': staleLaneThresholdMinutes,
    'notificationDefaultsVersion': notificationDefaultsVersion,
    if (pushRelayUrl.isNotEmpty) 'pushRelayUrl': pushRelayUrl,
  });

  factory AppSettings.decode(String encoded) {
    final json = jsonDecode(encoded);
    if (json is! Map) throw const FormatException('Cài đặt không hợp lệ.');
    Set<NotificationKind> kinds(Object? names) => {
      for (final kind in NotificationKind.values)
        if (names is List && names.contains(kind.name)) kind,
    };
    final servers = json['serverDisabledKinds'];
    return AppSettings(
      disabledKinds: kinds(json['disabledKinds']),
      serverDisabledKinds: {
        if (servers is Map)
          for (final entry in servers.entries)
            if (entry.key is String) entry.key as String: kinds(entry.value),
      },
      keepBackgroundConnection: json['keepBackgroundConnection'] == true,
      notificationPermissionRequested:
          json['notificationPermissionRequested'] == true,
      autoConnectOnLaunch: json['autoConnectOnLaunch'] != false,
      agentStepProgress: json['agentStepProgress'] != false,
      autoStopStaleLanes: json['autoStopStaleLanes'] != false,
      staleLaneThresholdMinutes:
          const {15, 30, 60, 120}.contains(json['staleLaneThresholdMinutes'])
          ? json['staleLaneThresholdMinutes'] as int
          : 60,
      notificationDefaultsVersion: json['notificationDefaultsVersion'] is int
          ? json['notificationDefaultsVersion'] as int
          : 0,
      lastConnectedServerIds: json['lastConnectedServerIds'] is List
          ? (json['lastConnectedServerIds'] as List).whereType<String>().toSet()
          : const {},
      pushRelayUrl: json['pushRelayUrl'] is String
          ? (json['pushRelayUrl'] as String).trim()
          : '',
    );
  }
}
