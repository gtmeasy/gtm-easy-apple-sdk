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
/// The windows are counted from the first update Apple accepts, not from the first launch. Apple:
/// "The conversion window begins when the installed app first updates the conversion value."
/// https://developer.apple.com/documentation/adattributionkit/testing-adattributionkit-with-developer-mode
///
/// Only an install whose first launch had this SDK version (0.12.0 or later) gets updates. Apple
/// has no call to read the current value, and a later call replaces an earlier one, also with a
/// lower value. For any other install the earlier value is unknown, so nothing is sent.
///
/// Fine value: revenue bucket (3 bits), funnel stage (2 bits), engagement (1 bit). The coarse
/// value comes from the revenue bucket. When `GrowthAnalytics.isSuppressed`, nothing is called or
/// stored.
public actor GrowthSKAN {
  /// Forwards to `skan` of the app's `GrowthAnalytics`. Does nothing before one exists.
  @available(*, deprecated, message: "Use analytics.skan")
  public static let shared = GrowthSKAN()

  static let stateKey = "gtm_easy_growth_skan_state"
  private static let configured = WeakSKANReference()

  private let defaults: UserDefaults
  private let isSuppressed: Bool
  private let isForwarder: Bool
  nonisolated let isNewInstall: Bool
  private let poster: GrowthSKANPoster?
  private let now: @Sendable () -> Date
  /// State of an install that has none stored. `nil`: the earlier value at Apple is unknown.
  private let initialState: GrowthSKANState?
  /// Last queued operation. Each one reads, posts and stores before the next one starts.
  private var tail: Task<Void, Never>?

  /// `isNewInstall`: no earlier launch left any SDK state on this device.
  init(
    defaults: UserDefaults,
    isSuppressed: Bool,
    isNewInstall: Bool,
    poster: GrowthSKANPoster? = .live,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.defaults = defaults
    self.isSuppressed = isSuppressed
    self.isForwarder = false
    self.isNewInstall = isNewInstall
    self.poster = poster
    self.now = now
    self.initialState = isNewInstall ? GrowthSKANState() : nil
    // Stored now, not at the first update: a later launch must still see that this install is
    // known from its first launch.
    if !isSuppressed, poster != nil, let initialState, defaults.data(forKey: Self.stateKey) == nil,
       let data = try? JSONEncoder().encode(initialState) {
      growthPersistOnMain { defaults.set(data, forKey: Self.stateKey) }
    }
  }

  /// The forwarder behind `shared`: no storage and no system call of its own.
  private init() {
    defaults = .standard
    isSuppressed = true
    isForwarder = true
    isNewInstall = false
    poster = nil
    now = { Date() }
    initialState = nil
  }

  /// Called once by `GrowthAnalytics`, so `shared` can find its instance.
  nonisolated func becomeShared() { Self.configured.set(self) }

  /// Register the install and open the current conversion window. Safe on every launch and
  /// foreground: it calls Apple only when this window has no value yet.
  public func registerForAttribution() async {
    if isForwarder { await Self.configured.get()?.registerForAttribution(); return }
    enqueue(nil)
    await flush()
  }

  /// Raise the conversion value. A lower value than the current one is merged, not applied.
  ///
  /// `revenue` counts only when `currency` is USD, because the buckets are USD amounts.
  /// `lockWindow` ends the current window early (iOS 16.1+). Once Apple accepts the lock, later
  /// updates in that window are ignored.
  public func updateConversion(
    funnel: GrowthSKANFunnelStage,
    revenue: Double = 0,
    engagementBit: Bool = false,
    lockWindow: Bool = false,
    currency: String? = "USD"
  ) async {
    if isForwarder {
      await Self.configured.get()?.updateConversion(
        funnel: funnel, revenue: revenue, engagementBit: engagementBit, lockWindow: lockWindow, currency: currency
      )
      return
    }
    enqueue(GrowthSKANUpdate(
      funnel: funnel, revenue: revenue, currency: currency, engagementBit: engagementBit, lockWindow: lockWindow
    ))
    await flush()
  }

  /// Queue an update without waiting for Apple's answer. `nil` only opens the current window.
  func enqueue(_ update: GrowthSKANUpdate?) {
    enqueue { await $0.perform(update, poster: $1) }
  }

  /// This install is older than its SKAN state, so an unknown value may exist: stop for good.
  func stopUpdates() async {
    enqueue { skan, _ in
      guard var state = skan.loadState(), !state.isStopped else { return }
      state.isStopped = true
      await skan.store(state)
    }
    await flush()
  }

  func flush() async { await tail?.value }

  private func enqueue(_ operation: @escaping @Sendable (isolated GrowthSKAN, GrowthSKANPoster) async -> Void) {
    guard !isSuppressed, let poster else { return }
    let previous = tail
    tail = Task {
      await previous?.value
      await operation(self, poster)
    }
  }

  private func loadState() -> GrowthSKANState? {
    defaults.data(forKey: Self.stateKey).flatMap { try? JSONDecoder().decode(GrowthSKANState.self, from: $0) } ?? initialState
  }

  private func perform(_ update: GrowthSKANUpdate?, poster: GrowthSKANPoster) async {
    guard let loaded = loadState(), !loaded.isStopped else { return }
    var state = loaded
    guard state.advance(to: now(), hasWindows: poster.hasWindows) else { return }
    if let update { state.apply(update, canLock: poster.hasWindows) }
    // Stored before the call: transactions and values must survive a kill or a failure.
    if state != loaded { await store(state) }
    guard !state.isPosted, await post(state, poster: poster) else { return }
    state.markAccepted(at: now())
    await store(state)
  }

  private func post(_ state: GrowthSKANState, poster: GrowthSKANPoster) async -> Bool {
    let (fine, coarse, lock) = (state.fineValue, state.coarseValue, state.wantsLock)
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

/// The `skan` of the app's `GrowthAnalytics`. Weak, so it lives exactly as long as that instance.
private final class WeakSKANReference: @unchecked Sendable {
  private let lock = NSLock()
  private weak var value: GrowthSKAN?
  func set(_ new: GrowthSKAN) { lock.lock(); value = new; lock.unlock() }
  func get() -> GrowthSKAN? { lock.lock(); defer { lock.unlock() }; return value }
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
  /// StoreKit ids, when the event has them. They decide whether a payment is new or a renewal.
  var transactionId: String?
  var originalTransactionId: String?
  /// The payment was taken back. It never raises the value, but it uses up its trial.
  var isRevoked = false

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
    let transactionId = string("transaction_id")
    let originalId = string("original_transaction_id") ?? transactionId
    func update(_ funnel: GrowthSKANFunnelStage, revenue: Double = 0) -> GrowthSKANUpdate {
      GrowthSKANUpdate(
        funnel: funnel, revenue: revenue, currency: metricLabel ?? string("currency"),
        transactionId: transactionId, originalTransactionId: originalId
      )
    }

    if event == "purchase.refunded" || (event == "purchase.completed" && properties["revocation_date"] != nil) {
      // A trial has no payment to take back: price 0, or no price on an introductory offer.
      if let price = number("price") ?? metricValue { guard price != 0 else { return nil } }
      else if string("offer_type") == "introductory" { return nil }
      var revoked = update(.purchase)
      revoked.isRevoked = true
      return revoked
    }

    switch event {
    case "trial.started":
      return update(.trial)
    case "purchase.completed":
      let price = metricValue ?? number("price")
      if let price, price > 0 { return update(.purchase, revenue: price) }
      // StoreKit reports a free trial as a transaction with price 0.
      if string("offer_type") == "introductory" { return update(.trial) }
      return price == nil ? update(.purchase) : nil
    default:
      return nil
    }
  }
}

/// Persisted conversion state. Pure, so every rule is testable without StoreKit.
struct GrowthSKANState: Codable, Equatable {
  /// When Apple accepted the first update. `nil`: no window is running yet.
  private(set) var windowsStartedAt: Date?
  /// 0, 1 or 2.
  private(set) var window = 0
  /// Highest value so far. Kept across windows: SKAdNetwork 4 ignores it after the first one, and
  /// an ad signed with version 3 still reads it.
  private(set) var fineValue = 0
  private(set) var coarseValue = GrowthSKANCoarseValue.low
  /// Apple accepted a lock for this window.
  private(set) var isLocked = false
  /// A lock was requested. It blocks nothing until Apple accepts it.
  private(set) var wantsLock = false
  /// False while Apple has not accepted the current values.
  private(set) var isPosted = false
  /// See `GrowthSKAN.stopUpdates()`.
  var isStopped = false
  /// Original transaction ids whose trial was seen here and whose first payment was not.
  private(set) var openTrials: [String] = []
  /// Transactions already handled, so a retry cannot count again in a later window.
  private(set) var handledTransactions: [String] = []

  /// Per list. The windows end after 35 days, so an install stays far below it.
  static let maxStoredIds = 200

  mutating func markAccepted(at date: Date) {
    if windowsStartedAt == nil { windowsStartedAt = date }
    isPosted = true
    if wantsLock { isLocked = true }
  }

  /// Apple: the windows end 2, 7 and 35 days after they started. `nil` after the last one.
  static func window(at date: Date, startedAt: Date) -> Int? {
    let days = date.timeIntervalSince(startedAt) / 86_400
    if days < 2 { return 0 }
    if days < 7 { return 1 }
    return days < 35 ? 2 : nil
  }

  /// Move to the window for `date`. Returns false when no update can count any more.
  mutating func advance(to date: Date, hasWindows: Bool) -> Bool {
    guard let windowsStartedAt else { return true }
    guard let current = Self.window(at: date, startedAt: windowsStartedAt) else { return false }
    // `>`: a clock set back must not reopen an earlier window.
    if hasWindows, current > window {
      window = current
      coarseValue = .low
      isLocked = false
      wantsLock = false
      isPosted = false
    }
    return true
  }

  mutating func apply(_ update: GrowthSKANUpdate, canLock: Bool) {
    // First, so a transaction is remembered even when a locked window cannot use it.
    guard isNewConversion(update), !isLocked else { return }
    let old = GrowthSKANConversionValue.decode(fine: fineValue)
    let bucket = GrowthSKANConversionValue.revenueBucket(update.revenueUSD)
    let fine = GrowthSKANConversionValue.fine(
      bucket: max(old.revenueBucket, bucket),
      funnel: old.funnel.rawValue >= update.funnel.rawValue ? old.funnel : update.funnel,
      engagementBit: old.engagementBit || update.engagementBit
    )
    let coarse = max(coarseValue, GrowthSKANConversionValue.coarse(bucket))
    let lock = wantsLock || (canLock && update.lockWindow)
    guard fine != fineValue || coarse != coarseValue || lock != wantsLock else { return }
    fineValue = fine
    coarseValue = coarse
    wantsLock = lock
    isPosted = false
  }

  /// Records the transaction and tells whether it may raise the value. A transaction whose id
  /// differs from its original id is a renewal, unless it is the first payment after a trial that
  /// was seen on this device.
  private mutating func isNewConversion(_ update: GrowthSKANUpdate) -> Bool {
    guard let id = update.transactionId, let original = update.originalTransactionId else { return !update.isRevoked }
    if update.isRevoked {
      if !handledTransactions.contains(id) { Self.remember(id, in: &handledTransactions) }
      if id != original { openTrials.removeAll { $0 == original } }
      return false
    }
    guard !handledTransactions.contains(id) else { return false }
    Self.remember(id, in: &handledTransactions)
    let isFollowUp = id != original
    if update.funnel == .trial {
      if !openTrials.contains(original) { Self.remember(original, in: &openTrials) }
      return !isFollowUp
    }
    guard isFollowUp else { return true }
    guard let trial = openTrials.firstIndex(of: original) else { return false }
    openTrials.remove(at: trial)
    return true
  }

  private static func remember(_ id: String, in list: inout [String]) {
    list.append(id)
    if list.count > maxStoredIds { list.removeFirst(list.count - maxStoredIds) }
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
