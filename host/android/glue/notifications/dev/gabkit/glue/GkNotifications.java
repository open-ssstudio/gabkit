package dev.gabkit.glue;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.os.Build;
import android.util.Log;

import java.util.Map;

/**
 * Local notifications for host.notifications (docs/host.md "Local notifications"). A scheduled notification is an
 * inexact {@link AlarmManager#setAndAllowWhileIdle} alarm that needs no permission beyond POST_NOTIFICATIONS; it
 * survives the app being closed, and with the boot flag it is set again after a reboot or an update. The pending
 * notifications live in SharedPreferences ("n&lt;id&gt;" = time, title, body, channel), so the receiver and the boot
 * receiver need no running game. Native code calls the public static methods from the SDL thread; the receivers run on
 * the main thread and only push records to the queue that {@link #poll()} drains.
 */
public final class GkNotifications {
    private static final String TAG = "GabKit";
    private static final String PREFS = "gabkit_notifications";
    private static final String DEFAULT_CHANNEL = "gk_default";
    private static final String POST_NOTIFICATIONS = "android.permission.POST_NOTIFICATIONS";
    static final String EXTRA_ID = "gk_notification_id";
    private static final GkQueue QUEUE = new GkQueue();
    private static int published = -1;
    private static long checked;

    private GkNotifications() {}

    private static Context app() {
        return GkContext.context().getApplicationContext();
    }

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    /** 0 not asked yet, 1 granted, 2 denied (the permission, or the player's switch in the system settings). */
    private static int permission(Context context) {
        NotificationManager manager = context.getSystemService(NotificationManager.class);
        boolean enabled = manager != null && manager.areNotificationsEnabled();
        if (Build.VERSION.SDK_INT >= 33) {
            if (context.checkSelfPermission(POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return enabled ? 1 : 2;
            return prefs(context).getBoolean("asked", false) ? 2 : 0;
        }
        return enabled ? 1 : 2;
    }

    /** True when the system dialog can still show: Android 13 or later, and the permission is not granted. */
    public static boolean requestNeeded() {
        try {
            Context context = app();
            return Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED;
        } catch (RuntimeException failure) {
            return false;
        }
    }

    /** The system dialog was answered: from now on a missing permission reads as denied, not as "not asked". */
    public static void asked() {
        try {
            prefs(app()).edit().putBoolean("asked", true).apply();
            checked = 0;
        } catch (RuntimeException failure) {
            Log.w(TAG, "Notification permission answer not stored", failure);
        }
    }

    /**
     * Declares a channel. Android 13 shows the permission dialog on its own when an app creates a channel, so the
     * system channel is only made once the permission is granted (here, when the state turns granted, and when a
     * notification is posted); until then the definition waits in the preferences. importance: 0 low, 1 default, 2 high.
     */
    public static void defineChannel(String id, String name, int importance) {
        try {
            Context context = app();
            prefs(context).edit().putString("c" + id, importance + "\u001f" + name).apply();
            if (permission(context) == 1) ensureChannel(context, id);
        } catch (RuntimeException failure) {
            Log.w(TAG, "Notification channel not defined", failure);
        }
    }

    static void ensureChannel(Context context, String id) {
        NotificationManager manager = context.getSystemService(NotificationManager.class);
        if (manager == null) return;
        if (id.isEmpty()) id = DEFAULT_CHANNEL;
        if (manager.getNotificationChannel(id) != null) return;
        String saved = prefs(context).getString("c" + id, null);
        int importance = 1;
        String name = id.equals(DEFAULT_CHANNEL) ? "Notifications" : id;
        if (saved != null) {
            int cut = saved.indexOf('\u001f');
            if (cut > 0) {
                try {
                    importance = Integer.parseInt(saved.substring(0, cut));
                } catch (NumberFormatException ignored) {
                    // keep the default
                }
                name = saved.substring(cut + 1);
            }
        }
        int level = importance == 0 ? NotificationManager.IMPORTANCE_LOW
            : importance == 2 ? NotificationManager.IMPORTANCE_HIGH : NotificationManager.IMPORTANCE_DEFAULT;
        manager.createNotificationChannel(new NotificationChannel(id, name, level));
    }

    /** Sets the alarm and stores the notification. Returns false when the system refused (no alarm service). */
    public static boolean schedule(int id, long delayMs, String title, String body, String channel) {
        try {
            Context context = app();
            long at = System.currentTimeMillis() + Math.max(0L, delayMs);
            prefs(context).edit()
                .putString("n" + id, at + "\u001f" + title + "\u001f" + body + "\u001f" + channel).apply();
            return setAlarm(context, id, at);
        } catch (RuntimeException failure) {
            Log.w(TAG, "Notification not scheduled", failure);
            return false;
        }
    }

    public static void cancel(int id) {
        try {
            Context context = app();
            prefs(context).edit().remove("n" + id).apply();
            cancelAlarm(context, id);
            NotificationManager manager = context.getSystemService(NotificationManager.class);
            if (manager != null) manager.cancel(id);
        } catch (RuntimeException failure) {
            Log.w(TAG, "Notification not cancelled", failure);
        }
    }

    /** Cancels every pending alarm and removes every notification of the app from the shade. */
    public static void cancelAll() {
        try {
            Context context = app();
            SharedPreferences prefs = prefs(context);
            SharedPreferences.Editor edit = prefs.edit();
            for (String key : prefs.getAll().keySet()) {
                if (!key.startsWith("n")) continue;
                try {
                    cancelAlarm(context, Integer.parseInt(key.substring(1)));
                } catch (NumberFormatException ignored) {
                    // not one of ours
                }
                edit.remove(key);
            }
            edit.apply();
            NotificationManager manager = context.getSystemService(NotificationManager.class);
            if (manager != null) manager.cancelAll();
        } catch (RuntimeException failure) {
            Log.w(TAG, "Notifications not cancelled", failure);
        }
    }

    /** The next record: "perm" with 0, 1 or 2, or "tap" with a notification id; null when none. */
    public static byte[] poll() {
        // The permission checks are binder calls: look once a second, not every frame.
        long now = System.nanoTime();
        if (checked == 0 || now - checked > 1_000_000_000L) {
            checked = now == 0 ? 1 : now;
            publishPermission();
        }
        return QUEUE.poll();
    }

    private static void publishPermission() {
        try {
            Context context = app();
            int state = permission(context);
            if (state != published) {
                published = state;
                if (state == 1) {
                    // The dialog is answered: make the channels the game defined while it waited.
                    for (String key : prefs(context).getAll().keySet()) {
                        if (key.startsWith("c")) ensureChannel(context, key.substring(1));
                    }
                }
                QUEUE.push("perm", Integer.toString(state));
            }
        } catch (RuntimeException failure) {
            // No activity yet: the next poll tries again.
            checked = 0;
        }
    }

    static void tapped(int id) {
        QUEUE.push("tap", Integer.toString(id));
    }

    private static PendingIntent alarmIntent(Context context, int id) {
        Intent intent = new Intent(context, GkNotificationReceiver.class).putExtra(EXTRA_ID, id);
        return PendingIntent.getBroadcast(context, id, intent, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    /** Inexact on purpose: setAndAllowWhileIdle needs no SCHEDULE_EXACT_ALARM. It fires within minutes of the time, also in Doze. */
    static boolean setAlarm(Context context, int id, long atMillis) {
        AlarmManager alarms = context.getSystemService(AlarmManager.class);
        if (alarms == null) return false;
        alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMillis, alarmIntent(context, id));
        return true;
    }

    private static void cancelAlarm(Context context, int id) {
        AlarmManager alarms = context.getSystemService(AlarmManager.class);
        if (alarms != null) alarms.cancel(alarmIntent(context, id));
    }

    /** Sets every stored alarm again after a reboot or an update (alarms do not survive either); overdue ones are dropped. */
    static void restore(Context context) {
        SharedPreferences prefs = prefs(context);
        SharedPreferences.Editor edit = prefs.edit();
        long now = System.currentTimeMillis();
        for (Map.Entry<String, ?> entry : prefs.getAll().entrySet()) {
            String key = entry.getKey();
            if (!key.startsWith("n") || !(entry.getValue() instanceof String)) continue;
            try {
                int id = Integer.parseInt(key.substring(1));
                String value = (String) entry.getValue();
                long at = Long.parseLong(value.substring(0, value.indexOf('\u001f')));
                if (at > now) setAlarm(context, id, at);
                else edit.remove(key);
            } catch (RuntimeException failure) {
                edit.remove(key);
            }
        }
        edit.apply();
    }

    /** Posts the stored notification of an alarm, once. */
    static void post(Context context, int id) {
        SharedPreferences prefs = prefs(context);
        String stored = prefs.getString("n" + id, null);
        if (stored == null) return;
        prefs.edit().remove("n" + id).apply();
        String[] parts = stored.split("\u001f", 4);
        if (parts.length < 4) return;
        NotificationManager manager = context.getSystemService(NotificationManager.class);
        if (manager == null || !manager.areNotificationsEnabled()) return;
        String channel = parts[3].isEmpty() ? DEFAULT_CHANNEL : parts[3];
        ensureChannel(context, channel);
        Intent tap = new Intent(context, GkNotificationTapActivity.class).putExtra(EXTRA_ID, id);
        PendingIntent open = PendingIntent.getActivity(context, id, tap, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        int icon = context.getResources().getIdentifier("gk_notification_icon", "drawable", context.getPackageName());
        if (icon == 0) icon = context.getApplicationInfo().icon;
        Notification note = new Notification.Builder(context, channel)
            .setSmallIcon(icon)
            .setContentTitle(parts[1])
            .setContentText(parts[2])
            .setStyle(new Notification.BigTextStyle().bigText(parts[2]))
            .setAutoCancel(true)
            .setContentIntent(open)
            .build();
        manager.notify(id, note);
    }
}
