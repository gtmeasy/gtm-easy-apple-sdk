import SwiftUI
import TwilarSampleFeature
import GTMEasyGrowth

@main
struct TwilarSampleApp: App {
  var body: some Scene {
    WindowGroup {
      ContentView()
        .task { await launchSequence() }
        .onOpenURL { url in
          // Persist any click ids from inbound deep links + universal links.
          // Real apps would also route to the appropriate screen here.
          Task { _ = await GrowthClient.analytics.captureClickIds(from: url) }
        }
    }
  }

  /// Run the cold-launch sequence so the first outbound event is enriched.
  /// `GrowthAutoInstrument.start()` fires `app.first_open` only once per
  /// install (UserDefaults-guarded) and `app.opened` on this launch.
  ///
  /// The SDK never shows the App Tracking Transparency prompt, and this sample
  /// does not ask for permission, so there is no prompt to sequence here.
  @MainActor
  private func launchSequence() async {
    await GrowthClient.autoInstrument.start()
    // After start(), so an install that is not new is recognized first.
    await GrowthClient.skan.registerForAttribution()
  }
}
