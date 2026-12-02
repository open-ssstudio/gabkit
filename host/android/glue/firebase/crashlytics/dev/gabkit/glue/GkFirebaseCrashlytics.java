package dev.gabkit.glue;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;
import android.util.Log;

import com.google.firebase.crashlytics.FirebaseCrashlytics;

import java.util.List;

/** Crashlytics from Java: non-fatals, the collection switch, and keys and the user id until the native API is ready
 *  (afterwards they go through it). */
final class GkFirebaseCrashlytics {
    private GkFirebaseCrashlytics() {}

    /** The non-fatal's type: Crashlytics groups issues by it, so its name survives R8 (rules/firebase.pro). */
    static final class GkError extends Exception {
        GkError(String message) {
            super(message);
        }
    }

    /** A frozen game thread (host/src/watchdog.zig); its name survives R8 like GkError's. */
    static final class GkFreeze extends Exception {
        GkFreeze(String message) {
            super(message);
        }
    }

    /** How an earlier run of the app ended, from ApplicationExitInfo. */
    static final class GkExit extends Exception {
        GkExit(String message) {
            super(message);
        }
    }

    private static final String PREFS = "gk_firebase";
    /** When the last reported freeze began (wall clock ms), until it ends: tells a kill during a freeze apart. */
    private static final String FREEZE_AT = "freeze_at";
    /** The newest ApplicationExitInfo timestamp already forwarded. */
    private static final String EXIT_SEEN = "exit_seen";

    private static SharedPreferences prefs() {
        Context context = GkContext.context();
        return context == null ? null : context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    static void recordFreeze(String message, StackTraceElement[] frames) {
        SharedPreferences p = prefs();
        // Committed first: the system may kill the app before the report goes out.
        if (p != null) p.edit().putLong(FREEZE_AT, System.currentTimeMillis()).commit();
        GkFreeze freeze = new GkFreeze(message);
        freeze.setStackTrace(frames);
        FirebaseCrashlytics.getInstance().recordException(freeze);
    }

    static void freezeEnded(int ms) {
        SharedPreferences p = prefs();
        if (p != null) p.edit().remove(FREEZE_AT).commit();
        FirebaseCrashlytics crashlytics = FirebaseCrashlytics.getInstance();
        crashlytics.log("GabKit freeze ended after " + ms + " ms");
        crashlytics.setCustomKey("gk_last_freeze_ms", ms);
    }

    /** Forwards the exits since the last launch (at most the newest 5): a GkExit non-fatal or a log line each. */
    static void exits() {
        if (Build.VERSION.SDK_INT < 30) return;
        Context context = GkContext.context();
        SharedPreferences p = prefs();
        if (context == null || p == null) return;
        ActivityManager manager = context.getSystemService(ActivityManager.class);
        if (manager == null) return;
        List<ApplicationExitInfo> exits;
        try {
            exits = manager.getHistoricalProcessExitReasons(null, 0, 5);
        } catch (RuntimeException e) {
            Log.w("GabKit", "GkFirebase: exit reasons unavailable: " + e);
            return;
        }
        long seen = p.getLong(EXIT_SEEN, 0);
        long freezeAt = p.getLong(FREEZE_AT, 0);
        long newest = seen;
        FirebaseCrashlytics crashlytics = FirebaseCrashlytics.getInstance();
        for (ApplicationExitInfo exit : exits) {
            long at = exit.getTimestamp();
            if (at <= seen) continue;
            newest = Math.max(newest, at);
            boolean duringFreeze = freezeAt != 0 && freezeAt <= at;
            String line = GkFirebase.exitLine(exit.getReason(), exit.getStatus(), exit.getImportance(), exit.getDescription(), duringFreeze);
            if (GkFirebase.classifyExit(exit.getReason(), exit.getImportance(), duringFreeze)) {
                GkExit error = new GkExit(line);
                error.setStackTrace(new StackTraceElement[] {
                    new StackTraceElement("gabkit", GkFirebase.exitReason(exit.getReason()), "ApplicationExitInfo", 0)});
                crashlytics.recordException(error);
            } else {
                crashlytics.log("GkExit: " + line);
            }
        }
        p.edit().putLong(EXIT_SEEN, newest).remove(FREEZE_AT).commit();
    }

    static void recordError(String name, String message) {
        GkError error = new GkError(name + ": " + message);
        // The stack would only show this worker; the issue is told apart by its name.
        error.setStackTrace(new StackTraceElement[] {new StackTraceElement("gabkit", name, "native", 0)});
        FirebaseCrashlytics.getInstance().recordException(error);
    }

    static void collection(boolean on) {
        FirebaseCrashlytics.getInstance().setCrashlyticsCollectionEnabled(on);
    }

    static void setKey(String key, String value) {
        FirebaseCrashlytics.getInstance().setCustomKey(key, value);
    }

    static void setUserId(String id) {
        FirebaseCrashlytics.getInstance().setUserId(id);
    }
}
