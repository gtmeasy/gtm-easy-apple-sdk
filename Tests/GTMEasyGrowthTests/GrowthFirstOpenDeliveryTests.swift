import Foundation
import XCTest
@testable import GTMEasyGrowth

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Session whose answer can change: a status code, or `nil` for "offline".
actor SwitchableSession: GrowthHTTPSession {
  private(set) var bodies: [[String: Any]] = []
  private var status: Int?
  private var response = #"{"event":{"id":"e","eventName":"x"},"warnings":[]}"#
  init(status: Int?) { self.status = status }
  func set(status: Int?) { self.status = status }
  func set(response: String) { self.response = response }
  func data(for request: URLRequest) async throws -> (Data, URLResponse) {
    bodies.append(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any] ?? [:])
    guard let status else { throw URLError(.notConnectedToInternet) }
    return (Data(response.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
  }
  func strings(_ key: String, event: String) -> [String?] {
    bodies.filter { $0["eventName"] as? String == event }.map { $0[key] as? String }
  }
  var names: [String] { bodies.compactMap { $0["eventName"] as? String } }
}

final class GrowthFirstOpenDeliveryTests: XCTestCase {
  private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "GrowthFirstOpenDeliveryTests-\(UUID().uuidString)")!
  }

  private func instrument(
    _ defaults: UserDefaults, _ session: SwitchableSession, at time: TimeInterval = 1_700_000_000, version: String = "1"
  ) -> GrowthAutoInstrument {
    GrowthAutoInstrument(
      analytics: GrowthAnalytics(
        configuration: GrowthAnalyticsConfiguration(
          app: "milelog", writeKey: "k", endpoint: URL(string: "https://gtmeasy.test")!, userDefaults: defaults
        ),
        session: session, buildChannelProbes: nil
      ),
      defaults: defaults, now: { Date(timeIntervalSince1970: time) }, appVersion: { version }, buildNumber: { version }
    )
  }

  func testFailedFirstOpenIsSentAgainOnTheNextLaunchUntilAccepted() async throws {
    let defaults = freshDefaults()
    let session = SwitchableSession(status: nil)
    for (status, time, version) in [(nil, 0, "1"), (503, 100, "1"), (201, 200, "2"), (201, 300, "2")] as [(Int?, Double, String)] {
      await session.set(status: status)
      let app = instrument(defaults, session, at: 1_700_000_000 + time, version: version)
      await app.start()
      await app.stop()
    }
    let ids = await session.strings("eventId", event: "app.first_open")
    let times = await session.strings("occurredAt", event: "app.first_open")
    let versions = await session.strings("appVersion", event: "app.first_open")
    XCTAssertEqual(ids.count, 3)
    XCTAssertEqual(Set(ids).count, 1)
    XCTAssertNotNil(UUID(uuidString: (ids.first ?? nil) ?? ""))
    XCTAssertEqual(Set(times), ["2023-11-14T22:13:20.000Z"])
    XCTAssertEqual(Set(versions), ["1"])  // the version that was installed, not the current one
  }

  func testFailedFirstOpenIsSentAgainOnForeground() async throws {
    let session = SwitchableSession(status: nil)
    let app = instrument(freshDefaults(), session)
    await app.start()
    await session.set(status: 201)
    await foreground()
    await waitForEvents(session, "app.opened", count: 2)
    await foreground()
    await waitForEvents(session, "app.opened", count: 3)
    await app.stop()
    let names = await session.names
    XCTAssertEqual(names.filter { $0 == "app.first_open" }.count, 2)
  }

  func testAcceptedFirstOpenWithUnreadableAnswerIsNotSentAgain() async throws {
    let defaults = freshDefaults()
    let session = SwitchableSession(status: 201)
    await session.set(response: "not json")
    for _ in 0..<2 {
      let app = instrument(defaults, session)
      await app.start()
      await app.stop()
    }
    let names = await session.names
    XCTAssertEqual(names.filter { $0 == "app.first_open" }.count, 1)
  }

  func testInstallCountedByAnOlderSDKSendsNoFirstOpen() async throws {
    let defaults = freshDefaults()
    defaults.set(true, forKey: "gtm_easy_growth_first_open_fired")
    defaults.set(1_600_000_000.0, forKey: "gtm_easy_growth_install_at")
    let session = SwitchableSession(status: 201)
    let app = instrument(defaults, session)
    await app.start()
    await app.stop()
    let names = await session.names
    XCTAssertFalse(names.contains("app.first_open"))
  }

  func testOverlappingStartsOpenOnceAndObserveOnce() async throws {
    let single = instrument(freshDefaults(), SwitchableSession(status: 201))
    await single.start()
    let expected = await single.observers.count
    await single.stop()

    let session = SwitchableSession(status: 201)
    let app = instrument(freshDefaults(), session)
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<5 { group.addTask { await app.start() } }
    }
    let observers = await app.observers.count
    await app.stop()
    let names = await session.names
    XCTAssertEqual(names, ["app.first_open", "app.opened"])
    XCTAssertEqual(observers, expected)
  }

  @MainActor private func foreground() async {
    #if canImport(UIKit)
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #elseif canImport(AppKit)
    NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: nil)
    try? await Task.sleep(nanoseconds: 100_000_000)  // the observer's hop to the actor
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    #endif
  }

  private func waitForEvents(_ session: SwitchableSession, _ name: String, count: Int) async {
    for _ in 0..<300 {
      if await session.names.filter({ $0 == name }).count >= count { return }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("\(name) did not reach \(count)")
  }
}
