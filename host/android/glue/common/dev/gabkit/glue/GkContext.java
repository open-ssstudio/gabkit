package dev.gabkit.glue;

import android.app.Activity;
import android.content.Context;
import android.os.Handler;
import android.os.Looper;

import org.libsdl.app.SDLActivity;

/** The activity and the UI thread, for glue classes. Native code calls glue methods from the SDL thread. */
final class GkContext {
    private static final Handler UI = new Handler(Looper.getMainLooper());

    private GkContext() {}

    /** Runs on the Android UI thread: now when already there, else posted. */
    static void ui(Runnable task) {
        if (Looper.myLooper() == Looper.getMainLooper()) task.run();
        else UI.post(task);
    }

    static void uiDelayed(Runnable task, long delayMs) {
        UI.postDelayed(task, delayMs);
    }

    static void cancel(Runnable task) {
        UI.removeCallbacks(task);
    }

    static Context context() {
        return SDLActivity.getContext();
    }

    /** The running activity, or null when it is gone or finishing. */
    static Activity activity() {
        Context context = SDLActivity.getContext();
        if (context instanceof Activity) {
            Activity activity = (Activity) context;
            if (!activity.isFinishing() && !activity.isDestroyed()) return activity;
        }
        return null;
    }
}
