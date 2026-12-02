package dev.gabkit.glue;

/** Glue.firebase.crashlytics off: no Crashlytics SDK, every call does nothing. */
final class GkFirebaseCrashlytics {
    private GkFirebaseCrashlytics() {}

    static void recordError(String name, String message) {}

    static void collection(boolean on) {}

    static void setKey(String key, String value) {}

    static void setUserId(String id) {}

    static void recordFreeze(String message, StackTraceElement[] frames) {}

    static void freezeEnded(int ms) {}

    static void exits() {}
}
