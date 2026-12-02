package dev.gabkit.glue;

import android.util.GkLogStub;
import java.util.concurrent.CountDownLatch;

/** Records GkFirebase's Crashlytics calls; recordError releases the test, as the worker's last task. */
final class GkFirebaseCrashlytics {
    static final CountDownLatch DONE = new CountDownLatch(1);

    static void recordError(String name, String message) {
        GkLogStub.calls.append("error ").append(name).append(':').append(message).append(';');
        DONE.countDown();
    }

    static void collection(boolean on) { GkLogStub.calls.append("crash collection ").append(on).append(';'); }

    static void setKey(String key, String value) {
        GkLogStub.calls.append("crash key ").append(key).append('=').append(value).append(';');
    }

    static void setUserId(String id) { GkLogStub.calls.append("crash user ").append(id).append(';'); }

    static void exits() { GkLogStub.calls.append("exits;"); }

    static void recordFreeze(String message, StackTraceElement[] frames) {
        GkLogStub.calls.append("freeze ").append(message);
        for (StackTraceElement frame : frames) {
            GkLogStub.calls.append(" [").append(frame.getClassName()).append(' ').append(frame.getMethodName()).append(' ')
                .append(frame.getFileName()).append(' ').append(frame.getLineNumber()).append(']');
        }
        GkLogStub.calls.append(';');
    }

    static void freezeEnded(int ms) { GkLogStub.calls.append("freeze ended ").append(ms).append(';'); }
}
