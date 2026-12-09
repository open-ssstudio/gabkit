// The iOS notification opt-in (see ios_bridge.m and notifications.zig). It lives in plain C so `zig build test-ios-optin` can link it on Linux.
//
// notifications.zig exports a strong `gk_ios_notifications_enabled` (1) when a game uses `host.notifications`. The weak definition here
// gives every other game the default 0: Zig's Mach-O linker does not leave a weak *reference* empty, it reports an undefined symbol,
// so the bridge must never refer to a symbol that may be absent.
__attribute__((weak)) const int gk_ios_notifications_enabled = 0;

int gk_ios_notifications_opted_in(void) {
    return gk_ios_notifications_enabled;
}
