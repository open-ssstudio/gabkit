package dev.gabkit.glue;

import com.google.firebase.crashlytics.FirebaseCrashlytics;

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
