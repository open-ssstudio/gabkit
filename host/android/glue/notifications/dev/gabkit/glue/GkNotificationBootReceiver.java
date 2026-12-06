package dev.gabkit.glue;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/** Sets the stored alarms again after a reboot or an app update, and posts the ones that came due meanwhile (Glue.notifications_boot). */
public final class GkNotificationBootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        String action = intent == null ? null : intent.getAction();
        if (!Intent.ACTION_BOOT_COMPLETED.equals(action) && !Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)) return;
        try {
            GkNotifications.restore(context);
        } catch (RuntimeException failure) {
            Log.w("GabKit", "Notifications not restored", failure);
        }
    }
}
