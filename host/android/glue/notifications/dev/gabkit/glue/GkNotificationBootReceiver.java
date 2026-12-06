package dev.gabkit.glue;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/** Sets the stored alarms again after a reboot or an app update (Glue.notifications_boot). */
public final class GkNotificationBootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        try {
            GkNotifications.restore(context);
        } catch (RuntimeException failure) {
            Log.w("GabKit", "Notifications not restored", failure);
        }
    }
}
