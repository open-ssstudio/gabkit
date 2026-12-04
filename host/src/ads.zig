//! Ads host: AppLovin MAX behind one game-facing controller (docs/ads.md, docs/host.md "AppLovin MAX host").
//!
//! The controller owns what the SDKs make awkward: consent before the first request, load retry with exponential
//! backoff, one loaded ad per format, "reward earned" versus "ad closed" bookkeeping, and pausing game audio while a
//! full-screen ad is up. Backends:
//!
//!   * Android: MAX through the Java glue (ads_android.zig, host/android/glue/ads).
//!   * Fake: scripted fill, no-fill, reward and failure, for desktop builds and tests (`Fake`).
//!
//! iOS has no MAX glue yet ("to port" in docs/ads.md); on iOS the controller reports `init_failed`.
//!
//! The client-side reward event is for UI only. A game that sells anything real (premium currency, a progression
//! item) must grant on the server-to-server callback (docs/ads.md "Reward verification") and pass `custom_data`
//! through `show` so the server can tie the callback to the request.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("glue_wire.zig");
const hostlog = @import("log.zig");

const is_android = builtin.abi.isAndroid();

const log = hostlog.scoped(.gk_ads);

pub const Format = wire.AdFormat;
pub const Geography = wire.Geography;
pub const ConsentState = wire.ConsentState;

pub const Config = struct {
    /// AppLovin SDK key (Account > Keys). From the game's build or config, never a literal in source.
    sdk_key: []const u8 = "",
    rewarded_unit: []const u8 = "",
    interstitial_unit: []const u8 = "",
    /// Required by MAX's consent flow. The flow is what shows Terms/Privacy and, for GDPR users, the Google UMP form.
    privacy_policy_url: []const u8 = "",
    terms_url: []const u8 = "",
    /// Sent to the server-to-server callback as {USER_ID}. Set the account id (or an opaque id), never a name or email.
    user_id: []const u8 = "",
    /// Comma separated advertising ids of test devices (MAX test mode). Empty in release.
    test_device_ids: []const u8 = "",
    /// Forces the consent flow geography for testing: .gdpr shows the UMP form outside the EU.
    debug_geography: enum { none, gdpr, other } = .none,
    verbose_logging: bool = false,
    /// Show MAX's alert before the GDPR form (the SDK's default is the form alone).
    gdpr_alert: bool = false,
    /// Load retry delay is `2^min(max_backoff_exponent, attempt)` seconds (AppLovin's documented formula, 64 s at 6).
    max_backoff_exponent: u8 = 6,
};

pub const ConfigError = error{
    NoSdkKey,
    /// MAX requires the privacy policy URL for its consent flow.
    NoPrivacyPolicy,
    NoAdUnits,
    /// A field holds the glue's field separator.
    BadField,
};

/// Checks what a real backend needs before any request goes out. The fake backend skips it.
pub fn validate(cfg: Config) ConfigError!void {
    if (cfg.sdk_key.len == 0) return error.NoSdkKey;
    if (cfg.privacy_policy_url.len == 0) return error.NoPrivacyPolicy;
    if (cfg.rewarded_unit.len == 0 and cfg.interstitial_unit.len == 0) return error.NoAdUnits;
}

/// The `key=value` list (separated by U+001F) that `GkAds.init` parses.
pub fn configString(buf: []u8, cfg: Config) error{ NoSpaceLeft, BadField }![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    const entries = [_]struct { []const u8, []const u8 }{
        .{ "sdk_key", cfg.sdk_key },
        .{ "rewarded_unit", cfg.rewarded_unit },
        .{ "interstitial_unit", cfg.interstitial_unit },
        .{ "privacy_policy_url", cfg.privacy_policy_url },
        .{ "terms_url", cfg.terms_url },
        .{ "user_id", cfg.user_id },
        .{ "test_device_ids", cfg.test_device_ids },
        .{ "debug_geography", switch (cfg.debug_geography) {
            .none => "",
            .gdpr => "gdpr",
            .other => "other",
        } },
        .{ "verbose", if (cfg.verbose_logging) "1" else "0" },
        .{ "gdpr_alert", if (cfg.gdpr_alert) "1" else "0" },
    };
    for (entries, 0..) |e, i| {
        if (std.mem.indexOfScalar(u8, e[1], wire.sep) != null) return error.BadField;
        w.print("{s}{s}={s}", .{ if (i == 0) "" else "\x1f", e[0], e[1] }) catch return error.NoSpaceLeft;
    }
    return w.buffered();
}

pub const State = enum {
    /// `init` not called yet.
    idle,
    /// The SDK is initializing and, on first launch, the consent flow may be on screen. No ad is requested yet.
    initializing,
    ready,
    failed,
};

pub const Event = union(enum) {
    /// Initialization and the consent flow finished; ads may load now.
    ready: struct { geography: Geography, consent: ConsentState, test_mode: bool, privacy_options_available: bool },
    init_failed,
    loaded: Format,
    /// A load failed; the controller retries in `retry_in_ms` while the format is wanted. 0 means final (no ad unit for
    /// the format).
    load_failed: struct { format: Format, code: i32, retry_in_ms: u64 },
    shown: Format,
    show_failed: struct { format: Format, code: i32 },
    /// The player earned the reward. UI only: the server-to-server callback is what grants (see the file comment).
    rewarded: struct { amount: i32 },
    clicked: Format,
    /// The ad closed. `rewarded` is whether a reward event came before: false means the player skipped it.
    closed: struct { format: Format, rewarded: bool },
    privacy_options_done: bool,
    /// One paid impression, from MAX's revenue listener: `revenue` in USD (-1 when MAX has no value) and its
    /// `precision` ("publisher_defined", "exact", "estimated" or "undefined"). With the firebase glue it also went to
    /// Firebase as `ad_impression` (docs/analytics.md). Texts longer than their buffer are cut.
    revenue: Revenue,
};

pub const Revenue = struct {
    format: Format,
    revenue: f64,
    network: Text(32) = .{},
    ad_unit: Text(32) = .{},
    placement: Text(32) = .{},
    precision: Text(20) = .{},
};

/// A short text held inline in an event (events are queued; the glue record they came from is reused).
pub fn Text(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = undefined,
        len: u8 = 0,

        pub fn init(s: []const u8) @This() {
            var t: @This() = .{};
            t.len = @intCast(@min(s.len, cap));
            @memcpy(t.buf[0..t.len], s[0..t.len]);
            return t;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

pub const AdStatus = enum { none, loading, loaded, showing };

/// Load failure code the glue answers when the build has no ad unit for the format: final, never retried.
pub const code_no_ad_unit: i32 = -3;

const FormatState = struct {
    /// A load failed in a way retrying cannot fix (no ad unit for this format).
    dead: bool = false,
    /// The game wants this format kept loaded.
    wanted: bool = false,
    status: AdStatus = .none,
    /// Consecutive failed loads.
    attempt: u8 = 0,
    /// Earliest time (controller clock, ms) the next load may start.
    retry_at: u64 = 0,
    rewarded: bool = false,
};

// ---- fake backend -------------------------------------------------------------------------------------------

pub const LoadOutcome = enum { fill, no_fill, no_ad_unit };
pub const ShowOutcome = enum {
    /// Displayed, the reward fires, the player closes it.
    reward,
    /// Displayed and closed with no reward (skipped).
    skipped,
    /// The SDK refuses to display it.
    display_error,
};

/// A scripted MAX: `load_script` and `show_script` are consumed in order (the last entry repeats), so a test says
/// "no fill twice, then fill". Answers arrive on the next `update` after the call, like the real SDK's callback.
pub const Fake = struct {
    load_script: []const LoadOutcome = &.{.fill},
    show_script: []const ShowOutcome = &.{.reward},
    /// The SDK reports ready this long after `init` (0 = on the next update).
    init_ok: bool = true,
    geography: Geography = .other,
    consent: ConsentState = .does_not_apply,
    /// Whether the SDK reports a supported CMP; null follows the geography (GDPR has one).
    has_cmp: ?bool = null,
    reward_amount: i32 = 1,
    /// Ad requests the fake saw before the SDK reported ready. Must stay 0: consent comes first.
    requests_before_ready: u32 = 0,
    loads: u32 = 0,
    shows: u32 = 0,
    privacy_shown: u32 = 0,
    /// A shown ad stays on screen until `release` (to observe the paused-audio window).
    hold_close: bool = false,
    /// Set: each displayed ad also reports this revenue (USD), as MAX's revenue listener does.
    paid_revenue: ?f64 = null,
    ready_sent: bool = false,
    inited: bool = false,
    load_cursor: usize = 0,
    show_cursor: usize = 0,
    queue: [16]wire.AdsEvent = undefined,
    head: usize = 0,
    len: usize = 0,

    fn push(self: *Fake, e: wire.AdsEvent) void {
        std.debug.assert(self.len < self.queue.len);
        self.queue[(self.head + self.len) % self.queue.len] = e;
        self.len += 1;
    }

    fn pop(self: *Fake) ?wire.AdsEvent {
        if (self.len == 0) return null;
        const e = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        self.len -= 1;
        return e;
    }

    fn pick(comptime T: type, script: []const T, cursor: *usize) T {
        const i = @min(cursor.*, script.len - 1);
        cursor.* += 1;
        return script[i];
    }

    fn init(self: *Fake) void {
        self.inited = true;
        if (self.init_ok) {
            self.push(.{ .ready = .{ .geography = self.geography, .consent = self.consent, .test_mode = true, .has_cmp = self.has_cmp orelse (self.geography == .gdpr) } });
        } else self.push(.{ .init_failed = "scripted" });
        self.ready_sent = self.init_ok;
    }

    fn load(self: *Fake, format: Format) void {
        if (!self.ready_sent) self.requests_before_ready += 1;
        self.loads += 1;
        switch (pick(LoadOutcome, self.load_script, &self.load_cursor)) {
            .fill => self.push(.{ .loaded = format }),
            .no_fill => self.push(.{ .load_failed = .{ .format = format, .code = 204, .message = "no fill" } }),
            .no_ad_unit => self.push(.{ .load_failed = .{ .format = format, .code = code_no_ad_unit, .message = "no ad unit for this format" } }),
        }
    }

    /// Closes the ad a `hold_close` show left on screen.
    pub fn release(self: *Fake, format: Format) void {
        self.push(.{ .hidden = format });
    }

    fn paid(self: *Fake, format: Format) void {
        const revenue = self.paid_revenue orelse return;
        self.push(.{ .revenue = .{ .format = format, .network = "AppLovin", .ad_unit = "fake-unit", .placement = "", .revenue = revenue, .precision = "exact" } });
    }

    fn show(self: *Fake, format: Format) void {
        if (!self.ready_sent) self.requests_before_ready += 1;
        self.shows += 1;
        switch (pick(ShowOutcome, self.show_script, &self.show_cursor)) {
            .reward => {
                self.push(.{ .displayed = format });
                self.paid(format);
                if (format == .rewarded) self.push(.{ .reward = .{ .format = format, .label = "coins", .amount = self.reward_amount } });
                if (!self.hold_close) self.push(.{ .hidden = format });
            },
            .skipped => {
                self.push(.{ .displayed = format });
                self.paid(format);
                if (!self.hold_close) self.push(.{ .hidden = format });
            },
            .display_error => self.push(.{ .display_failed = .{ .format = format, .code = -4, .message = "scripted" } }),
        }
    }
};

pub const Backend = union(enum) {
    none,
    fake: *Fake,
    android: if (is_android) @import("ads_android.zig").Backend else void,
};

/// The scripted fake is for desktop builds only: on iOS (no MAX glue yet) or any other target it must not exist, or a
/// production build would grant scripted rewards. `.none` makes `init` fail with `init_failed`.
pub fn nativeBackend(fake: *Fake) Backend {
    return backendFor(builtin.os.tag, is_android, fake);
}

pub fn backendFor(comptime os: std.Target.Os.Tag, comptime android: bool, fake: *Fake) Backend {
    if (android) return if (is_android) .{ .android = .{} } else .none;
    return switch (os) {
        .linux, .macos, .windows => .{ .fake = fake },
        else => .none,
    };
}

pub const AudioHook = struct {
    context: ?*anyopaque = null,
    /// Called with true when a full-screen ad opens and false when it closes (also when it fails to open after the
    /// pause). Pause game audio here (`audio.Mixer.pause` and `resume`).
    set_paused: *const fn (context: ?*anyopaque, paused: bool) void,
};

pub const Controller = struct {
    backend: Backend,
    config: Config = .{},
    state: State = .idle,
    audio: ?AudioHook = null,
    formats: [2]FormatState = @splat(.{}),
    /// The format on screen, if any.
    showing: ?Format = null,
    audio_paused: bool = false,
    consent: ConsentState = .unknown,
    geography: Geography = .unknown,
    test_mode: bool = false,
    privacy_options_available: bool = false,
    privacy_pending: bool = false,
    now_ms: u64 = 0,
    events: [32]Event = undefined,
    ev_head: usize = 0,
    ev_len: usize = 0,
    dropped_events: u32 = 0,
    dropped_records: u32 = 0,
    record: [2048]u8 = undefined,

    pub fn create(backend: Backend) Controller {
        return .{ .backend = backend };
    }

    fn fmt(self: *Controller, f: Format) *FormatState {
        return &self.formats[@intFromEnum(f)];
    }

    fn emit(self: *Controller, e: Event) void {
        if (self.ev_len == self.events.len) {
            self.dropped_events += 1;
            return;
        }
        self.events[(self.ev_head + self.ev_len) % self.events.len] = e;
        self.ev_len += 1;
    }

    pub fn nextEvent(self: *Controller) ?Event {
        if (self.ev_len == 0) return null;
        const e = self.events[self.ev_head];
        self.ev_head = (self.ev_head + 1) % self.events.len;
        self.ev_len -= 1;
        return e;
    }

    /// Starts the SDK and its consent flow. No ad request goes out until the `ready` event (`update` holds loads back
    /// while `state != .ready`). Call once, as early as the game can show a dialog over its first screen.
    pub fn init(self: *Controller, config: Config) void {
        std.debug.assert(self.state == .idle);
        self.config = config;
        self.state = .initializing;
        switch (self.backend) {
            .none => self.fail("no ads backend"),
            .fake => |f| f.init(),
            .android => |*a| if (comptime is_android) {
                validate(config) catch |e| return self.fail(hostlog.errorText(e));
                var buf: [4096]u8 = undefined;
                const cfg = configString(&buf, config) catch |e| return self.fail(hostlog.errorText(e));
                a.init(cfg) catch |e| self.fail(hostlog.errorText(e));
            },
        }
    }

    fn fail(self: *Controller, why: []const u8) void {
        log.warn("ads init failed: {s}", .{why});
        self.state = .failed;
        self.emit(.init_failed);
    }

    /// Keeps `format` loaded: loads now (once ready) and again after every show and every failure, with backoff.
    pub fn want(self: *Controller, format: Format) void {
        self.fmt(format).wanted = true;
    }

    pub fn unwant(self: *Controller, format: Format) void {
        self.fmt(format).wanted = false;
    }

    pub fn status(self: *const Controller, format: Format) AdStatus {
        return self.formats[@intFromEnum(format)].status;
    }

    pub fn isLoaded(self: *const Controller, format: Format) bool {
        return self.status(format) == .loaded;
    }

    /// Shows a loaded ad. False when none is loaded, another ad is showing, or the SDK is not ready (the game keeps
    /// its "watch ad" button disabled on `isLoaded`). `placement` is the MAX placement name for reporting and
    /// `custom_data` reaches the server-to-server callback as {CUSTOM_DATA}; either may be empty.
    pub fn show(self: *Controller, format: Format, placement: []const u8, custom_data: []const u8) bool {
        if (self.state != .ready or self.showing != null or !self.isLoaded(format)) return false;
        const st = self.fmt(format);
        st.status = .showing;
        st.rewarded = false;
        self.showing = format;
        switch (self.backend) {
            .none => unreachable,
            .fake => |f| f.show(format),
            .android => |*a| if (comptime is_android) a.show(format, placement, custom_data) catch |e| {
                log.warn("ad show failed: {s}", .{hostlog.errorText(e)});
                self.showFailed(format, -1);
            },
        }
        return true;
    }

    fn showFailed(self: *Controller, format: Format, code: i32) void {
        const st = self.fmt(format);
        st.status = .none;
        self.showing = null;
        self.setAudio(false);
        self.emit(.{ .show_failed = .{ .format = format, .code = code } });
    }

    /// Opens the consent form again so the player can change their choice (GDPR). Needs `privacy_options_available`.
    /// Answers `privacy_options_done`.
    pub fn showPrivacyOptions(self: *Controller) bool {
        if (self.state != .ready or self.privacy_pending or !self.privacy_options_available) return false;
        switch (self.backend) {
            .none => return false,
            .fake => |f| {
                f.privacy_shown += 1;
                self.emit(.{ .privacy_options_done = true });
            },
            .android => |*a| if (comptime is_android) {
                a.showPrivacyOptions() catch return false;
                self.privacy_pending = true;
            },
        }
        return true;
    }

    /// Opens the MAX mediation debugger (consent state, test mode, adapters). Debug builds only.
    pub fn showDebugger(self: *Controller) void {
        switch (self.backend) {
            .android => |*a| if (comptime is_android) a.showDebugger() catch {},
            else => {},
        }
    }

    pub fn setUserId(self: *Controller, user_id: []const u8) void {
        self.config.user_id = user_id;
        switch (self.backend) {
            .android => |*a| if (comptime is_android) a.setUserId(user_id) catch {},
            else => {},
        }
    }

    fn setAudio(self: *Controller, paused: bool) void {
        if (self.audio_paused == paused) return;
        self.audio_paused = paused;
        if (self.audio) |hook| hook.set_paused(hook.context, paused);
    }

    /// 2^min(max_backoff_exponent, attempt) seconds, in ms.
    pub fn retryDelayMs(self: *const Controller, attempt: u8) u64 {
        const exp: u6 = @intCast(@min(self.config.max_backoff_exponent, attempt, 20));
        return (@as(u64, 1) << exp) * 1000;
    }

    fn apply(self: *Controller, ev: wire.AdsEvent) void {
        switch (ev) {
            .ready => |r| {
                self.state = .ready;
                self.geography = r.geography;
                self.consent = r.consent;
                self.test_mode = r.test_mode;
                // AppLovin: the privacy options entry is for GDPR users only (reopening the form resets consent).
                self.privacy_options_available = r.has_cmp and r.geography == .gdpr;
                self.emit(.{ .ready = .{ .geography = r.geography, .consent = r.consent, .test_mode = r.test_mode, .privacy_options_available = self.privacy_options_available } });
            },
            .init_failed => |why| self.fail(why),
            .loaded => |f| {
                const st = self.fmt(f);
                st.status = .loaded;
                st.attempt = 0;
                self.emit(.{ .loaded = f });
            },
            .load_failed => |l| {
                const st = self.fmt(l.format);
                st.status = .none;
                if (l.code == code_no_ad_unit) {
                    st.dead = true;
                    self.emit(.{ .load_failed = .{ .format = l.format, .code = l.code, .retry_in_ms = 0 } });
                    return;
                }
                st.attempt +|= 1;
                const delay = self.retryDelayMs(st.attempt);
                st.retry_at = self.now_ms + delay;
                log.info("{s} load failed (code {d}: {s}); retry in {d} ms", .{ @tagName(l.format), l.code, l.message, delay });
                self.emit(.{ .load_failed = .{ .format = l.format, .code = l.code, .retry_in_ms = delay } });
            },
            .displayed => |f| {
                self.setAudio(true);
                self.emit(.{ .shown = f });
            },
            .display_failed => |d| {
                log.warn("{s} display failed (code {d}: {s})", .{ @tagName(d.format), d.code, d.message });
                self.showFailed(d.format, d.code);
            },
            .clicked => |f| self.emit(.{ .clicked = f }),
            .reward => |r| {
                self.fmt(r.format).rewarded = true;
                self.emit(.{ .rewarded = .{ .amount = r.amount } });
            },
            .hidden => |f| {
                const st = self.fmt(f);
                const earned = st.rewarded;
                st.status = .none; // a shown ad is spent; the next one loads from `update`
                st.rewarded = false;
                st.attempt = 0;
                st.retry_at = self.now_ms;
                self.showing = null;
                self.setAudio(false);
                self.emit(.{ .closed = .{ .format = f, .rewarded = earned } });
            },
            .revenue => |r| self.emit(.{ .revenue = .{
                .format = r.format,
                .revenue = r.revenue,
                .network = .init(r.network),
                .ad_unit = .init(r.ad_unit),
                .placement = .init(r.placement),
                .precision = .init(r.precision),
            } }),
            .cmp_done => |c| {
                self.privacy_pending = false;
                if (!c.ok) log.warn("privacy options failed: {s} {s}", .{ c.code, c.message });
                self.emit(.{ .privacy_options_done = c.ok });
            },
        }
    }

    fn poll(self: *Controller) ?wire.AdsEvent {
        switch (self.backend) {
            .none => return null,
            .fake => |f| return f.pop(),
            .android => |*a| if (comptime is_android) {
                const rec = a.poll(&self.record) catch |e| {
                    log.warn("ads record dropped: {s}", .{hostlog.errorText(e)});
                    self.dropped_records += 1;
                    return null;
                } orelse return null;
                return wire.parseAds(rec) orelse {
                    self.dropped_records += 1;
                    log.warn("ads record dropped: unreadable ({d} bytes)", .{rec.len});
                    return null;
                };
            },
        }
        return null;
    }

    fn startLoad(self: *Controller, format: Format) void {
        const st = self.fmt(format);
        st.status = .loading;
        switch (self.backend) {
            .none => {},
            .fake => |f| f.load(format),
            .android => |*a| if (comptime is_android) a.load(format) catch |e| {
                log.warn("ad load call failed: {s}", .{hostlog.errorText(e)});
                self.apply(.{ .load_failed = .{ .format = format, .code = -1, .message = "glue" } });
            },
        }
    }

    /// One game-thread step: applies the SDK's answers, then starts due loads. `now_ms` is any monotonic ms clock.
    pub fn update(self: *Controller, now_ms: u64) void {
        self.now_ms = now_ms;
        while (self.poll()) |ev| self.apply(ev);
        if (self.state != .ready) return;
        inline for (.{ Format.rewarded, Format.interstitial }) |f| {
            const st = self.fmt(f);
            if (st.wanted and !st.dead and st.status == .none and now_ms >= st.retry_at and self.showing == null) self.startLoad(f);
        }
        // A fake answers within the same step.
        while (self.poll()) |ev| self.apply(ev);
    }
};
