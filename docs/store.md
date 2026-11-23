# gk_store: the in-app purchase order coordinator

`src/store/` (`gk_store`, port-catalog E2). A state machine with **no I/O**: the host's store glue and the game's network
layer feed it events, and it hands back commands for the host, validation requests for the network layer, and events for
the game. It imports only `std`, never SDL or a platform SDK, allocates nothing after `init`, and reads no clock: the
caller passes `now` (monotonic milliseconds) into every call.

**Invariant: the client never grants an entitlement.** Every purchase goes store result, server validation, finish
(consume or acknowledge) in the store, then a `granted` event that carries the grants **as the server reported them**.
Nothing else produces a grant.

Not a port of GabCore `Core/IAP`. That module is a wrapper around Unity Purchasing; the Zig design is the coordinator
alone, with the host binding Play Billing or StoreKit 2 (see resss02 technical doc §16).

## Wiring

```text
 player ── beginPurchase ──▶ ┌─────────────┐ ── HostCommand ──▶ host store glue (Play Billing / StoreKit 2)
                             │ Coordinator │ ◀─ StoreResult ──  (callbacks only enqueue; the game thread feeds them in)
 network layer ◀─ NetRequest ┤             │
               ── response ─▶│             │ ── Event ──▶ game (UI, entitlement cache, analytics)
 server revocation ─────────▶└─────────────┘
 save ◀── save()/takeDirty() ── pending-order table ── load() ──▶
```

Each frame: `tick(now)`, drain `nextCommand()`, `nextRequest(buf, now)` and `nextEvent()`.

```zig
const store = gabkit.store;
const Coord = store.Coordinator(.{});            // capacities are comptime: orders, queues, payload and scratch bytes
const catalog = [_]store.Product{
    .{ .id = "gems_100", .kind = .consumable },
    .{ .id = "comfort_club", .kind = .subscription },
};
var c: *Coord = try gpa.create(Coord);           // ~176 KB: heap or a global, never the stack (see Capacities)
c.initInPlace(.{ .platform = .google_play, .package_name = "com.example.game", .query_lists_pending = true }, &catalog);

c.load(saved_bytes) catch {};                    // before startup; ignore on first run
c.startup(now);                                  // emits query_unfinished
try c.beginPurchase("gems_100", session.store_account_token, now);   // from gk_auth's SessionView, see below

while (c.nextCommand()) |cmd| switch (cmd) {     // host store glue
    .launch_purchase => |p| host.launch(p.product_id.slice(), p.account_token.slice()),
    .finish => |f| host.finish(f.transaction_id.slice(), f.mode),   // then c.onFinishResult(txn, ok, now)
    .query_unfinished => host.queryUnfinished(),                    // results via onStoreResult, then onUnfinishedDone(ok)
    .restore_purchases => host.restore(),                           // results via onStoreResult(.restore), then onRestoreDone
};
var body: [20 * 1024]u8 = undefined;             // payload (at most Options.payload_bytes, 16 KiB) + ~400 bytes
while (try c.nextRequest(&body, now)) |req|      // network layer: POST req.body to req.route with the session bearer
    net.send(req.id, req.route, req.body.bytes(), req.idempotency_key);  // then c.onValidationResponse(req.id, status, resp, now)
while (c.nextEvent()) |ev| switch (ev) { .granted => ..., .rejected => ..., ... };
if (c.takeDirty()) { var out: [Coord.max_save_bytes]u8 = undefined; save_blob(try c.save(&out)); }
```

All slices in commands and events point into the value you received (`Str(N)` buffers), so keep the command or event
variable alive while you use them. `NetRequest.body` and `idempotency_key` are valid until the next coordinator call.

**Receipts are sensitive.** `NetRequest.body` is a `Hidden` slice (`body.bytes()` reads it) and the order's receipt sits in a
`Secret`, so `{any}` and `{f}` of a request print no receipt bytes. Do not format a whole `Coordinator` or log request
bodies, response bodies or payloads anywhere; log the transaction id and the verdict.

### Host wiring per platform

`store.Host` (`host/src/store.zig`, [host.md](host.md) "Store host") runs the commands above on the platform store and
feeds the answers back; the game calls `pump(coord, now)` once a frame after `tick`.

| Platform | Backend | Notes |
|---|---|---|
| Android | Play Billing 8.x through `GkBilling` (opt-in `.glue.billing`) | `launch_purchase` passes the account token as `obfuscatedAccountId`; `acknowledged` comes from `Purchase.isAcknowledged`; `query_unfinished` queries INAPP and SUBS and ends with `onUnfinishedDone(ok)`; a failed query is `ok = false`. Set `query_lists_pending` for Google Play. |
| iOS | StoreKit 2 through `host/ios/GkStore.swift` | `appAccountToken` is the account token; the request carries `jwsRepresentation`. **unverified: iOS compile.** |
| Desktop, tests | `store.Fake` | Success, cancel, pending then approve or decline, failure, refund; chosen at run time. Never a production backend. |

The host re-queries unfinished transactions when the billing connection returns after a loss, and
`Host.onForeground(coord, now)` (call it on the foreground event) kicks stalled orders, re-queries and reloads prices.
The product spec the glue gets names the kind (`consumable`, `inapp` for a non-consumable, `subs`) because an
acknowledged consumable still has to be consumed. On iOS a transaction StoreKit marks unverified is sent with its JWS:
the server's verification of Apple's chain is the one that counts.

The glue answers the coordinator when the store is unreachable (a failed launch, `onUnfinishedDone(false)`) so no order
waits for a callback that will never come. Prices come from the store (`Host.catalog`: localized string, ISO currency,
micros); the coordinator never sees them.

### The account token

`beginPurchase`'s `account_token` is what the store signs into the receipt (Play `obfuscatedAccountId`, StoreKit
`appAccountToken`), and what lets the server tell whose purchase it is. It comes from the **server**: `gk_auth`'s session
response carries `store_account_token` and `SessionView.store_account_token` exposes it (it is also kept in the credential
blob, so it is known before the first refresh answers). Rules:

- The coordinator refuses an empty token (`error.MissingAccountToken`) unless `Config.allow_empty_account_token` is set
  (dev builds, or a game with its own binding). It refuses a malformed one (`error.InvalidAccountToken`): a UUID on the
  App Store (`appAccountToken` must be one), at most 64 printable characters on Play.
- The server must generate it as an opaque random value per account (a UUID works for both). On Play it must not be PII
  or the account id itself: Google rejects identifiers that look like personal data, and it travels through Google.
- Never derive it from the email, device id or any value the player can see.

## Inputs

| Call | From | Meaning |
|---|---|---|
| `startup(now)` | game, after `load` | Ask the host for unfinished transactions. |
| `beginPurchase(product, account_token, now)` | UI | Opens an order; `ProductBusy` if the product already has a live one (double tap), `UnknownProduct` if not in the catalog, `MissingAccountToken` / `InvalidAccountToken` (above). A deferred order the player abandoned is **replaced**, so an Ask to Buy that was never answered cannot lock the product. |
| `onStoreResult(StoreResult, now)` | host | `purchased` (needs `transaction_id` and `payload`), `pending`, `cancelled`, `failed` (with `StoreErrorKind` and the store's code). `origin` says where it came from. `acknowledged` (restore, unfinished and update results) says the store already shows it acknowledged: a non-consumable is then not acknowledged again, a consumable is still consumed. Only the result for the player's own `purchase` can free the order they started, whatever the error. An error (`InvalidResult`, `PayloadTooLarge`, `OrderTableFull`) means the result was refused: the matching order the player started is freed with a `failed{ invalid_result }` event (code 1, 2, 3), so the product is never stuck; a refused restore result makes `restore_finished.ok` false. The store keeps the transaction unfinished and it returns at the next query. |
| `onUnfinishedDone(ok, now)` | host | The unfinished query is complete (`ok`), or the store query itself failed (`!ok`: billing client disconnected, StoreKit error). On `!ok` nothing is swept (no `lost`, no deferred expiry: an incomplete answer proves nothing) and the next `startup` or `kick` sends a new query. No answer within `Config.store_query_timeout_ms` (60 s) counts as `!ok`; a late answer is ignored. `onRestoreDone` has the same timeout and reports `restore_finished{ ok = false }`. |
| `restore(now)`, `onRestoreDone(ok, now)` | UI, host | Restore purchases (iOS requires a button). |
| `onValidationResponse(id, http_status, body, now)` | network | Status 0 is a transport failure. |
| `onFinishResult(txn, ok, now)` | host | Report `ok` also when the transaction was already finished or is gone. |
| `onServerRevocation(Revocation, now)` | game | The server reported a refund or revocation (`wire.parseRevocation` reads its JSON). `error.QueueFull` means nothing was queued: drain events and call again, or the revocation is lost. |
| `kick(now)` | game | On foreground or sign-in: restart `stalled` orders and skip pending backoff. |
| `tick(now)` | game | Backoff timers, lost-response timeouts. |

`StoreResult.transaction_id` is the store's stable id for one transaction: Play `orderId` (or the purchase token when
there is none), App Store `transactionId`. Printable ASCII without spaces, at most 192 bytes. `payload` is what the
server verifies: the Play purchase token, or the StoreKit 2 signed transaction (JWS). A JWS carries Apple's certificate
chain (`x5c`) in its header and runs **about 6 to 8 KB**, so `Options.payload_bytes` defaults to 16 KiB; a payload over it
is `PayloadTooLarge` (refused as above). Size the request buffer for `payload_bytes` plus about 400 bytes.

`StoreResult.origin`: `purchase` (the player pressed buy), `unfinished` (from `query_unfinished`), `restore`,
`store_update` (Ask to Buy approval, promo code, a renewal, a purchase made outside the app). Unsolicited results simply
create an order, so nothing is lost when the app was not running.

## Order state machine

One order per open purchase, keyed by store transaction id. A product has at most one open order. Views:
`orderFor(product)`, `orderAt(i)`, `orderCount()` return `OrderView{ state, attempts, retry_at_ms, ... }`.

```text
beginPurchase
   │
launch_ready ──(launch_purchase command)──▶ launching ──cancelled/failed──▶ (freed, `cancelled`/`failed` event)
                                               │  ├─ pending ──▶ deferred ──cancelled/declined──▶ (freed)
                                               │  │                 │
                                               └──┴─ purchased ◀────┘ approved (arrives as `store_update`)
                                                        │
 load() ──▶ recovered ──store redelivers──▶ validate_ready ◀─────────── kick / backoff elapsed
                │                                │
                │ (not redelivered)        nextRequest()
                ├─ was deferred ▶ deferred       ▼
                └─ else ▶ freed + `lost`     validating ──retry / timeout──▶ validate_wait ──▶ validate_ready
                                                 │                              │ attempts ≥ max
                              valid ─────────────┤                              ▼
                              invalid (explicit) ┘                           stalled ──kick──▶
                                                 ▼
                                           finish_ready ──(finish command)──▶ finishing ──fail──▶ finish_wait ──▶ finish_ready
                                                 │                                │ ok
                                                 │  (restore origin skips finish) │
                                                 └───────────────▶ report_ready ◀┘
                                                                      │ event queue has room
                                                                      ▼
                                                        `granted` or `rejected` event, order freed
```

- **valid** makes finish mode `consume` (consumable) or `acknowledge` (non-consumable, subscription). A **final
  invalid** (`not_purchased`, `refunded`, `token_replayed`) makes it `discard_rejected` (see Finish modes). Any other
  `invalid` reason (`account_mismatch`, `bad_signature`, `product_mismatch`, `unsupported_platform`, `malformed`,
  `unknown`) may be a server or configuration fault, so the transaction is **never finished**: the order goes `stalled`
  with a `rejected{ final = false }` event and stays tracked and saved. `kick`, or the next start, asks the server again,
  so a server fix still grants a paid purchase.
- **Deferred** orders leave when the store resolves them (approved, declined) and also when it stops listing them: with
  `Config.query_lists_pending` (Play: `queryPurchasesAsync` returns pending purchases) a deferred order a completed
  unfinished query did not report is expired, and every deferred order is expired after `Config.deferred_max_age_ms`
  (default 3 days, caller clock, counted from this process; recovered orders count from the start-up query). Expiry emits
  `deferred_expired` and frees the product. Leave `query_lists_pending` off on iOS, where Ask to Buy results only arrive
  through `Transaction.updates`.
- The `granted` event is emitted **after** the store transaction is finished, never before. A full event queue holds the
  order in `report_ready` until there is room, so a grant is never dropped.
- Orders go `stalled` after `Backoff.max_attempts` failures (default 12; delay doubles from 2 s to 5 min) and stay
  tracked and saved. `kick` resets them.

## Idempotency and restarts

| Situation | Behaviour |
|---|---|
| Duplicate `purchased` callback for a known transaction | Ignored (counted in `stats.duplicates`), also while validating or finishing. |
| Same `purchased` after the order completed (flaky store redelivers a finished transaction) | A new order, validated again; the server answers `already_granted: true`, the game gets `granted{already_granted = true}`. Apply grants idempotently by `grant_id`. |
| Repeated or stale validation response, repeated finish result | Ignored (`stats.stale`). |
| App killed between "store said purchased" and "server granted" | The save holds the transaction id (state `recovered`). `startup` asks the store, which still has the unfinished transaction, and the normal path continues. |
| App killed after the server granted but before the store finish | Same: the order is recovered as unvalidated, the server validates again idempotently (`already_granted`), then finish and report. |
| Recovered order the store no longer returns | Dropped with a `lost` event, held until the event fits in the queue. **The game must refresh the player's state from the server on `lost`**: the usual cause is an app kill after the store finish but before the game applied and saved the grant (`granted` is emitted once, never repeated after a crash). |
| Deferred (Ask to Buy, slow payment) | Tracked as `deferred` and saved; kept across restarts even if the store does not list it, until approved, declined or failed. |
| `ITEM_ALREADY_OWNED` (`StoreErrorKind.already_owned`) | The `failed` event is emitted and a `query_unfinished` command recovers the unconsumed purchase. |
| Order table full (`OrderTableFull`) | The store keeps the transaction unfinished; it returns at the next query. Raise `Options.max_orders` if this ever happens. |
| Event queue full | Nothing that matters is dropped: a grant stays in `report_ready`, `lost`, `stalled` and non-final `rejected` events are owed until there is room, `onServerRevocation` returns `QueueFull`, and `query_unfinished` / `restore_purchases` wait for command-queue room (and a second `query_unfinished` waits for `onUnfinishedDone` of the first, so answer every query) (`restore_active` clears when `restore_finished` is emitted). Only the informational events (started, deferred, cancelled, failed, unknown_product) are dropped and counted in `stats.dropped_events`. Drain events every frame. |
| Restore orders | Not saved (the player can restore again). Finished like any order unless the result says `acknowledged`: Play refunds an unacknowledged purchase after 3 days, and a repeated finish on an acknowledged one is harmless (report `ok`). A rejected restore is never finished by the client, whatever the reason. |

Retry: delays come from `Backoff` and the caller's clock only (no jitter: the module has no randomness). A server
`retry_after_ms` hint can lengthen a delay, never shorten it, and is capped at `max_ms`. A validation request with no
answer after `Config.request_timeout_ms` (60 s) counts as a transport failure.

**Rejection needs an explicit server verdict.** A transport failure, 401, 429, 5xx, an unreadable body, a 404 from a
mis-deployed route, a response about another transaction or product: all of these only retry. A paid purchase is never
discarded because the server was down or misconfigured. And only a **final** verdict discards: see the finish modes.

## Finish modes

| `FinishMode` | When | Play Billing | StoreKit 2 |
|---|---|---|---|
| `consume` | server validated a consumable | `consumeAsync(purchaseToken)` | `transaction.finish()` |
| `acknowledge` | server validated a non-consumable or subscription | `acknowledgePurchase(purchaseToken)` within 3 days | `transaction.finish()` |
| `discard_rejected` | server gave a **final** verdict: `not_purchased`, `refunded`, `token_replayed` | do nothing (never acknowledge or consume), report the finish as done; Play refunds unacknowledged purchases after 3 days | `transaction.finish()` so it is not redelivered forever |

A transaction rejected for any other reason is never finished (see the state machine). After a final rejection the
transaction id goes into a small saved memory (`Options.max_rejected`, 8, oldest forgotten first): the store keeps
redelivering an unacknowledged Play purchase on every start for 3 days, and a remembered id is skipped without asking the
server again. **Play caveat:** until the store refunds it (up to 3 days) a rejected, unconsumed purchase still holds the
product, so buying it again can fail with `ITEM_ALREADY_OWNED`; show the `rejected` event's reason to the player.

Restored transactions (`origin = .restore`) are finished unless the store reports them as already acknowledged.

## Persistence

The pending-order table is a small versioned blob; the game stores it in its save (`gk_save` module data, as bytes).
Format: [formats/store-orders.md](formats/store-orders.md). Call `takeDirty()` after each batch of calls; when it is
true, `save(&buf)` and write it. `Coord.max_save_bytes` sizes the buffer. The blob holds **transaction ids and product
ids only**: no receipt payload, no grants, no account token. Version 2 adds the remembered rejected ids; `load` reads
versions 1 and 2, and it is all or nothing: on any error the coordinator is unchanged. After a restart the store supplies the payload again.
`load` rejects a wrong magic, version or CRC; the caller then starts with an empty table and `startup` still recovers
whatever the store holds.

## Wire contract with the game server

JSON, UTF-8, version `v: 1`. The network layer adds the player's session bearer (see [auth.md](auth.md)) and the
`Idempotency-Key` header (the transaction id), and POSTs `NetRequest.body` to `NetRequest.route` (default
`/v1/store/validate`, `Config.routes`).

Request (Google Play):

```json
{"v":1,"platform":"google_play","product_id":"gems_100","transaction_id":"GPA.3333-1111-2222-12345","kind":"consumable","origin":"purchase","package":"com.example.game","purchase_token":"opaque-purchase-token.AO39"}
```

Request (App Store, StoreKit 2):

```json
{"v":1,"platform":"app_store","product_id":"comfort_club","transaction_id":"2000000123456789","kind":"subscription","origin":"restore","signed_transaction":"eyJhbGciOiJFUzI1NiJ9.eyJ0IjoxfQ.c2ln"}
```

`kind` is `consumable`, `non_consumable` or `subscription`; `origin` is `purchase`, `unfinished`, `restore` or
`store_update`. The `fake` platform sends `fake_token` and exists only for dev builds. No account id is sent: the server
reads the account token from the signed receipt and compares it with the authenticated session (below).

Response, always HTTP 200 for a verdict:

```json
{"v":1,"status":"valid","transaction_id":"GPA.3333-1111-2222-12345","product_id":"gems_100","grant_id":"g-8f2c","already_granted":false,
 "entitlements":[{"id":"gems","quantity":100},{"id":"comfort_club","expires_at_ms":1893456000000}]}
{"v":1,"status":"invalid","reason":"token_replayed"}
{"v":1,"status":"retry","retry_after_ms":5000}
```

- `valid` needs `v: 1`, an HTTP 2xx, a non-empty `grant_id`, and **both** `transaction_id` and `product_id` present and
  exactly equal to the order's; anything less is a protocol fault (retry). At most 8 entitlements; `id` up to 48 bytes;
  `grant_id` up to 64.
  `grant_id` is the server's idempotency handle for the grant. Same transaction, same `grant_id`, `already_granted: true`
  on every later validation.
- `invalid` reasons: final ones `not_purchased`, `refunded`, `token_replayed`; the rest `bad_signature`,
  `account_mismatch`, `product_mismatch`, `malformed`, `unsupported_platform`, and anything unknown (`unknown`). It needs
  `v: 1` and is honoured only with a 200 or a 4xx other than 401, 408, 425, 429. Only the final reasons discard the
  transaction; use a non-final reason whenever the fault might be on the server's side.
- Everything else (0, 401, 408, 425, 429, 5xx, bodies that do not parse, `status: retry`, an unknown `v`) is a retry.
  `retry_after_ms` is read from any parseable body.

Refund or revocation, pushed to the game by whatever channel the server uses (entitlement sync, push, a poll) and handed
to `wire.parseRevocation` then `onServerRevocation`:

```json
{"v":1,"transaction_id":"GPA.3333-1111-2222-12345","product_id":"gems_100","reason":"refunded","entitlement_ids":["gems"]}
```

`reason`: `refunded`, `chargeback`, `subscription_expired`, `fraud`. The coordinator forwards it as a `revoked` event
and changes nothing else: the game removes the listed entitlements. An order still in flight reaches its own verdict
(`invalid`/`refunded`) from the server.

### What the server must verify

GabKit has no server code. The server (Rust, resss02's server lineage) owns all of this, and the client trusts none of it
to be checked locally:

1. **Authenticate the session first**, then validate. The request is the player's, never an anonymous one.
2. **Google Play.** Call the Play Developer API (`purchases.products.get` for in-app products, `purchases.subscriptionsv2.get`
   for subscriptions) with the `package`, `product_id` and `purchase_token` from the request, never trusting client-claimed
   product or kind. Require `purchaseState == PURCHASED` (reject pending, canceled), check `productId` equals the request
   and the product is in the server's catalog, check `consumptionState` and `acknowledgementState` to detect
   consumed or already-granted tokens, and compare `obfuscatedExternalAccountId` with the account the server derived for
   this session. For subscriptions also read expiry, auto-renew and `linkedPurchaseToken`.
3. **App Store.** Verify the JWS in `signed_transaction` against Apple's chain (header `x5c`: leaf, intermediate, Apple Root
   CA G3, ES256), or fetch the transaction from the App Store Server API with the transaction id and trust that response.
   Check `bundleId`, `productId`, `type`, `revocationDate` (reject revoked), `expiresDate` for subscriptions, and
   `appAccountToken` as in step 4. **The production server must accept `Sandbox` transactions.** Apple's App Review
   tests purchases against the sandbox of the production build, and a server that rejects them fails review. Validate
   against production and fall back to sandbox, record the environment, and make sandbox grants harmless (marked in the
   ledger, excluded from revenue, optionally limited to test accounts) rather than refusing them.
4. **Whose purchase is it.** Record the transaction id (Play: the purchase token; Apple: `originalTransactionId` for
   subscriptions) in a table with a unique constraint and the owning account. **The server credits the account bound in
   the signed receipt**, found by looking up the `obfuscatedExternalAccountId` / `appAccountToken` it issued as that
   account's `store_account_token`, **never the session's account just because it submitted first** (GabCore finding F6).
   - Receipt bound to the session's account: grant (step 5).
   - Receipt bound to **another** account (the player signed in to a different account after buying, or a receipt
     leaked): credit the bound account anyway, since the money was paid for it, and answer this session `valid` with
     empty `entitlements` and `already_granted: true` so the store transaction is finished and nothing is granted to the
     wrong account. Do not answer `invalid`: a non-final reason stalls the order, and a final one would discard a paid
     purchase.
   - Receipt already owned by another account in the ledger and not yet credited to the bound one: `token_replayed`.
     **Not for family sharing.** An App Store transaction with `inAppOwnershipType` `FAMILY_SHARED` (a family member's
     view of a non-consumable or subscription the organizer bought) carries the **purchaser's** `appAccountToken`, so by
     the rules above it looks like someone else's receipt. Check the field first. For `FAMILY_SHARED`, verify the JWS as
     usual (it is signed by Apple, and the transaction is present in this device's own entitlements, which is the proof the
     member is in the family), reject it only when `revocationDate` is set (the member left the family or sharing was
     turned off), and **grant the entitlement to the session's account**, keyed in the ledger by (`originalTransactionId`,
     session account) rather than by the transaction alone, so the purchaser's own grant and every member's grant coexist.
     Answer `valid`. Never answer `token_replayed` for it: that is a final verdict, the client would `finish()` the shared
     transaction and the entitlement would stop being redelivered. Consumables cannot be shared, so a shared consumable is
     `invalid` / `not_purchased`. The client treats restore results specially (a rejected restore is not finished) but a
     family-shared transaction usually arrives through `Transaction.updates` or `currentEntitlements`, so the rule belongs
     on the server.
   - **Receipts with no account token** arrive from purchases the app did not launch: offer codes and promo codes redeemed
     in the store, App Store promoted in-app purchases started outside the app, and renewals seen through
     `store_update` or `restore`. There is nothing to bind them to, so the server must pick a policy. The recommended one:
     credit the authenticated session's account on first claim, record the transaction id with that account (unique
     constraint, so the claim cannot repeat), and refuse later claims with `token_replayed`. The cost is that whoever
     submits first wins; it is bounded because a signed receipt is only available to the holder of the store account on that
     device. A stricter server answers the non-final `account_mismatch` and lets support resolve it. Either way, record the
     policy: it is a product decision, not a client one.
5. **Idempotency.** Granting must be one database transaction keyed by the store transaction id: a second request for the
   same transaction returns the same `grant_id` with `already_granted: true` and grants nothing new. Honour the
   `Idempotency-Key` header the same way.
6. **Refunds and revocations.** Subscribe to Google Real-time Developer Notifications (voided purchases, `SUBSCRIPTION_REVOKED`,
   `SUBSCRIPTION_EXPIRED`) and App Store Server Notifications V2 (`REFUND`, `REVOKE`, `EXPIRED`, `DID_CHANGE_RENEWAL_STATUS`).
   On a refund, mark the transaction refunded (later validations answer `invalid`/`refunded`), remove the entitlements
   and tell the client with the revocation message. Run a periodic voided-purchases poll as a backstop.
7. **No secrets in logs.** Do not log tokens, JWS or receipts (GabCore finding F6). Log the transaction id and the verdict.
8. **Reject platform `fake`** in production.
9. **Rate-limit** validation per account and per transaction, and return 429 for floods.

## Fake store and fake server

`store.fake` (dev builds and tests; never ship `.fake` to production):

- `FakeStore`: answers host commands. `behavior`: `.success`, `.cancel`, `.pending_then_approve` (then `approve()` or
  `decline()`), `.fail`, `.already_owned`; `fail_finishes` makes the next N finishes fail; `redeliver(txn)` replays a
  callback; `markRefunded(txn)`.
- `FakeServer`: implements the validation route over the real wire format with an idempotency ledger. `mode`: `.ok`,
  `.reject` (`reject_reason`), `.retry_later`, `.unreachable_net`; `fail_next` answers 503 N times first; `account`
  selects the authenticated account, so another account presenting a known transaction gets `token_replayed`;
  `refund(txn, buf)` marks a transaction refunded and returns the revocation JSON.
- `Driver(Coord)`: `step(&coord, now)` shuttles commands, store results and requests between the coordinator, the fake store
  and the fake server until nothing moves.

```zig
var d: store.fake.Driver(Coord) = .{ .server = .{ .grants = &.{.{ .product = "gems_100", .entitlement = "gems", .quantity = 100 }} } };
try c.beginPurchase("gems_100", "", now);
try d.step(&c, now);                       // launch, purchase, validate, finish, report
```

## Threat notes

| Threat | Defence |
|---|---|
| Client-side tampering (patched APK, memory edit, injected store result) | The client grants nothing; entitlements come only from server verdicts. A forged result fails server verification. Local state is a UX hint. |
| Replayed receipt or purchase token | Server ledger keyed by transaction id; account token bound in the signed receipt; `token_replayed`. |
| Receipt shared across accounts | Server-issued account token from `beginPurchase` (`obfuscatedAccountId`/`appAccountToken`); the server credits the bound account, not the submitter. |
| Server bug or misconfiguration rejects a paid purchase | Only final verdicts discard; every other rejection stalls the order unfinished, and a fixed server grants it on the next `kick` or start. |
| Receipt in logs or a crash dump | `Hidden` request bodies and `Secret` payloads print no bytes with `{any}` or `{f}`; do not format whole coordinators. |
| Man in the middle | TLS with certificate validation is the network layer's job (GabCore finding F1 was a client that skipped it: do not). The receipt is verified against Apple/Google, so a MITM cannot mint a valid one; the validation response is the only trust edge, so pin or at least validate the server certificate. |
| Refund abuse (buy, spend, refund) | Server refund notifications drive `revoked` events; the server tracks negative balances or locks affected grants. The coordinator never revokes by itself. |
| Dropped or killed app mid-order | Persisted table, startup recovery, idempotent server grant, finish only after the server confirmed. |
| Server outage | Bounded backoff, then `stalled`; nothing is finished or discarded, the player keeps the store transaction, `kick` retries. |
| Misconfigured server or proxy (404, captive portal) | Never rejects without an explicit `invalid` verdict. |
| Secrets in saves and logs | The table holds ids only; receipts are not logged by this module. |
| Unknown product from the store | `unknown_product` event, left unfinished. |

## Capacities and costs

`Options` (compile time): `max_orders` 8, `max_commands` 16, `max_events` 16, `payload_bytes` 16 KiB, `max_rejected` 8,
`scratch_bytes` 16 KiB. About 172 KiB for the defaults (the receipt payloads dominate: 8 x 16 KiB), all inside the
`Coordinator` value; lower `max_orders` or raise `payload_bytes` to fit your game. **Do not put it on the stack**: allocate it once
(`gpa.create`) or keep it in a global, and call `initInPlace(config, products)`; `init` returns the value and copies it. Only
the tests do that. Responses parse into the internal scratch with
a fixed-buffer allocator: no heap, and a response that does not fit simply retries. Nothing allocates per event once
initialised; the module takes no allocator at all.

Not in this module: the server verification itself, HTTP, the store SDK bindings, product price and title queries
(host UI), subscription management screens.
