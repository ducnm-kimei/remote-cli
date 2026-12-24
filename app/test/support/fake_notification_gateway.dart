import 'package:remote_cli/core/notify/local_notifier.dart';
import 'package:remote_cli/core/notify/notification_intent.dart';

class FakeNotificationGateway implements NotificationGateway {
  @override
  bool get supported => true;

  NotificationPermissionState permissionState =
      NotificationPermissionState.unknown;
  int permissionChecks = 0;
  int permissionRequests = 0;
  int settingsOpened = 0;
  Future<NotificationPermissionState> Function()? onCheck;
  Future<bool> Function()? onRequest;

  @override
  Future<NotificationPermissionState> checkPermissionState() async {
    permissionChecks++;
    return onCheck == null ? permissionState : await onCheck!();
  }

  @override
  Future<bool> requestPermission() async {
    permissionRequests++;
    if (onRequest case final request?) return request();
    permissionState = NotificationPermissionState.granted;
    return true;
  }

  @override
  Future<void> openNotificationSettings() async => settingsOpened++;

  @override
  Future<NotificationPayload?> initialize({
    required void Function(NotificationPayload) onOpen,
    required void Function(PendingNotificationAction) onAction,
  }) async => null;

  @override
  Future<void> show(NotificationIntent intent) async {}

  @override
  Future<void> cancelAction(PendingNotificationAction action) async {}

  @override
  Future<void> actionFailed(PendingNotificationAction action) async {}
}
