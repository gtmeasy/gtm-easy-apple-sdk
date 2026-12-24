import Foundation
import XCTest
@testable import GTMEasyGrowth

#if canImport(StoreKit)
/// The server treats a payment whose trial it has not seen as a renewal, so one subscription's
/// transactions must arrive in the order they happened.
@available(iOS 15.0, macOS 12.0, *)
final class GrowthPurchaseOrderTests: XCTestCase {
  /// Accepts everything except the listed transactions, and records what it accepted.
  private actor Server: GrowthHTTPSession {
    private(set) var accepted: [String] = []
    private var rejected: Set<String> = []
    private var delayed: Set<String> = []
    func reject(_ ids: Set<String>) { rejected = ids }
    func delay(_ ids: Set<String>) { delayed = ids }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
      let json = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
      let id = (json?["properties"] as? [String: Any])?["transaction_id"] as? String ?? "?"
      if delayed.contains(id) { try await Task.sleep(nanoseconds: 100_000_000) }
      let ok = !rejected.contains(id)
      if ok { accepted.append((json?["eventName"] as? String == "purchase.refunded" ? "refund-" : "") + id) }
      return (Data(#"{"event":null,"warnings":[]}"#.utf8),
              HTTPURLResponse(url: request.url!, statusCode: ok ? 201 : 503, httpVersion: nil, headerFields: nil)!)
    }
  }

  private actor Store {
    private(set) var records: [GrowthPurchaseRecord] = []
    func set(_ new: [GrowthPurchaseRecord]) { records = new }
  }

  private func record(_ id: String, original: String? = nil, at seconds: TimeInterval, revoked: Bool = false) -> GrowthPurchaseRecord {
    let date = Date().addingTimeInterval(3600 + seconds)
    return GrowthPurchaseRecord(
      transactionId: id, originalTransactionId: original ?? id, productId: "p", price: 5, currency: "USD",
      purchaseDate: date, revocationDate: revoked ? date.addingTimeInterval(1) : nil
    )
  }

  /// Already baselined on an empty history.
  private func tracker(_ server: Server, _ store: Store) async -> GrowthPurchaseTracker {
    let defaults = UserDefaults(suiteName: "GrowthPurchaseOrderTests-\(UUID().uuidString)")!
    let tracker = GrowthPurchaseTracker(
      analytics: GrowthAnalytics(
        configuration: GrowthAnalyticsConfiguration(
          app: "milelog", writeKey: "k", endpoint: URL(string: "https://gtmeasy.test")!, userDefaults: defaults
        ),
        session: server
      ),
      defaults: defaults, isEnabled: { _ in true }, allRecords: { await store.records }
    )
    await tracker.sync()
    return tracker
  }

  func testPendingTransactionsAreSentOldestFirst() async {
    let server = Server(), store = Store()
    let tracker = await tracker(server, store)
    let tied = record("10", at: 20)
    var tiedEarlier = record("9", at: 0)
    tiedEarlier.purchaseDate = tied.purchaseDate  // same time: 9 before 10, compared as numbers
    await store.set([record("30", original: "1", at: 30), tied, tiedEarlier, record("1", at: 0)])
    await tracker.sync()
    let accepted = await server.accepted
    XCTAssertEqual(accepted, ["1", "9", "10", "30"])
  }

  func testFailureHoldsBackLaterTransactionsOfTheSameSubscriptionOnly() async {
    let server = Server(), store = Store()
    let tracker = await tracker(server, store)
    await store.set([
      record("3", original: "1", at: 30), record("2", original: "1", at: 20, revoked: true), record("1", at: 0), record("7", at: 10),
    ])
    await server.reject(["1"])
    await tracker.sync()
    let first = await server.accepted
    XCTAssertEqual(first, ["7"])

    await server.reject([])
    await tracker.sync()
    let second = await server.accepted
    XCTAssertEqual(second, ["7", "1", "2", "refund-2", "3"])
  }

  func testTrackedPaymentDoesNotOvertakeAFailedTrial() async {
    let server = Server(), store = Store()
    let tracker = await tracker(server, store)
    let trial = record("1", at: 0), payment = record("2", original: "1", at: 10)
    await store.set([trial])
    await server.reject(["1"])
    await tracker.sync()
    await store.set([payment, trial])
    await tracker.track(record: payment)
    let first = await server.accepted
    XCTAssertEqual(first, [])
    await server.reject([])
    await tracker.track(record: payment)
    let second = await server.accepted
    XCTAssertEqual(second, ["1", "2"])
  }

  func testTrackedPaymentWaitsForATrialInFlight() async throws {
    let server = Server(), store = Store()
    let tracker = await tracker(server, store)
    let trial = record("1", at: 0), payment = record("2", original: "1", at: 10)
    await store.set([trial])
    await server.delay(["1"])
    async let sync: Void = tracker.sync()
    try await Task.sleep(nanoseconds: 30_000_000)
    await tracker.track(record: payment)
    await sync
    let accepted = await server.accepted
    XCTAssertEqual(accepted, ["1", "2"])
  }
}
#endif
