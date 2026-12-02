# Ads: AppLovin MAX host and reward verification

The ads module (`host/src/ads.zig`, Android glue `host/android/glue/ads`) puts AppLovin MAX behind one game-facing
controller: consent before the first request, rewarded and interstitial ads, load retry with exponential backoff, a
queue of events for the game thread and audio pause while a full-screen ad is up. Host wiring is in
[host.md](host.md) "AppLovin MAX host"; this page is the reward contract and the consent behaviour.

Status: Android is built (glue compiled and checked against the dex, never run on a device in this repository's checks).
iOS has no MAX glue: the controller reports `init_failed` there ("to port"). Desktop runs a scripted fake.

## Rule: the client reward event is UI only

The `rewarded` event the controller delivers comes from the device. A player can forge or replay it. A game that grants
anything real (premium currency, a progression item) grants on the **server-to-server (S2S) callback** only, and treats
the client event as "show the reward animation". Ads that only fund the player's own comfort (a skip of a timer that
costs nothing real) may use the client event; decide per reward, and write the choice next to the reward in the design.

## Reward verification (S2S)

AppLovin sends an HTTP request to your server after a live rewarded ad completes. Everything below is what the AppLovin
pages document; items they do not document are marked **to-confirm** and must be settled in the AppLovin dashboard or
with AppLovin support before the server relies on them.

Sources:

- <https://support.applovin.com/en/max/advanced-features/s2s-rewarded-callback-api>
- <https://support.applovin.com/en/max/faq/how-server-to-server-callback-works>

### Request

- Method: `GET` over HTTP or HTTPS (use HTTPS only). The URL is the **Server Side Callback URL** field on the rewarded ad
  unit's Edit Ad Unit page, per ad unit.
- The query string carries the macros you list in that URL. Documented macros: `{AD_UNIT_ID}`, `{AD_UNIT_NAME}`,
  `{AMOUNT}`, `{CC}`, `{CURRENCY}`, `{CUSTOM_DATA}`, `{EVENT_ID}`, `{EVENT_TOKEN}`, `{EVENT_TOKEN_ALL}`, `{IDFA}`, `{IDFV}`,
  `{IP}`, `{NETWORK_NAME}`, `{PACKAGE_NAME}`, `{PLACEMENT}`, `{PLATFORM}`, `{TS}`, `{USER_ID}`.
- Recommended URL (no device identifiers, so no privacy exposure beyond the account):

```text
https://api.example.com/v1/ads/reward?user_id={USER_ID}&event={EVENT_ID}&custom={CUSTOM_DATA}&placement={PLACEMENT}&unit={AD_UNIT_ID}&amount={AMOUNT}&currency={CURRENCY}&token={EVENT_TOKEN}
```

- `{USER_ID}`: the publisher user id, set by the host with `AppLovinSdkSettings.setUserIdentifier` (Java), from
  `Config.user_id` or `Controller.setUserId`. URL-encoded, at most 8192 characters. Use the gk_auth account id or an
  opaque id; never a name or an email.
- `{CUSTOM_DATA}`: a publisher string passed at show time (`MaxRewardedAd.showAd(placement, customData, activity)`),
  which the host exposes as `Controller.show(format, placement, custom_data)`. URL-encoded, recommended under 8192
  characters. Use it to tie the callback to the request the game made (below).
- `{AMOUNT}` and `{CURRENCY}` come from the ad unit's configuration in the dashboard, not from the device.
- `{EVENT_ID}`: the id of this reward event.
- No signed header, shared-secret handshake or IP allowlist is documented. See "What the server must verify".

### Timing and retries

- Sent "soon after the ad completion", and may be delayed by a few minutes; do not block the player on it. The game
  shows the reward UI from the client event, and credits when the server's entitlement sync arrives (the same channel
  [store.md](store.md) uses for revocations).
- Not sent for test ads, only live ads, so the S2S path cannot be exercised with MAX test mode. Test the server with a
  hand-built request and the fake store's server in dev builds.
- Timeout: the request times out after five seconds without a response, and AppLovin retries the callback up to two
  times.
- **to-confirm:** which response codes count as success, the retry intervals, which failures trigger a retry, how duplicate
  callbacks are treated, the source IP ranges, and whether `{TS}` is the ad load time or the impression time (the page
  defines it as load time while describing it as an impression timestamp for delays).

### What the server must verify

1. **The token.** `{EVENT_TOKEN}` is documented as `sha1(EVENT_ID + EventKey)` where the Event Key is in the AppLovin
   dashboard (Account > General > Keys). The server recomputes it with its own copy of the key and compares in constant
   time. `{EVENT_TOKEN_ALL}` is documented as `sha256` over all other macros, alphabetically and URL-decoded, plus the
   Event Key (with `{EVENT_TOKEN}` left out of that string when both are in the URL); use it too when the exact
   concatenation has been confirmed (**to-confirm**: byte-exact format of that string). SHA-1 is weak; the token only
   proves the request came from someone holding the key, so keep the key on the server and rotate it when it leaks.
2. **Idempotency on `{EVENT_ID}`.** Store every accepted event id and grant at most once per id. AppLovin retries and
   the documentation says nothing about duplicates.
3. **The request the player made.** The game puts an opaque, server-issued, single-use nonce in `custom_data` (the server
   hands it out when the player taps "watch ad", binds it to the account and the placement and gives it a short life).
   The callback grants only when `{CUSTOM_DATA}` is a live nonce of `{USER_ID}`; that blocks a reward with no request
   behind it and a callback replayed against another account. An unknown or used nonce is acknowledged and not granted.
4. **The reward from the server's table.** Grant by placement and ad unit from the server's own configuration. Treat
   `{AMOUNT}` as information to log; never let a query value choose the grant.
5. **Rate limits.** Cap grants per account per day per placement.
6. **The account.** `{USER_ID}` must match an existing account. It is device-supplied before it reaches AppLovin, so it is
   a claim; the nonce in step 3 is what binds the grant to a session the server authenticated.

Respond `200` quickly (the five second timeout) after verification and an idempotent record, including for
duplicates; do the grant work after responding or in the same transaction if it is fast. **to-confirm:** the success
code AppLovin expects.

### Threat notes

| Threat | Defence |
|---|---|
| Forged client reward event | The client event never grants; only the S2S callback does. |
| Forged S2S request | The token check with the server-held Event Key; the nonce check; HTTPS only. |
| Replayed callback | Idempotency on `{EVENT_ID}`; single-use nonce. |
| Callback for another account | `{USER_ID}` must own the nonce. |
| Key leak | Rotate the Event Key in the dashboard; the server accepts only the current key (a short overlap is the server's choice). |
| Server outage | AppLovin retries twice, then drops; the player may lose a reward. Accept this, or let the player re-watch. |

## Consent

MAX's Terms and Privacy Policy flow handles consent, and Google's User Messaging Platform (UMP) form is its CMP for GDPR
users. Documentation:

- <https://support.applovin.com/en/max/android/overview/terms-and-privacy-policy-flow>
- <https://support.applovin.com/en/max/android/overview/integration>
- <https://support.applovin.com/en/android/ad-formats/rewarded-ads/>

What GabKit does, in order (`GkAds.initNow`, `ads.Controller`):

1. The game calls `Controller.init(config)` with the SDK key, ad unit ids and the privacy policy URL (and terms URL) from
   its build or config. `validate` refuses an empty key, an empty privacy policy URL or no ad unit before anything runs.
2. Before `initialize`, the glue enables the Terms and Privacy flow (`AppLovinTermsAndPrivacyPolicyFlowSettings`) with
   the URLs, because MAX requires the flow configured before initialization and requires a privacy policy URL. Debug
   geography and the GDPR alert are set only from the config (testing).
3. `AppLovinSdk.initialize` runs. During it the SDK shows the flow when it applies: the Terms and Privacy Policy dialog,
   and for GDPR users the UMP form. The SDK's init callback fires after the player finished.
4. Only then does the glue push `ready` (geography, consent dialog state, test mode, whether a CMP is supported). The
   controller does not issue a load before `ready`: `want` before that only records the wish, and `load` calls from
   outside answer `load_failed` "not initialized". No ad request leaves the device before consent.
5. After `ready`, `want(format)` loads, and the controller keeps one ad per wanted format loaded.
6. **Privacy options.** `Controller.showPrivacyOptions` calls `showCmpForExistingUser`. AppLovin's page says to offer it
   to existing users in GDPR regions (a settings entry such as "Manage Existing Privacy Settings"), checked with
   `getConsentFlowUserGeography()` returning `GDPR`, and that calling it resets the user's existing consent. So
   `ready.privacy_options_available` is true only when a CMP is supported **and** the geography is GDPR, and the glue
   refuses the call otherwise. `privacy_options_done` reports the result. MAX's mediation debugger (`showDebugger`) is for dev builds.
7. **Test mode.** Put the advertising id of a test device in `ads-test-device-ids` (comma separated; MAX logs the device's advertising id in logcat on the first request
   with verbose logging on, **to-confirm**) to get test ads there. S2S callbacks are not sent for test ads (above).

**Google UMP needs the AdMob app.** The UMP SDK shows the message created for your AdMob application, so the manifest
needs the AdMob app id as `com.google.android.gms.ads.APPLICATION_ID` meta-data (format
`ca-app-pub-xxxxxxxxxxxxxxxx~yyyyyyyyyy`, per <https://developers.google.com/admob/android/privacy>) and the GDPR
message must be created and published on the AdMob dashboard for MAX to display it (per AppLovin's Terms and Privacy
Policy flow page: target "Everywhere", add your ad partners, publish). `.glue.admob_app_id` writes the meta-data
(through a string resource); `Glue.ads` without it fails the build. A game that uses the AdMob mediation adapter must not
declare `APPLICATION_ID` itself (two declarations fail manifest merging): set `.glue.admob_app_id` and nothing else. AppLovin's page does not mention the meta-data
and Google's page does not say whether it is mandatory or what a wrong one does (**to-confirm**); GabKit requires it
because UMP reads the message from that app id. Owner steps: [host.md](host.md) "Owner steps".

**to-confirm** (checked against AppLovin at integration time, not by this repository):

- The exact UMP behaviour in the player's region; use `ads-debug-gdpr` to force the GDPR flow outside the EU.
- Age-restricted audiences: whether MAX needs its age-restricted-user setting for the game's audience is a product and legal decision, not made here.
- The SDK key placement: AppLovin 13.x takes the key in `AppLovinSdkInitializationConfiguration.builder`, so GabKit
  passes it at runtime from the build option instead of a manifest `meta-data` entry.

## Load retry and backoff

A failed load schedules the next one after `2^min(6, attempt)` seconds (1, 2, 4 ... 64 s), AppLovin's documented
formula; a success resets the attempt count. The delay runs on the controller's clock (`update(now_ms)`), so a paused
game does not hammer the network. A load that fails because the build has no ad unit for the format (code -3) is final: the controller reports
`load_failed` with `retry_in_ms = 0` once and never loads that format again.

## Event order: closed and rewarded

`closed.rewarded` says whether a reward event arrived before the ad closed. The SDK can deliver the reward callback
after the hidden callback in rare cases; the controller then emits `rewarded` after `closed`, with `closed.rewarded`
false. A game that shows "no reward" on `closed` must tolerate a late `rewarded` (or ignore the client event, which is
UI only: grant on the S2S callback).

## Revenue

Each paid impression arrives as `Event.revenue` (`format`, `revenue` in USD as `f64`, `network`, `ad_unit`, `placement`,
`precision`), from MAX's `MaxAdRevenueListener` on both ad objects, after the ad shows. MAX reports -1 when the revenue
is unknown; a record whose revenue is NaN or infinite is dropped. With the Firebase glue the Java side also logs
Firebase's `ad_impression` (analytics.md "Ad revenue"), skipping unknown, NaN and infinite revenue. New after 0.1.0, and
breaking for an exhaustive `switch` over `Event` (migrations/0.2.0.md).
The fake reports one when `Fake.paid_revenue` is set.

## Audio

While a rewarded or interstitial ad is displayed the controller calls the game's `AudioHook.set_paused(true)` (the
audio mixer's `pause`) and `set_paused(false)` when the ad closes or fails to display. The hook is the game's, so a game
with its own audio policy overrides it.

## Fake backend

Desktop builds and tests use `ads.Fake`: `load_script` (fill or no fill per load), `show_script` (reward, skip, display
failure), `hold_close` and `release` (keep an ad up, to check that audio stays paused) and a scripted init failure.
The demo (`zig build store-demo`, agent command `fake_ads`, flag `--fake-ads=`) drives it. Headless tests:
`host/tests/ads.zig`.
