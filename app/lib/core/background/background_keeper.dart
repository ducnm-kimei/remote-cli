import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';

final backgroundKeeperProvider = Provider<BackgroundKeeper>((ref) {
  final keeper = BackgroundKeeper();
  ref.onDispose(() => unawaited(keeper.dispose()));
  return keeper;
});

class BackgroundKeeper {
  static const _channel = MethodChannel('rc.background');
  StreamSubscription<Position>? _location;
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
      if (Platform.isIOS) {
        if (!await Geolocator.isLocationServiceEnabled()) {
          await _stop();
          _report('Hãy bật Dịch vụ định vị trong Cài đặt để giữ kết nối nền.');
          return;
        }
        var permission = await Geolocator.checkPermission();
        if (requestPermission && permission == LocationPermission.denied) {
          permission = await Geolocator.requestPermission();
        }
        if (requestPermission && permission == LocationPermission.whileInUse) {
          await _channel.invokeMethod<void>('requestAlwaysAuthorization');
          permission = await Geolocator.checkPermission();
        }
        if (permission != LocationPermission.always) {
          await _stop();
          _report(
            'Mở Cài đặt → Remote CLI → Vị trí → Luôn luôn để giữ kết nối khi khoá máy.',
          );
          return;
        }
        if (_location == null && !_disposed) {
          _location =
              Geolocator.getPositionStream(
                locationSettings: AppleSettings(
                  accuracy: LocationAccuracy.reduced,
                  distanceFilter: 1000,
                  pauseLocationUpdatesAutomatically: false,
                  allowBackgroundLocationUpdates: true,
                  showBackgroundLocationIndicator: true,
                  activityType: ActivityType.other,
                ),
              ).listen(
                (_) {}, // Intentionally discard every location: never store/send/show it.
                onError: (Object _) {
                  unawaited(_location?.cancel());
                  _location = null;
                  _report(
                    'Không giữ được kết nối nền. Kiểm tra quyền Vị trí trong Cài đặt.',
                  );
                },
              );
        }
      } else if (Platform.isAndroid) {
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

  Future<void> openSettings() => Geolocator.openAppSettings();

  Future<void> _stop() async {
    final subscription = _location;
    _location = null;
    await subscription?.cancel();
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
