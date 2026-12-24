import Flutter
import UIKit
import UserNotifications
import flutter_local_notifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var apnsChannel: FlutterMethodChannel?
  private var apnsDeviceToken: String?
  private var pendingTapPayload: [String: String]?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    FlutterLocalNotificationsPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    if let remote = launchOptions?[.remoteNotification] as? [AnyHashable: Any],
      let payload = Self.extractPushTarget(from: remote) {
      pendingTapPayload = payload
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    apnsDeviceToken = token
    DispatchQueue.main.async { [weak self] in
      self?.apnsChannel?.invokeMethod("onToken", arguments: token)
    }
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if response.notification.request.trigger is UNPushNotificationTrigger,
      let payload = Self.extractPushTarget(from: response.notification.request.content.userInfo) {
      if let channel = apnsChannel {
        DispatchQueue.main.async {
          channel.invokeMethod("onTap", arguments: payload)
        }
      } else {
        pendingTapPayload = payload
      }
      completionHandler()
      return
    }
    super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
  }

  private static func extractPushTarget(from userInfo: [AnyHashable: Any]) -> [String: String]? {
    guard let serverId = userInfo["serverId"] as? String, !serverId.isEmpty,
      let sessionId = userInfo["sessionId"] as? String, !sessionId.isEmpty else {
      return nil
    }
    return ["serverId": serverId, "sessionId": sessionId]
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RemoteCliBackground")!
    FlutterMethodChannel(name: "rc.background", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { call, result in
        guard call.method == "openAppSettings",
          let url = URL(string: UIApplication.openSettingsURLString) else {
          result(FlutterMethodNotImplemented)
          return
        }
        DispatchQueue.main.async {
          UIApplication.shared.open(url, options: [:]) { opened in
            result(opened)
          }
        }
      }
    let apns = FlutterMethodChannel(name: "rc.apns", binaryMessenger: registrar.messenger())
    apnsChannel = apns
    apns.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "register":
        DispatchQueue.main.async {
          UIApplication.shared.registerForRemoteNotifications()
          result(self?.apnsDeviceToken)
        }
      case "getToken":
        result(self?.apnsDeviceToken)
      case "getInitialTap":
        let payload = self?.pendingTapPayload
        self?.pendingTapPayload = nil
        result(payload)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    FlutterMethodChannel(name: "rc.notifications", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { call, result in
        if call.method == "getCategories" {
          let center = UNUserNotificationCenter.current()
          center.getNotificationCategories { categories in
            center.getDeliveredNotifications { delivered in
              let inUse = Set(delivered.map { $0.request.content.categoryIdentifier })
              let saved = categories.filter { inUse.contains($0.identifier) }.map { category in
                ["id": category.identifier, "actions": category.actions.map { action in
                  ["id": action.identifier, "title": action.title, "destructive": action.options.contains(.destructive)]
                }] as [String: Any]
              }
              DispatchQueue.main.async { result(saved) }
            }
          }
          return
        }
        guard call.method == "registerCategory",
          let args = call.arguments as? [String: Any],
          let identifier = args["id"] as? String,
          let definitions = args["actions"] as? [[String: Any]] else {
          result(FlutterMethodNotImplemented)
          return
        }
        let actions = definitions.compactMap { definition -> UNNotificationAction? in
          guard let id = definition["id"] as? String,
            let title = definition["title"] as? String else { return nil }
          // Deliberately omit .foreground so a tap does not open the app.
          let options: UNNotificationActionOptions = definition["destructive"] as? Bool == true ? [.destructive] : []
          return UNNotificationAction(identifier: id, title: title, options: options)
        }
        let category = UNNotificationCategory(identifier: identifier, actions: actions, intentIdentifiers: [], options: [])
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { categories in
          var merged = Set(categories.filter { $0.identifier != identifier })
          merged.insert(category)
          center.setNotificationCategories(merged)
          DispatchQueue.main.async { result(nil) }
        }
      }
  }
}
