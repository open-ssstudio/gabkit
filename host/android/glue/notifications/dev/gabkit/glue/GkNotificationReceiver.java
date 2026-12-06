package dev.gabkit.glue;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/** The alarm of a scheduled notification: posts it. Runs without the game (the app may be closed). */
public final class GkNotificationReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        try {
            GkNotifications.post(context, intent.getIntExtra(GkNotifications.EXTRA_ID, 0));
        } catch (RuntimeException failure) {
            Log.w("GabKit", "Notification not posted", failure);
        }
    }
}
