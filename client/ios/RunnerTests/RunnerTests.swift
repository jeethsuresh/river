import Foundation
import UserNotifications
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  private func request(subject: String = "alice", kind: String = "matrix.event") -> UNNotificationRequest {
    let content = UNMutableNotificationContent()
    content.title = "Untrusted title"
    content.body = "Untrusted push text"
    content.userInfo = ["subject": subject, "payload": ["subject": subject,
      "issuer": "https://gravitas.cool", "kind": kind, "room_id": "!room:remote", "event_id": "$event",
      "body": "Untrusted message body"]]
    return UNNotificationRequest(identifier: "message", content: content, trigger: nil)
  }
  private func service() -> NotificationService {
    let service = NotificationService()
    service.readSession = { ["enabled": true, "subject": "alice", "store": "/device/matrix", "generation": "login-1"] }
    return service
  }
  func testLogoutInvalidatesPendingNotificationSetup() {
    let initial = NotificationSession.preparationToken()
    NotificationSession.deactivate()
    XCTAssertNotEqual(NotificationSession.preparationToken(), initial)
    let disabled = NotificationSession.preparationToken()
    NotificationSession.clear()
    XCTAssertNotEqual(NotificationSession.preparationToken(), disabled)
  }
  func testResolvedMessageBodyIsDeliveredBeforeDisplay() {
    for body in ["Hello from an unencrypted chat", "Decrypted locally 🌊🔐"] {
      let service = service()
      service.resolve = { ticket in
        let data = try! JSONSerialization.jsonObject(with: Data(ticket.utf8)) as! [String: String]
        XCTAssertEqual(data["room_id"], "!room:remote")
        XCTAssertEqual(data["event_id"], "$event")
        XCTAssertEqual(data["generation"], "login-1")
        XCTAssertNil(data["body"])
        return ["title": "Friends", "sender": "Bob", "body": body]
      }
      let delivered = expectation(description: "resolved content")
      service.didReceive(request()) { content in
        XCTAssertEqual(content.title, "Friends")
        XCTAssertEqual(content.subtitle, "Bob")
        XCTAssertEqual(content.body, body)
        delivered.fulfill()
      }
      wait(for: [delivered], timeout: 3)
    }
  }
  func testWrongAccountAndNonMessagePayloadNeverResolve() {
    for request in [request(subject: "mallory"), request(kind: "other.event")] {
      let service = service()
      service.resolve = { _ in XCTFail("Must reject before fetching"); return nil }
      let delivered = expectation(description: "generic content")
      service.didReceive(request) { content in
        XCTAssertEqual(content.body, "New message")
        delivered.fulfill()
      }
      wait(for: [delivered], timeout: 1)
    }
  }
  func testUnavailableKeysOrNetworkKeepGenericAlert() {
    let service = service()
    service.resolve = { _ in nil }
    let delivered = expectation(description: "generic content")
    service.didReceive(request()) { content in
      XCTAssertEqual(content.body, "New message")
      XCTAssertEqual(content.title, "River")
      delivered.fulfill()
    }
    wait(for: [delivered], timeout: 3)
  }
  func testLogoutDuringDecryptionDiscardsPreview() {
    let service = service()
    let started = expectation(description: "fetch started")
    let release = DispatchSemaphore(value: 0)
    service.resolve = { _ in started.fulfill(); release.wait(); return ["body": "Private"] }
    let delivered = expectation(description: "generic after logout")
    service.didReceive(request()) { content in
      XCTAssertEqual(content.body, "New message")
      delivered.fulfill()
    }
    wait(for: [started], timeout: 1)
    service.readSession = { nil }
    release.signal()
    wait(for: [delivered], timeout: 3)
  }
  func testDeadlineCompletesOnceAndIgnoresLateDecryption() {
    let service = service()
    let started = expectation(description: "fetch started")
    let release = DispatchSemaphore(value: 0)
    let resolved = expectation(description: "fetch ended")
    service.resolve = { _ in
      started.fulfill(); release.wait(); resolved.fulfill()
      return ["body": "Late private text"]
    }
    let delivered = expectation(description: "deadline fallback")
    delivered.assertForOverFulfill = true
    service.didReceive(request()) { content in
      XCTAssertEqual(content.body, "New message")
      delivered.fulfill()
    }
    wait(for: [started], timeout: 1)
    service.serviceExtensionTimeWillExpire()
    release.signal()
    wait(for: [delivered, resolved], timeout: 3)
    let drained = expectation(description: "completion drained")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { drained.fulfill() }
    wait(for: [drained], timeout: 1)
  }
}
