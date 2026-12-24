import Foundation

#if canImport(StoreKit)
import StoreKit
#endif

/// Conversion values for Apple's aggregated ad postbacks. Use `GrowthAnalytics.skan`.
///
/// Only SKAdNetwork is called. The system mirrors each update into AdAttributionKit, so a second
/// call there would be redundant:
/// https://developer.apple.com/documentation/adattributionkit/adattributionkit-skadnetwork-interoperability
///
/// State is persisted, so a relaunch never resets a value:
/// - the first value is set once, on the first launch;
/// - inside one conversion window a value never goes down;
/// - each later window (days 3 to 7 and 8 to 35) starts with its own coarse value, which Apple
///   needs before it sends a postback for that window;
/// - a rejected update is tried again on the next call.
///
/// Fine value: revenue bucket (3 bits), funnel stage (2 bits), engagement (1 bit). The coarse
/// value comes from the revenue bucket. When `GrowthAnalytics.isSuppressed`, nothing is called or
/// stored.
public actor GrowthSKAN {
  /// Has no configuration, so it cannot know about `disabled` or `suppressTestBuilds`.
  @available(*, deprecated, message: "Use analytics.skan, which respects disabled and suppressTestBuilds")
  public static let shared = GrowthSKAN(defaults: .standard, isSuppressed: false, earlierFirstOpenAt: nil)

  static let stateKey = "gtm_easy_growth_skan_state"

  private let defaults: UserDefaults
  private let isSuppressed: Bool
  /// First open recorded in an *earlier* launch. Then this is not the first launch, even when no
  /// SKAN state exists yet (SDK versions before 0.12.0 kept none).
  private let earlierFirstOpenAt: Date?
  private let poster: GrowthSKANPoster?
  private let now: @Sendable () -> Date
  /// Last queued operation. Each one reads, posts and stores before the next one starts.
  private var tail: Task<Void, Never>?

  init(
    defaults: UserDefaults,
    isSuppressed: Bool,
    earlierFirstOpenAt: Date?,
    poster: GrowthSKANPoster? = .live,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.defaults = defaults
    self.isSuppressed = isSuppressed
    self.earlierFirstOpenAt = earlierFirstOpenAt
    self.poster = poster
    self.now = now
  }

  /// Register the install and open the current conversion window. Safe on every launch and
  /// foreground: it calls Apple only when this window has no value yet.
  public func registerForAttribution() async {
    enqueue(nil)
    await flush()
  }

  /// Raise the conversion value. A lower value than the current one is merged, not applied.
  ///
  /// `revenue` counts only when `currency` is USD, because the buckets are USD amounts.
  /// `lockWindow` ends the current window early (iOS 16.1+); later updates in it are ignored.
  public func updateConversion(
    funnel: GrowthSKANFunnelStage,
    revenue: Double = 0,
    engagementBit: Bool = false,
    lockWindow: Bool = false,
    currency: String? = "USD"
  ) async {
    enqueue(GrowthSKANUpdate(
      funnel: funnel, revenue: revenue, currency: currency, engagementBit: engagementBit, lockWindow: lockWindow
    ))
    await flush()
  }

  /// Queue an update without waiting for Apple's answer. `nil` only opens the current window.
  func enqueue(_ update: GrowthSKANUpdate?) {
    guard !isSuppressed, let poster else { return }
    let previous = tail
    tail = Task {
      await previous?.value
      await self.perform(update, poster: poster)
    }
  }

  func flush() async { await tail?.value }

  private func perform(_ update: GrowthSKANUpdate?, poster: GrowthSKANPoster) async {
    let date = now()
    let stored = defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(GrowthSKANState.self, from: $0) }
    var state = stored ?? GrowthSKANState(firstLaunchAt: earlierFirstOpenAt ?? date, isFirstLaunch: earlierFirstOpenAt == nil)

    let isOpen = state.advance(to: date, hasWindows: poster.hasWindows)
    if isOpen, let update { state.apply(update, canLock: poster.hasWindows) }
    guard isOpen, !state.isPosted else {
      if state != stored { await store(state) }
      return
    }
    // Stored before the call: the first launch time must survive a kill or a failure.
    await store(state)
    guard await post(state, poster: poster) else { return }
    state.isPosted = true
    await store(state)
  }

  private func post(_ state: GrowthSKANState, poster: GrowthSKANPoster) async -> Bool {
    let (fine, coarse, lock) = (state.fineValue, state.coarseValue, state.isLocked)
    // Bounded, so a call that never answers cannot block every later update.
    let accepted = await withTimeoutOrNil(seconds: 10) { () -> Bool? in
      do {
        try await poster.post(fine, coarse, lock)
        return true
      } catch {
        #if DEBUG
        print("[GrowthSKAN] update failed: \(error)")
        #endif
        return false
      }
    } ?? false
    await GrowthDebugSink.shared.record(.init(
      kind: .attribution,
      label: "skan.conversion",
      properties: [
        "fine": .number(Double(fine)),
        "coarse": .string(coarse.rawValue),
        "window": .number(Double(state.window)),
        "lock": .bool(lock),
        "accepted": .bool(accepted),
      ]
    ))
    return accepted
  }

  private func store(_ state: GrowthSKANState) async {
    guard let data = try? JSONEncoder().encode(state) else { return }
    await growthPersistOnMainAndWait { [defaults] in defaults.set(data, forKey: Self.stateKey) }
  }
}

/// The system call, injectable for tests. `nil` on platforms without SKAdNetwork.
struct GrowthSKANPoster: Sendable {
  /// False before iOS 16.1: one conversion period, no coarse value and no lock.
  let hasWindows: Bool
  let post: @Sendable (_ fine: Int, _ coarse: GrowthSKANCoarseValue, _ lock: Bool) async throws -> Void

  static var live: GrowthSKANPoster? {
    #if canImport(StoreKit) && os(iOS)
    if #available(iOS 16.1, *) {
      return GrowthSKANPoster(hasWindows: true) { fine, coarse, lock in
        try await SKAdNetwork.updatePostbackConversionValue(fine, coarseValue: coarse.skanValue, lockWindow: lock)
      }
    }
    if #available(iOS 15.4, *) {
      return GrowthSKANPoster(hasWindows: false) { fine, _, _ in
        try await SKAdNetwork.updatePostbackConversionValue(fine)
      }
    }
    return GrowthSKANPoster(hasWindows: false) { fine, _, _ in SKAdNetwork.updateConversionValue(fine) }
    #else
    return nil
    #endif
  }
}

/// One requested change.
struct GrowthSKANUpdate: Equatable, Sendable {
  var funnel: GrowthSKANFunnelStage
  var revenue: Double = 0
  var currency: String?
  var engagementBit = false
  var lockWindow = false
  /// The transaction id differs from the original one: a renewal, or the first payment after a trial.
  var isFollowUpTransaction = false

  var revenueUSD: Double { currency?.uppercased() == "USD" ? revenue : 0 }

  /// What an analytics event means for the conversion value. `nil`: nothing to report.
  static func from(
    event: String,
    properties: [String: GrowthJSONValue],
    metricValue: Double?,
    metricLabel: String?
  ) -> GrowthSKANUpdate? {
    func string(_ key: String) -> String? {
      if case .string(let value)? = properties[key] { return value }
      return nil
    }
    func number(_ key: String) -> Double? {
      if case .number(let value)? = properties[key] { return value }
      return nil
    }
    guard string("store_environment") ?? "production" == "production", properties["family_shared"] != .bool(true) else { return nil }

    switch event {
    case "trial.started":
      return GrowthSKANUpdate(funnel: .trial)
    case "purchase.completed":
      let price = metricValue ?? number("price")
      // StoreKit reports a free trial as a transaction with price 0.
      guard let price, price > 0 else {
        let isIntroductory = string("offer_type") == "introductory"
        if price == nil, !isIntroductory { return GrowthSKANUpdate(funnel: .purchase) }
        return isIntroductory ? GrowthSKANUpdate(funnel: .trial) : nil
      }
      let transaction = string("transaction_id"), original = string("original_transaction_id")
      return GrowthSKANUpdate(
        funnel: .purchase,
        revenue: price,
        currency: metricLabel ?? string("currency"),
        isFollowUpTransaction: transaction != nil && original != nil && transaction != original
      )
    default:
      return nil
    }
  }
}

/// Persisted conversion state. Pure, so every rule is testable without StoreKit.
struct GrowthSKANState: Codable, Equatable {
  let firstLaunchAt: Date
  /// 0, 1 or 2.
  private(set) var window = 0
  /// Highest value so far. Kept across windows: SKAdNetwork 4 ignores it after the first one, and
  /// an ad signed with version 3 still reads it.
  private(set) var fineValue = 0
  private(set) var coarseValue = GrowthSKANCoarseValue.low
  private(set) var isLocked = false
  /// False while Apple has not accepted the current values.
  var isPosted: Bool

  init(firstLaunchAt: Date, isFirstLaunch: Bool) {
    self.firstLaunchAt = firstLaunchAt
    // After an upgrade from an SDK without state, the value already at Apple is unknown: do not
    // reset it to 0.
    self.isPosted = !isFirstLaunch
  }

  /// Apple: the windows end 2, 7 and 35 days after the first launch. `nil` after the last one.
  static func window(at date: Date, firstLaunchAt: Date) -> Int? {
    let days = date.timeIntervalSince(firstLaunchAt) / 86_400
    if days < 2 { return 0 }
    if days < 7 { return 1 }
    return days < 35 ? 2 : nil
  }

  /// Move to the window for `date`. Returns false when no update can count any more.
  mutating func advance(to date: Date, hasWindows: Bool) -> Bool {
    guard let current = Self.window(at: date, firstLaunchAt: firstLaunchAt) else { return false }
    // `>`: a clock set back must not reopen an earlier window.
    if hasWindows, current > window {
      window = current
      coarseValue = .low
      isLocked = false
      isPosted = false
    }
    return true
  }

  mutating func apply(_ update: GrowthSKANUpdate, canLock: Bool) {
    guard !isLocked else { return }
    let old = GrowthSKANConversionValue.decode(fine: fineValue)
    // A renewal is not a new conversion. The first payment after a trial is.
    if update.isFollowUpTransaction, old.funnel == .purchase { return }

    let bucket = GrowthSKANConversionValue.revenueBucket(update.revenueUSD)
    let fine = GrowthSKANConversionValue.fine(
      bucket: max(old.revenueBucket, bucket),
      funnel: old.funnel.rawValue >= update.funnel.rawValue ? old.funnel : update.funnel,
      engagementBit: old.engagementBit || update.engagementBit
    )
    let coarse = max(coarseValue, GrowthSKANConversionValue.coarse(bucket))
    let lock = canLock && update.lockWindow
    guard fine != fineValue || coarse != coarseValue || lock else { return }
    fineValue = fine
    coarseValue = coarse
    isLocked = lock
    isPosted = false
  }
}

public enum GrowthSKANFunnelStage: Int, Sendable {
  case install = 0
  case onboarded = 1
  case trial = 2
  case purchase = 3
}

public enum GrowthSKANCoarseValue: String, Sendable, Codable, Comparable {
  case low
  case medium
  case high

  public static func < (lhs: GrowthSKANCoarseValue, rhs: GrowthSKANCoarseValue) -> Bool {
    lhs.rank < rhs.rank
  }

  private var rank: Int {
    switch self {
    case .low: return 0
    case .medium: return 1
    case .high: return 2
    }
  }

  #if canImport(StoreKit) && os(iOS)
  @available(iOS 16.1, *)
  var skanValue: SKAdNetwork.CoarseConversionValue {
    switch self {
    case .low: return .low
    case .medium: return .medium
    case .high: return .high
    }
  }
  #endif
}

public struct GrowthSKANConversionValue: Sendable {
  public let fineValue: Int
  public let coarseValue: GrowthSKANCoarseValue

  /// 6-bit fine value: `(revenueBucket << 3) | (funnelStage << 1) | engagementBit`.
  ///
  /// Revenue buckets (USD):
  /// 0=$0, 1=$0–1, 2=$1–5, 3=$5–10, 4=$10–25, 5=$25–50, 6=$50–100, 7=$100+
  public static func encode(funnel: GrowthSKANFunnelStage, revenue: Double, engagementBit: Bool) -> GrowthSKANConversionValue {
    let bucket = revenueBucket(revenue)
    return GrowthSKANConversionValue(
      fineValue: fine(bucket: bucket, funnel: funnel, engagementBit: engagementBit),
      coarseValue: coarse(bucket)
    )
  }

  static func fine(bucket: Int, funnel: GrowthSKANFunnelStage, engagementBit: Bool) -> Int {
    (bucket << 3) | (funnel.rawValue << 1) | (engagementBit ? 1 : 0)
  }

  /// Decode a fine value back to its components — useful for server-side
  /// postback interpretation + unit tests.
  public static func decode(fine: Int) -> (funnel: GrowthSKANFunnelStage, revenueBucket: Int, engagementBit: Bool) {
    let f = fine & 0b111111
    let bucket = (f >> 3) & 0b111
    let funnelRaw = (f >> 1) & 0b11
    let engagement = (f & 0b1) == 1
    return (GrowthSKANFunnelStage(rawValue: funnelRaw) ?? .install, bucket, engagement)
  }

  static func revenueBucket(_ revenue: Double) -> Int {
    if revenue <= 0 { return 0 }
    if revenue <= 1 { return 1 }
    if revenue <= 5 { return 2 }
    if revenue <= 10 { return 3 }
    if revenue <= 25 { return 4 }
    if revenue <= 50 { return 5 }
    if revenue <= 100 { return 6 }
    return 7
  }

  static func coarse(_ bucket: Int) -> GrowthSKANCoarseValue {
    switch bucket {
    case 0...2: return .low
    case 3...5: return .medium
    default: return .high
    }
  }
}
