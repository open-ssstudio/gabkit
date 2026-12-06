package dev.gabkit.glue;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

/**
 * The tap on a notification: records which one, brings the game forward and finishes. A broadcast receiver cannot start
 * the game from a notification (Android 12), so the tap goes through this invisible activity. It works on a cold start
 * and with the game running; the record reaches the game through {@link GkNotifications#poll()}.
 */
public final class GkNotificationTapActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        try {
            GkNotifications.tapped(getIntent().getIntExtra(GkNotifications.EXTRA_ID, 0));
            Intent launch = getPackageManager().getLaunchIntentForPackage(getPackageName());
            if (launch != null) startActivity(launch);
        } catch (RuntimeException failure) {
            Log.w("GabKit", "Notification tap not handled", failure);
        }
        finish();
    }
}
