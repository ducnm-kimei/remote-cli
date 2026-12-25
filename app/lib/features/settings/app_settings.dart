import 'dart:convert';

import '../../core/live_status/live_status_summary.dart';
import '../../core/notify/notification_intent.dart';
import '../../core/speech/speech_service.dart';

enum ContextMeterMode {
  modelWindow,
  fixedBudget;

  String get label => switch (this) {
    ContextMeterMode.modelWindow => 'Theo /context (PC)',
    ContextMeterMode.fixedBudget => 'Theo mức cố định',
  };
}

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
    this.speechLocale = defaultSpeechLocale,
    this.speechSilenceSeconds = defaultSpeechSilenceSeconds,
    this.liveActivityMode = LiveActivityMode.auto,
    this.hideLiveActivityTitles = false,
    this.contextMeterMode = ContextMeterMode.modelWindow,
  });

  final Set<NotificationKind> disabledKinds;
  final Map<String, Set<NotificationKind>> serverDisabledKinds;
  final bool keepBackgroundConnection;
  // Retained for storage compatibility; OS authorization controls prompting.
  final bool notificationPermissionRequested;
  final bool autoConnectOnLaunch;
  final Set<String> lastConnectedServerIds;
  final bool agentStepProgress;
  final bool autoStopStaleLanes;
  final int staleLaneThresholdMinutes;
  final int notificationDefaultsVersion;
  final String pushRelayUrl;
  final String speechLocale;
  final int speechSilenceSeconds;
  final LiveActivityMode liveActivityMode;
  final bool hideLiveActivityTitles;
  final ContextMeterMode contextMeterMode;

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
    String? speechLocale,
    int? speechSilenceSeconds,
    LiveActivityMode? liveActivityMode,
    bool? hideLiveActivityTitles,
    ContextMeterMode? contextMeterMode,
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
    speechLocale: speechLocale ?? this.speechLocale,
    speechSilenceSeconds: speechSilenceSeconds ?? this.speechSilenceSeconds,
    liveActivityMode: liveActivityMode ?? this.liveActivityMode,
    hideLiveActivityTitles:
        hideLiveActivityTitles ?? this.hideLiveActivityTitles,
    contextMeterMode: contextMeterMode ?? this.contextMeterMode,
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
    'speechLocale': speechLocale,
    'speechSilenceSeconds': speechSilenceSeconds,
    'liveActivityMode': liveActivityMode.name,
    'hideLiveActivityTitles': hideLiveActivityTitles,
    'contextMeterMode': contextMeterMode.name,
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
      speechLocale: supportedSpeechLocales.contains(json['speechLocale'])
          ? json['speechLocale'] as String
          : defaultSpeechLocale,
      speechSilenceSeconds: json['speechSilenceSeconds'] is int
          ? (json['speechSilenceSeconds'] as int).clamp(
              minSpeechSilenceSeconds,
              maxSpeechSilenceSeconds,
            )
          : defaultSpeechSilenceSeconds,
      liveActivityMode: LiveActivityMode.values.firstWhere(
        (m) => m.name == json['liveActivityMode'],
        orElse: () => LiveActivityMode.auto,
      ),
      hideLiveActivityTitles: json['hideLiveActivityTitles'] == true,
      contextMeterMode: ContextMeterMode.values.firstWhere(
        (m) => m.name == json['contextMeterMode'],
        orElse: () => ContextMeterMode.modelWindow,
      ),
    );
  }
}
