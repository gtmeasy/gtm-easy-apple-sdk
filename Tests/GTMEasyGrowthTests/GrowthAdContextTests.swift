import Foundation
import XCTest
@testable import GTMEasyGrowth

/// Mutable ATT status, so a test can withdraw permission between two events.
final class ATTStatusStub: @unchecked Sendable {
  private let lock = NSLock()
  private var value: GrowthATTStatus?
  init(_ value: GrowthATTStatus?) { self.value = value }
  func set(_ new: GrowthATTStatus?) { lock.lock(); value = new; lock.unlock() }
  func get() -> GrowthATTStatus? { lock.lock(); defer { lock.unlock() }; return value }
}

final class GrowthAdContextTests: XCTestCase {
  private let okResponse = #"{"event":{"id":"e","eventName":"x"},"warnings":[]}"#
  private let idfa = UUID(uuidString: "6d92078a-8246-4ba4-ae5b-76104861e7dc")!

  private func freshDefaults() -> UserDefaults {
    UserDefaults(suiteName: "GrowthAdContextTests-\(UUID().uuidString)")!
  }

  private func makeAnalytics(
    _ defaults: UserDefaults,
    session: MockSession,
    att: ATTStatusStub = ATTStatusStub(.authorized),
    disabled: Bool = false,
    debug: Bool = false
  ) -> GrowthAnalytics {
    GrowthAnalytics(
      configuration: GrowthAnalyticsConfiguration(
        app: "milelog", writeKey: "k",
        endpoint: URL(string: "https://gtmeasy.test")!, environment: .production, userDefaults: defaults,
        debug: debug, disabled: disabled
      ),
      session: session,
      buildChannelProbes: nil,
      attStatus: { att.get() }
    )
  }

  private func contexts(_ session: MockSession, container: String = "properties") async throws -> [[String: Any]] {
    try await session.requests.map { request in
      let json = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]
      return try XCTUnwrap((json?[container] as? [String: Any])?["_ctx"] as? [String: Any])
    }
  }

  func testAppThatCallsNothingNewSendsNoAdvertisingValues() async throws {
    let session = MockSession(response: okResponse)
    _ = try await makeAnalytics(freshDefaults(), session: session).track("x")
    let sent = try await contexts(session)
    let ctx = try XCTUnwrap(sent.first)
    for key in ["idfa", "odm_info", "ad_user_data", "ad_personalization", "first_open_at"] {
      XCTAssertNil(ctx[key], key)
    }
    XCTAssertEqual(ctx["att_status"] as? String, "authorized")
    XCTAssertFalse((ctx["os_build"] as? String ?? "").isEmpty)
    XCTAssertEqual(ctx["bundle_id"] as? String, Bundle.main.bundleIdentifier)
    XCTAssertEqual(ctx["build_number"] as? String, Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
  }

  func testIDFAIsUppercaseAndDroppedForGoodWhenPermissionIsWithdrawn() async throws {
    let session = MockSession(response: okResponse)
    let att = ATTStatusStub(.authorized)
    let analytics = makeAnalytics(freshDefaults(), session: session, att: att)
    await analytics.setAdvertisingIdentifier(idfa)
    _ = try await analytics.track("a")
    att.set(.denied)
    _ = try await analytics.track("b")
    att.set(.authorized)
    _ = try await analytics.track("c")

    let sent = try await contexts(session)
    XCTAssertEqual(sent[0]["idfa"] as? String, "6D92078A-8246-4BA4-AE5B-76104861E7DC")
    XCTAssertEqual(sent[1]["att_status"] as? String, "denied")
    XCTAssertNil(sent[1]["idfa"])
    XCTAssertNil(sent[2]["idfa"])  // must be supplied again
  }

  func testIDFAIsIgnoredWithoutPermissionAndWhenAllZero() async throws {
    let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    let cases: [(GrowthATTStatus?, UUID)] = [
      (.denied, idfa), (.restricted, idfa), (.notDetermined, idfa), (nil, idfa), (.authorized, zero),
    ]
    for (status, value) in cases {
      let session = MockSession(response: okResponse)
      let analytics = makeAnalytics(freshDefaults(), session: session, att: ATTStatusStub(status))
      await analytics.setAdvertisingIdentifier(value)
      _ = try await analytics.track("a")
      let sent = try await contexts(session)
      XCTAssertNil(sent[0]["idfa"], String(describing: status))
      XCTAssertEqual(sent[0]["att_status"] as? String, status?.rawValue)
    }
  }

  func testConsentAndODMSurviveRelaunchButIDFADoesNot() async throws {
    let defaults = freshDefaults()
    let first = makeAnalytics(defaults, session: MockSession(response: okResponse))
    await first.setAdvertisingIdentifier(idfa)
    await first.setAdConsent(adUserData: false, adPersonalization: nil)
    await first.setOnDeviceMeasurementInfo("odm")
    XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { "\($0)".uppercased().contains(idfa.uuidString) })

    let session = MockSession(response: okResponse)
    let second = makeAnalytics(defaults, session: session)
    _ = try await second.track("a")
    await second.setAdConsent(adUserData: nil, adPersonalization: nil)
    _ = try await second.track("b")
    let sent = try await contexts(session)
    XCTAssertNil(sent[0]["idfa"])
    XCTAssertEqual(sent[0]["ad_user_data"] as? Bool, false)
    XCTAssertNil(sent[0]["ad_personalization"])  // unknown stays unknown
    XCTAssertEqual(sent[0]["odm_info"] as? String, "odm")
    XCTAssertNil(sent[1]["ad_user_data"])
  }

  func testODMInfoLengthLimitRejectsInsteadOfTruncating() async throws {
    let session = MockSession(response: okResponse)
    let analytics = makeAnalytics(freshDefaults(), session: session)
    let longest = String(repeating: "a", count: 2048)
    await analytics.setOnDeviceMeasurementInfo(longest)
    await analytics.setOnDeviceMeasurementInfo(longest + "a")
    await analytics.setOnDeviceMeasurementInfo("")
    _ = try await analytics.track("a")
    let sent = try await contexts(session)
    XCTAssertEqual(sent[0]["odm_info"] as? String, longest)
  }

  func testIdentifyCarriesAdvertisingValuesAndSurveysDoNot() async throws {
    let analyticsSession = MockSession(response: okResponse)
    let analytics = makeAnalytics(freshDefaults(), session: analyticsSession)
    await analytics.setAdvertisingIdentifier(idfa)
    _ = try await analytics.identify(userId: "u")
    let identify = try await contexts(analyticsSession, container: "traits")
    XCTAssertNotNil(identify[0]["idfa"])

    let surveySession = MockSession(response: #"{"submissionId":"s","accepted":1,"warnings":[]}"#)
    let surveys = makeAnalytics(freshDefaults(), session: surveySession)
    await surveys.setAdvertisingIdentifier(idfa)
    await surveys.setAdConsent(adUserData: true, adPersonalization: true)
    await surveys.setOnDeviceMeasurementInfo("odm")
    _ = try await surveys.submitSurvey(surveyId: "s", responses: [.rating("r", 5)])
    let survey = try await contexts(surveySession)
    for key in ["idfa", "odm_info", "ad_user_data", "ad_personalization"] { XCTAssertNil(survey[0][key], key) }
  }

  func testSuppressedInstancePersistsNothing() async throws {
    let defaults = freshDefaults()
    let analytics = makeAnalytics(defaults, session: MockSession(response: okResponse), disabled: true)
    await analytics.setAdConsent(adUserData: true, adPersonalization: true)
    await analytics.setOnDeviceMeasurementInfo("odm")
    XCTAssertEqual(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("gtm_easy") }, [])
  }

  func testDebugSinkMasksIdentifiers() async throws {
    let analytics = makeAnalytics(freshDefaults(), session: MockSession(response: okResponse), debug: true)
    await analytics.setAdvertisingIdentifier(idfa)
    await analytics.setOnDeviceMeasurementInfo("odm")
    await analytics.setAdConsent(adUserData: true, adPersonalization: false)
    let label = "ad.redaction.\(UUID().uuidString)"
    _ = try await analytics.track(label)
    let recent = await GrowthDebugSink.shared.recent(limit: 200)
    guard case .object(let ctx)? = recent.last(where: { $0.label == label })?.properties["_ctx"] else {
      return XCTFail("no mirrored event")
    }
    XCTAssertEqual(ctx["idfa"], .string("<redacted>"))
    XCTAssertEqual(ctx["odm_info"], .string("<redacted>"))
    XCTAssertEqual(ctx["ad_user_data"], .string("<redacted>"))
    XCTAssertEqual(ctx["ad_personalization"], .string("<redacted>"))
  }

  func testSurveyAlsoDropsTheIDFAWhenPermissionIsWithdrawn() async throws {
    let session = MockSession(response: #"{"submissionId":"s","accepted":1,"warnings":[]}"#)
    let att = ATTStatusStub(.authorized)
    let analytics = makeAnalytics(freshDefaults(), session: session, att: att)
    await analytics.setAdvertisingIdentifier(idfa)
    att.set(.denied)
    _ = try await analytics.submitSurvey(surveyId: "s", responses: [.rating("r", 5)])
    att.set(.authorized)
    let held = await analytics.adContext.idfa
    XCTAssertNil(held)
  }

  func testOverlappingWritesKeepTheNewestValues() async {
    for _ in 0..<200 {
      let defaults = freshDefaults()
      let analytics = makeAnalytics(defaults, session: MockSession(response: okResponse))
      await withTaskGroup(of: Void.self) { group in
        for i in 0..<8 {
          group.addTask { await analytics.setAdConsent(adUserData: i % 2 == 0, adPersonalization: nil) }
          group.addTask { await analytics.setOnDeviceMeasurementInfo("odm-\(i)") }
        }
      }
      let memory = await analytics.adContext
      let stored = GrowthAdContext(defaults: defaults)
      XCTAssertEqual(stored.adUserData, memory.adUserData)
      XCTAssertEqual(stored.odmInfo, memory.odmInfo)
    }
  }

  func testContextBuildNumberFollowsTheOverride() async throws {
    let session = MockSession(response: okResponse)
    _ = try await makeAnalytics(freshDefaults(), session: session).track("a", buildNumberOverride: "777")
    let sent = try await contexts(session)
    XCTAssertEqual(sent[0]["build_number"] as? String, "777")
  }

  func testEventDuringTheODMWaitHasTheFirstOpenTime() async throws {
    let openedAt = Date(timeIntervalSince1970: 1_700_000_000)
    for preExisting in [false, true] {
      let defaults = freshDefaults()
      let session = MockSession(response: okResponse)
      let analytics = makeAnalytics(defaults, session: session)
      let instrument = GrowthAutoInstrument(
        analytics: analytics, defaults: defaults, now: { openedAt }, appVersion: { "1" }, buildNumber: { "1" },
        odmInfoProvider: { _ in _ = try? await analytics.track("during.wait"); return nil }
      )
      if preExisting {
        await instrument.markInstalledBeforeTracking()
        _ = try await analytics.track("before.start")
      }
      await instrument.start()
      await instrument.stop()
      let sent = try await contexts(session)
      XCTAssertEqual(sent[0]["first_open_at"] as? String, preExisting ? nil : "2023-11-14T22:13:20.000Z")
    }
  }

  // MARK: - First open + ODM provider

  private actor ProviderLog {
    private(set) var dates: [Date] = []
    func add(_ date: Date) { dates.append(date) }
  }

  func testFirstOpenWaitsForODMInfoAndCarriesItsTime() async throws {
    let defaults = freshDefaults()
    let session = MockSession(response: okResponse)
    let log = ProviderLog()
    let openedAt = Date(timeIntervalSince1970: 1_700_000_000.25)
    let instrument = GrowthAutoInstrument(
      analytics: makeAnalytics(defaults, session: session), defaults: defaults, now: { openedAt },
      appVersion: { "1" }, buildNumber: { "1" },
      odmInfoProvider: { await log.add($0); return "odm" }
    )
    // Overlapping starts must still count one install.
    async let one: Void = instrument.start()
    async let two: Void = instrument.start()
    _ = await (one, two)
    await instrument.stop()

    let names = try await session.requests.map {
      (try JSONSerialization.jsonObject(with: $0.httpBody!) as? [String: Any])?["eventName"] as? String
    }
    XCTAssertEqual(names.filter { $0 == "app.first_open" }.count, 1)
    let sent = try await contexts(session)
    XCTAssertEqual(names.first, "app.first_open")
    XCTAssertEqual(sent[0]["odm_info"] as? String, "odm")
    XCTAssertEqual(sent[0]["first_open_at"] as? String, "2023-11-14T22:13:20.250Z")
    let dates = await log.dates
    XCTAssertEqual(dates, [openedAt])

    // Relaunch: the provider is not asked again, and the values stay on later events.
    let relaunchSession = MockSession(response: okResponse)
    let relaunch = GrowthAutoInstrument(
      analytics: makeAnalytics(defaults, session: relaunchSession), defaults: defaults,
      appVersion: { "1" }, buildNumber: { "1" },
      odmInfoProvider: { await log.add($0); return "other" }
    )
    await relaunch.start()
    await relaunch.stop()
    let later = try await contexts(relaunchSession)
    XCTAssertEqual(later[0]["odm_info"] as? String, "odm")
    XCTAssertEqual(later[0]["first_open_at"] as? String, "2023-11-14T22:13:20.250Z")
    let asked = await log.dates.count
    XCTAssertEqual(asked, 1)
  }

  func testSlowODMProviderDoesNotBlockFirstOpenAndItsLateAnswerIsKept() async throws {
    let defaults = freshDefaults()
    let session = MockSession(response: okResponse)
    let analytics = makeAnalytics(defaults, session: session)
    let (gate, release) = AsyncStream<Void>.makeStream()
    let instrument = GrowthAutoInstrument(
      analytics: analytics, defaults: defaults, appVersion: { "1" }, buildNumber: { "1" },
      odmInfoTimeout: 0.05,
      odmInfoProvider: { _ in for await _ in gate { break }; return "late" }
    )
    await instrument.start()
    await instrument.stop()
    let sent = try await contexts(session)
    XCTAssertEqual(sent.count, 2)
    XCTAssertNil(sent[0]["odm_info"])

    release.yield()
    for _ in 0..<500 {
      if await analytics.adContext.odmInfo != nil { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    _ = try await analytics.track("purchase.completed")
    let later = try await contexts(session)
    XCTAssertEqual(later.last?["odm_info"] as? String, "late")
  }

  func testPreExistingInstallHasNoFirstOpenTimeAndSkipsTheProvider() async throws {
    let defaults = freshDefaults()
    let session = MockSession(response: okResponse)
    let log = ProviderLog()
    let instrument = GrowthAutoInstrument(
      analytics: makeAnalytics(defaults, session: session), defaults: defaults,
      appVersion: { "2" }, buildNumber: { "2" },
      odmInfoProvider: { await log.add($0); return "odm" }
    )
    await instrument.markInstalledBeforeTracking()
    await instrument.start()
    await instrument.stop()
    let sent = try await contexts(session)
    XCTAssertNil(sent[0]["first_open_at"])
    let asked = await log.dates.count
    XCTAssertEqual(asked, 0)
  }
}
