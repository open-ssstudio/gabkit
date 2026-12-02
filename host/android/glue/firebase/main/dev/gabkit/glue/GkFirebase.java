package dev.gabkit.glue;

import android.os.Bundle;
import android.os.SystemClock;

import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Firebase Analytics and Crashlytics behind gk_host.analytics and gk_host.firebase (host/src/firebase.zig).
 *
 * Native code calls {@link #send} at most once a frame with the frame's analytics records. One background worker
 * parses them and calls Firebase, so the SDL thread never waits on the SDK. Records are UTF-8, separated by U+001E,
 * fields by U+001F (src/analytics/queue.zig):
 *   e name (type name value)...   an event; type i (long), d (double) or s (text)
 *   u id                          the user id (empty clears)
 *   p name value                  a user property (empty clears)
 *   c analytics ad user_data ad_personalization   consent: 1 granted, 0 denied, empty unchanged
 *   k analytics crashlytics       collection on (1), off (0) or unchanged (empty)
 */
public final class GkFirebase {
    private static final char RECORD = '\u001e';
    private static final char FIELD = '\u001f';
    private static final ExecutorService WORKER = Executors.newSingleThreadExecutor(task -> {
        Thread thread = new Thread(task, "gk-firebase");
        thread.setDaemon(true);
        return thread;
    });

    /** The build's channel, kept for the worker: the measurement SDK drops a user property set while collection is
     *  off (consent first), so gk_channel is set again each time Analytics collection turns on. Worker thread only. */
    private static String channel;

    private GkFirebase() {}

    /** Once, after the native crash handler is installed. {@code channel} is dev, beta or release. Also forwards how
     *  earlier runs of the app ended (ApplicationExitInfo, Android 11 and newer). */
    public static void start(byte[] channel) {
        String name = new String(channel, StandardCharsets.UTF_8);
        WORKER.execute(() -> {
            GkFirebase.channel = name;
            GkFirebaseAnalytics.userProperty("gk_channel", name);
            GkFirebaseCrashlytics.exits();
        });
    }

    /** One batch of analytics records. */
    public static void send(byte[] batch) {
        WORKER.execute(() -> apply(new String(batch, StandardCharsets.UTF_8)));
    }

    /** A non-fatal error: {@code name U+001F message}. Rate-limited on the native side. */
    public static void recordError(byte[] record) {
        String[] f = pair(record);
        WORKER.execute(() -> GkFirebaseCrashlytics.recordError(f[0], f[1]));
    }

    /** A custom key, {@code key U+001F value}, set before Crashlytics' native API is ready. */
    public static void setKey(byte[] record) {
        String[] f = pair(record);
        WORKER.execute(() -> GkFirebaseCrashlytics.setKey(f[0], f[1]));
    }

    /** The user id, {@code id U+001F}, set before Crashlytics' native API is ready. */
    public static void setUserId(byte[] record) {
        String[] f = pair(record);
        WORKER.execute(() -> GkFirebaseCrashlytics.setUserId(f[0]));
    }

    /** A frozen game thread, from the native watchdog's thread: {@code message U+001F frame U+001F frame...}, each frame
     *  {@code module+0xOFFSET BUILD} (host/src/watchdog.zig). Capped per session on the native side. */
    public static void recordFreeze(byte[] record) {
        String[] f = new String(record, StandardCharsets.UTF_8).split(String.valueOf(FIELD), -1);
        StackTraceElement[] frames = frames(f);
        WORKER.execute(() -> GkFirebaseCrashlytics.recordFreeze(f[0], frames));
    }

    /** The game thread ran again after a reported freeze of {@code ms}. */
    public static void freezeEnded(int ms) {
        WORKER.execute(() -> GkFirebaseCrashlytics.freezeEnded(ms));
    }

    /** A freeze record's frames as stack elements: the module as the class, the offset as the method, the build ID
     *  prefix as the file and -2 (native) as the line. Without frames, one placeholder, as a non-fatal needs a stack. */
    static StackTraceElement[] frames(String[] f) {
        if (f.length < 2 || (f.length == 2 && f[1].isEmpty()))
            return new StackTraceElement[] {new StackTraceElement("gabkit", "freeze", "native", -2)};
        StackTraceElement[] out = new StackTraceElement[f.length - 1];
        for (int i = 1; i < f.length; i++) {
            String frame = f[i];
            int space = frame.lastIndexOf(' ');
            String build = space < 0 ? "" : frame.substring(space + 1);
            String at = space < 0 ? frame : frame.substring(0, space);
            int plus = at.lastIndexOf("+0x");
            String module = plus <= 0 ? "?" : at.substring(0, plus);
            String offset = plus < 0 ? at : at.substring(plus + 1);
            out[i - 1] = new StackTraceElement(module, offset, build.isEmpty() ? null : build, -2);
        }
        return out;
    }

    /** ActivityManager.RunningAppProcessInfo.IMPORTANCE_VISIBLE. */
    static final int IMPORTANCE_VISIBLE = 200;

    /** Whether an ApplicationExitInfo becomes a GkExit non-fatal: a reason for how a vendor or the system ends a stuck
     *  app (ANR, SIGNALED, OTHER, FREEZER, EXCESSIVE_RESOURCE_USAGE) while the app was visible or a reported freeze had
     *  not ended. The rest (routine kills of a cached app among them) are one log line, so they do not use up the
     *  session's non-fatals. */
    static boolean classifyExit(int reason, int importance, boolean duringFreeze) {
        if (importance > IMPORTANCE_VISIBLE && !duringFreeze) return false;
        switch (reason) {
            case 2: // REASON_SIGNALED
            case 6: // REASON_ANR
            case 9: // REASON_EXCESSIVE_RESOURCE_USAGE
            case 13: // REASON_OTHER
            case 14: // REASON_FREEZER
                return true;
            default:
                return false;
        }
    }

    static String exitReason(int reason) {
        String[] names = {"unknown", "exit_self", "signaled", "low_memory", "crash", "crash_native", "anr",
            "initialization_failure", "permission_change", "excessive_resource_usage", "user_requested", "user_stopped",
            "dependency_died", "other", "freezer", "package_state_change", "package_updated"};
        return reason >= 0 && reason < names.length ? names[reason] : "reason_" + reason;
    }

    /** {@code reason status importance description during_freeze}, the GkExit message. */
    static String exitLine(int reason, int status, int importance, String description, boolean duringFreeze) {
        return exitReason(reason) + " status=" + status + " importance=" + importance + " description="
            + (description == null ? "" : description) + " during_freeze=" + duringFreeze;
    }

    private static String[] pair(byte[] record) {
        String text = new String(record, StandardCharsets.UTF_8);
        int at = text.indexOf(FIELD);
        return new String[] {at < 0 ? text : text.substring(0, at), at < 0 ? "" : text.substring(at + 1)};
    }

    /** host.firebase.testCrash: 0 a Java exception on the UI thread, 3 an ANR (the UI thread blocked for 10 s). */
    public static void testCrash(int kind) {
        if (kind == 0) GkContext.ui(() -> { throw new RuntimeException("gk test crash (host.firebase.testCrash java)"); });
        else if (kind == 3) GkContext.ui(() -> SystemClock.sleep(10_000));
    }

    /** MAX revenue as Firebase's ad_impression (GkAdsRevenue). Revenue is in USD; -1 means MAX had none. */
    static void adImpression(String network, String format, String adUnit, double revenue) {
        // -1 is MAX's "unknown"; NaN and infinities are no revenue either.
        if (!(revenue >= 0) || Double.isInfinite(revenue)) return;
        WORKER.execute(() -> GkFirebaseAnalytics.adImpression(network, format, adUnit, revenue));
    }

    private static void apply(String batch) {
        int start = 0;
        while (start <= batch.length()) {
            int end = batch.indexOf(RECORD, start);
            if (end < 0) end = batch.length();
            if (end > start) {
                try {
                    record(batch.substring(start, end).split(String.valueOf(FIELD), -1));
                } catch (RuntimeException e) {
                    // A malformed record is GabKit's bug: skip it, keep the rest of the batch.
                    android.util.Log.w("GabKit", "GkFirebase: bad record: " + e);
                }
            }
            start = end + 1;
        }
    }

    private static void record(String[] f) {
        switch (f[0]) {
            case "e": {
                Bundle params = new Bundle();
                for (int i = 2; i + 2 < f.length; i += 3) {
                    if (f[i].equals("i")) params.putLong(f[i + 1], Long.parseLong(f[i + 2]));
                    else if (f[i].equals("d")) params.putDouble(f[i + 1], Double.parseDouble(f[i + 2]));
                    else params.putString(f[i + 1], f[i + 2]);
                }
                GkFirebaseAnalytics.log(f[1], params);
                break;
            }
            case "u":
                GkFirebaseAnalytics.userId(f[1].isEmpty() ? null : f[1]);
                break;
            case "p":
                GkFirebaseAnalytics.userProperty(f[1], f[2].isEmpty() ? null : f[2]);
                break;
            case "c":
                GkFirebaseAnalytics.consent(flag(f[1]), flag(f[2]), flag(f[3]), flag(f[4]));
                break;
            case "k": {
                Boolean analytics = flag(f[1]);
                Boolean crashlytics = flag(f[2]);
                if (analytics != null) {
                    GkFirebaseAnalytics.collection(analytics);
                    if (analytics && channel != null) GkFirebaseAnalytics.userProperty("gk_channel", channel);
                }
                if (crashlytics != null) GkFirebaseCrashlytics.collection(crashlytics);
                break;
            }
            default:
                android.util.Log.w("GabKit", "GkFirebase: unknown record " + f[0]);
        }
    }

    private static Boolean flag(String text) {
        return text.isEmpty() ? null : Boolean.valueOf("1".equals(text));
    }
}
