package dev.gabkit.glue;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.util.Log;

/**
 * Online and metered state of the default network for host.connectivity (docs/host.md "Connectivity"). A
 * {@link ConnectivityManager.NetworkCallback} runs on a system thread and only pushes a record when the state
 * changed; the game thread drains the queue through {@link #poll()}. Needs ACCESS_NETWORK_STATE (the glue's manifest).
 *
 * Online means the system validated the default network's internet access. It is a hint: a request can still fail.
 */
public final class GkConnectivity {
    private static final String TAG = "GabKit";
    private static final Object LOCK = new Object();
    private static final GkQueue QUEUE = new GkQueue();

    private static ConnectivityManager manager;
    private static ConnectivityManager.NetworkCallback callback;
    private static Network network;
    private static int last = -1;

    private GkConnectivity() {}

    /** Registers the callback (once). The first record follows at once with the current state, offline included. */
    public static void start() {
        synchronized (LOCK) {
            if (callback != null) return;
            try {
                Context context = GkContext.context().getApplicationContext();
                ConnectivityManager cm = context.getSystemService(ConnectivityManager.class);
                if (cm == null) return;
                ConnectivityManager.NetworkCallback cb = new ConnectivityManager.NetworkCallback() {
                    @Override
                    public void onCapabilitiesChanged(Network n, NetworkCapabilities caps) {
                        synchronized (LOCK) {
                            if (callback != this) return;
                            network = n;
                            publish(caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                                && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED),
                                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED));
                        }
                    }

                    @Override
                    public void onLost(Network n) {
                        synchronized (LOCK) {
                            if (callback != this) return;
                            // The old network's loss can arrive after the new default's capabilities.
                            if (n.equals(network)) {
                                network = null;
                                publish(false, false);
                            }
                        }
                    }
                };
                cm.registerDefaultNetworkCallback(cb);
                manager = cm;
                callback = cb;
                // With no default network the callback never fires: a game launched offline must still hear it.
                if (cm.getActiveNetwork() == null) publish(false, false);
            } catch (RuntimeException failure) {
                // SecurityException without ACCESS_NETWORK_STATE, or a dead service: the game keeps its unknown state.
                Log.w(TAG, "Connectivity callback not registered", failure);
            }
        }
    }

    /** Unregisters the callback. No record follows; the next {@link #start()} reports the state again. */
    public static void stop() {
        synchronized (LOCK) {
            if (callback == null) return;
            try {
                manager.unregisterNetworkCallback(callback);
            } catch (RuntimeException failure) {
                Log.w(TAG, "Connectivity callback not unregistered", failure);
            }
            callback = null;
            manager = null;
            network = null;
            last = -1;
            while (QUEUE.poll() != null) { /* a stale record must not outlive the registration */ }
        }
    }

    /** The next change record ("state", online, metered as 1 or 0), or null. */
    public static byte[] poll() {
        return QUEUE.poll();
    }

    private static void publish(boolean online, boolean metered) {
        int state = (online ? 1 : 0) | (metered ? 2 : 0);
        if (state == last) return;
        last = state;
        QUEUE.push("state", online ? "1" : "0", metered ? "1" : "0");
    }
}
