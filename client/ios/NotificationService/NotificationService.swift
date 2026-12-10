import Foundation
import UserNotifications
#if RIVER_NOTIFICATION_TESTS
@testable import Runner
#endif

final class NotificationService: UNNotificationServiceExtension {
  private var handler: ((UNNotificationContent) -> Void)?
  private var content: UNMutableNotificationContent?
  var readSession: () -> [String: Any]? = NotificationSession.read
  var resolve: (String) -> [String: Any]? = { ticket in
    guard let result = ticket.withCString({ river_ios_notification($0) }) else { return nil }
    defer { river_ios_string_free(result) }
    return (try? JSONSerialization.jsonObject(with: Data(String(cString: result).utf8))) as? [String: Any]
  }

  override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
    if !Thread.isMainThread {
      DispatchQueue.main.async { self.didReceive(request, withContentHandler: contentHandler) }
      return
    }
    handler = contentHandler
    guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
      finish(request.content); return
    }
    self.content = content
    // The APNs server carries identifiers only. Never display message text
    // supplied by a push payload, including one for an unencrypted room.
    content.title = "River"
    content.subtitle = ""
    content.body = "New message"
    let data = content.userInfo
    guard let subject = data["subject"] as? String,
          let payload = data["payload"] as? [String: Any],
          payload["subject"] as? String == subject,
          payload["issuer"] as? String == "https://gravitas.cool",
          payload["kind"] as? String == "matrix.event",
          let room = payload["room_id"] as? String, room.hasPrefix("!"),
          let event = payload["event_id"] as? String, event.hasPrefix("$"),
          let config = readSession(), config["enabled"] as? Bool == true, config["subject"] as? String == subject,
          let store = config["store"] as? String,
          let generation = config["generation"] as? String,
          let bytes = try? JSONSerialization.data(withJSONObject: ["store": store, "subject": subject,
            "generation": generation, "room_id": room, "event_id": event]),
          let ticket = String(data: bytes, encoding: .utf8) else { finish(content); return }
    NotificationSession.installCallbacks()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let preview = self?.resolve(ticket)
      DispatchQueue.main.async {
        guard let self, self.handler != nil else { return }
        if let current = self.readSession(), current["enabled"] as? Bool == true,
           current["generation"] as? String == generation,
           let body = preview?["body"] as? String, !body.isEmpty {
          content.title = preview?["title"] as? String ?? "River"
          content.subtitle = preview?["sender"] as? String ?? ""
          content.body = body
          content.threadIdentifier = room
        }
        self.finish(content)
      }
    }
  }
  override func serviceExtensionTimeWillExpire() {
    if !Thread.isMainThread {
      DispatchQueue.main.async { self.serviceExtensionTimeWillExpire() }
      return
    }
    if let content { finish(content) }
  }
  private func finish(_ value: UNNotificationContent) {
    // Lifecycle callbacks and our completion are serialized on the main queue. The
    // deadline and late network completion must deliver exactly once.
    let callback = handler
    handler = nil
    callback?(value)
  }
}
