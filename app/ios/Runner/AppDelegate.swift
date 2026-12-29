import Flutter
import UIKit
import UserNotifications
import flutter_local_notifications
#if canImport(ActivityKit)
import ActivityKit
#endif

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
        if call.method == "getPermissionState" {
          UNUserNotificationCenter.current().getNotificationSettings { settings in
            let state: String
            switch settings.authorizationStatus {
            case .notDetermined: state = "unknown"
            case .denied: state = "denied"
            case .authorized, .provisional, .ephemeral: state = "granted"
            @unknown default:
              DispatchQueue.main.async {
                result(FlutterError(code: "unknown_permission", message: "Unknown notification authorization status", details: nil))
              }
              return
            }
            DispatchQueue.main.async { result(state) }
          }
          return
        }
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
    FlutterMethodChannel(name: "rc.clipboard", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { call, result in
        switch call.method {
        case "hasImage":
          result(UIPasteboard.general.hasImages)
        case "readImage":
          guard let image = UIPasteboard.general.image else {
            result(nil)
            return
          }
          let maxDim: CGFloat = 2048
          let pixelWidth = image.size.width * image.scale
          let pixelHeight = image.size.height * image.scale
          let largest = max(pixelWidth, pixelHeight)
          let targetImage: UIImage
          if largest > maxDim, largest > 0 {
            let scale = maxDim / largest
            let newSize = CGSize(
              width: max(1, floor(pixelWidth * scale)),
              height: max(1, floor(pixelHeight * scale))
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
            targetImage = renderer.image { _ in
              image.draw(in: CGRect(origin: .zero, size: newSize))
            }
          } else {
            targetImage = image
          }
          if let jpg = targetImage.jpegData(compressionQuality: 0.85) {
            result(["bytes": FlutterStandardTypedData(bytes: jpg), "filename": "clipboard.jpg", "mimeType": "image/jpeg"])
          } else if let png = targetImage.pngData() {
            result(["bytes": FlutterStandardTypedData(bytes: png), "filename": "clipboard.png", "mimeType": "image/png"])
          } else {
            result(nil)
          }
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    FlutterMethodChannel(name: "rc.liveactivity", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { call, result in
        #if canImport(ActivityKit)
        if #available(iOS 16.2, *) {
          let authInfo = ActivityAuthorizationInfo()
          switch call.method {
          case "current":
            let active = Activity<RemoteCliActivityAttributes>.activities.first
            result(active?.id)
          case "start":
            guard authInfo.areActivitiesEnabled,
              let args = call.arguments as? [String: Any],
              let state = Self.parseLiveStatusState(args) else {
              result(nil)
              return
            }
            let staleDate = Self.parseStaleDate(args)
            let content = ActivityContent(state: state, staleDate: staleDate)
            do {
              let activity = try Activity<RemoteCliActivityAttributes>.request(
                attributes: RemoteCliActivityAttributes(),
                content: content,
                pushType: nil
              )
              result(activity.id)
            } catch {
              result(nil)
            }
          case "update":
            guard let args = call.arguments as? [String: Any],
              let id = args["id"] as? String,
              let state = Self.parseLiveStatusState(args),
              let activity = Activity<RemoteCliActivityAttributes>.activities.first(where: { $0.id == id }) else {
              result(false)
              return
            }
            let staleDate = Self.parseStaleDate(args)
            let alert = args["alert"] as? Bool == true
            let content = ActivityContent(state: state, staleDate: staleDate)
            let alertConfig: AlertConfiguration? = alert
              ? AlertConfiguration(
                  title: LocalizedStringResource(stringLiteral: state.headline),
                  body: LocalizedStringResource(stringLiteral: state.lanes.first?.title ?? "Agent cần bạn chú ý"),
                  sound: .default
                )
              : nil
            Task {
              await activity.update(content, alertConfiguration: alertConfig)
              DispatchQueue.main.async { result(true) }
            }
          case "end":
            guard let args = call.arguments as? [String: Any],
              let id = args["id"] as? String,
              let activity = Activity<RemoteCliActivityAttributes>.activities.first(where: { $0.id == id }) else {
              result(nil)
              return
            }
            let state = Self.parseLiveStatusState(args) ?? activity.content.state
            let dismissAfter = (args["dismissAfterSeconds"] as? Double) ?? 900.0
            let content = ActivityContent(state: state, staleDate: nil)
            let policy: ActivityUIDismissalPolicy = dismissAfter > 0
              ? .after(Date().addingTimeInterval(dismissAfter))
              : .immediate
            Task {
              await activity.end(content, dismissalPolicy: policy)
              DispatchQueue.main.async { result(nil) }
            }
          default:
            result(FlutterMethodNotImplemented)
          }
          return
        }
        #endif
        switch call.method {
        case "current", "start", "end":
          result(nil)
        case "update":
          result(false)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  #if canImport(ActivityKit)
  @available(iOS 16.2, *)
  private static func parseStaleDate(_ args: [String: Any]) -> Date? {
    if let epoch = args["staleDateEpochSeconds"] as? Double {
      return Date(timeIntervalSince1970: epoch)
    }
    return Date().addingTimeInterval(120)
  }

  @available(iOS 16.2, *)
  private static func parseLiveStatusState(_ args: [String: Any]) -> RemoteCliActivityAttributes.ContentState? {
    let running = (args["running"] as? Int) ?? 0
    let waiting = (args["waiting"] as? Int) ?? 0
    let errored = (args["errored"] as? Int) ?? 0
    let doneRecently = (args["doneRecently"] as? Int) ?? 0
    let connectionState = (args["connectionState"] as? String) ?? "ok"
    let headline = (args["headline"] as? String) ?? "Remote CLI"
    let primaryDeepLink = (args["primaryDeepLink"] as? String) ?? "remotecli://"
    let rawLanes = (args["lanes"] as? [[String: Any]]) ?? []
    let lanes: [RemoteCliActivityAttributes.LaneSnapshot] = rawLanes.prefix(3).compactMap { row in
      guard let serverId = row["serverId"] as? String,
        let sessionId = row["sessionId"] as? String,
        let title = row["title"] as? String else { return nil }
      return RemoteCliActivityAttributes.LaneSnapshot(
        serverId: serverId,
        sessionId: sessionId,
        title: title,
        project: (row["project"] as? String) ?? "",
        cli: (row["cli"] as? String) ?? "",
        phase: (row["phase"] as? String) ?? "running",
        deepLink: (row["deepLink"] as? String) ?? primaryDeepLink,
        startedAtEpochSeconds: row["startedAtEpochSeconds"] as? Double,
        detail: row["detail"] as? String
      )
    }
    return RemoteCliActivityAttributes.ContentState(
      running: running,
      waiting: waiting,
      errored: errored,
      doneRecently: doneRecently,
      connectionState: connectionState,
      headline: headline,
      primaryDeepLink: primaryDeepLink,
      lanes: lanes
    )
  }
  #endif
}
