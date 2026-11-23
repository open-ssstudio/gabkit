//! gk_store: the in-app purchase order coordinator. Headless: no I/O, no SDL, no platform code, no allocation after
//! init. The host's store glue and the network layer feed it events; it returns commands, validation requests and
//! game events. The client never grants an entitlement itself: every purchase is validated by the game server and
//! finished in the store before the game hears about it. See docs/store.md and docs/formats/store-orders.md.

pub const types = @import("types.zig");
pub const wire = @import("wire.zig");
pub const fake = @import("fake.zig");
const coordinator = @import("coordinator.zig");

pub const Coordinator = coordinator.Coordinator;
pub const Error = coordinator.Error;
pub const LoadError = coordinator.LoadError;
pub const Stats = coordinator.Stats;

pub const Str = types.Str;
pub const Platform = types.Platform;
pub const ProductKind = types.ProductKind;
pub const Product = types.Product;
pub const Origin = types.Origin;
pub const StoreResult = types.StoreResult;
pub const HostCommand = types.HostCommand;
pub const FinishMode = types.FinishMode;
pub const Event = types.Event;
pub const Grant = types.Grant;
pub const GrantList = types.GrantList;
pub const OrderState = types.OrderState;
pub const OrderView = types.OrderView;
pub const NetRequest = types.NetRequest;
pub const Revocation = types.Revocation;
pub const Config = types.Config;
pub const Options = types.Options;
pub const Backoff = types.Backoff;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
}
