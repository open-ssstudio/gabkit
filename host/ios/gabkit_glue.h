/* GabKit iOS glue: C declarations of the Swift @_cdecl functions in this directory. host/src/store_ios.zig,
 * credentials.zig and identity.zig declare the same prototypes as `extern fn`; keep the three in step.
 *
 * Records are UTF-8 fields separated by U+001F (host/src/glue_wire.zig). Every poll function copies the next record
 * into `out` and returns its length, 0 when there is none, -1 when `cap` is too small (the record is dropped). */
#ifndef GABKIT_GLUE_H
#define GABKIT_GLUE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* StoreKit 2 (GkStore.swift). spec is "product_id=inapp|subs,..." */
void gk_store_start(const char *spec);
void gk_store_query_products(void);
void gk_store_launch(const char *product_id, const char *account_token);
/* mode: 0 consume, 1 acknowledge, 2 discard_rejected; StoreKit finishes in every case. */
void gk_store_finish(const char *transaction_id, int32_t mode);
void gk_store_query_unfinished(void);
void gk_store_restore(void);
int64_t gk_store_poll(uint8_t *out, size_t cap);

/* Keychain credential (GkCredentials.swift). load returns -1 when there is no blob or it does not fit. */
int64_t gk_credential_load(uint8_t *out, size_t cap);
bool gk_credential_store(const uint8_t *data, size_t len);
void gk_credential_clear(void);
/* Save-signing key (GkCredentials.swift), a second Keychain item. load returns 32 (the key, written to out), -1 when there is
 * none, -2 when the Keychain cannot be read now. store takes exactly 32 bytes. */
int64_t gk_savekey_load(uint8_t *out, size_t cap);
bool gk_savekey_store(const uint8_t *data, size_t len);

/* Game Center identity verification (GkIdentity.swift). */
void gk_identity_request_game_center(void);
int64_t gk_identity_poll(uint8_t *out, size_t cap);

#endif
