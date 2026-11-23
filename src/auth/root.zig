//! gk_auth: the account auth protocol core. Headless: no I/O, no SDL, no platform code, no allocation after init.
//! It builds request descriptors for the game server's account routes, interprets the responses, runs the session
//! state machine (single-flight refresh, expiry from server lifetimes and the caller's clock) and PKCE for browser
//! sign-in. The credential store stays in the platform: this core emits opaque bytes for Keystore or Keychain.
//! See docs/auth.md.

pub const types = @import("types.zig");
pub const wire = @import("wire.zig");
pub const pkce = @import("pkce.zig");
const session = @import("session.zig");

pub const Session = session.Session;
pub const Error = session.Error;
pub const Stats = session.Stats;

pub const Secret = types.Secret;
pub const Str = types.Str;
pub const AuthError = types.AuthError;
pub const SessionState = types.SessionState;
pub const SessionView = types.SessionView;
pub const OpKind = types.OpKind;
pub const Provider = types.Provider;
pub const Platform = types.Platform;
pub const PlatformIdentity = types.PlatformIdentity;
pub const Request = types.Request;
pub const Command = types.Command;
pub const Event = types.Event;
pub const AuthHeader = types.AuthHeader;
pub const Config = types.Config;
pub const Options = types.Options;
pub const Routes = types.Routes;
pub const constantTimeEql = pkce.ctEql;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
}
