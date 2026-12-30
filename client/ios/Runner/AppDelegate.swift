import CryptoKit
import Flutter
import Photos
import Security
import UIKit
import UserNotifications

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let endpoint = URL(string: "https://chat.gravitas.cool/api/notifications/ios")!
  private let defaults = UserDefaults.standard
  private lazy var service: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
  }()
  private var push: FlutterMethodChannel?
  private var credential: String?
  private var apnsToken: String?
  private var inFlight: String?
  private var pendingOpen: [AnyHashable: Any]?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    NotificationSession.installCallbacks()
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      let photos = FlutterMethodChannel(
        name: "cool.gravitas.river/photo-library", binaryMessenger: controller.binaryMessenger
      )
      photos.setMethodCallHandler { call, result in
        switch call.method {
        case "authorize":
          PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async { result(status == .authorized) }
          }
        case "save":
          guard PHPhotoLibrary.authorizationStatus(for: .addOnly) == .authorized,
                let args = call.arguments as? [String: Any],
                let bytes = args["bytes"] as? FlutterStandardTypedData,
                !bytes.data.isEmpty, bytes.data.count <= 32 * 1024 * 1024,
                let video = args["video"] as? Bool else {
            result(FlutterError(code: "photos", message: "Photo library unavailable.", details: nil))
            return
          }
          PHPhotoLibrary.shared().performChanges({
            PHAssetCreationRequest.forAsset().addResource(
              with: video ? .video : .photo, data: bytes.data, options: nil
            )
          }) { saved, _ in
            DispatchQueue.main.async {
              if saved { result(nil) }
              else { result(FlutterError(code: "photos", message: "Could not save this attachment.", details: nil)) }
            }
          }
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      let sharedFiles = FlutterMethodChannel(
        name: "cool.gravitas.river/shared-files", binaryMessenger: controller.binaryMessenger
      )
      sharedFiles.setMethodCallHandler { call, result in
        guard call.method == "paste" else { result(FlutterMethodNotImplemented); return }
        Self.pasteFiles(result)
      }
      let channel = FlutterMethodChannel(name: "cool.gravitas/apns", binaryMessenger: controller.binaryMessenger)
      push = channel
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self else { result(nil); return }
        switch call.method {
        case "clearMatrix":
          NotificationSession.clear()
          result(nil)
        case "prepareMatrix":
          guard let config = call.arguments as? [String: Any] else {
            result(FlutterError(code: "notification_session", message: "Invalid Matrix device", details: nil)); return
          }
          let preparation = NotificationSession.preparationToken()
          DispatchQueue.global(qos: .userInitiated).async {
            do {
              let prepared = try NotificationSession.prepare(config, token: preparation)
              DispatchQueue.main.async { result(prepared) }
            } catch {
              DispatchQueue.main.async { result(FlutterError(code: "notification_session", message: "Unable to prepare notification previews", details: nil)) }
            }
          }
        case "bind":
          let next = call.arguments as? String
          if self.credential != next || self.apnsToken == nil {
            self.credential = next
            self.registerForPush()
          } else {
            self.sendRegistration()
          }
          result(nil)
        case "unbind":
          self.unbind(result)
        case "takeOpen":
          result(self.pendingOpen)
          self.pendingOpen = nil
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private static func pasteFiles(_ result: @escaping FlutterResult) {
    let urls = (UIPasteboard.general.urls ?? []).filter(\.isFileURL)
    guard !urls.isEmpty else { result([]); return }
    DispatchQueue.global(qos: .userInitiated).async {
      var files: [[String: Any]] = []
      var remaining = 32 * 1024 * 1024
      do {
        guard urls.count <= 8 else { throw CocoaError(.fileReadTooLarge) }
        for url in urls {
          let scoped = url.startAccessingSecurityScopedResource()
          defer { if scoped { url.stopAccessingSecurityScopedResource() } }
          let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
          guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CocoaError(.fileReadUnsupportedScheme)
          }
          let handle = try FileHandle(forReadingFrom: url)
          defer { try? handle.close() }
          guard let bytes = try handle.read(upToCount: remaining + 1),
                !bytes.isEmpty, bytes.count <= remaining else {
            throw CocoaError(.fileReadTooLarge)
          }
          remaining -= bytes.count
          files.append(["name": url.lastPathComponent, "bytes": FlutterStandardTypedData(bytes: bytes)])
        }
        let pasted = files
        DispatchQueue.main.async { result(pasted) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "clipboard",
            message: "River could not open the clipboard files. Choose readable files totaling up to 32 MiB.",
            details: nil
          ))
        }
      }
    }
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    super.applicationDidBecomeActive(application)
    registerForPush()
  }

  private func registerForPush() {
    guard credential != nil else { return }
    UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
      DispatchQueue.main.async {
        guard let self, self.credential != nil else { return }
        switch settings.authorizationStatus {
        case .notDetermined:
          UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            DispatchQueue.main.async {
              if granted && self.credential != nil { UIApplication.shared.registerForRemoteNotifications() }
            }
          }
        case .authorized, .provisional, .ephemeral:
          UIApplication.shared.registerForRemoteNotifications()
          self.sendRegistration()
        default:
          if self.defaults.string(forKey: "apns.binding") != nil {
            self.removeBinding(self.credential) { _ in }
          }
        }
      }
    }
  }

  override func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    apnsToken = deviceToken.map { String(format: "%02x", $0) }.joined()
    sendRegistration()
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  private func sendRegistration() {
    guard let credential, let token = apnsToken,
          let environment = Bundle.main.object(forInfoDictionaryKey: "APNSEnvironment") as? String else { return }
    let bytes = Data((credential + "\u{0}" + token + "\u{0}" + environment).utf8)
    let fingerprint = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    guard fingerprint != inFlight, fingerprint != defaults.string(forKey: "apns.binding") else { return }
    inFlight = fingerprint
    send("PUT", credential: credential, data: ["token": token, "environment": environment]) { [weak self] status in
      guard let self, self.inFlight == fingerprint else { return }
      self.inFlight = nil
      if status == 204 { self.defaults.set(fingerprint, forKey: "apns.binding") }
    }
  }

  private func unbind(_ result: @escaping FlutterResult) {
    let previous = credential
    NotificationSession.deactivate()
    credential = nil
    removeBinding(previous, result)
  }

  private func removeBinding(_ previous: String?, _ result: @escaping FlutterResult) {
    apnsToken = nil
    inFlight = nil
    pendingOpen = nil
    defaults.removeObject(forKey: "apns.binding")
    UIApplication.shared.unregisterForRemoteNotifications()
    UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    guard let previous else { result(nil); return }
    send("DELETE", credential: previous, data: [:]) { _ in result(nil) }
  }

  private func send(_ method: String, credential: String, data: [String: Any], completion: @escaping (Int?) -> Void) {
    var installation = defaults.string(forKey: "apns.installation")
    if installation == nil {
      var bytes = [UInt8](repeating: 0, count: 32)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        completion(nil)
        return
      }
      installation = bytes.map { String(format: "%02x", $0) }.joined()
      defaults.set(installation, forKey: "apns.installation")
    }
    let generation = defaults.integer(forKey: "apns.generation") + 1
    defaults.set(generation, forKey: "apns.generation")
    var body = data
    body["installation"] = installation
    body["generation"] = generation
    var request = URLRequest(url: endpoint)
    if method == "DELETE" { request.timeoutInterval = 4 }
    request.httpMethod = method
    request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("1", forHTTPHeaderField: "X-Gravitas-CSRF")
    request.httpBody = try? JSONSerialization.data(withJSONObject: body)
    service.dataTask(with: request) { _, response, _ in
      let status = (response as? HTTPURLResponse)?.statusCode
      DispatchQueue.main.async { completion(status) }
    }.resume()
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let data = response.notification.request.content.userInfo
    if let subject = data["subject"] as? String,
       let payload = data["payload"] as? [AnyHashable: Any], payload["subject"] as? String == subject {
      pendingOpen = payload
      push?.invokeMethod("opened", arguments: nil)
    }
    completionHandler()
  }
}
