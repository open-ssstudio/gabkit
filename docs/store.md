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
var c = Coord.init(.{ .platform = .google_play, .package_name = "com.example.game" }, &catalog);

c.load(saved_bytes) catch {};                    // before startup; ignore on first run
c.startup(now);                                  // emits query_unfinished
try c.beginPurchase("gems_100", account_token, now);

while (c.nextCommand()) |cmd| switch (cmd) {     // host store glue
    .launch_purchase => |p| host.launch(p.product_id.slice(), p.account_token.slice()),
    .finish => |f| host.finish(f.transaction_id.slice(), f.mode),   // then c.onFinishResult(txn, ok, now)
    .query_unfinished => host.queryUnfinished(),                    // results via onStoreResult, then onUnfinishedDone
    .restore_purchases => host.restore(),                           // results via onStoreResult(.restore), then onRestoreDone
};
var body: [8192]u8 = undefined;                  // payload (at most Options.payload_bytes) + ~400 bytes
while (try c.nextRequest(&body, now)) |req|      // network layer: POST req.body to req.route with the session bearer
    net.send(req.id, req.route, req.body, req.idempotency_key);      // then c.onValidationResponse(req.id, status, resp, now)
while (c.nextEvent()) |ev| switch (ev) { .granted => ..., .rejected => ..., ... };
if (c.takeDirty()) { var out: [Coord.max_save_bytes]u8 = undefined; save_blob(try c.save(&out)); }
```

All slices in commands and events point into the value you received (`Str(N)` buffers), so keep the command or event
variable alive while you use them. `NetRequest.body` and `idempotency_key` are valid until the next coordinator call.

## Inputs

| Call | From | Meaning |
|---|---|---|
| `startup(now)` | game, after `load` | Ask the host for unfinished transactions. |
| `beginPurchase(product, account_token, now)` | UI | Opens an order; `ProductBusy` if the product already has one (double tap), `UnknownProduct` if not in the catalog. |
| `onStoreResult(StoreResult, now)` | host | `purchased` (needs `transaction_id` and `payload`), `pending`, `cancelled`, `failed` (with `StoreErrorKind` and the store's code). `origin` says where it came from. |
| `onUnfinishedDone(now)` | host | The unfinished query is complete. |
| `restore(now)`, `onRestoreDone(ok, now)` | UI, host | Restore purchases (iOS requires a button). |
| `onValidationResponse(id, http_status, body, now)` | network | Status 0 is a transport failure. |
| `onFinishResult(txn, ok, now)` | host | Report `ok` also when the transaction was already finished or is gone. |
| `onServerRevocation(Revocation, now)` | game | The server reported a refund or revocation (`wire.parseRevocation` reads its JSON). |
| `kick(now)` | game | On foreground or sign-in: restart `stalled` orders and skip pending backoff. |
| `tick(now)` | game | Backoff timers, lost-response timeouts. |

`StoreResult.transaction_id` is the store's stable id for one transaction: Play `orderId` (or the purchase token when
there is none), App Store `transactionId`. Printable ASCII without spaces, at most 192 bytes. `payload` is what the
server verifies: the Play purchase token, or the StoreKit 2 signed transaction (JWS). A payload over
`Options.payload_bytes` (4096) is `PayloadTooLarge`.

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

- **valid** makes finish mode `consume` (consumable) or `acknowledge` (non-consumable, subscription). **invalid**
  makes it `discard_rejected` (see Finish modes).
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
| Recovered order the store no longer returns | Dropped with a `lost` event. The game should refresh its entitlements from the server. |
| Deferred (Ask to Buy, slow payment) | Tracked as `deferred` and saved; kept across restarts even if the store does not list it, until approved, declined or failed. |
| `ITEM_ALREADY_OWNED` (`StoreErrorKind.already_owned`) | The `failed` event is emitted and a `query_unfinished` command recovers the unconsumed purchase. |
| Order table full (`OrderTableFull`) | The store keeps the transaction unfinished; it returns at the next query. Raise `Options.max_orders` if this ever happens. |
| Event queue full | The grant stays in `report_ready`; non-money events (started, cancelled, ...) are dropped and counted in `stats.dropped_events`. Drain events every frame. |

Retry: delays come from `Backoff` and the caller's clock only (no jitter: the module has no randomness). A server
`retry_after_ms` hint can lengthen a delay, never shorten it, and is capped at `max_ms`. A validation request with no
answer after `Config.request_timeout_ms` (60 s) counts as a transport failure.

**Rejection needs an explicit server verdict.** A transport failure, 401, 429, 5xx, an unreadable body, a 404 from a
mis-deployed route, a response about another transaction or product: all of these only retry. A paid purchase is never
discarded because the server was down or misconfigured.

## Finish modes

| `FinishMode` | When | Play Billing | StoreKit 2 |
|---|---|---|---|
| `consume` | server validated a consumable | `consumeAsync(purchaseToken)` | `transaction.finish()` |
| `acknowledge` | server validated a non-consumable or subscription | `acknowledgePurchase(purchaseToken)` within 3 days | `transaction.finish()` |
| `discard_rejected` | server explicitly rejected the transaction | do nothing (never acknowledge or consume), report the finish as done; Play refunds unacknowledged purchases after 3 days | `transaction.finish()` so it is not redelivered forever |

Restored transactions (`origin = .restore`) are not finished again.

## Persistence

The pending-order table is a small versioned blob; the game stores it in its save (`gk_save` module data, as bytes).
Format: [formats/store-orders.md](formats/store-orders.md). Call `takeDirty()` after each batch of calls; when it is
true, `save(&buf)` and write it. `Coord.max_save_bytes` sizes the buffer. The blob holds **transaction ids and product
ids only**: no receipt payload, no grants, no account token. After a restart the store supplies the payload again.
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

- `valid` needs `v: 1` and an HTTP 2xx. `transaction_id` and `product_id`, when present, must equal the order's, or the
  response is treated as a protocol fault (retry). At most 8 entitlements; `id` up to 48 bytes; `grant_id` up to 64.
  `grant_id` is the server's idempotency handle for the grant. Same transaction, same `grant_id`, `already_granted: true`
  on every later validation.
- `invalid` reasons: `bad_signature`, `token_replayed`, `account_mismatch`, `product_mismatch`, `refunded`,
  `not_purchased`, `malformed`, `unsupported_platform`; anything else reads as `unknown`. It is honoured only with a 200
  or a 4xx other than 401, 408, 425, 429.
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
   Check `bundleId`, `productId`, `environment` (Sandbox transactions only in non-production), `type`,
   `revocationDate` (reject revoked), `expiresDate` for subscriptions, and `appAccountToken` against the session's account.
4. **Replay across accounts.** Record the transaction id (Play: the purchase token; Apple: `originalTransactionId` for
   subscriptions) in a table with a unique constraint and the owning account. Ownership comes from the account token inside
   the signed receipt (`obfuscatedExternalAccountId`, `appAccountToken`), which the client set at launch from the
   server-issued value, never from whichever account submits the receipt first (GabCore finding F6). A receipt with no
   account token, or one that does not match the session, is `account_mismatch`; a transaction already owned by another
   account is `token_replayed`.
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
| Receipt shared across accounts | Account token from `beginPurchase` (`obfuscatedAccountId`/`appAccountToken`) checked against the session. |
| Man in the middle | TLS with certificate validation is the network layer's job (GabCore finding F1 was a client that skipped it: do not). The receipt is verified against Apple/Google, so a MITM cannot mint a valid one; the validation response is the only trust edge, so pin or at least validate the server certificate. |
| Refund abuse (buy, spend, refund) | Server refund notifications drive `revoked` events; the server tracks negative balances or locks affected grants. The coordinator never revokes by itself. |
| Dropped or killed app mid-order | Persisted table, startup recovery, idempotent server grant, finish only after the server confirmed. |
| Server outage | Bounded backoff, then `stalled`; nothing is finished or discarded, the player keeps the store transaction, `kick` retries. |
| Misconfigured server or proxy (404, captive portal) | Never rejects without an explicit `invalid` verdict. |
| Secrets in saves and logs | The table holds ids only; receipts are not logged by this module. |
| Unknown product from the store | `unknown_product` event, left unfinished. |

## Capacities and costs

`Options` (compile time): `max_orders` 8, `max_commands` 16, `max_events` 16, `payload_bytes` 4096, `scratch_bytes`
16 KiB. About 75 KiB for the defaults, all inside the `Coordinator` value. Responses parse into the internal scratch with
a fixed-buffer allocator: no heap, and a response that does not fit simply retries. Nothing allocates per event once
initialised; the module takes no allocator at all.

Not in this module: the server verification itself, HTTP, the store SDK bindings, product price and title queries
(host UI), subscription management screens.
