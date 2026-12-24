import Foundation
import XCTest
@testable import GTMEasyGrowth

final class GrowthSKANTests: XCTestCase {
  private struct Call: Equatable { let fine: Int; let coarse: GrowthSKANCoarseValue; let lock: Bool }

  private actor Recorder {
    private(set) var calls: [Call] = []
    var failing = false
    func setFailing(_ value: Bool) { failing = value }
    func add(_ call: Call) throws {
      calls.append(call)
      if failing { throw URLError(.unknown) }
    }
  }

  private let day: TimeInterval = 86_400
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "GrowthSKANTests-\(UUID().uuidString)")!
  }

  private func poster(_ recorder: Recorder, hasWindows: Bool = true) -> GrowthSKANPoster {
    GrowthSKANPoster(hasWindows: hasWindows) { try await recorder.add(Call(fine: $0, coarse: $1, lock: $2)) }
  }

  /// A fresh instance per call stands for a relaunch at `days` after the first launch.
  private func launch(
    _ defaults: UserDefaults, _ recorder: Recorder, days: Double = 0,
    hasWindows: Bool = true, earlierFirstOpenAt: Date? = nil, suppressed: Bool = false
  ) -> GrowthSKAN {
    let date = start.addingTimeInterval(days * day)
    return GrowthSKAN(
      defaults: defaults, isSuppressed: suppressed, earlierFirstOpenAt: earlierFirstOpenAt,
      poster: poster(recorder, hasWindows: hasWindows), now: { date }
    )
  }

  func testFirstValueIsSetOnceAndNeverResetOnRelaunch() async {
    let defaults = freshDefaults(), recorder = Recorder()
    let first = launch(defaults, recorder)
    await first.registerForAttribution()
    await first.registerForAttribution()
    await first.updateConversion(funnel: .purchase, revenue: 9.99)
    let relaunch = launch(defaults, recorder, days: 1)
    await relaunch.registerForAttribution()
    await relaunch.updateConversion(funnel: .onboarded)
    let calls = await recorder.calls
    XCTAssertEqual(calls, [Call(fine: 0, coarse: .low, lock: false), Call(fine: 30, coarse: .medium, lock: false)])
  }

  func testLowerUpdateOnlyAddsWhatIsNew() async {
    let defaults = freshDefaults(), recorder = Recorder()
    let skan = launch(defaults, recorder)
    await skan.updateConversion(funnel: .purchase, revenue: 60)
    await skan.updateConversion(funnel: .onboarded, engagementBit: true)
    let calls = await recorder.calls
    XCTAssertEqual(calls.map(\.fine), [54, 55])
    XCTAssertEqual(calls.map(\.coarse), [.high, .high])
  }

  func testLaterWindowsStartTheirOwnCoarseValueAndKeepTheFineValue() async {
    let defaults = freshDefaults(), recorder = Recorder()
    await launch(defaults, recorder).updateConversion(funnel: .purchase, revenue: 60)
    for days in [3.0, 4, 8, 34, 36] { await launch(defaults, recorder, days: days).registerForAttribution() }
    let calls = await recorder.calls
    XCTAssertEqual(calls, [
      Call(fine: 54, coarse: .high, lock: false),
      Call(fine: 54, coarse: .low, lock: false),  // day 3
      Call(fine: 54, coarse: .low, lock: false),  // day 8
    ])
  }

  func testWindowBoundariesMatchApple() {
    let cases: [(Double, Int?)] = [(-1, 0), (0, 0), (1.99, 0), (2, 1), (6.99, 1), (7, 2), (34.99, 2), (35, nil)]
    for (days, expected) in cases {
      XCTAssertEqual(GrowthSKANState.window(at: start.addingTimeInterval(days * day), firstLaunchAt: start), expected, "\(days)")
    }
  }

  func testLockEndsOnlyTheCurrentWindow() async {
    let defaults = freshDefaults(), recorder = Recorder()
    let skan = launch(defaults, recorder)
    await skan.updateConversion(funnel: .trial, lockWindow: true)
    await skan.updateConversion(funnel: .purchase, revenue: 60)
    await launch(defaults, recorder, days: 3).updateConversion(funnel: .purchase, revenue: 60)
    let calls = await recorder.calls
    XCTAssertEqual(calls, [Call(fine: 4, coarse: .low, lock: true), Call(fine: 54, coarse: .high, lock: false)])
  }

  func testOldSystemsHaveOnePeriodAndNoLock() async {
    let defaults = freshDefaults(), recorder = Recorder()
    let skan = launch(defaults, recorder, hasWindows: false)
    await skan.updateConversion(funnel: .trial, lockWindow: true)
    await launch(defaults, recorder, days: 3, hasWindows: false).registerForAttribution()
    await launch(defaults, recorder, days: 3, hasWindows: false).updateConversion(funnel: .purchase)
    let calls = await recorder.calls
    XCTAssertEqual(calls.map(\.fine), [4, 6])
    XCTAssertEqual(calls.map(\.lock), [false, false])
  }

  func testFailedUpdateIsRetriedOnNextLaunchWithTheSameWindowStart() async {
    let defaults = freshDefaults(), recorder = Recorder()
    await recorder.setFailing(true)
    await launch(defaults, recorder).updateConversion(funnel: .trial)
    await recorder.setFailing(false)
    await launch(defaults, recorder, days: 1).registerForAttribution()
    await launch(defaults, recorder, days: 1).registerForAttribution()
    await launch(defaults, recorder, days: 2.5).registerForAttribution()
    let calls = await recorder.calls
    XCTAssertEqual(calls.map(\.fine), [4, 4, 4])  // failed, retried, then window 2
  }

  func testUpgradeFromAnSDKWithoutStateDoesNotResetTheValue() async {
    let defaults = freshDefaults(), recorder = Recorder()
    await launch(defaults, recorder, days: 1, earlierFirstOpenAt: start).registerForAttribution()
    let before = await recorder.calls
    XCTAssertEqual(before, [])
    await launch(defaults, recorder, days: 3, earlierFirstOpenAt: start).registerForAttribution()
    let after = await recorder.calls
    XCTAssertEqual(after.count, 1)
  }

  func testSuppressedDoesNothing() async {
    let defaults = freshDefaults(), recorder = Recorder()
    let skan = launch(defaults, recorder, suppressed: true)
    await skan.registerForAttribution()
    await skan.updateConversion(funnel: .purchase, revenue: 60)
    let calls = await recorder.calls
    XCTAssertEqual(calls, [])
    XCTAssertNil(defaults.data(forKey: GrowthSKAN.stateKey))
  }

  func testRevenueCountsOnlyInUSD() async {
    for (currency, fine) in [("USD", 54), ("usd", 54), ("JPY", 6), (nil, 6)] as [(String?, Int)] {
      let recorder = Recorder()
      await launch(freshDefaults(), recorder).updateConversion(funnel: .purchase, revenue: 60, currency: currency)
      let calls = await recorder.calls
      XCTAssertEqual(calls.map(\.fine), [fine], currency ?? "nil")
    }
  }

  // MARK: - Automatic updates

  private func update(
    price: Decimal?, currency: String? = "USD", id: String = "1", original: String = "1",
    environment: String? = "production", familyShared: Bool = false, offerType: String? = nil
  ) -> GrowthSKANUpdate? {
    let record = GrowthPurchaseRecord(
      transactionId: id, originalTransactionId: original, productId: "p", productType: "auto_renewable",
      environment: environment, price: price, currency: currency, purchaseDate: start,
      isFamilyShared: familyShared, offerType: offerType
    )
    return .from(
      event: "purchase.completed", properties: record.completedProperties(),
      metricValue: price.map { NSDecimalNumber(decimal: $0).doubleValue }, metricLabel: currency
    )
  }

  func testEventMapping() {
    XCTAssertEqual(update(price: 5)?.funnel, .purchase)
    XCTAssertEqual(update(price: 5)?.revenueUSD, 5)
    XCTAssertEqual(update(price: 5, currency: "EUR")?.revenueUSD, 0)
    XCTAssertEqual(update(price: 0, offerType: "introductory")?.funnel, .trial)
    XCTAssertEqual(update(price: nil, offerType: "introductory")?.funnel, .trial)
    XCTAssertEqual(update(price: nil)?.funnel, .purchase)
    XCTAssertNil(update(price: 0))
    XCTAssertNil(update(price: 5, environment: "sandbox"))
    XCTAssertNil(update(price: 5, familyShared: true))
    XCTAssertEqual(update(price: 5, id: "2")?.isFollowUpTransaction, true)
    XCTAssertEqual(GrowthSKANUpdate.from(event: "trial.started", properties: [:], metricValue: nil, metricLabel: nil)?.funnel, .trial)
    XCTAssertNil(GrowthSKANUpdate.from(event: "purchase.refunded", properties: [:], metricValue: -5, metricLabel: "USD"))
  }

  func testFirstPaymentAfterTrialCountsAndRenewalDoesNot() {
    var state = GrowthSKANState(firstLaunchAt: start, isFirstLaunch: true)
    state.apply(GrowthSKANUpdate(funnel: .trial), canLock: true)
    state.apply(update(price: 7, id: "2")!, canLock: true)
    let converted = state
    XCTAssertEqual(converted.fineValue, 30)
    state.apply(update(price: 200, id: "3")!, canLock: true)
    XCTAssertEqual(state, converted)
  }

  func testAutomaticUpdatesAreOptInAndWorkWhenTheNetworkFails() async throws {
    for enabled in [false, true] {
      let recorder = Recorder()
      let analytics = GrowthAnalytics(
        configuration: GrowthAnalyticsConfiguration(
          app: "milelog", writeKey: "k", endpoint: URL(string: "https://gtmeasy.test")!,
          userDefaults: freshDefaults(), automaticSKANUpdates: enabled
        ),
        session: MockSession(statusCode: 500, response: "{}"),
        buildChannelProbes: nil, skanPoster: poster(recorder)
      )
      _ = try? await analytics.trackAppOpen()
      _ = try? await analytics.track("feature.used")
      _ = try? await analytics.trackPurchaseCompleted(amount: 9.99, currency: "USD")
      await analytics.skan.flush()
      let calls = await recorder.calls
      XCTAssertEqual(calls.map(\.fine), enabled ? [0, 30] : [])
    }
  }
}
