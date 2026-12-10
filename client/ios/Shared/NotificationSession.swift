import CryptoKit
import Foundation
import Darwin
import Security

/// Only encrypted Matrix databases enter the App Group. The database key and
/// device credentials stay in the shared, device-only Keychain after first unlock.
enum NotificationSession {
  static let group = "group.cool.gravitas.river"
  private static let mutex = NSRecursiveLock()
  private static var revision = UUID().uuidString
  static func preparationToken() -> String {
    mutex.lock(); defer { mutex.unlock() }
    return revision
  }
  private static var query: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "cool.gravitas.river.notifications",
     kSecAttrAccount as String: "matrix",
     kSecAttrAccessGroup as String: Bundle.main.object(forInfoDictionaryKey: "RiverKeychainGroup") as? String ?? ""]
  }
  static func installCallbacks() {
    river_ios_set_callbacks(riverLoadSession, riverSaveSession)
  }
  static func read() -> [String: Any]? {
    mutex.lock(); defer { mutex.unlock() }
    var request = query
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }
  private static func withWriteLock<T>(_ action: () throws -> T) throws -> T {
    guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
      throw failure("Notification storage is unavailable")
    }
    // The app and extension have separate mutexes. Serialize only the Keychain
    // update, so logging out can disable previews during a network request.
    let path = root.appendingPathComponent("notification-session.lock").path
    let descriptor = Darwin.open(path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw failure("Notification storage is unavailable") }
    defer { Darwin.close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw failure("Notification storage is busy") }
    return try action()
  }
  private static func write(_ config: [String: Any], create: Bool = false) throws {
    let data = try JSONSerialization.data(withJSONObject: config)
    let values: [String: Any] = [kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound && create {
      status = SecItemAdd(query.merging(values) { _, next in next } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw failure("Unable to save the notification device") }
  }
  static func deactivate() {
    mutex.lock(); defer { mutex.unlock() }
    revision = UUID().uuidString
    do {
      try withWriteLock {
        guard var config = read() else { return }
        config["enabled"] = false
        config["generation"] = revision
        try write(config)
      }
    } catch { SecItemDelete(query as CFDictionary) }
  }
  static func clear() {
    mutex.lock(); defer { mutex.unlock() }
    revision = UUID().uuidString
    do { _ = try withWriteLock { SecItemDelete(query as CFDictionary) } }
    catch { SecItemDelete(query as CFDictionary) }
  }
  static func prepare(_ incoming: [String: Any], token: String) throws -> [String: Any] {
    if incoming["homeserver"] as? String != "https://gravitas.cool" {
      clear(); return incoming
    }
    guard
          let subject = incoming["subject"] as? String, !subject.isEmpty,
          let source = incoming["store"] as? String,
          let user = incoming["user_id"] as? String,
          let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    else { throw failure("Notification storage is unavailable") }
    let name = SHA256.hash(data: Data((user + "\u{0}" + source.components(separatedBy: "/").last!).utf8))
      .map { String(format: "%02x", $0) }.joined()
    // Keep a stable destination even when Dart already saved the migrated path.
    let directory = source.hasPrefix(root.path + "/") ? URL(fileURLWithPath: source) : root.appendingPathComponent("matrix/" + name)
    let files = FileManager.default
    try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !files.fileExists(atPath: directory.path) {
      if files.fileExists(atPath: source) {
        try files.moveItem(at: URL(fileURLWithPath: source), to: directory)
      } else {
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
      }
    }
    // Apply to migrated files as well as the directory inherited by new SQLite files.
    let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    try files.setAttributes(attributes, ofItemAtPath: directory.path)
    if let children = files.enumerator(at: directory, includingPropertiesForKeys: nil) {
      for case let file as URL in children { try files.setAttributes(attributes, ofItemAtPath: file.path) }
    }
    var excluded = directory
    var values = URLResourceValues(); values.isExcludedFromBackup = true
    try excluded.setResourceValues(values)
    let descriptor = Darwin.open(directory.appendingPathComponent("notification.lock").path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw failure("Notification storage is busy") }
    defer { Darwin.close(descriptor) }
    guard flock(descriptor, LOCK_EX) == 0 else { throw failure("Notification storage is busy") }
    defer { flock(descriptor, LOCK_UN) }
    mutex.lock(); defer { mutex.unlock() }
    guard revision == token else { throw failure("The account changed during notification setup") }
    var config = incoming
    config["store"] = directory.path
    config["enabled"] = true
    return try withWriteLock {
      let previous = read()
      if previous?["store"] as? String == directory.path,
         previous?["subject"] as? String == subject,
         previous?["user_id"] as? String == user {
        // Native storage owns refresh tokens once shared. Dart's older snapshot
        // must never overwrite a token rotated while River was terminated.
        config["session"] = previous?["session"]
        config["generation"] = previous?["generation"]
      } else {
        config["generation"] = UUID().uuidString
      }
      try write(config, create: true)
      return config
    }
  }
  static func save(store: String, session: String) -> Bool {
    mutex.lock(); defer { mutex.unlock() }
    do {
      return try withWriteLock {
        guard var config = read(), config["store"] as? String == store,
              let data = session.data(using: .utf8),
              let credentials = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              credentials["user_id"] as? String == config["user_id"] as? String else { return false }
        if let saved = config["session"] as? String,
           let bytes = saved.data(using: .utf8),
           let previous = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
           previous["device_id"] as? String != credentials["device_id"] as? String { return false }
        config["session"] = session
        try write(config)
        return true
      }
    } catch { return false }
  }
  static func failure(_ message: String) -> NSError {
    NSError(domain: "RiverNotification", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
}

private func riverLoadSession(_ store: UnsafePointer<CChar>?, _ output: UnsafeMutablePointer<UInt8>?, _ capacity: Int) -> Int {
  guard let store else { return -1 }
  guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: NotificationSession.group),
        String(cString: store).hasPrefix(root.path + "/") else { return 0 }
  guard let output, let config = NotificationSession.read(),
        config["store"] as? String == String(cString: store),
        let data = try? JSONSerialization.data(withJSONObject: config), data.count <= capacity else { return -1 }
  data.copyBytes(to: output, count: data.count)
  return data.count
}
private func riverSaveSession(_ store: UnsafePointer<CChar>?, _ session: UnsafePointer<CChar>?) -> Bool {
  guard let store, let session else { return false }
  return NotificationSession.save(store: String(cString: store), session: String(cString: session))
}
