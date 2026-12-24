import Foundation

/// Sends pending purchase actions in order, coordinating with the ledger. After a failed send,
/// later actions of the same original transaction wait for the next sync: the server reads a
/// payment whose trial it has not seen as a renewal.
enum GrowthPurchaseActionProcessor {
  static func process(
    actions: [GrowthPurchaseAction],
    isEnabled: @Sendable (GrowthPurchaseRecord) async -> Bool = { _ in true },
    shouldContinue: @Sendable () async -> Bool = { true },
    send: (GrowthPurchaseAction) async throws -> Void,
    ledger: GrowthPurchaseLedger
  ) async {
    var heldBack: Set<String> = []
    for index in actions.indices {
      let action = actions[index]
      guard await shouldContinue() else {
        for remaining in actions[index...] {
          await ledger.releaseInFlight(remaining)
        }
        return
      }
      if heldBack.contains(action.record.originalTransactionId) {
        await ledger.releaseInFlight(action)
        continue
      }
      switch action {
      case .completed(let record):
        if !(await isEnabled(record)) {
          await ledger.markSuppressed(record)
          continue
        }
      case .refunded(let record):
        let saleSuppressed = await ledger.isSuppressed(record)
        if saleSuppressed {
          await ledger.markSent(action)
          continue
        }
        if !(await isEnabled(record)) {
          await ledger.markSent(action)
          continue
        }
      }
      do {
        try await send(action)
        await ledger.markSent(action)
      } catch {
        heldBack.insert(action.record.originalTransactionId)
        // Not marked sent, so the next sync retries it.
        await ledger.releaseInFlight(action)
      }
    }
  }
}
