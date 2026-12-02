package dev.gabkit.glue;

/** Glue.firebase.crashlytics off: no Crashlytics SDK, every call does nothing. */
final class GkFirebaseCrashlytics {
    private GkFirebaseCrashlytics() {}

    static void recordError(String name, String message) {}

    static void collection(boolean on) {}
}
