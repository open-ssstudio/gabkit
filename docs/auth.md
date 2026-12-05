# gk_auth: account auth protocol core

`src/auth/` (`gk_auth`, port-catalog E1). A protocol core with **no I/O**: it builds HTTP request descriptors for the game
server's account routes, interprets the responses, runs the session state machine and PKCE for browser sign-in, and
hands credential bytes to the platform's keystore. It imports only `std`, never SDL or a platform SDK, allocates nothing
after `init`, reads no clock (the caller passes `now`, monotonic milliseconds) and draws no randomness (the host passes
CSPRNG bytes; GabKit `Rng` is for deterministic gameplay and is predictable by design, never for secrets).

Not a port of GabCore `Core/Server`. That module is an HTTP client (Best HTTP, which skipped TLS certificate validation:
finding F1), a PKCE-less implicit flow, password flows and 2.8k lines of AccountCenter UI. The Zig design keeps what a
mobile game needs: guest accounts, platform identities (Play Games, Game Center), browser sign-in, rotating refresh tokens,
real sign-out and account deletion. The `CasErr` codes that remain are mapped into [`AuthError`](#error-set). Password and
email flows are not built; the AccountCenter UI is the game's.

## Wiring

```text
 game ── signInGuest / signInWithIdentity / beginBrowserFlow / link / signOut ──▶ ┌─────────┐ ──▶ Request (route, headers, body)
 network layer ◀──────────────── nextRequest(buf, now) ───────────────────────── │ Session │ ◀── onResponse(id, status, body, now)
 game requests ── authHeader(buf, now) ──▶ ready(Bearer ...) | wait | unauthenticated │         │ ──▶ Command (host: Keystore, browser)
 host ── onCredential(bytes) / onRedirect(url) ─────────────────────────────────▶ └─────────┘ ──▶ Event (game)
```

```zig
const auth = gabkit.auth;
const Sess = auth.Session(.{});                      // capacities are comptime
var s: *Sess = try gpa.create(Sess);                 // ~39 KiB: heap or a global, never the stack
s.initInPlace(.{
    .platform = .android, .app_version = "1.4.2",
    .authorize_url = "https://api.example.com/v1/auth/oauth/authorize",
    .client_id = "game-android", .redirect_uri = "com.example.game:/oauth",
});
s.start();                                           // emits load_credential
// every frame
s.tick(now);
while (s.nextCommand()) |cmd| switch (cmd) {
    .load_credential => s.onCredential(keystore.read(), now),        // opaque bytes or null
    .store_credential => |blob| keystore.write(blob.reveal()),       // opaque bytes
    .clear_credential => keystore.delete(),
    .open_browser => |url| host.openBrowser(url.slice()),            // then s.onRedirect(redirect_url, now)
};
var buf: [4096]u8 = undefined;                       // body + Authorization value
while (try s.nextRequest(&buf, now)) |req|           // network layer
    net.send(req.id, req.route, req.body.bytes(), req.headerSlice());   // header.value() reads a Hidden; then s.onResponse(req.id, status, resp, now)
while (s.nextEvent()) |ev| ...;
// the game's own requests:
switch (try s.authHeader(&hdr, now)) { .ready => |h| attach(h.bytes()), .wait => hold(), .unauthenticated => signInScreen() }
// keep h.generation with the request; if the server answers it with 401 although the header was ready: s.onUnauthorized(h.generation, now)
```

**The clock.** Every `now` is the caller's monotonic milliseconds, and it **must keep counting while the device is
suspended or the app is backgrounded**: `CLOCK_BOOTTIME` (`clock_gettime`), `SystemClock.elapsedRealtime()` on Android,
`mach_continuous_time()` on iOS. `CLOCK_MONOTONIC`, `System.nanoTime()` and `mach_absolute_time()` stop in sleep, so a token
that expired while the phone slept would still look fresh on wake. As a second guard, call `onUnauthorized(generation, now)` on any
401 from the game's own requests, with the `generation` of the `Ready` header that request carried: it marks the access
token unusable (`authHeader` answers `wait`) and queues the single-flight refresh, so a wrong clock costs one round trip,
not a broken session. A 401 for a token a refresh has already replaced (the request was in flight meanwhile) is ignored by
the generation, so late 401s never throw a fresh token away. It is ignored when signed out. `Ready` holds the header as a
`Hidden` slice: `bytes()` reads it, `{any}` prints no bytes.

`view()` is the source of truth (`SessionView`: state, account id, guest, linked providers, expiry, `can_resume_guest`,
`browser_flow_active`, `store_account_token`); events are conveniences and can be dropped if the queue is full (`stats.dropped_events`).

## Session state machine

```text
                  signInGuest / signInWithIdentity / resumeGuest / browser redirect
 signed_out ───────────────────────────────────────────────────────────▶ signing_in ──ok──▶ signed_in
     ▲  ▲                                          failure: back to the state it left ◀──┘        │ │
     │  │                       (signed_out or expired)                         token inside skew  │ │ signOut / deletion
     │  └── signOut / deletion ok (from any state, wipes everything) ◀──────────────────────────────┼─┘
     │                                                                                            ▼
     │                                    transient failure: backoff, retry      ┌── refreshing ◀───┘ (single flight)
     │                                                 ▲                         │
     │                                                 └─────────────────────────┤ ok: rotate tokens, signed_in
     │                                                                           │
   expired ◀── refresh answered 401 (`refresh_rejected` / `unauthorized`), or no refresh token ──┘
     │  guest secret held: resumeGuest() ──▶ signing_in
```

- **Expiry** is `now_at_send + expires_in_s` from the server, counted from when the request left (a slow response never
  makes a token look younger). The access token is fresh until `refresh_skew_ms` (60 s) before expiry. Lifetimes over 30
  days are clamped; zero or missing is `bad_response`.
- **Single-flight refresh.** There is one refresh slot. `tick`, `nextRequest` and `authHeader` all start it when needed and
  none starts a second. While it runs, a stale-but-valid token is still handed out; past real expiry `authHeader` answers
  `wait` and authorised ops are held until the new token arrives.
- **Refresh failures.** Only the server saying the token is dead ends the session: a 401 or an explicit
  `refresh_rejected` / `unauthorized` error. Everything else (transport, 404 from a mis-deployed route, a captive-portal HTML
  page, 429, 5xx, an unreadable or unknown error body) retries forever with capped backoff (2 s doubling to 60 s) and
  emits a `failed` event each time, so a deployment fault never logs every player out. When the token is dead the session
  becomes `expired`, `session_expired` fires, requests that carried the old bearer (link challenge, link, deletion) and the
  link nonce are dropped (their ops fail `unauthorized`), and the credential is cleared, except a guest's secret, which is
  kept so `resumeGuest` can sign back in to the same account. Never serve a 401 for anything but an unusable token.
- **A browser link ends with its session.** `expire()` and an account change also drop a pending browser link (its
  `open_browser` URL, state, verifier and nonce): a redirect that arrives after another account signed in fails
  `flow_expired` and sends nothing.
- **Rotation and reuse detection.** Refresh tokens rotate, so a response lost in transit (the app dies between the
  server rotating and the device saving) leaves the device holding a token the server already retired, which reuse
  detection then reads as theft. The server **must keep a short grace window** (a minute or two) in which the
  *previous* token returns the **same rotated pair** again instead of revoking the family. The host **must persist
  `store_credential` before it acts on the new session** (before it sends the next request with the new access token);
  the command is queued ahead of `signed_in` and `refreshed` for that reason.
- **Timeouts.** A request with no answer after `request_timeout_ms` (30 s) counts as a transport failure.
- **Sign-out** is local and immediate: all in-flight work is dropped, every secret is zeroed, `clear_credential` is
  emitted, and `signed_out` fires. The server-side revoke (`/v1/auth/signout` with the refresh token, fixing GabCore
  finding F3, where logout never revoked a 365-day token) runs in the background, retried up to `revoke_attempts` (3) times
  while the process lives. A second sign-out while an earlier revoke is still on the wire or waiting does **not**
  replace it: revokes queue FIFO (`Options.max_pending_revokes`, 3; when full the oldest waiting one is dropped). Signing out of a guest account with no linked identity abandons it: confirm with the player first.
- **Deletion** (`requestDeletion`) needs a session, sends the account id as confirmation, and on success wipes like
  sign-out and emits `deletion_requested{delete_after_s}` then `signed_out`.

## Browser sign-in (OAuth authorization code with PKCE)

For Google and Apple on any platform. The game server is the authorization server the app talks to; it brokers to the
provider.

1. `beginBrowserFlow(.google, &entropy, now)`. `entropy` is **48 bytes from the host CSPRNG** (`SecureRandom`,
   `SecRandomCopyBytes`); the first 32 become the code verifier (base64url, 43 chars), the last 16 the `state` (22 chars).
   The buffer is zeroed before the call returns, also on error.
2. The host gets `open_browser{url}`: `authorize_url?response_type=code&client_id=..&redirect_uri=..&provider=..&state=..&code_challenge=BASE64URL(SHA256(verifier))&code_challenge_method=S256`
   (percent-encoded). Use ASWebAuthenticationSession or a Custom Tab, never an embedded WebView. The verifier never
   leaves the device until the token exchange.
3. The app's registered redirect comes back; the host calls `onRedirect(url, now)` with the **full URL**.
   - The part before `?` and `#` must equal `redirect_uri` exactly; anything else, including a bare query string, is
     ignored and the flow stays open (another app, or noise).
   - **The flow is single use**: the first redirect that gets as far as the state check spends it, success or not.
   - The `state` is compared in constant time; missing or wrong is `state_mismatch` and the flow is gone (an attacker who
     fires a forged redirect at the app can only cancel the attempt, never complete it).
   - `error=` from the provider is `verification_failed`. A flow older than `browser_flow_ttl_ms` (10 min) is `flow_expired`
     (checked on `tick` and on the redirect).
4. On success the core queues `POST /v1/auth/oauth/token` with `code`, `code_verifier`, `redirect_uri`, `provider`. The server
   checks that `SHA256(code_verifier)` equals the `code_challenge` it stored when it issued the code, and that the code is
   unused and unexpired.

### Linking through the browser (signed-in players)

`beginBrowserLink(provider, &entropy, now)` is the same flow for a player who already has a session, to link a Google or
Apple identity. It needs a live link challenge (`requestLinkChallenge`, wait for `link_challenge_ready`; otherwise
`WrongState`). The challenge nonce is added to the authorization URL as `&nonce=` and the token exchange, and used up;
on the redirect the core queues `POST /v1/auth/link` (bearer) with `{"v":1,"method":"oauth","provider":..,"code":..,
"code_verifier":..,"redirect_uri":..,"nonce":..}` instead of a sign-in, and the result is a `linked` event. The server
passes the nonce to the provider as the OIDC `nonce` (Sign in with Apple and Google both echo it into the identity
token), then checks the claim against the challenge it issued to this session.

## Platform identities

`signInWithIdentity` and `link` take a `PlatformIdentity`:

- **Play Games:** `.play_games = .{ .server_auth_code }` from `requestServerSideAccess`.
- **Game Center:** `.game_center = .{ team_player_id, bundle_id, public_key_url, signature, salt, timestamp_ms }` from
  `fetchItems(forIdentityVerificationSignature:)`.

`link` binds the identity to the signed-in account. `requestLinkChallenge(provider)` asks the server for a single-use
challenge nonce tied to this session; `link_challenge_ready` fires, `linkNonce()` returns it, and the next `link` sends it
once and clears it. **What the nonce does and does not bind** (GabCore finding F5, only partly fixable): it is bound into
the provider's signed material only where the provider takes one. In the **browser link flow** (above) it goes to Google and
Apple, which sign it into the identity token. It is **not** bound into a Play Games server auth code or a Game Center
signature (neither carries a nonce field), so for those two the server's own checks are the defence, and they are required:

- Play Games: the server auth code is single use (Google enforces it; the server must also not accept the same code twice),
  and the player id comes from the server-side exchange.
- Game Center: a timestamp fresh within minutes and a replay cache keyed by `salt` plus signature.
- Everywhere: a link request needs the bearer of the session being linked, the challenge nonce is consumed once and
  expires, and an identity already tied to another account is `account_already_linked`, never merged.

## Wire contract

JSON, UTF-8, `v: 1`, all POST, default routes in `Config.routes`. Authorised routes carry `Authorization: Bearer <access>`
(a header marked `secret` in the descriptor); every request has `Content-Type: application/json`.

| Op | Route | Auth | Body |
|---|---|---|---|
| guest | `/v1/auth/guest` | none | `{"v":1,"platform":"android","device_id":"...","app_version":"1.0.0"}` |
| sign_in (guest) | `/v1/auth/signin` | none | `{"v":1,"method":"guest","account_id":"acc-1","guest_secret":"..."}` |
| sign_in (Play Games) | `/v1/auth/signin` | none | `{"v":1,"method":"play_games","server_auth_code":"4/abc"}` |
| sign_in (Game Center) | `/v1/auth/signin` | none | `{"v":1,"method":"game_center","team_player_id":"T:abc","bundle_id":"..","public_key_url":"https://static.gc.apple.com/public-key/gc-prod-4.cer","signature":"<b64>","salt":"<b64>","timestamp_ms":1700000000123}` |
| oauth_token | `/v1/auth/oauth/token` | none | `{"v":1,"provider":"google","code":"..","code_verifier":"..","redirect_uri":"com.example.game:/oauth"}` |
| refresh | `/v1/auth/refresh` | none | `{"v":1,"refresh_token":"..."}` |
| link_challenge | `/v1/auth/link/challenge` | bearer | `{"v":1,"provider":"game_center"}` |
| link | `/v1/auth/link` | bearer | the sign-in identity body plus optional `"nonce":"..."` |
| sign_out | `/v1/auth/signout` | none | `{"v":1,"refresh_token":"..."}` |
| delete_account | `/v1/auth/delete` | bearer | `{"v":1,"confirm":"<account id>"}` |

Session response (guest, sign_in, oauth_token, refresh), HTTP 2xx:

```json
{"v":1,"account_id":"acc-1","access_token":"...","refresh_token":"...","expires_in_s":900,"guest":true,
 "guest_secret":"...","linked":["play_games"]}
```

`account_id`, `access_token`, `refresh_token` and `expires_in_s` (at least 1) are required; `guest_secret` appears only
when a guest account is created; `linked` replaces the linked set when present. A refresh must return the same
`account_id`. Refresh tokens rotate: store and use the new one.

Other successes: link challenge `{"v":1,"nonce":"..","expires_in_s":300}`; link `{"v":1,"status":"linked","provider":"play_games","linked":["play_games"]}`;
delete `{"v":1,"status":"scheduled","delete_after_s":2592000}`; sign_out any 2xx.

Errors, any non-2xx: `{"error":"account_already_linked","msg":"human text","context":{}}` (`CasErr`'s shape). Mapping, in order:
status 0 or 408 `network`; 429 `rate_limited`; 5xx `server_unavailable`; then a recognised `error` code; then 401
`unauthorized`; other 4xx `bad_request`; anything else `bad_response`. The client never takes `wrong_state` or `busy` from
the wire.

### Error set

| `AuthError` | Meaning | GabCore `AuthenticationErrorType` |
|---|---|---|
| `network` | transport failure or timeout | n/a |
| `server_unavailable` | 5xx | n/a |
| `rate_limited` | 429 | n/a |
| `unauthorized` | credentials or session not accepted | `Unauthorized`, `TokenVerificationFailed` |
| `refresh_rejected` | refresh token unknown, revoked, expired or reused | n/a (new) |
| `verification_failed` | platform identity or OAuth proof did not verify | `OAuthVerificationFailed` |
| `account_already_linked` | identity belongs to another account | `OAuthAccountAlreadyLinked` |
| `provider_already_linked` | this account already has a provider of that kind | `OAuthProviderAlreadyLinked` |
| `unsupported_provider` | | `UnsupportedOAuthProvider` |
| `state_mismatch` | redirect `state` differs from the issued one | `OAuthStateMismatch` |
| `flow_expired` | browser flow timed out or was already used | `FlowExpiredOrNotFound` |
| `bad_request` | other 4xx | n/a |
| `bad_response` | unparseable or protocol-breaking reply | n/a |
| `wrong_state`, `busy` | client side: the call does not fit the session state, or the op is already queued | n/a |

Dropped from GabCore (no password or email flows): `EmailAlreadyTaken`, `UsernameOrPasswordIncorrect`,
`EmailOrPasswordIncorrect`, `AccountPasswordNotSet`, the password and username errors, `CannotUnlinkOnlyAuthMethod`,
`OAuthProviderNotLinked` (no unlink op in v1).

## Credentials and secrets

- **The credential store stays in the platform.** The core emits `store_credential` with opaque bytes (currently JSON:
  account id, refresh token, guest secret, guest flag, store account token; at most 2048 bytes) for Android Keystore-wrapped storage or the iOS
  Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, no iCloud sync), and `load_credential` /
  `clear_credential`. Treat the bytes as opaque: the format may change; an unreadable blob clears itself.
- **No sign-in before the credential is answered.** After `start()` the session waits for `onCredential` (`credentialPending()`
  is true). Until then `signInGuest`, `resumeGuest`, `signInWithIdentity` and `beginBrowserFlow` return `WrongState`: the
  stored credential may be a session or an unlinked guest account that a new sign-up would overwrite. Wait for the `loaded`
  event. A host that cannot read its store right now must keep the `load_credential` command pending and retry; answering
  `onCredential(null)` means "nothing is stored" and nothing else. A late `onCredential` never replaces a session that is
  already running (it reports `loaded` with the current state). A session that never called `start` has no such wait.
- **Secrets never appear in views or events.** Tokens, the verifier, the guest secret and request bodies live in
  `Secret(N)` buffers that format as `<redacted>` and are zeroed (`std.crypto.secureZero`) on sign-out, expiry and when an op
  ends. `Request` formats as a summary: route, body length, header names, `<redacted>` for `Authorization`. `Secret`,
  `Hidden` (request bodies and header values) and the `store_credential` payload also print as `.{ ... }` under `{any}`,
  never as bytes. **Hard rule: do not log requests, bodies, headers, responses or credential blobs at all**, with `{f}`,
  `{any}` or by hand; log the op kind and the status. `SessionView` has no token fields: its `store_account_token` is an
  opaque identifier the server issued for the stores, not a credential.
- Header values marked `secret` and response bodies carry tokens: the network layer must not log them. Response scratch is
  zeroed after parsing; the caller's own response buffer is the caller's to clear.
- **The save-signing key is not a credential.** It is a separate entry in the same platform storage (`Credentials.loadSaveKey`,
  [host.md](host.md) "Save signing key"): `store_credential`, `clear_credential` and sign-out never read, write or delete it, and
  the session entry's alias and file are unchanged. It only detects edits to local saves ([formats/save.md](formats/save.md)); it is
  not an account secret and the server never sees it. Cloud saves are uploaded unsigned and the server validates them.
- **Constant-time compare** (`auth.constantTimeEql`) for the OAuth `state`.

## What the server must verify

1. **Guest accounts.** `device_id` is a hint, not an identity; the guest secret is a 256-bit random value, stored only as
   a hash server-side, returned once. Rate-limit guest creation per IP and device to stop account farming.
2. **Platform identities.** Play Games: exchange the `server_auth_code` server-side with the OAuth client secret, then
   read the player id from the Play Games API; never accept a client-supplied player id. Game Center: require
   `public_key_url` to be https on `*.gc.apple.com`, download and cache the certificate and validate its chain to Apple,
   verify the signature over `teamPlayerID + bundleID + big-endian uint64(timestamp) + salt`, check the bundle id,
   a fresh timestamp (minutes, not days) and refuse a repeated `salt`/signature (replay cache). Apple Sign In: verify the
   identity token and the `nonce` claim against the issued challenge.
3. **Link conflicts.** Linking an identity already tied to another account is `account_already_linked`; do not merge
   silently. Consume link nonces once and expire them.
4. **Tokens.** Short access tokens (minutes), opaque or JWT. Refresh tokens are rotating and single use: a reused one
   revokes the whole family (theft detection) and answers 401 `refresh_rejected`, **except** inside a short grace window
   after a rotation (see Rotation and reuse detection), where the previous token returns the same new pair. Hash refresh
   tokens at rest.
   `signout` revokes the presented refresh token; `delete` revokes all.
5. **Browser flow.** Issue one-time, short-lived codes bound to `state`, `redirect_uri` and the S256 `code_challenge`;
   require the exact registered `redirect_uri`; check `code_verifier` at the token exchange. For a link, also require the
   challenge `nonce` and match it to the provider's identity-token claim.
5a. **Store account token.** Generate an opaque random `store_account_token` per account (a UUID: App Store
   `appAccountToken` must be one), return it in every session response (it may be omitted from a refresh, the client keeps
   it) and use it to find the owner of a store receipt ([store.md](store.md)). It must not be PII or the account id: on
   Play it travels to Google as `obfuscatedAccountId` (at most 64 characters). A malformed value never fails the session
   (a failed refresh response would discard the rotated token pair, and retrying the retired one trips reuse detection):
   the client applies the rest, keeps any token it already had, counts `stats.bad_store_tokens` and emits
   `store_account_token_rejected`. With no token, `gk_store` refuses `beginPurchase` (`MissingAccountToken`), so watch the
   event in server-side health checks.
6. **Account deletion** is scheduled with a grace period, reversible by signing in during it, and removes personal data
   afterwards (store policies require in-app deletion).
7. **Transport.** TLS with full certificate validation at the network layer (GabCore finding F1); consider pinning.
   Rate-limit every auth route; avoid account-enumeration differences in errors.
8. **Never log** tokens, codes, verifiers, signatures or guest secrets.

## Threat notes

| Threat | Defence |
|---|---|
| Token theft from the device | Tokens only in memory and Keystore/Keychain, zeroed on sign-out; short access tokens; rotating refresh with reuse detection; device-local, non-synced Keychain item. |
| Token in logs | `Secret`/`Request` redaction; `SessionView` has no token fields; the network layer must not log headers marked `secret`. |
| Authorization-code interception (custom scheme hijack) | PKCE S256: the stolen code is useless without the verifier, which never leaves the app until the exchange. |
| Forged or replayed redirect | Constant-time `state` check, single-use flows, ten-minute expiry, exact redirect base check. |
| CSRF on the redirect | `state` bound to the flow. |
| MITM | TLS validation in the network layer (GabCore F1); bearer tokens are short-lived; sign-in material is single use. |
| Weak randomness | PKCE and state bytes come from the host CSPRNG; the core cannot judge entropy quality, so the host must pass real CSPRNG bytes. It never uses `Rng`. |
| Logout that does not log out | Local wipe at once plus server revoke with bounded retries (F3). If the app dies before the revoke lands, the refresh token lives until it expires: keep its lifetime moderate. |
| Linking confusion or takeover | Server challenge nonce (bound by Google and Apple in the browser link flow; Play and Game Center rely on single-use codes, timestamp and replay checks), conflict errors, no silent merges (F5, partly). |
| Access token that outlives its expiry unseen (device slept, clock disagreement) | `now` includes suspend time; `onUnauthorized` forces a refresh on any 401. |
| Stale link or deletion request sent under another account | `expire()` and an account change drop bearer ops and the link nonce. |
| Client-side tampering | The client decides nothing about identity; every claim is verified server-side. |

## Capacities and costs

`Options` (compile time): `token_bytes` 1536, `op_body_bytes` 2048, `max_events` 16, `max_pending_revokes` 3, `scratch_bytes`
8 KiB. About 39 KiB for the defaults, all inside the `Session` value; the module takes no allocator. Do not put the session on
the stack: allocate it once or keep it in a global and call `initInPlace(config)` (`init` returns the value and copies it). One request slot per operation kind, so
at most one of each is queued or in flight (`Busy` otherwise).

Not in this module: HTTP itself and TLS, the keystore, the browser, the platform identity SDKs, the account UI, password
and email flows.
