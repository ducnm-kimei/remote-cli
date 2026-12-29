import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final backgroundKeeperProvider = Provider<BackgroundKeeper>((ref) {
  final keeper = BackgroundKeeper();
  ref.onDispose(() => unawaited(keeper.dispose()));
  return keeper;
});

class BackgroundKeeper {
  static const _channel = MethodChannel('rc.background');
  Future<void> _tail = Future.value();
  bool _disposed = false;
  String? issue;
  void Function(String)? onIssue;

  // Serialized so a slow permission request cannot start a keeper after disable.
  Future<void> update({
    required bool enabled,
    required int readyServers,
    bool requestPermission = false,
  }) {
    final result = _tail.then(
      (_) => _update(
        enabled: enabled,
        readyServers: readyServers,
        requestPermission: requestPermission,
      ),
    );
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _update({
    required bool enabled,
    required int readyServers,
    required bool requestPermission,
  }) async {
    if (_disposed) return;
    issue = null;
    if (!enabled || readyServers == 0) {
      await _stop();
      return;
    }
    try {
      if (Platform.isAndroid) {
        FlutterForegroundTask.init(
          androidNotificationOptions: AndroidNotificationOptions(
            channelId: 'rc.connection.v1',
            channelName: 'Giữ kết nối',
            onlyAlertOnce: true,
          ),
          iosNotificationOptions: const IOSNotificationOptions(
            showNotification: false,
          ),
          foregroundTaskOptions: ForegroundTaskOptions(
            eventAction: ForegroundTaskEventAction.nothing(),
            allowWifiLock: true,
            allowAutoRestart: false,
            stopWithTask: true,
          ),
        );
        final title = 'Đang giữ kết nối tới $readyServers server';
        final running = await FlutterForegroundTask.isRunningService;
        final result = running
            ? await FlutterForegroundTask.updateService(
                notificationTitle: title,
                notificationText: 'Nhận thông báo từ mọi lane đang kết nối.',
              )
            : await FlutterForegroundTask.startService(
                serviceId: 6,
                serviceTypes: [ForegroundServiceTypes.dataSync],
                notificationTitle: title,
                notificationText: 'Nhận thông báo từ mọi lane đang kết nối.',
              );
        if (result is ServiceRequestFailure) {
          _report('Không bật được dịch vụ giữ kết nối. Mở app và thử lại.');
        }
      }
    } catch (_) {
      _report('Không giữ được kết nối nền. Kiểm tra quyền trong Cài đặt.');
    }
  }

  void _report(String message) {
    issue = message;
    if (!_disposed) onIssue?.call(message);
  }

  Future<void> openSettings() async {
    if (Platform.isIOS) {
      await _channel.invokeMethod<void>('openAppSettings');
    } else if (Platform.isAndroid) {
      await FlutterForegroundTask.openSystemAlertWindowSettings();
    }
  }

  /// Updates the existing Android foreground service notification with the
  /// throttled live lane summary without creating any new notification channel.
  Future<void> updateLiveStatusNotification({
    required String title,
    required String text,
  }) async {
    if (_disposed || !Platform.isAndroid) return;
    try {
      if (!await FlutterForegroundTask.isRunningService) return;
      await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: text,
      );
    } catch (_) {
      // Ignore foreground service update failures silently.
    }
  }

  Future<void> _stop() async {
    if (Platform.isAndroid && await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.stopService();
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await _tail;
    await _stop();
  }
}
