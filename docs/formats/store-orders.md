# Store order table v1

Implemented by `src/store/` (`gk_store`, `Coordinator.save` / `load`). The pending-order table a game keeps in its save so
an app kill between "the store said purchased" and "the server granted" recovers. GabKit's own format; the game stores
the bytes as opaque module data (for example base64 inside a `gk_save` module). Guide: [../store.md](../store.md).

All integers are little-endian. A blob is at most `Coordinator.max_save_bytes`.

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `GKSO` |
| 4 | 2 | `version`, 1 |
| 6 | 2 | `count`, the number of entries |
| 8 | ... | `count` entries |
| end | 4 | CRC-32 (IEEE, `std.hash.Crc32`) of every preceding byte |

Entry:

| Size | Field |
|---|---|
| 1 | `state`: 1 deferred (pending at the store), 2 purchased (store charged; validation or finish not yet complete) |
| 1 | `origin`: 0 purchase, 1 unfinished, 2 restore, 3 store_update |
| 1 | `product_len` (1..64) |
| 1 | `txn_len` (0..192; 0 only for a deferred order whose store gave no transaction id) |
| n | product id bytes |
| n | transaction id bytes |

An empty table is 12 bytes (header and CRC).

Not stored, on purpose: the receipt payload (the store returns it again at the next query), grants, account tokens, retry
counters and timers (they restart at zero), and orders that have not reached the store yet. Nothing in the blob is a secret.

`load` returns `Truncated`, `BadMagic`, `UnsupportedVersion` or `Corrupt` (bad CRC, bad lengths, unknown state or origin,
trailing bytes) and leaves the table unchanged; the caller starts empty. Entries whose product id is not in the current
catalog, or whose transaction is already tracked, are skipped. Loaded orders are `recovered` until the store redelivers
their transaction. A layout change bumps `version` and this document.
