# GTM Easy Apple SDK

First-party Swift Package Manager SDK for GTM Easy growth analytics, native attribution, and ad-platform conversion APIs.

The SDK sends events to the GTM Easy ingestion API, identifies users, persists an anonymous ID, captures the first-party device identifier (IDFV), persists click IDs (fbc/fbp/gclid/wbraid/gbraid/ttclid/msclkid/twclid/igshid), provides paywall + subscription typed helpers, captures flexible onboarding surveys, drives SKAdNetwork 4.0 conversion postbacks, and collects Apple Search Ads attribution. It reads the App Tracking Transparency (ATT) status but never shows the prompt, and it does not link AdSupport: the advertising identifier (IDFA) is sent only if your app supplies it.

## What's new (v0.12.0)

- **Context for ad platforms.** `_ctx` now has `att_status`, `bundle_id`, `build_number`, `os_build` and
  `first_open_at`, plus the values your app supplies: `idfa`, `odm_info`, `ad_user_data` and
  `ad_personalization`. See [Ad measurement on iOS](#ad-measurement-on-ios).
- **SKAdNetwork values are safe across launches.** Use `analytics.skan`. A relaunch no longer resets the
  value to 0, a value never goes down inside a conversion window, and later windows are handled.
  Opt in to `automaticSKANUpdates` to drive it from trial and purchase events.
- **`app.first_open` survives a failed send.** It is kept and sent again, with the same event id and time, on
  the next launch or foreground until the server accepts or permanently refuses it.
- **Deprecated:** `GrowthSKAN.shared`. It now forwards to `analytics.skan` and does nothing before a
  `GrowthAnalytics` exists.
- **Changed:** `updateConversion` merges a lower value instead of applying it, and counts `revenue` only when
  the new `currency` argument is USD (the default).

An app that calls none of the new methods sends no IDFA, consent or `odm_info`.

## What's new (v0.11.0)

- **`suppressTestBuilds`: drop debug / TestFlight / internal-test events.** One flag instead of
  hand-rolled `#if DEBUG` / `sandboxReceipt` checks. The SDK resolves a `GrowthBuildChannel`
  (`debug`, `testflight`, `internalTest`, `production`, `unknown`) offline, once per process,
  and suppresses the instance when the channel is a test build. Default is `false`
  (non-breaking) — opt in:

```swift
let analytics = GrowthAnalytics(
  configuration: .init(
    app: "<gtm-easy-app-id>",
    writeKey: "<per-app-write-key>",
    suppressTestBuilds: true
  )
)
analytics.isSuppressed          // true on simulator / Xcode runs / TestFlight / Ad Hoc
analytics.resolvedBuildChannel  // e.g. .testflight
```

Mac TestFlight builds can't be told apart from Mac App Store builds offline, so pass the channel
yourself (e.g. from a TestFlight-only build configuration flag). A non-nil `buildChannel` always
wins over detection:

```swift
#if TESTFLIGHT   // your own Swift flag, set only on the TestFlight configuration
let channel: GrowthBuildChannel? = .testflight
#else
let channel: GrowthBuildChannel? = nil   // auto-detect
#endif

let analytics = GrowthAnalytics(
  configuration: .init(
    app: "<gtm-easy-app-id>",
    writeKey: "<per-app-write-key>",
    suppressTestBuilds: true,
    buildChannel: channel
  )
)
```

Detection (no network, no `AppTransaction`, no App Store prompt):

| Platform | Evidence | Channel |
|---|---|---|
| any | simulator | `debug` |
| iOS / visionOS | `embedded.mobileprovision` with `get-task-allow` | `debug` |
| iOS / visionOS | profile with `ProvisionsAllDevices` (enterprise) or `ProvisionedDevices` (ad hoc) | `internalTest` |
| iOS / visionOS | no profile, receipt named `sandboxReceipt` | `testflight` |
| iOS / visionOS | no profile, App Store receipt present | `production` |
| macOS / Catalyst | unsigned, ad-hoc, or `get-task-allow` entitlement | `debug` |
| macOS / Catalyst | `Developer ID Application` certificate, or Mac App Store receipt | `production` |
| anything else | — | `unknown` |

Rules:
- `suppressed = disabled || (suppressTestBuilds && channel in {debug, testflight, internalTest})`.
  `unknown` is **never** suppressed, so a detection miss can't silently drop production data.
- Suppressed (and plain `disabled`) instances make **no network calls** and write **no durable
  SDK state**: `GrowthAutoInstrument` skips the install probe and launch classification,
  `markInstalledBeforeTracking()` is a no-op, `GrowthPurchaseTracker` never baselines or marks
  transactions sent, and identity / click ids stay in memory. An App Store build that later
  replaces a TestFlight build on the same device still sends `app.first_open` and every purchase
  exactly once. (Before v0.11.0, `disabled` still persisted install state — fixed.)
- An existing anonymous id is reused; otherwise a suppressed instance uses an in-memory one.
- With `debug: true`, suppressed calls are still mirrored to `GrowthDebugSink` with
  `GrowthDebugEvent.suppressed == true` and `properties["_suppressed"] = true` (no `_ctx`).
- One info log line at init: `GTM Easy: suppressing events (channel=debug)`.

## What's new (v0.10.1)

- **macOS hardware model.** On macOS `_ctx.device_model` now carries
  `hw.model` (e.g. `Mac15,3`) instead of the CPU arch (`arm64`), so the
  server can show `MacBook Pro 14-inch (M3, 2023)` in install notifications.

## v0.10.0

- **StoreKit 2 purchase tracking.** Opt-in `GrowthPurchaseTracker` sends
  `purchase.completed` and `purchase.refunded` exactly once per transaction
  through the existing analytics pipeline — no historical backfill on first run.

```swift
let purchases = GrowthPurchaseTracker(
  analytics: analytics,
  isEnabled: { record in
    await consentStore.allowsPurchaseTracking(
      at: record.purchaseDate,
      revocationDate: record.revocationDate
    )
  }
)
await purchases.start()                  // at launch, after analytics is configured
// after Product.purchase():
await purchases.track(result)
// on foreground / after a restore or a purchase made by another SDK:
await purchases.sync()
```

Rules:
- Each transaction is reported at most once (completed + refunded separately).
- Transactions are sent oldest first. If a send fails, later ones of the same subscription wait for the next
  `sync()`, so a trial always arrives before its first payment (v0.12.0). A transaction the server permanently
  refuses (400, 404, 409, 413 or 422) is not sent again and holds nothing back; its refund is not sent either.
- First run baselines existing `Transaction.all` history without sending events.
- Pass `isEnabled` per record — decide from `record.purchaseDate` (and `record.revocationDate`
  for refunds) whether tracking was allowed then and is allowed now. Suppressed sales are
  never sent and their refunds are suppressed too. Toggle consent through `isEnabled` instead
  of `stop()`/`start()`. The send-time window between the consent check and the HTTP request
  matches every other `track` call (no transport-level consent switch yet).
- The tracker **never** calls `transaction.finish()` — your app owns finishing.
- Sandbox / Xcode transactions include `store_environment` so the server can filter.

## What's new (v0.9.0)

- **Hardware device context on every event.** `GrowthDeviceIdentifiers` now attaches raw
  hardware fields under `properties._ctx` (matching Android):
  - `device_model` — raw `utsname.machine` (e.g. `iPhone17,1`), **not** a marketing name
  - `device_manufacturer` — always `Apple`
  - `os_version` — system version string
  - `physical_memory_bytes` — `ProcessInfo.processInfo.physicalMemory`
  - plus existing `idfv`
- **Server maps marketing names.** GTM Easy enrichers map `device_model` →
  `device_model_label` (e.g. `iPhone 16 Pro`) before Discord / dashboard display. Clients
  must not ship a marketing-name table.

## What's new (v0.8.0)

- **System context (locale / timezone).** Every `identify` / `track` / survey / Apple Search Ads
  call now sends BCP-47 `locale` (e.g. `en-US`) and IANA `timezone` (e.g. `America/Los_Angeles`)
  via Foundation (`Locale` / `TimeZone`), matching Kotlin/JS. A denser snapshot is mirrored under
  `properties._ctx`: `region`, `language`, `utc_offset_min`, `preferred_languages` (≤5),
  `calendar`, `measurement_system` (iOS 16+ / macOS 13+). No location permission; Settings only.
- **Injectable for tests.** Pass `systemContext: FixedGrowthSystemContextProvider(...)` into
  `GrowthAnalytics` so unit tests don't depend on the host machine's locale/tz.
- **Not geo country.** Top-level `country` stays unset on the client (server fills IP geo from
  Cloudflare). Settings region lives only in `_ctx.region`.

## Context fields (stable contract)

| Field | Where | Source |
|--------|--------|--------|
| `locale` | top-level + `_ctx` | BCP-47 from `Locale` |
| `timezone` | top-level + `_ctx` | IANA from `TimeZone` |
| `country` | top-level | server IP geo only (client sends `null`) |
| `_ctx.region` | `_ctx` | Settings region code (`US`, …) |
| `_ctx.language` | `_ctx` | primary language subtag |
| `_ctx.utc_offset_min` | `_ctx` | minutes from UTC (DST-aware) |
| `_ctx.preferred_languages` | `_ctx` | up to 5 preferred tags |
| `_ctx.idfv` | `_ctx` | first-party vendor id |
| `_ctx.device_model` | `_ctx` | raw `utsname.machine` (`iPhone17,1`) |
| `_ctx.device_manufacturer` | `_ctx` | `Apple` |
| `_ctx.os_version` | `_ctx` | system version |
| `_ctx.physical_memory_bytes` | `_ctx` | physical RAM in bytes |
| `_ctx.os_build` | `_ctx` | `kern.osversion` (`22F76`) |
| `_ctx.bundle_id`, `_ctx.build_number` | `_ctx` | `CFBundleIdentifier`, `CFBundleVersion` |
| `_ctx.first_open_at` | `_ctx` | ISO 8601, only when this SDK saw the first open |
| `_ctx.att_status` | `_ctx` | iOS only: `authorized`, `denied`, `restricted`, `notDetermined` |
| `_ctx.idfa`, `_ctx.odm_info` | `_ctx` | supplied by the app; `track` and `identify` only |
| `_ctx.ad_user_data`, `_ctx.ad_personalization` | `_ctx` | booleans stated by the app; `track` and `identify` only |
| click ids | `_ctx` | fbc/fbp/gclid/… |

## What's new (v0.6.0)

- **App updates are no longer counted as new installs.** `GrowthAutoInstrument` now fires
  `app.first_open` only for a genuine fresh install. When the app's version/build changes
  between launches it fires `app.updated` (a non-install lifecycle event the server never
  counts as an acquisition, never alerts on, and never forwards to an ad platform).
- **Adoption-spike protection.** When an app with an existing user base first adds the SDK,
  it would otherwise report every existing user as a new install. Call
  `autoInstrument.markInstalledBeforeTracking()` for users you already know are existing
  (signed-in, has local data), or pass a fail-safe
  `StoreKitInstallProbe(firstTrackedAppVersion:)` to suppress them automatically (iOS 16+/
  macOS 13+; uses Apple's `AppTransaction.originalAppVersion`, production-only, never
  suppresses a genuine fresh install).
- **macOS lifecycle.** `app.opened` now fires on macOS app re-activation, not just at launch.

## What's new (v0.5.0)

- **Version alignment**: the GTM Easy SDKs (Swift / TypeScript / Kotlin) are now unified at **0.5.0** — no API changes since 0.4.x. Folds in onboarding surveys + extensible survey metadata (v0.4.1) on top of the v0.4.0 ATT/IDFA-removal privacy release.

## What's new (v0.4.1)

- **Onboarding surveys**: `analytics.submitSurvey(surveyId:responses:)` captures flexible, self-describing survey answers (single/multi choice, rating, NPS, scale, boolean, free text) with no length truncation. Build answers with the `GrowthSurveyAnswer` factories. `trackSurveyShown` / `trackSurveyStarted` power the shown→completed funnel on the dashboard.
- **Extensible survey metadata**: attach free-form `metadata` to a submission (echoed onto every answer row) or to a single answer (merged over the submission-level payload) — stored in a JSON column read with `JSONExtract` on demand, no schema migration for new fields.

## What's new (v0.4.0)

- **Removed cross-app tracking (ATT/IDFA)**: the SDK no longer links AppTrackingTransparency or AdSupport, no longer reads the advertising identifier (IDFA), and no longer prompts for tracking authorization. `GrowthDeviceIdentifiers` now collects only the first-party vendor identifier (IDFV). Apps no longer need `NSUserTrackingUsageDescription`. **Breaking:** `requestTrackingAuthorization()`, `GrowthATTStatus`, and the `idfa`/`attStatus` fields on `GrowthDeviceSnapshot` are removed — delete any calls to them.

## What's new (v0.3.0)

- **First-class identity**: `identify(userId:username:email:traits:)` accepts optional `username` and `email` as top-level fields, persisted and reused on every later `track`.
- **Logout-safe reset**: identity lives inside the `GrowthAnalytics` actor and is hydrated in its initializer, so `track`/`identify` snapshot a consistent `(userId, anonymousId)` with no `await` boundary. `reset()` rotates the anon id and clears identity atomically.
- **Identity-aware bridges**: Clarity / PostHog / Sentry / Statsig propagate `username`/`email` and clear on logout.

## What's new (v0.2.0)

- **Auto-instrumentation**: `GrowthAutoInstrument` fires `app.first_open` (once per install) + `app.opened` on every foreground.
- **Device identifiers**: `GrowthDeviceIdentifiers.shared` reads IDFA/IDFV/ATT status; `requestTrackingAuthorization()` prompts ATT. _(Removed in v0.4.0 — IDFV only, no ATT/IDFA.)_
- **Click ID store**: `GrowthClickIdStore` persists every supported ad-platform click id with 90-day TTL, synthesizes Meta `_fbc`/`_fbp`. `analytics.captureClickIds(from: deepLinkURL)` walks query params.
- **Typed paywall events**: `analytics.trackPaywallOpened(placement:variant:productIds:)` and 7 more helpers.
- **SKAdNetwork 4.0**: `GrowthSKAN.shared.registerForAttribution()` + `updateConversion(funnel:revenue:engagementBit:lockWindow:)` with Adjust-style CV encoding.
- **Debug mirror**: `GrowthAnalyticsConfiguration(debug: true)` mirrors every event to `GrowthDebugSink` + posts a `NotificationCenter` notification per event.
- **Generated low-level client**: `GTMEasyGrowthAPI` target — typed URLSession client auto-generated from the OpenAPI spec; the high-level `GrowthAnalytics` actor wraps it.

## Installation

### Xcode

1. Open your app project in Xcode.
2. Choose `File` -> `Add Package Dependencies...`.
3. Enter:

```text
https://github.com/gtmeasy/gtm-easy-apple-sdk
```

4. Add the `GTMEasyGrowth` product to your app target.

### Package.swift

```swift
dependencies: [
  .package(url: "https://github.com/gtmeasy/gtm-easy-apple-sdk", branch: "main"),
],
targets: [
  .target(
    name: "YourApp",
    dependencies: [
      .product(name: "GTMEasyGrowth", package: "gtm-easy-apple-sdk"),
    ]
  ),
]
```

## Quick Start

Create a growth app in GTM Easy, then copy its App ID and one-time write key.

```swift
import Foundation
import GTMEasyGrowth

let analytics = GrowthAnalytics(
  configuration: .init(
    app: "<gtm-easy-app-id>",
    writeKey: "<per-app-write-key>"
  )
)

try await analytics.identify(userId: "user_123", traits: ["plan": .string("pro")])
try await analytics.trackPurchaseCompleted(amount: 9.99, currency: "USD", productId: "pro_monthly")
```

> **Lifecycle events:** wire `GrowthAutoInstrument.start()` once (see
> [Install vs. update tracking](#install-vs-update-tracking)) — it fires `app.first_open`,
> `app.updated`, and `app.opened` for you, gated by `UserDefaults`. Do **not** call the raw
> `analytics.trackFirstOpen()` on every launch: it fires unconditionally and would count
> every app *update* as a brand-new install.

`endpoint` defaults to `https://www.gtmeasy.com`. Override it only when running
against a self-hosted GTM Easy deployment or a local development server:

```swift
let configuration = GrowthAnalyticsConfiguration(
  app: "<gtm-easy-app-id>",
  writeKey: "<per-app-write-key>",
  endpoint: URL(string: "https://your-self-hosted.example.com")!,
  environment: .development
)
```

## Install vs. update tracking

`GrowthAutoInstrument.start()` is UserDefaults-guarded and safe to call on every launch.
It emits exactly one lifecycle signal per launch:

| Situation                                   | Event fired      | Counts as install? |
|---------------------------------------------|------------------|--------------------|
| Genuine fresh install                       | `app.first_open` | ✅ yes             |
| App version or build changed since last run | `app.updated`    | ❌ no              |
| Same version as last run                    | *(none)*         | ❌ no              |

`app.opened` fires on top of the above, on every foreground.

### Suppressing the adoption spike

If you add this SDK to an app that **already has users**, every existing device would look
like a brand-new install on its next launch. Two ways to avoid it:

```swift
// Preferred: deterministic + offline. Call once for users you know are existing,
// in the release that first adds the SDK — BEFORE start().
if userWasAlreadyOnboardedBeforeThisRelease {
  await GrowthClient.autoInstrument.markInstalledBeforeTracking()
}
await GrowthClient.autoInstrument.start()
```

```swift
// Automatic (iOS 16+/macOS 13+): suppress anyone whose first download predates the
// version where you shipped the SDK. Fail-safe — never suppresses a real fresh install.
static let autoInstrument = GrowthAutoInstrument(
  analytics: analytics,
  installProbe: StoreKitInstallProbe(firstTrackedAppVersion: "42") // the CFBundleVersion (iOS) / CFBundleShortVersionString (macOS) of the first SDK release
)
```

`app.updated` carries `{ from_version, from_build, to_version, to_build, reason, is_real_update }`.
Update adoption shows up in the dashboard's per-version breakdown; it is never an install.

> **Kept until accepted:** the install is classified once and its `app.first_open` is stored before
> it is sent. If the send fails, the SDK sends the same event (same `eventId`, `occurredAt` and version)
> on the next launch or foreground, until the server accepts it. A permanent refusal (400, 404, 409, 413 or
> 422) also ends it; 401 and 403 do not, because a wrong key can be repaired. If only the answer was lost, the
> repeat has the same `eventId`, so the server can recognize it.

Create one `GrowthAnalytics` and one `GrowthAutoInstrument` per app. Several instances that share the same
`UserDefaults` are not supported.

## Identifying users

`identify` attaches a stable **userId** plus optional **username** and **email** to
the current anonymous stream. All three are first-class (not smuggled in `traits`),
persisted to `UserDefaults`, and reused automatically on later `track` calls — so a
purchase after an app relaunch still attributes to the signed-in user. On the server
these power the People dashboard and feed hashed ad-platform match keys (email is
hashed only at ad-platform egress; plaintext at rest).

```swift
try await analytics.identify(
  userId: "user_123",
  username: "john_wayne",
  email: "john@example.com",
  traits: ["plan": .string("pro")]
)
```

Pass only the fields you have; a `nil` argument leaves that field unchanged. On
logout, call `reset()` to forget the identity and rotate the anonymous id so later
events start a fresh anonymous stream instead of re-stitching onto the previous user:

```swift
await analytics.reset()
```

## Onboarding surveys

Capture flexible onboarding-survey answers. Each answer is self-describing (it
carries its question type + optional human label), so the GTM Easy dashboard
aggregates choice breakdowns, rating histograms, NPS, and free-text samples
without any server-side survey definition. Answers are stored verbatim (no
240-char truncation) in a dedicated survey store.

```swift
// Optionally mark the survey as shown so the dashboard can compute a
// shown → completed completion rate.
try await analytics.trackSurveyShown(surveyId: "onboarding_v1", surveyName: "Onboarding")

let ack = try await analytics.submitSurvey(
  surveyId: "onboarding_v1",
  responses: [
    .singleChoice("source", "tiktok", label: "TikTok", questionText: "Where did you hear about us?"),
    .multiChoice("goals", ["focus", "limits"], labels: ["Stay focused", "Set limits"]),
    .nps("recommend", 9),
    .rating("first_impression", 5),
    .text("anything_else", "Loving it so far"),
  ],
  surveyName: "Onboarding",
  surveyVersion: "2"
)
print(ack.submissionId, ack.accepted) // idempotency key + rows persisted
```

Pass `status: .partial` to store answers without completing the survey (no
completion event fires), or `status: .dismissed` when the user closes it. Supply
your own `submissionId` to make retries idempotent. A completed or dismissed
submission also records a `survey.completed` / `survey.dismissed` lifecycle event
for the user-journey timeline and connector fan-out.

### Extensible metadata

Attach free-form `metadata` to a submission (echoed onto every answer row) or to
an individual answer (merged **over** the submission-level payload). It lands in
a dedicated JSON column read with `JSONExtract` on demand — add A/B variants,
answer timings, or any future field **without a schema migration**.

```swift
let ack = try await analytics.submitSurvey(
  surveyId: "onboarding_v1",
  responses: [
    .rating("first_impression", 5, metadata: ["ms_to_answer": .number(1200)]),
    .text("anything_else", "Loving it"),
  ],
  metadata: ["variant": .string("B"), "flow": .string("paywall_first")] // on every row
)
```

## Apple Search Ads Attribution

On iOS, call:

```swift
try await analytics.collectAppleSearchAdsAttribution()
```

The SDK uses `AdServices` when available and sends the attribution token only to:

```text
/api/v1/growth/attribution/apple-search-ads
```

The GTM Easy server resolves the token with Apple's attribution API and stores the returned campaign metadata, not the raw token.

## Ad measurement on iOS

Everything here is optional.

### 1. Get copies of Apple's postbacks

Add both keys at the top level of your app's `Info.plist`. Apple uses only the registrable domain:

```xml
<key>NSAdvertisingAttributionReportEndpoint</key>
<string>https://gtmeasy.com</string>
<key>AttributionCopyEndpoint</key>
<string>https://gtmeasy.com</string>
```

The first is for [SKAdNetwork](https://developer.apple.com/documentation/bundleresources/information-property-list/nsadvertisingattributionreportendpoint),
the second for [AdAttributionKit](https://developer.apple.com/documentation/adattributionkit/configuring-an-advertised-app)
(shown in Xcode as "AdAttributionKit - Postback Copy URL").

To also receive copies of re-engagement postbacks, add the optional Boolean key
`EligibleForAdAttributionKitReengagementPostbackCopies` with the value `YES`.

### 2. Set conversion values

```swift
let analytics = GrowthAnalytics(
  configuration: .init(app: "<gtm-easy-app-id>", writeKey: "<per-app-write-key>", automaticSKANUpdates: true)
)
```

With `GrowthAutoInstrument.start()`, this registers the install on the first launch, opens the later
conversion windows (days 3 to 7 and 8 to 35), and raises the value on `trial.started` and on the first paid
`purchase.completed`. Renewals, refunds, family sharing and sandbox purchases do not count. Revenue counts
only in USD; a purchase in another currency still counts as a purchase. Automatic updates run only when
`environment` is `.production`.

A payment that follows a free trial counts only if this device saw the trial. With `trackTrialStarted`, pass
the `transactionId`; `GrowthPurchaseTracker` does this for you.

To set values yourself:

```swift
await autoInstrument.start()                    // first, so an existing install is recognized
await analytics.skan.registerForAttribution()   // every launch; calls Apple only when needed
await analytics.skan.updateConversion(funnel: .purchase, revenue: 9.99, currency: "USD")
```

**Only new installs get updates.** Apple has no call to read the current value, and
[a later update replaces an earlier one](https://developer.apple.com/documentation/storekit/skadnetwork/updatepostbackconversionvalue(_:coarsevalue:lockwindow:completionhandler:)).
So the SDK sends nothing for an install whose earlier value it cannot know: one first launched with an SDK before
0.12.0, or one that existed before tracking (`markInstalledBeforeTracking()` or the install probe). If your app
set conversion values without this SDK before, call `markInstalledBeforeTracking()` for existing users. The gap
closes by itself, because Apple's last window ends after 35 days.

The windows start when Apple accepts the first update, so call `registerForAttribution()` on the first launch.
Apple's pages differ here: [one says](https://developer.apple.com/documentation/adattributionkit/testing-adattributionkit-with-developer-mode)
the window begins with the first update, [another](https://developer.apple.com/documentation/storekit/receiving-postbacks-in-multiple-conversion-windows)
with the first launch. Registering on the first launch makes both the same.

The SDK calls SKAdNetwork only. The system
[mirrors those calls into AdAttributionKit](https://developer.apple.com/documentation/adattributionkit/adattributionkit-skadnetwork-interoperability).
Do not let another SDK set conversion values in the same app: the last call wins.

### 3. Ask for permission, then supply the IDFA

The SDK never shows the ATT prompt. Your app needs `NSUserTrackingUsageDescription` and must ask while it is active:

```swift
import AdSupport
import AppTrackingTransparency

// On every launch, once the app is active. The prompt appears only the first time.
if await ATTrackingManager.requestTrackingAuthorization() == .authorized {
  await analytics.setAdvertisingIdentifier(ASIdentifierManager.shared().advertisingIdentifier)
}
```

The IDFA stays in memory, is ignored unless ATT is `authorized`, and is dropped when the user withdraws
permission. Remember to declare it in your App Store privacy answers.

### 4. State consent

```swift
await analytics.setAdConsent(adUserData: true, adPersonalization: false)
```

Call it when your consent dialog closes. Leave a value `nil` when you do not know it. It is kept on the device
and is not cleared by `reset()`.

### 5. Google on-device measurement (optional)

Add Google's [GoogleAdsOnDeviceConversion](https://developers.google.com/app-conversion-tracking/api/integrated-conversion-measurement)
package and pass its result to the SDK:

```swift
import GoogleAdsOnDeviceConversion

let autoInstrument = GrowthAutoInstrument(
  analytics: analytics,
  odmInfoProvider: { firstLaunchAt in
    ConversionManager.sharedInstance.setFirstLaunchTime(firstLaunchAt)
    return await withCheckedContinuation { continuation in
      ConversionManager.sharedInstance.fetchAggregateConversionInfo(for: .installation) { info, _ in
        continuation.resume(returning: info)
      }
    }
  }
)
```

It runs only before `app.first_open`, which waits up to `odmInfoTimeout` (3 seconds). The value is stored and
sent with later conversions too.

### What is measured

| | ATT `authorized` | Any other ATT status |
|---|---|---|
| GTM Easy dashboard (your own analytics) | yes | yes |
| Meta, TikTok app events | yes, if consent allows | not sent |
| Google app conversions | yes, if consent allows | aggregate form only, and only with `gbraid` or `odm_info` |
| Apple postbacks (SKAdNetwork, AdAttributionKit) | yes, aggregated | yes, aggregated |

The GTM Easy server applies these rules. A user who has not been asked yet is `notDetermined`, so events sent
before the prompt, usually including `app.first_open`, are in the right-hand column.

## Supported Platforms

- iOS 15+
- macOS 12+

## Development

```bash
swift test
```

## License

MIT
