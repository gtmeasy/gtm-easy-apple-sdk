import Foundation
import XCTest
@testable import GTMEasyGrowth

/// SKAdNetwork rules seen through `GrowthAnalytics`, the way an app uses them.
final class GrowthSKANAnalyticsTests: XCTestCase {
  private actor Recorder {
    private(set) var fine: [Int] = []
    private(set) var coarse: [GrowthSKANCoarseValue] = []
    private(set) var locks: [Bool] = []
    private var failing = false
    func setFailing(_ value: Bool) { failing = value }
    func add(_ f: Int, _ c: GrowthSKANCoarseValue, _ l: Bool) throws {
      fine.append(f); coarse.append(c); locks.append(l)
      if failing { throw URLError(.unknown) }
    }
  }

  private let start = Date(timeIntervalSince1970: 1_700_000_000)
  private let okResponse = #"{"event":{"id":"e","eventName":"x"},"warnings":[]}"#

  private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "GrowthSKANAnalyticsTests-\(UUID().uuidString)")!
  }

  /// A new instance on the same defaults is a relaunch.
  private func launch(
    _ defaults: UserDefaults, _ recorder: Recorder, days: Double = 0,
    environment: GrowthAnalyticsConfiguration.Environment = .production, disabled: Bool = false
  ) -> GrowthAnalytics {
    let date = start.addingTimeInterval(days * 86_400)
    return GrowthAnalytics(
      configuration: GrowthAnalyticsConfiguration(
        app: "milelog", writeKey: "k", endpoint: URL(string: "https://gtmeasy.test")!,
        environment: environment, userDefaults: defaults, disabled: disabled, automaticSKANUpdates: true
      ),
      session: MockSession(response: okResponse),
      buildChannelProbes: nil,
      skanPoster: GrowthSKANPoster(hasWindows: true) { try await recorder.add($0, $1, $2) },
      now: { date }
    )
  }

  private func buy(
    _ analytics: GrowthAnalytics, _ id: String, original: String? = nil, price: Decimal,
    offerType: String? = nil, revoked: Bool = false
  ) async throws {
    _ = try await analytics.trackPurchaseCompleted(GrowthPurchaseRecord(
      transactionId: id, originalTransactionId: original ?? id, productId: "p", productType: "auto_renewable",
      environment: "production", price: price, currency: "USD", purchaseDate: start,
      revocationDate: revoked ? start : nil, offerType: offerType
    ))
    await analytics.skan.flush()
  }

  // MARK: - Shared

  func testSharedForwardsToTheConfiguredInstance() async {
    let recorder = Recorder()
    let analytics = launch(freshDefaults(), recorder)
    await sharedUpdate()
    await analytics.skan.flush()
    let fine = await recorder.fine
    XCTAssertEqual(fine, [30])
  }

  func testSharedRespectsSuppressionAndDoesNothingWithoutAnInstance() async {
    let recorder = Recorder()
    let before = UserDefaults.standard.data(forKey: GrowthSKAN.stateKey)
    var analytics: GrowthAnalytics? = launch(freshDefaults(), recorder, disabled: true)
    await sharedUpdate()
    XCTAssertEqual(analytics?.isSuppressed, true)
    analytics = nil
    await sharedUpdate()
    let fine = await recorder.fine
    XCTAssertEqual(fine, [])
    XCTAssertEqual(UserDefaults.standard.data(forKey: GrowthSKAN.stateKey), before)
  }

  @available(*, deprecated)
  private func deprecatedSharedUpdate() async {
    await GrowthSKAN.shared.updateConversion(funnel: .purchase, revenue: 9.99)
  }

  private func sharedUpdate() async { await (self as SharedCaller).callShared() }

  // MARK: - Environment

  func testAutomaticUpdatesRunOnlyInProduction() async throws {
    for environment in [GrowthAnalyticsConfiguration.Environment.staging, .development] {
      let recorder = Recorder()
      let analytics = launch(freshDefaults(), recorder, environment: environment)
      _ = try await analytics.trackAppOpen()
      try await buy(analytics, "1", price: 60)
      let fine = await recorder.fine
      XCTAssertEqual(fine, [], environment.rawValue)
    }
  }

  // MARK: - Transactions

  func testOnlyTheFirstPaymentAfterATrialCounts() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    try await buy(launch(defaults, recorder), "1", price: 0, offerType: "introductory")
    try await buy(launch(defaults, recorder, days: 1), "2", original: "1", price: 7)
    try await buy(launch(defaults, recorder, days: 1), "3", original: "1", price: 200)
    try await buy(launch(defaults, recorder, days: 3), "4", original: "1", price: 200)
    let fine = await recorder.fine, coarse = await recorder.coarse
    // The renewal on day 3 only opens window 2, with its lowest coarse value.
    XCTAssertEqual(fine, [4, 30, 30])
    XCTAssertEqual(coarse, [.low, .medium, .low])
  }

  func testRenewalOfAnUnseenSubscriptionNeverCounts() async throws {
    let recorder = Recorder()
    let analytics = launch(freshDefaults(), recorder)
    _ = try await analytics.trackTrialStarted(productId: "p")  // no transaction id: no proof of which one
    try await buy(analytics, "2", original: "1", price: 60)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [4])
  }

  func testRetriedTransactionIsNotAppliedAgainInALaterWindow() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    try await buy(launch(defaults, recorder), "1", price: 60)
    try await buy(launch(defaults, recorder, days: 3), "1", price: 60)
    let coarse = await recorder.coarse
    XCTAssertEqual(coarse.filter { $0 == .high }.count, 1)
  }

  func testSecondProductCounts() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    try await buy(launch(defaults, recorder), "1", price: 7)
    try await buy(launch(defaults, recorder), "9", price: 60)
    try await buy(launch(defaults, recorder, days: 3), "10", price: 60)
    let fine = await recorder.fine, coarse = await recorder.coarse
    XCTAssertEqual(fine, [30, 54, 54])
    XCTAssertEqual(coarse, [.medium, .high, .high])
  }

  func testRevokedPurchaseDoesNotCount() async throws {
    let recorder = Recorder()
    try await buy(launch(freshDefaults(), recorder), "1", price: 60, revoked: true)
    let fine = await recorder.fine
    XCTAssertTrue(fine.allSatisfy { $0 == 0 })  // at most the install itself
  }

  func testRevokedFirstPaymentClosesItsTrial() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    let analytics = launch(defaults, recorder)
    try await buy(analytics, "1", price: 0, offerType: "introductory")
    try await buy(analytics, "2", original: "1", price: 7, revoked: true)
    try await buy(launch(defaults, recorder), "3", original: "1", price: 60)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [4])
  }

  func testRefundEventClosesTheTrialOfAPaymentNeverSeen() async throws {
    let recorder = Recorder()
    let analytics = launch(freshDefaults(), recorder)
    try await buy(analytics, "1", price: 0, offerType: "introductory")
    _ = try await analytics.trackPurchaseRefunded(GrowthPurchaseRecord(
      transactionId: "2", originalTransactionId: "1", productId: "p", price: 7, currency: "USD",
      purchaseDate: start, revocationDate: start
    ))
    try await buy(analytics, "3", original: "1", price: 60)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [4])
  }

  func testRefundedTrialStaysOpenForItsFirstPayment() async throws {
    let recorder = Recorder()
    let analytics = launch(freshDefaults(), recorder)
    try await buy(analytics, "1", price: 0, offerType: "introductory")
    _ = try await analytics.trackPurchaseRefunded(GrowthPurchaseRecord(
      transactionId: "1", originalTransactionId: "1", productId: "p", price: 0, currency: "USD",
      purchaseDate: start, revocationDate: start, offerType: "introductory"
    ))
    try await buy(analytics, "2", original: "1", price: 60)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [4, 54])
  }

  // MARK: - Installs with an unknown earlier value

  func testInstallFromAnOlderSDKGetsNoUpdates() async throws {
    let seeds: [[String: Any]] = [
      ["gtm_easy_growth_anonymous_id": "a"],
      ["gtm_easy_growth_first_open_fired": true],  // existed before tracking: no install time
      ["gtm_easy_growth_first_open_fired": true, "gtm_easy_growth_install_at": start.timeIntervalSince1970],
    ]
    for seed in seeds {
      let defaults = freshDefaults(), recorder = Recorder()
      for (key, value) in seed { defaults.set(value, forKey: key) }
      for days in [1.0, 3, 8] {
        let analytics = launch(defaults, recorder, days: days)
        await analytics.skan.registerForAttribution()
        try await buy(analytics, "\(days)", price: 60)
      }
      let fine = await recorder.fine
      XCTAssertEqual(fine, [], "\(seed.keys)")
    }
  }

  func testInstallStateInOtherDefaultsStopsUpdates() async throws {
    // The app keeps install state apart, and that state says this install is older than the SDK state.
    let analyticsDefaults = freshDefaults(), installDefaults = freshDefaults(), recorder = Recorder()
    installDefaults.set(true, forKey: "gtm_easy_growth_first_open_fired")
    let analytics = launch(analyticsDefaults, recorder)
    let instrument = GrowthAutoInstrument(analytics: analytics, defaults: installDefaults, appVersion: { "1" }, buildNumber: { "1" })
    await instrument.start()
    await instrument.stop()
    try await buy(analytics, "1", price: 60)
    try await buy(launch(analyticsDefaults, recorder, days: 1), "2", price: 60)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [])
  }

  func testMarkedPreExistingInstallGetsNoUpdates() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    let analytics = launch(defaults, recorder)
    let instrument = GrowthAutoInstrument(analytics: analytics, defaults: defaults, appVersion: { "1" }, buildNumber: { "1" })
    await instrument.markInstalledBeforeTracking()
    await instrument.start()
    await instrument.stop()
    try await buy(analytics, "1", price: 60)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [])
  }

  func testNewInstallCanStartUpdatingOnALaterLaunch() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    _ = try await launch(defaults, recorder).track("feature.used")  // SKAN not used on launch one
    await launch(defaults, recorder, days: 1).skan.updateConversion(funnel: .trial)
    let fine = await recorder.fine
    XCTAssertEqual(fine, [4])
  }

  func testWindowsAreCountedFromTheFirstAcceptedUpdate() async throws {
    let defaults = freshDefaults(), recorder = Recorder()
    _ = launch(defaults, recorder)
    await recorder.setFailing(true)
    await launch(defaults, recorder, days: 0.5).skan.registerForAttribution()  // rejected: starts nothing
    await recorder.setFailing(false)
    await launch(defaults, recorder, days: 1).skan.updateConversion(funnel: .purchase, revenue: 60)
    // Day 2.5 after the launch is day 1.5 for Apple: a new coarse value here would lower this window.
    await launch(defaults, recorder, days: 2.5).skan.registerForAttribution()
    let early = await recorder.coarse
    XCTAssertEqual(early, [.low, .high])
    await launch(defaults, recorder, days: 3.1).skan.registerForAttribution()
    await launch(defaults, recorder, days: 7.9).skan.registerForAttribution()
    await launch(defaults, recorder, days: 8.1).skan.registerForAttribution()
    await launch(defaults, recorder, days: 35.9).skan.updateConversion(funnel: .purchase, revenue: 60)
    await launch(defaults, recorder, days: 36.1).skan.updateConversion(funnel: .purchase, revenue: 500)
    let all = await recorder.coarse
    XCTAssertEqual(all, [.low, .high, .low, .low, .high])
  }

  // MARK: - Lock

  func testRejectedLockDoesNotBlockABetterValue() async {
    let recorder = Recorder()
    let skan = launch(freshDefaults(), recorder).skan
    await recorder.setFailing(true)
    await skan.updateConversion(funnel: .trial, lockWindow: true)
    await recorder.setFailing(false)
    await skan.updateConversion(funnel: .purchase, revenue: 60)
    await skan.updateConversion(funnel: .purchase, revenue: 500)  // locked now
    let fine = await recorder.fine, locks = await recorder.locks
    XCTAssertEqual(fine, [4, 54])
    XCTAssertEqual(locks, [true, true])
  }
}

/// Reaches the deprecated entry point without a warning in every test.
private protocol SharedCaller { func callShared() async }
extension GrowthSKANAnalyticsTests: SharedCaller {
  @available(*, deprecated)
  fileprivate func callShared() async { await deprecatedSharedUpdate() }
}
