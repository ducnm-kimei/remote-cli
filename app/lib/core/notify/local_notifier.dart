import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';

import '../storage/secure_store.dart';
import '../agents/agent_backend_id.dart';
import '../opencode/models.dart';
import 'notification_intent.dart';
import 'pending_action_queue.dart';

const notificationActionPortName = 'rc.notification.actions';
final _backgroundQueue = PendingActionQueue(const FlutterSecureStore());

@pragma('vm:entry-point')
void notificationBackgroundResponse(NotificationResponse response) async {
  WidgetsFlutterBinding.ensureInitialized();
  final action = PendingNotificationAction.decode(response.actionId);
  if (action == null) return;
  final port = IsolateNameServer.lookupPortByName(notificationActionPortName);
  if (port != null) {
    port.send(action.encode());
    return;
  }
  try {
    await _backgroundQueue.enqueue(action);
    // Cover startup racing with a headless callback that found no main port.
    final startedPort = IsolateNameServer.lookupPortByName(
      notificationActionPortName,
    );
    if (startedPort != null) {
      startedPort.send('drain');
    } else {
      await showActionFailure(FlutterLocalNotificationsPlugin(), action);
    }
  } catch (_) {
    await showActionFailure(FlutterLocalNotificationsPlugin(), action);
  }
}

int actionFailureId(PendingNotificationAction action) =>
    notificationId('${action.requestKey}:failure');

Future<void> showActionFailure(
  FlutterLocalNotificationsPlugin plugin,
  PendingNotificationAction action,
) => plugin.show(
  id: actionFailureId(action),
  title: 'Không gửi được — mở app để trả lời',
  body: 'Kết nối lại server để gửi hành động đang chờ.',
  payload: action.target.encode(),
  notificationDetails: NotificationDetails(
    iOS: DarwinNotificationDetails(
      threadIdentifier: action.target.threadIdentifier,
    ),
    android: AndroidNotificationDetails(
      'rc.events.v1',
      'Thông báo lane',
      icon: 'ic_notification',
      importance: Importance.high,
      priority: Priority.high,
      groupKey: action.target.threadIdentifier,
    ),
  ),
);

enum NotificationPermissionState { unknown, granted, denied, unsupported }

abstract interface class NotificationGateway {
  bool get supported;
  Future<NotificationPayload?> initialize({
    required void Function(NotificationPayload) onOpen,
    required void Function(PendingNotificationAction) onAction,
  });
  Future<NotificationPermissionState> checkPermissionState();
  Future<bool> requestPermission();
  Future<void> openNotificationSettings();
  Future<void> show(NotificationIntent intent);
  Future<void> cancelAction(PendingNotificationAction action);
  Future<void> actionFailed(PendingNotificationAction action);
}

abstract interface class ProgressNotificationGateway {
  Future<void> cancelProgress(NotificationPayload target);
}

final notificationGatewayProvider = Provider<NotificationGateway>(
  (ref) => LocalNotifier(),
);

class LocalNotifier
    implements NotificationGateway, ProgressNotificationGateway {
  LocalNotifier({FlutterLocalNotificationsPlugin? plugin})
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();
  final FlutterLocalNotificationsPlugin _plugin;
  Future<void> _showTail = Future.value();
  static const _categories = MethodChannel('rc.notifications');
  final _logoFiles = <AgentBackendId, File>{};

  @override
  bool get supported => Platform.isIOS || Platform.isAndroid;

  @override
  Future<NotificationPayload?> initialize({
    required void Function(NotificationPayload) onOpen,
    required void Function(PendingNotificationAction) onAction,
  }) async {
    if (!supported) return null;
    final categories = <DarwinNotificationCategory>[
      // A nonempty category list also initializes the plugin's foreground-action
      // registry to [], ensuring headless actions are routed to its background engine.
      const DarwinNotificationCategory('rc.background.v1'),
    ];
    if (Platform.isIOS) {
      final saved =
          await _categories.invokeListMethod<Object?>('getCategories') ?? [];
      for (final value in saved) {
        final category = jsonObject(value);
        final id = jsonString(category['id']);
        if (id == null) continue;
        categories.add(
          DarwinNotificationCategory(
            id,
            actions: [
              for (final value in category['actions'] as List)
                DarwinNotificationAction.plain(
                  jsonObject(value)['id'] as String,
                  jsonObject(value)['title'] as String,
                  options: {
                    if (jsonObject(value)['destructive'] == true)
                      DarwinNotificationActionOption.destructive,
                  },
                ),
            ],
          ),
        );
      }
    }
    void receive(NotificationResponse response) {
      final action = PendingNotificationAction.decode(response.actionId);
      if (action != null) {
        onAction(action);
      } else if (response.notificationResponseType ==
          NotificationResponseType.selectedNotification) {
        final target = NotificationPayload.decode(response.payload);
        if (target != null) onOpen(target);
      }
    }

    await _plugin.initialize(
      settings: InitializationSettings(
        android: const AndroidInitializationSettings('ic_notification'),
        iOS: IOSInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
          defaultPresentAlert: false,
          defaultPresentBanner: false,
          defaultPresentList: false,
          defaultPresentSound: false,
          defaultPresentBadge: false,
          notificationCategories: categories,
        ),
      ),
      onDidReceiveNotificationResponse: receive,
      onDidReceiveBackgroundNotificationResponse:
          notificationBackgroundResponse,
    );
    final launch = await _plugin.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp != true) return null;
    final response = launch?.notificationResponse;
    final action = PendingNotificationAction.decode(response?.actionId);
    if (action != null) {
      onAction(action);
      return null;
    }
    return NotificationPayload.decode(response?.payload);
  }

  @override
  Future<NotificationPermissionState> checkPermissionState() async {
    if (!supported) return NotificationPermissionState.unsupported;
    final value = await _categories.invokeMethod<String>('getPermissionState');
    return switch (value) {
      'unknown' => NotificationPermissionState.unknown,
      'granted' => NotificationPermissionState.granted,
      'denied' => NotificationPermissionState.denied,
      _ => throw StateError('Invalid notification permission state'),
    };
  }

  @override
  Future<void> openNotificationSettings() async {
    if (!supported) return;
    if (!await Geolocator.openAppSettings()) {
      throw StateError('Cannot open app settings');
    }
  }

  @override
  Future<bool> requestPermission() async {
    if (Platform.isIOS) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                IOSFlutterLocalNotificationsPlugin
              >()
              ?.requestPermissions(alert: true, sound: true, badge: true) ??
          false;
    }
    if (Platform.isAndroid) {
      return await _plugin
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.requestNotificationsPermission() ??
          false;
    }
    return false;
  }

  @override
  Future<void> show(NotificationIntent intent) {
    final result = _showTail.then((_) => _show(intent));
    _showTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> _show(NotificationIntent intent) async {
    if (!supported) return;
    final backend = intent.target.backend;
    final asset = backend.asset;
    final logo = asset == null
        ? null
        : (await rootBundle.load(asset)).buffer.asUint8List();
    File? logoFile;
    if (Platform.isIOS && logo != null) {
      logoFile = _logoFiles[backend];
      if (logoFile == null || !await logoFile.exists()) {
        final directory = await Directory.systemTemp.createTemp('rc-cli-logo-');
        logoFile = await File('${directory.path}/${backend.name}.png')
            .writeAsBytes(logo);
        _logoFiles[backend] = logoFile;
      }
    }
    String? categoryId;
    if (Platform.isIOS && intent.actions.isNotEmpty) {
      categoryId = 'rc.actions.${intent.id}';
      // Merge native categories so concurrent requests and delivered notifications
      // retain their exact labels, including after a process restart.
      await _categories.invokeMethod<void>('registerCategory', {
        'id': categoryId,
        'actions': [
          for (final action in intent.actions)
            {
              'id': action.response.encode(),
              'title': action.title,
              'destructive':
                  action.response.value == 'reject' &&
                  action.response.kind == NotificationKind.permission,
            },
        ],
      });
    }
    await _plugin.show(
      id: intent.id,
      title: '${backend.label} · ${intent.title}',
      body: intent.body,
      payload: intent.target.encode(),
      notificationDetails: NotificationDetails(
        iOS: DarwinNotificationDetails(
          threadIdentifier: intent.target.threadIdentifier,
          categoryIdentifier: categoryId,
          presentAlert: false,
          presentBanner: false,
          presentList: false,
          presentSound: !intent.silent,
          presentBadge: false,
          sound: intent.silent ? null : 'default',
          attachments: logoFile == null
              ? null
              : [DarwinNotificationAttachment(logoFile.path)],
        ),
        android: AndroidNotificationDetails(
          intent.silent ? 'rc.progress.v1' : 'rc.events.v1',
          intent.silent ? 'Tiến độ từng bước' : 'Thông báo lane',
          channelDescription:
              'Lane mới, agent hoàn tất, quyền, câu hỏi và lỗi.',
          importance: intent.silent ? Importance.low : Importance.high,
          priority: intent.silent ? Priority.low : Priority.high,
          playSound: !intent.silent,
          enableVibration: !intent.silent,
          onlyAlertOnce: intent.silent,
          groupKey: intent.target.threadIdentifier,
          largeIcon: logo == null ? null : ByteArrayAndroidBitmap(logo),
          styleInformation: BigTextStyleInformation(intent.body),
          actions: [
            for (final action in intent.actions)
              AndroidNotificationAction(
                action.response.encode(),
                action.title,
                showsUserInterface: false,
                cancelNotification: false,
              ),
          ],
        ),
      ),
    );
  }

  @override
  Future<void> cancelAction(PendingNotificationAction action) async {
    if (!supported) return;
    await _plugin.cancel(id: action.id);
    await _plugin.cancel(id: actionFailureId(action));
  }

  @override
  Future<void> cancelProgress(NotificationPayload target) {
    // Serialize removal after any queued update, so a late show cannot revive it.
    final result = _showTail.then((_) async {
      if (supported) await _plugin.cancel(id: progressNotificationId(target));
    });
    _showTail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  @override
  Future<void> actionFailed(PendingNotificationAction action) async {
    if (supported) await showActionFailure(_plugin, action);
  }
}
