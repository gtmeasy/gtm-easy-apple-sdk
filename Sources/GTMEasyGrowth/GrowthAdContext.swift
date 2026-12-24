import Foundation

#if canImport(AppTrackingTransparency) && os(iOS)
import AppTrackingTransparency
#endif

/// App Tracking Transparency status, as sent in `_ctx.att_status`.
public enum GrowthATTStatus: String, Sendable {
  case authorized
  case denied
  case restricted
  case notDetermined

  /// Reads the current status. Never shows the system prompt: the host app owns that.
  /// `nil` where ATT does not apply (macOS always answers `notDetermined`, which would say
  /// nothing about the user) or for a status this SDK version does not know.
  public static func current() -> GrowthATTStatus? {
    #if canImport(AppTrackingTransparency) && os(iOS)
    switch ATTrackingManager.trackingAuthorizationStatus {
    case .authorized: return .authorized
    case .denied: return .denied
    case .restricted: return .restricted
    case .notDetermined: return .notDetermined
    @unknown default: return nil
    }
    #else
    return nil
    #endif
  }
}

/// Advertising values the host app supplied. Owned by `GrowthAnalytics`.
///
/// The IDFA is never persisted: Apple asks apps not to store it because the user can withdraw
/// permission at any time. Consent and `odm_info` are persisted, because Google needs both on
/// conversions that happen in later launches.
struct GrowthAdContext {
  enum Keys {
    static let adUserData = "gtm_easy_growth_ad_user_data"
    static let adPersonalization = "gtm_easy_growth_ad_personalization"
    static let odmInfo = "gtm_easy_growth_odm_info"
  }

  static let maxODMInfoLength = 2048

  private(set) var idfa: String?
  var adUserData: Bool?
  var adPersonalization: Bool?
  private(set) var odmInfo: String?

  init(defaults: UserDefaults) {
    adUserData = defaults.object(forKey: Keys.adUserData) as? Bool
    adPersonalization = defaults.object(forKey: Keys.adPersonalization) as? Bool
    odmInfo = defaults.string(forKey: Keys.odmInfo)
  }

  /// Holds the IDFA only while tracking is authorized. The all-zero value means "no IDFA".
  mutating func setIDFA(_ value: UUID?, status: GrowthATTStatus?) {
    let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    guard status == .authorized, let value, value != zero else {
      idfa = nil
      return
    }
    idfa = value.uuidString
  }

  /// `nil` clears the value. Returns false, and changes nothing, for an empty or oversized
  /// value: `odm_info` is opaque, so a shortened one would be invalid.
  mutating func setODMInfo(_ value: String?) -> Bool {
    if let value, value.isEmpty || value.count > Self.maxODMInfoLength { return false }
    odmInfo = value
    return true
  }

  /// Forget the IDFA for good: it must be supplied again after a new permission.
  mutating func dropIDFA() { idfa = nil }

  var properties: [String: GrowthJSONValue] {
    var out: [String: GrowthJSONValue] = [:]
    if let idfa { out["idfa"] = .string(idfa) }
    if let odmInfo { out["odm_info"] = .string(odmInfo) }
    if let adUserData { out["ad_user_data"] = .bool(adUserData) }
    if let adPersonalization { out["ad_personalization"] = .bool(adPersonalization) }
    return out
  }

  func persist(to defaults: UserDefaults) async {
    let values: [(String, Any?)] = [
      (Keys.adUserData, adUserData), (Keys.adPersonalization, adPersonalization), (Keys.odmInfo, odmInfo),
    ]
    await growthPersistOnMainAndWait {
      for (key, value) in values {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
      }
    }
  }

  /// Copy of event properties for the debug sink, which also prints: values the app supplied for ads are masked.
  static func redacted(_ properties: [String: GrowthJSONValue]) -> [String: GrowthJSONValue] {
    guard case .object(var ctx)? = properties["_ctx"] else { return properties }
    for key in ["idfa", "odm_info", "ad_user_data", "ad_personalization"] where ctx[key] != nil { ctx[key] = .string("<redacted>") }
    var out = properties
    out["_ctx"] = .object(ctx)
    return out
  }
}

public extension GrowthAnalytics {
  /// Supply the IDFA your app read from `ASIdentifierManager`, after the user allowed tracking.
  /// The SDK does not link AdSupport. The value is kept in memory only, ignored unless ATT is
  /// `authorized`, and dropped when permission is withdrawn, so call this on every launch.
  func setAdvertisingIdentifier(_ idfa: UUID?) {
    adContext.setIDFA(idfa, status: currentATTStatus())
  }

  /// State the user's ad consent (Google's `ad_user_data` and `ad_personalization`). `nil` means
  /// "not known" and is sent as absent, never as granted or denied. Persisted per device and not
  /// cleared by `reset()`; if your consent is per account, call this again after a logout.
  func setAdConsent(adUserData: Bool?, adPersonalization: Bool?) async {
    adContext.adUserData = adUserData
    adContext.adPersonalization = adPersonalization
    await persistAdContext()
  }

  /// Supply the conversion info from Google's on-device measurement SDK. Persisted and sent with
  /// later conversions too, as Google requires. Prefer `GrowthAutoInstrument(odmInfoProvider:)`,
  /// which also puts it on `app.first_open`. Empty values and values over 2048 characters are ignored.
  func setOnDeviceMeasurementInfo(_ info: String?) async {
    guard adContext.setODMInfo(info) else { return }
    await persistAdContext()
  }
}
