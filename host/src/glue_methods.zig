//! The Java methods the host looks up on the GabKit glue classes (host/android/glue). Single source of truth for the
//! Zig callers (jni.zig) and for `scripts/android-glue-check.py`, which parses the `.class`/`.name`/`.sig` literals below
//! and verifies every one against the built dex: public static, exact descriptor. Keep one method per line.

pub const Method = struct {
    class: []const u8,
    name: []const u8,
    sig: []const u8,
};

pub const billing = struct {
    pub const start: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "start", .sig = "(Ljava/lang/String;)V" };
    pub const query_products: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "queryProducts", .sig = "()V" };
    pub const launch: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "launch", .sig = "(Ljava/lang/String;Ljava/lang/String;)V" };
    pub const finish: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "finish", .sig = "(Ljava/lang/String;I)V" };
    pub const query_unfinished: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "queryUnfinished", .sig = "()V" };
    pub const restore: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "restore", .sig = "()V" };
    pub const poll: Method = .{ .class = "dev/gabkit/glue/GkBilling", .name = "poll", .sig = "()[B" };
};

pub const ads = struct {
    pub const init: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "init", .sig = "(Ljava/lang/String;)V" };
    pub const load: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "load", .sig = "(Ljava/lang/String;)V" };
    pub const show: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "show", .sig = "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;)V" };
    pub const set_user_id: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "setUserId", .sig = "(Ljava/lang/String;)V" };
    pub const show_privacy_options: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "showPrivacyOptions", .sig = "()V" };
    pub const show_debugger: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "showDebugger", .sig = "()V" };
    pub const poll: Method = .{ .class = "dev/gabkit/glue/GkAds", .name = "poll", .sig = "()[B" };
};

pub const identity = struct {
    pub const request_server_auth_code: Method = .{ .class = "dev/gabkit/glue/GkIdentity", .name = "requestServerAuthCode", .sig = "(Ljava/lang/String;Z)V" };
    pub const poll: Method = .{ .class = "dev/gabkit/glue/GkIdentity", .name = "poll", .sig = "()[B" };
};

pub const credentials = struct {
    pub const load: Method = .{ .class = "dev/gabkit/glue/GkCredentials", .name = "load", .sig = "()[B" };
    pub const store: Method = .{ .class = "dev/gabkit/glue/GkCredentials", .name = "store", .sig = "([B)Z" };
    pub const clear: Method = .{ .class = "dev/gabkit/glue/GkCredentials", .name = "clear", .sig = "()V" };
    pub const load_save_key: Method = .{ .class = "dev/gabkit/glue/GkCredentials", .name = "loadSaveKey", .sig = "()[B" };
    pub const store_save_key: Method = .{ .class = "dev/gabkit/glue/GkCredentials", .name = "storeSaveKey", .sig = "([B)Z" };
};

pub const firebase = struct {
    pub const start: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "start", .sig = "([B)V" };
    pub const send: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "send", .sig = "([B)V" };
    pub const record_error: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "recordError", .sig = "([B)V" };
    pub const set_key: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "setKey", .sig = "([B)V" };
    pub const set_user_id: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "setUserId", .sig = "([B)V" };
    pub const test_crash: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "testCrash", .sig = "(I)V" };
    pub const record_freeze: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "recordFreeze", .sig = "([B)V" };
    pub const freeze_ended: Method = .{ .class = "dev/gabkit/glue/GkFirebase", .name = "freezeEnded", .sig = "(I)V" };
};

pub const connectivity = struct {
    pub const start: Method = .{ .class = "dev/gabkit/glue/GkConnectivity", .name = "start", .sig = "()V" };
    pub const stop: Method = .{ .class = "dev/gabkit/glue/GkConnectivity", .name = "stop", .sig = "()V" };
    pub const poll: Method = .{ .class = "dev/gabkit/glue/GkConnectivity", .name = "poll", .sig = "()[B" };
};

/// The Java methods of `dev.gabkit.glue.GkNotifications`, called by `host.notifications` on Android.
pub const notifications = struct {
    pub const reset: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "reset", .sig = "()V" };
    pub const request_needed: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "requestNeeded", .sig = "()Z" };
    pub const asked: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "asked", .sig = "()V" };
    pub const define_channel: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "defineChannel", .sig = "(Ljava/lang/String;Ljava/lang/String;I)V" };
    pub const schedule: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "schedule", .sig = "(IJLjava/lang/String;Ljava/lang/String;Ljava/lang/String;)Z" };
    pub const cancel: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "cancel", .sig = "(I)V" };
    pub const cancel_all: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "cancelAll", .sig = "()V" };
    pub const poll: Method = .{ .class = "dev/gabkit/glue/GkNotifications", .name = "poll", .sig = "()[B" };
};
