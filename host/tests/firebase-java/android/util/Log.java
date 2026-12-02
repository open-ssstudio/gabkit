package android.util;

/** JVM stub for the GkFirebase check. */
public final class Log {
    public static int w(String tag, String message) {
        GkLogStub.calls.append("warn ").append(message).append(';');
        return 0;
    }
}
